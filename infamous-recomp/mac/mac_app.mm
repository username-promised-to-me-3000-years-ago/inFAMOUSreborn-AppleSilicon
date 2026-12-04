/* macOS app (Apple port): the .app bundle set-up and the first-run import.
 *
 * port_mac_app_init: only inside a .app bundle (a release build started from
 * Finder). Uses ~/Library/Application Support/inFamous as the working folder
 * (settings, saves, logs, the imported game), sends the logs there when there
 * is no terminal, and reads Contents/Resources/launch.env, the launcher
 * environment from installer/infamous.toml (values already set win).
 *
 * port_mac_find_game: called by main.cpp when no game path was given and none
 * was found next to the program. Returns the imported game in the working
 * folder, or shows a window that asks for the player's disc image or game
 * folder and imports it there (import/disc_import.c). NULL if the player quits.
 *
 * The plain build-mac binary run from a terminal with a game path never gets
 * here, so the developer tooling is unchanged. */
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <crt_externs.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <pthread.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#include "../import/disc_import.h"
#include "../apple/gfx_settings.h"

/* INFAMOUS_DATA_DIR overrides the folder (tests, or a game kept on another drive). */
static NSString* data_dir(void)
{
    const char* e = getenv("INFAMOUS_DATA_DIR");
    NSString* base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString* d = (e && *e) ? [NSString stringWithUTF8String:e] : [base stringByAppendingPathComponent:@"inFamous"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

static void start_app(void);
extern "C" void port_ss_boot_late(void);   /* ppu_ss_probe.cpp */

static bool in_app_bundle(void)
{
    return [NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"app"];
}

extern "C" void port_mac_app_init(void)
{
    @autoreleasepool {
        port_gfx_live_env();   /* Resolution changes in game, terminal runs too */
        if (!in_app_bundle()) return;
        NSString* d = data_dir();
        chdir(d.fileSystemRepresentation);
        /* Save states (PORT_SAVE_STATES builds): <data folder>/saves. A value already set wins. */
        NSString* saves = [d stringByAppendingPathComponent:@"saves"];
        [NSFileManager.defaultManager createDirectoryAtPath:saves withIntermediateDirectories:YES attributes:nil error:nil];
        setenv("SS_DIR", saves.fileSystemRepresentation, 0);
        port_ss_boot_late();   /* a load asked for by the last run (Game > Load State) */
        /* Started from Finder: stdout/stderr are /dev/null. Keep a terminal
         * or a redirect as it is. */
        struct stat st;
        if (fstat(STDERR_FILENO, &st) == 0 && S_ISCHR(st.st_mode) && !isatty(STDERR_FILENO)) {
            freopen([d stringByAppendingPathComponent:@"play.out.log"].fileSystemRepresentation, "w", stdout);
            freopen([d stringByAppendingPathComponent:@"play.err.log"].fileSystemRepresentation, "w", stderr);
            setvbuf(stderr, NULL, _IONBF, 0);
        }
        port_gfx_apply_env();   /* the Graphics menu's saved choices, before launch.env */
        NSString* envp = [NSBundle.mainBundle pathForResource:@"launch" ofType:@"env"];
        FILE* f = envp ? fopen(envp.fileSystemRepresentation, "r") : NULL;
        int n = 0;
        if (f) {
            char line[4096];
            while (fgets(line, sizeof line, f)) {
                line[strcspn(line, "\r\n")] = 0;
                char* eq = strchr(line, '=');
                if (!eq || eq == line) continue;
                *eq = 0;
                setenv(line, eq + 1, 0);
                n++;
            }
            fclose(f);
        }
        fprintf(stderr, "[mac] app bundle: folder %s, launch.env %d variables\n", d.fileSystemRepresentation, n);
        start_app();
    }
}

/* ------------------------------------------------------------------------- */

@interface PortMacImport : NSObject <NSWindowDelegate>
@property(nonatomic, copy) NSString* destRoot;
@property(nonatomic, readonly) NSWindow* window;
- (void)show;
- (void)importFrom:(NSString*)path;
@end

@implementation PortMacImport {
    NSWindow*            _win;
    NSTextField*         _body;
    NSTextField*         _status;
    NSTextField*         _error;
    NSButton*            _pick;
    NSButton*            _quit;
    NSButton*            _stop;
    NSProgressIndicator* _bar;
    std::string          _source;
    std::string          _key;
    BOOL                 _pickingKey;
    BOOL                 _busy;
    volatile int         _cancel;
}

static NSTextField* label(NSString* s, CGFloat size, NSFontWeight w, NSColor* c)
{
    NSTextField* t = [NSTextField wrappingLabelWithString:s ?: @""];
    t.font = [NSFont systemFontOfSize:size weight:w];
    t.textColor = c;
    t.alignment = NSTextAlignmentCenter;
    t.translatesAutoresizingMaskIntoConstraints = NO;
    t.selectable = NO;
    return t;
}

- (NSWindow*)window { return _win; }

/* Test hook: INFAMOUS_UI_SNAPSHOT=<dir> writes the window as <dir>/ui-<tag>.png
 * (the window draws itself; no screen recording needed). */
- (void)snapshot:(NSString*)tag
{
    const char* dir = getenv("INFAMOUS_UI_SNAPSHOT");
    if (!dir || !*dir) return;
    NSView* v = _win.contentView.superview ?: _win.contentView;   /* the frame view draws the background */
    [v layoutSubtreeIfNeeded];
    [v displayIfNeeded];
    NSBitmapImageRep* rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSString* f = [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:
                   [NSString stringWithFormat:@"ui-%@.png", tag]];
    [png writeToFile:f atomically:YES];
}

/* Start an import without the open panel (the test hook INFAMOUS_IMPORT_TEST). */
- (void)importFrom:(NSString*)path
{
    _source = path.fileSystemRepresentation;
    _key.clear();
    [self run];
}

- (void)show
{
    _win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 620, 420)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                         backing:NSBackingStoreBuffered defer:NO];
    _win.title = @"inFamous";
    _win.delegate = self;
    _win.releasedWhenClosed = NO;
    _win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSTextField* title = label(@"inFamous", 30, NSFontWeightBold, NSColor.labelColor);
    _body = label(@"To play, choose your copy of the game:\n"
                   "a disc image (.iso), or a game folder (the one with PS3_GAME inside).\n\n"
                   "It needs the European disc, BCES00220. The app copies what it needs "
                   "(about 7.5 GB) into your Library folder and does not change your file.",
                  14, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _status = label(@"", 13, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _error  = label(@"", 14, NSFontWeightSemibold, NSColor.systemRedColor);
    _pick = [NSButton buttonWithTitle:@"Choose disc image or folder…" target:self action:@selector(pick:)];
    _pick.keyEquivalent = @"\r";
    _pick.controlSize = NSControlSizeLarge;
    _quit = [NSButton buttonWithTitle:@"Quit" target:self action:@selector(quit:)];
    _quit.controlSize = NSControlSizeLarge;
    _stop = [NSButton buttonWithTitle:@"Stop" target:self action:@selector(stop:)];
    _stop.controlSize = NSControlSizeLarge;
    _stop.hidden = YES;
    _bar = [NSProgressIndicator new];
    _bar.indeterminate = NO;
    _bar.minValue = 0;
    _bar.maxValue = 1;
    _bar.hidden = YES;
    _bar.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView* buttons = [NSStackView new];
    [buttons setViews:@[ _quit, _pick, _stop ] inGravity:NSStackViewGravityCenter];   /* centred row */
    buttons.spacing = 12;
    NSStackView* st = [NSStackView stackViewWithViews:@[ title, _body, _bar, _status, _error, buttons ]];
    st.orientation = NSUserInterfaceLayoutOrientationVertical;
    st.alignment = NSLayoutAttributeCenterX;
    st.spacing = 16;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    NSView* cv = _win.contentView;
    [cv addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:32],
        [st.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-32],
        [st.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
        [st.topAnchor constraintGreaterThanOrEqualToAnchor:cv.topAnchor constant:28],
        [st.bottomAnchor constraintLessThanOrEqualToAnchor:cv.bottomAnchor constant:-28],
        [buttons.widthAnchor constraintEqualToAnchor:st.widthAnchor],
        [_body.widthAnchor constraintEqualToAnchor:st.widthAnchor],
        [_status.widthAnchor constraintEqualToAnchor:st.widthAnchor],
        [_error.widthAnchor constraintEqualToAnchor:st.widthAnchor],
        [_bar.widthAnchor constraintEqualToAnchor:st.widthAnchor],
    ]];
    [_win center];
    [_win makeKeyAndOrderFront:nil];
    [self snapshot:@"start"];
}

- (void)setBusy:(BOOL)busy
{
    _busy = busy;
    _pick.hidden = busy;
    _quit.hidden = busy;
    _stop.hidden = !busy;
    _bar.hidden = !busy;
    if (busy) { _error.stringValue = @""; _bar.doubleValue = 0; }
}

- (void)showError:(NSString*)msg
{
    [self setBusy:NO];
    _status.stringValue = @"";
    _error.stringValue = msg ?: @"";
    _pick.title = _pickingKey ? @"Choose disc key (.dkey)…" : @"Choose disc image or folder…";
}

- (void)pick:(id)sender
{
    NSOpenPanel* p = [NSOpenPanel openPanel];
    p.allowsMultipleSelection = NO;
    if (_pickingKey) {
        p.canChooseFiles = YES;
        p.canChooseDirectories = NO;
        p.message = @"Choose the disc key file (.dkey) for this disc image.";
    } else {
        p.canChooseFiles = YES;
        p.canChooseDirectories = YES;
        p.message = @"Choose the inFamous disc image (.iso), or the game folder with PS3_GAME inside.";
    }
    p.prompt = @"Choose";
    [p beginSheetModalForWindow:_win completionHandler:^(NSModalResponse r) {
        if (r != NSModalResponseOK || !p.URL) return;
        if (self->_pickingKey) {
            self->_key = p.URL.fileSystemRepresentation;
        } else {
            self->_source = p.URL.fileSystemRepresentation;
            self->_key.clear();
        }
        [self run];
    }];
}

- (void)run
{
    const std::string src = _source, key = _key, dest = self.destRoot.fileSystemRepresentation;
    fprintf(stderr, "[import] source %s%s%s\n", src.c_str(), key.empty() ? "" : ", key ", key.c_str());
    [self setBusy:YES];
    _status.stringValue = @"Checking…";
    _cancel = 0;
    id activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityIdleSystemSleepDisabled
                                                               reason:@"Importing the game"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char err[1024] = "";
        di_info info;
        di_status s = di_probe(src.c_str(), key.empty() ? NULL : key.c_str(), &info, err, sizeof err);
        if (s == DI_OK) {
            di_callbacks cb;
            cb.progress = [](void* ctx, double f, const char* what) {
                PortMacImport* me = (__bridge PortMacImport*)ctx;
                NSString* w = [NSString stringWithUTF8String:what ?: ""];
                dispatch_async(dispatch_get_main_queue(), ^{ [me progress:f status:w]; });
            };
            cb.ctx = (__bridge void*)self;
            cb.cancel = &self->_cancel;
            s = di_import(src.c_str(), key.empty() ? NULL : key.c_str(), dest.c_str(), &cb, err, sizeof err);
        }
        fprintf(stderr, "[import] %s%s%s\n", di_status_name(s), err[0] ? ": " : "", err);
        NSString* msg = [NSString stringWithUTF8String:err];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSProcessInfo.processInfo endActivity:activity];
            [self finished:s message:msg];
        });
    });
}

- (void)progress:(double)f status:(NSString*)what
{
    _bar.doubleValue = f;
    _status.stringValue = [NSString stringWithFormat:@"%d%%  %@", (int)(f * 100), what];
    static bool shot;
    if (!shot && f >= 0.3) { shot = true; [self snapshot:@"progress"]; }
}

- (void)finished:(di_status)s message:(NSString*)msg
{
    if (s == DI_ERR_NEED_KEY || s == DI_ERR_BAD_KEY) {
        _pickingKey = YES;
        [self showError:msg];
        [self snapshot:@"needkey"];
        return;
    }
    _pickingKey = NO;
    if (s != DI_OK) { [self showError:msg]; [self snapshot:@"error"]; return; }
    [self setBusy:NO];
    _pick.hidden = YES;
    _quit.hidden = YES;
    _status.stringValue = @"Done. Starting the game…";
    [self snapshot:@"done"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self->_win orderOut:nil];
        [NSApp stopModalWithCode:NSModalResponseOK];
    });
}

- (void)stop:(id)sender
{
    _cancel = 1;
    _status.stringValue = @"Stopping…";
}

- (void)quit:(id)sender
{
    [_win orderOut:nil];
    [NSApp stopModalWithCode:NSModalResponseCancel];
}

- (BOOL)windowShouldClose:(NSWindow*)w
{
    if (_busy) { [self stop:nil]; return NO; }
    [self quit:nil];
    return NO;
}

@end

/* Graphics menu: Resolution 720p ... 360p, Shadows On / Near Only / Off and
 * Frame rate Unlocked / 40 / 30 fps, applied at once. Saved for the next
 * start only in the app bundle (a terminal run keeps its own env). Resolution
 * is greyed out when it cannot change in game (RENDER_SCALE_LIVE=0 or
 * RENDER_SCALE_PHASE). Tags: percent x 10. */
@interface PortGfxMenu : NSObject <NSMenuItemValidation>
@end
@implementation PortGfxMenu
- (void)setShadows:(NSMenuItem*)item
{
    port_gfx_set_shadows((long)item.tag, in_app_bundle());
}
- (void)setFrameRate:(NSMenuItem*)item
{
    port_gfx_set_frame_rate((long)item.tag, in_app_bundle());
}
- (void)setResolution:(NSMenuItem*)item
{
    port_gfx_set_render_scale((double)item.tag / 10.0, in_app_bundle());
}
- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    if (item.action == @selector(setResolution:)) {
        item.state = fabs((double)item.tag / 10.0 - rsx_engine_render_scale_pc()) < 0.7
                   ? NSControlStateValueOn : NSControlStateValueOff;
        return rsx_engine_render_scale_live() != 0;
    }
    if (item.action == @selector(setShadows:))
        item.state = item.tag == port_gfx_shadows_now() ? NSControlStateValueOn : NSControlStateValueOff;
    else if (item.action == @selector(setFrameRate:))
        item.state = item.tag == port_gfx_frame_rate_now() ? NSControlStateValueOn : NSControlStateValueOff;
    return YES;
}
@end

/* ------------------------------------------------------------------------- */
/* Save states (PORT_SAVE_STATES builds, ppu_ss_probe.cpp; other builds: none of
 * this shows). The .app keeps them in <data folder>/saves (SS_DIR); a terminal
 * run only with SS_DIR=<dir>.
 *   Game > Save State (Cmd-S): save.ss.
 *   Game > Load State (Cmd-L) / Load Quit Save: save.ss / auto.ss. A load only
 *   works at process start: it leaves the marker (port_ss_load_next) and the
 *   process starts again in place (execv), which loads it.
 *   Quitting (Cmd-Q, the Dock, log out, closing the game window) saves auto.ss first.
 *   At start a usable auto.ss (this build's) brings "Resume where you left
 *   off?". SS_RESUME=1 resumes, SS_RESUME=0 never asks; a headless run never
 *   asks.
 *   MENU_SCRIPT="<secs>:<step>,..." (test; steps save, load0, load1, quit):
 *   those menu actions at those seconds after the game starts.
 *   MENU_SCRIPT_NEXT: the MENU_SCRIPT of the start after a load. */
extern "C" int  port_ss_available(void);
extern "C" int  port_ss_dir(char* out, size_t n);
extern "C" int  port_ss_save_async(const char* path, void (*done)(int ok, void* user), void* user);
extern "C" int  port_ss_save_busy(void);
extern "C" int  port_ss_load_next(const char* name);
extern "C" int  port_ss_resume_offer(void);
extern "C" int  port_ss_resume_take(int yes);

static const char* const kSaveFile[2] = { "save.ss", "auto.ss" };
static volatile int s_game_started;   /* the game thread runs: a save makes sense */
static volatile int s_quitting;
static int s_headless;                /* no window, no AppKit loop: no notes, no dialogs */

static NSString* ss_path(int slot)
{
    char d[1024];
    if (!port_ss_dir(d, sizeof d)) return nil;
    return [[NSString stringWithUTF8String:d] stringByAppendingPathComponent:@(kSaveFile[slot])];
}

static NSDate* ss_date(int slot)
{
    NSString* p = ss_path(slot);
    NSDictionary* a = p ? [NSFileManager.defaultManager attributesOfItemAtPath:p error:nil] : nil;
    return a.fileModificationDate;
}

static NSString* when(NSDate* d)
{
    NSDateFormatter* f = [NSDateFormatter new];
    f.dateStyle = NSDateFormatterMediumStyle;
    f.timeStyle = NSDateFormatterShortStyle;
    f.doesRelativeDateFormatting = YES;
    return [f stringFromDate:d];
}

/* A short note under the window title ("Saving…", "State saved"). Main thread. */
static void show_note(NSString* s)
{
    NSWindow* w = NSApp.mainWindow ?: NSApp.keyWindow ?: NSApp.windows.firstObject;
    if (!w) return;
    if (@available(macOS 11.0, *)) {
        w.subtitle = s;
        static unsigned gen;
        const unsigned g = ++gen;
        if (![s hasSuffix:@"…"])
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (gen == g) w.subtitle = @"";
            });
    }
}

static void note_async(NSString* s)
{
    if (!s_headless) dispatch_async(dispatch_get_main_queue(), ^{ show_note(s); });
}

/* Runs on the save thread when a save ends. user: 0 menu save, 1 quit save. */
static void save_done(int ok, void* user)
{
    if ((intptr_t)user == 1) {
        fprintf(stderr, "[mac] quit: %s\n", ok ? "saved auto.ss" : "the save FAILED, quitting anyway");
        fflush(NULL);
        _exit(0);
    }
    note_async(ok ? @"State saved" : @"Save failed");
}

static int can_save(void) { return s_game_started && port_ss_available(); }

static void menu_save(void)
{
    NSString* p = ss_path(0);
    if (!can_save() || !p || s_quitting) return;
    if (!port_ss_save_async(p.fileSystemRepresentation, save_done, (void*)0)) {
        note_async(@"A save is still running");
        return;
    }
    note_async(@"Saving…");
}

static void* quit_watchdog(void*)
{
    sleep(30);
    fprintf(stderr, "[mac] quit: the save took over 30 s, quitting\n");
    fflush(NULL);
    _exit(0);
}

static void* quit_thread(void*)
{
    pthread_setname_np("quit-save");
    pthread_t w;
    if (pthread_create(&w, NULL, quit_watchdog, NULL) == 0) pthread_detach(w);
    while (port_ss_save_busy()) usleep(20000);   /* a menu save first */
    NSString* p = ss_path(1);
    if (!p || !port_ss_save_async(p.fileSystemRepresentation, save_done, (void*)1)) save_done(0, (void*)1);
    return NULL;
}

/* Quit with a save of auto.ss. Any thread. */
static void quit_saving(void)
{
    if (__atomic_exchange_n(&s_quitting, 1, __ATOMIC_ACQ_REL)) return;
    fprintf(stderr, "[mac] quit: saving auto.ss\n");
    note_async(@"Saving…");
    pthread_t t;
    if (pthread_create(&t, NULL, quit_thread, NULL) == 0) pthread_detach(t);
    else save_done(0, (void*)1);
}

/* Starts this program again in place; the new start reads the load marker. */
static void relaunch(void)
{
    char path[4096];
    uint32_t n = sizeof path;
    if (_NSGetExecutablePath(path, &n) != 0) { fprintf(stderr, "[mac] restart: no program path\n"); _exit(1); }
    unsetenv("SS_LOAD");
    const char* next = getenv("MENU_SCRIPT_NEXT");
    if (next && *next) { setenv("MENU_SCRIPT", next, 1); unsetenv("MENU_SCRIPT_NEXT"); }
    else unsetenv("MENU_SCRIPT");   /* the script ran in this start */
    fprintf(stderr, "[mac] starting again to load the save\n");
    fflush(NULL);
    execv(path, *_NSGetArgv());
    fprintf(stderr, "[mac] restart failed (errno %d)\n", errno);
    _exit(1);
}

static void do_load(int slot)
{
    if (!port_ss_load_next(kSaveFile[slot])) {
        fprintf(stderr, "[mac] load %s: no marker written\n", kSaveFile[slot]);
        note_async(@"Load failed");
        return;
    }
    fprintf(stderr, "[mac] load %s\n", kSaveFile[slot]);
    relaunch();
}

static void* script_thread(void* p)
{
    pthread_setname_np("menu-script");
    char* s = (char*)p;
    const double t0 = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    char* save = NULL;
    for (char* tok = strtok_r(s, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        const char* c = strchr(tok, ':');
        if (!c) continue;
        const double at = atof(tok);
        for (;;) {
            const double now = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9 - t0;
            if (now >= at) break;
            usleep((useconds_t)fmin(200000.0, (at - now) * 1e6));
        }
        c++;
        fprintf(stderr, "[mac] menu script %.0f s: %s\n", at, c);
        if (!strcmp(c, "save")) menu_save();
        else if (!strcmp(c, "load0") || !strcmp(c, "load1")) do_load(c[4] - '0');
        else if (!strcmp(c, "quit")) quit_saving();
    }
    return NULL;
}

/* "Resume where you left off?" before the game starts. */
static void resume_ask(void)
{
    if (port_ss_resume_offer() != 1) return;
    const char* r = getenv("SS_RESUME");
    if (r && *r == '1') { port_ss_resume_take(1); return; }
    if (s_headless) { port_ss_resume_take(0); return; }
    start_app();
    if (@available(macOS 14.0, *)) [NSApp activate];
    else                           [NSApp activateIgnoringOtherApps:YES];
    NSAlert* a = [NSAlert new];
    a.messageText = @"Resume where you left off?";
    NSDate* d = ss_date(1);
    a.informativeText = d ? [NSString stringWithFormat:@"Saved %@.", when(d)] : @"";
    [a addButtonWithTitle:@"Resume"];
    [a addButtonWithTitle:@"New Start"].keyEquivalent = @"\033";
    fprintf(stderr, "[mac] asking: resume auto.ss?\n");
    port_ss_resume_take([a runModal] == NSAlertFirstButtonReturn);
}

@interface PortSaveMenu : NSObject <NSMenuItemValidation, NSWindowDelegate, NSApplicationDelegate>
@end
@implementation PortSaveMenu
- (void)saveState:(id)sender
{
    menu_save();
}
- (void)loadState:(NSMenuItem*)item
{
    const int slot = item.tag ? 1 : 0;
    NSDate* d = ss_date(slot);
    if (!d) return;
    NSAlert* a = [NSAlert new];
    a.messageText = slot ? @"Load the save from when you last quit?" : @"Load the saved state?";
    a.informativeText = [NSString stringWithFormat:@"Saved %@. The game starts again from there; "
                                                   @"progress since then is lost.", when(d)];
    [a addButtonWithTitle:@"Load"];
    [a addButtonWithTitle:@"Cancel"];
    NSWindow* w = NSApp.mainWindow ?: NSApp.keyWindow;
    void (^go)(NSModalResponse) = ^(NSModalResponse r) {
        if (r == NSAlertFirstButtonReturn) do_load(slot);
    };
    if (w) [a beginSheetModalForWindow:w completionHandler:go];
    else   go([a runModal]);
}
/* Every quit (Cmd-Q, the Dock, log out): save auto.ss first; save_done ends the process. */
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)app
{
    if (!can_save()) return NSTerminateNow;
    quit_saving();
    return NSTerminateLater;
}
- (BOOL)windowShouldClose:(NSWindow*)w
{
    if (!can_save()) return YES;
    quit_saving();
    return NO;
}
- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    const int busy = port_ss_save_busy() || s_quitting;
    if (item.action == @selector(saveState:)) return can_save() && !busy;
    if (item.action == @selector(loadState:)) {
        NSDate* d = ss_date(item.tag ? 1 : 0);
        NSString* t = item.tag ? @"Load Quit Save" : @"Load State";
        item.title = d ? [NSString stringWithFormat:@"%@ (%@)", t, when(d)] : t;
        return d && !busy;
    }
    return YES;
}
@end

static PortSaveMenu* s_save_menu;

/* The app menu (the Metal backend's window comes without one). */
static void build_menu(void)
{
    if (NSApp.mainMenu) return;
    NSMenu* bar = [NSMenu new];
    NSMenuItem* appItem = [NSMenuItem new];
    [bar addItem:appItem];
    NSMenu* app = [[NSMenu alloc] initWithTitle:@"inFamous"];
    [app addItemWithTitle:@"Hide inFamous" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem* others = [app addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    others.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    [app addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Quit inFamous" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = app;
    if (port_ss_available()) {   /* save-state build: Game menu, Quit saves first */
        s_save_menu = [PortSaveMenu new];
        NSApp.delegate = s_save_menu;   /* applicationShouldTerminate: (NSApp keeps it weak; s_save_menu holds it) */
        NSMenuItem* gameItem = [NSMenuItem new];
        [bar addItem:gameItem];
        NSMenu* game = [[NSMenu alloc] initWithTitle:@"Game"];
        [game addItemWithTitle:@"Save State" action:@selector(saveState:) keyEquivalent:@"s"].target = s_save_menu;
        NSMenuItem* l0 = [game addItemWithTitle:@"Load State" action:@selector(loadState:) keyEquivalent:@"l"];
        l0.target = s_save_menu;
        l0.tag = 0;
        NSMenuItem* l1 = [game addItemWithTitle:@"Load Quit Save" action:@selector(loadState:) keyEquivalent:@""];
        l1.target = s_save_menu;
        l1.tag = 1;
        gameItem.submenu = game;
        /* The game window (made by the Metal backend, no delegate): closing it quits with a save. */
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification* n) {
            NSWindow* w = n.object;
            if (s_game_started && !w.delegate) w.delegate = s_save_menu;
        }];
    }
    NSMenuItem* winItem = [NSMenuItem new];
    [bar addItem:winItem];
    NSMenu* wm = [[NSMenu alloc] initWithTitle:@"Window"];
    [wm addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [wm addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    NSMenuItem* fs = [wm addItemWithTitle:@"Toggle Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fs.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    winItem.submenu = wm;
    static PortGfxMenu* gfx;
    gfx = [PortGfxMenu new];
    NSMenuItem* gfxItem = [NSMenuItem new];
    [bar insertItem:gfxItem atIndex:1];
    NSMenu* gm = [[NSMenu alloc] initWithTitle:@"Graphics"];
    [gm addItemWithTitle:@"Resolution" action:nil keyEquivalent:@""].enabled = NO;
    const struct { NSString* title; long tenths; } scales[] = {
        { @"720p", 1000 }, { @"630p", 875 }, { @"540p", 750 }, { @"450p", 625 }, { @"360p", 500 } };
    for (const auto& o : scales) {
        NSMenuItem* it = [gm addItemWithTitle:o.title action:@selector(setResolution:) keyEquivalent:@""];
        it.target = gfx;
        it.tag = o.tenths;
        it.indentationLevel = 1;
    }
    [gm addItem:NSMenuItem.separatorItem];
    [gm addItemWithTitle:@"Shadows" action:nil keyEquivalent:@""].enabled = NO;
    const struct { NSString* title; long value; } shadows[] = {
        { @"On", PORT_GFX_SHADOWS_ON }, { @"Near Only", PORT_GFX_SHADOWS_NEAR }, { @"Off", PORT_GFX_SHADOWS_OFF } };
    for (const auto& o : shadows) {
        NSMenuItem* it = [gm addItemWithTitle:o.title action:@selector(setShadows:) keyEquivalent:@""];
        it.target = gfx;
        it.tag = o.value;
        it.indentationLevel = 1;
    }
    [gm addItem:NSMenuItem.separatorItem];
    [gm addItemWithTitle:@"Frame rate" action:nil keyEquivalent:@""].enabled = NO;
    const struct { NSString* title; long value; } rates[] = {
        { @"Unlocked", 0 }, { @"40 fps", 40 }, { @"30 fps", 30 } };
    for (const auto& o : rates) {
        NSMenuItem* it = [gm addItemWithTitle:o.title action:@selector(setFrameRate:) keyEquivalent:@""];
        it.target = gfx;
        it.tag = o.value;
        it.indentationLevel = 1;
    }
    gfxItem.submenu = gm;
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = wm;
}

/* NSApp as the Metal backend makes it (rsx_metal_backend.m create_window
 * uses the same shared NSApplication), plus the menu. Main thread. */
static void start_app(void)
{
    static bool done = false;
    if (done) return;
    done = true;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    build_menu();
    [NSApp finishLaunching];
}

/* With a window, the Metal backend creates it and pumps its events on the
 * main thread (dispatch_sync to the main queue from the RSX thread). So the
 * main thread must run the AppKit loop, and the game runs on a thread of its
 * own (as on iOS, ios_shell.mm). Headless runs keep the game on the main
 * thread, as before. */
struct PortMacGame { int (*fn)(void*); void* arg; };

extern "C" void port_mac_kbm_install(void);

static void* port_mac_game_thread(void* p)
{
    pthread_setname_np("game-main");
    PortMacGame g = *(PortMacGame*)p;
    exit(g.fn(g.arg));   /* what returning from main() would do */
}

extern "C" int port_mac_run_game(int (*fn)(void*), void* arg)
{
    /* NFS port #4: while the game runs, ask macOS not to treat it as idle.
     * Without LatencyCritical a covered window or a sleeping display lets App
     * Nap move the threads to the efficiency cores (NFS ProStreet fell to
     * 16 fps). Held for the life of the process. MAC_LATENCY=0 turns it off. */
    {
        const char* lc = getenv("MAC_LATENCY");
        if (!(lc && *lc == '0')) {
            static id s_playing;
            s_playing = [NSProcessInfo.processInfo
                beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                                  reason:@"Playing"];
            (void)s_playing;   /* held, never read */
        }
    }
    const char* hl = getenv("PS3RECOMP_METAL_HEADLESS");
    s_headless = hl && *hl && *hl != '0';
    if (port_ss_available()) {
        resume_ask();
        const char* ms = getenv("MENU_SCRIPT");
        pthread_t st;
        if (ms && *ms && pthread_create(&st, NULL, script_thread, strdup(ms)) == 0) pthread_detach(st);
    }
    s_game_started = 1;
    if (s_headless) return fn(arg);
    static PortMacGame g;
    g = { fn, arg };
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 64u * 1024 * 1024);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_t t;
    const int err = pthread_create(&t, &attr, port_mac_game_thread, &g);
    pthread_attr_destroy(&attr);
    if (err != 0) {
        fprintf(stderr, "[mac] could not start the game thread (%d)\n", err);
        return 1;
    }
    @autoreleasepool {
        start_app();
        port_mac_kbm_install();   /* keyboard + mouse controls (mac_kbm.mm) */
    }
    [NSApp run];   /* never returns: the game thread, Quit or closing the window ends the process */
    return 0;
}

extern "C" const char* port_mac_find_game(char* out, size_t len)
{
    @autoreleasepool {
        NSString* d = data_dir();
        if (di_installed(d.fileSystemRepresentation, out, len)) {
            fprintf(stderr, "[mac] game: %s\n", out);
            return out;
        }
        fprintf(stderr, "[mac] no game in %s: showing the import window\n", d.fileSystemRepresentation);
        start_app();
        if (@available(macOS 14.0, *)) [NSApp activate];
        else                           [NSApp activateIgnoringOtherApps:YES];

        PortMacImport* ui = [PortMacImport new];
        ui.destRoot = d;
        [ui show];
        if (const char* t = getenv("INFAMOUS_IMPORT_TEST"); t && *t) {
            NSString* src = [NSString stringWithUTF8String:t];
            dispatch_async(dispatch_get_main_queue(), ^{ [ui importFrom:src]; });
        }
        const NSModalResponse r = [NSApp runModalForWindow:ui.window];
        if (r != NSModalResponseOK) {
            fprintf(stderr, "[mac] import window closed\n");
            return NULL;
        }
        if (!di_installed(d.fileSystemRepresentation, out, len)) return NULL;
        fprintf(stderr, "[mac] game: %s\n", out);
        return out;
    }
}
