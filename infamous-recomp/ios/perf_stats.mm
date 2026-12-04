/* Performance stats on screen (Apple port: iOS, iPadOS, tvOS).
 *
 * The in-game menu's "Stats" row (game_menu.mm) or the Settings page
 * (ios/Settings.bundle), key "PerfStats": 0 off (default), 1 FPS (one line),
 * 2 Full. PERF_STATS=0/1/2 in the environment sets it at start (tests); a
 * change in the menu or the Settings app still applies. Once a second:
 *
 *   30 fps · max 41 ms              game frames a second; the longest frame
 *   GPU 62% · CPU 3.1 cores · warm  GPU time (overlap counted once), the
 *                                   app's CPU time, the thermal state
 *   540p MetalFX · 2.1 GB, 1.4 free resolution, upscaler, the memory iOS
 *                                   counts against the app, memory left
 *
 * Frames and GPU time come from rsx_metal_backend.m (rsx_metal_perf_take),
 * counted only while the stats are on. The text turns orange when the
 * device is hot (the OS slows the chips) and red at critical. It sits under
 * the touch controls' MENU button when they show, else top left; it never
 * takes a touch. Also logged as [perf] every 10 s.
 */
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <sys/resource.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern "C" void   rsx_metal_perf_enable(int on);                                    /* rsx_metal_backend.m */
extern "C" void   rsx_metal_perf_take(unsigned* frames, double* max_ms, double* gpu_ms);
extern "C" int    rsx_metal_metalfx_now(void);
extern "C" double rsx_engine_render_scale_pc(void);                                 /* rsx_draw_engine.c */
extern "C" double port_touch_pad_clear_y(void);   /* touch_pad.mm: bottom of the MENU button, 0 when hidden */

static UIView*  s_host;
static UIView*  s_box;
static UILabel* s_label;
static NSTimer* s_timer;
static int      s_mode;               /* shown now: 0 off, 1 FPS, 2 full */
static long     s_saved_applied = -2; /* the saved value last applied */
static double   s_t0, s_cpu0;
static unsigned s_tick;

static double now_s(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static double cpu_s(void)
{
    struct rusage u;
    if (getrusage(RUSAGE_SELF, &u) != 0) return 0;
    return (double)u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + (double)u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6;
}

static double footprint_gb(void)
{
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) return 0;
    return (double)vi.phys_footprint / (1024.0 * 1024.0 * 1024.0);
}

/* The saved choice, 0..2 (0 when never set). */
static long saved_mode(void)
{
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"PerfStats"];
    if (![v respondsToSelector:@selector(integerValue)]) return 0;
    const long m = (long)[v integerValue];
    return m <= 0 ? 0 : m >= 2 ? 2 : 1;
}

static void place(void)
{
    const CGFloat p = TARGET_OS_TV ? 12 : 5;
    const CGSize ts = [s_label sizeThatFits:CGSizeMake(1000, 1000)];
    const CGFloat w = ceil(ts.width) + 2 * p, h = ceil(ts.height) + 2 * p;
    const UIEdgeInsets in = s_host.safeAreaInsets;
    const double pad_y = port_touch_pad_clear_y();
    CGFloat x, y;
    if (pad_y > 0) {   /* touch controls: under the MENU button, in the middle */
        x = floor((s_host.bounds.size.width - w) / 2);
        y = (CGFloat)pad_y + 6;
    } else {
        x = in.left + (TARGET_OS_TV ? 48 : 8);
        y = in.top + (TARGET_OS_TV ? 32 : 6);
    }
    s_box.frame = CGRectMake(x, y, w, h);
    s_label.frame = CGRectMake(p, p, w - 2 * p, h - 2 * p);
}

static void tick(void)
{
    unsigned frames = 0;
    double max_ms = 0, gpu_ms = 0;
    rsx_metal_perf_take(&frames, &max_ms, &gpu_ms);
    const double t = now_s(), c = cpu_s(), dt = t - s_t0, dc = c - s_cpu0;
    s_t0 = t;
    s_cpu0 = c;
    if (dt <= 0.05) return;

    NSString* text = frames ? [NSString stringWithFormat:@"%.0f fps · max %.0f ms", frames / dt, max_ms]
                            : @"0 fps";
    UIColor* col = UIColor.whiteColor;
    if (s_mode == 2) {
        static const char* const kHeat[] = { "cool", "warm", "hot", "very hot" };
        const NSProcessInfoThermalState th = NSProcessInfo.processInfo.thermalState;
        const int heat = th < 0 ? 0 : th > 3 ? 3 : (int)th;
        const int lines = (int)lround(720.0 * rsx_engine_render_scale_pc() / 100.0);
        const int mfx = rsx_metal_metalfx_now();
        const double avail = (double)os_proc_available_memory() / (1024.0 * 1024.0 * 1024.0);
        NSString* mem = avail > 0 ? [NSString stringWithFormat:@"%.1f GB, %.1f free", footprint_gb(), avail]
                                  : [NSString stringWithFormat:@"%.1f GB", footprint_gb()];
        text = [NSString stringWithFormat:@"%@\nGPU %.0f%% · CPU %.1f cores · %s\n%dp %s · %@",
                text, 100.0 * gpu_ms / 1000.0 / dt, dc / dt, kHeat[heat], lines,
                mfx > 0 ? "MetalFX" : "Simple", mem];
        if (heat >= 3) col = UIColor.systemRedColor;
        else if (heat == 2) col = UIColor.systemOrangeColor;
    }
    s_label.text = text;
    s_label.textColor = col;
    place();
    if (s_tick++ % 10 == 0)
        fprintf(stderr, "[perf] %s\n", [[text stringByReplacingOccurrencesOfString:@"\n" withString:@" | "] UTF8String]);
}

static void set_mode(int m)
{
    if (!s_host || m == s_mode) return;
    s_mode = m;
    [s_timer invalidate];
    s_timer = nil;
    rsx_metal_perf_enable(m > 0);
    s_box.hidden = m == 0;
    if (m) {
        s_t0 = now_s();
        s_cpu0 = cpu_s();
        s_tick = 0;
        s_label.text = @"…";
        s_label.textColor = UIColor.whiteColor;
        place();
        s_timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer*) { tick(); }];
        [NSRunLoop.mainRunLoop addTimer:s_timer forMode:NSRunLoopCommonModes];
    }
    fprintf(stderr, "[perf] stats %s\n", m == 0 ? "off" : m == 1 ? "FPS" : "full");
}

/* Main thread: what the overlay shows now (game_menu.mm, for a row never set). */
extern "C" int port_perf_stats_mode(void) { return s_mode; }

/* Main thread: a choice saved since the last call (menu row, Settings app). */
extern "C" void port_perf_stats_apply(void)
{
    const long m = saved_mode();
    if (m == s_saved_applied) return;
    s_saved_applied = m;
    set_mode((int)m);
}

/* Main thread, at start, after the touch controls (so the stats draw over them and
 * under the in-game menu). */
extern "C" void port_perf_stats_attach(void* uiwindow)
{
    UIWindow* w = (__bridge UIWindow*)uiwindow;
    s_host = w.rootViewController.view ? w.rootViewController.view : w;
    s_box = [[UIView alloc] init];
    s_box.userInteractionEnabled = NO;
    s_box.hidden = YES;
    s_box.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    s_box.layer.cornerRadius = TARGET_OS_TV ? 12 : 6;
    s_label = [[UILabel alloc] init];
    s_label.numberOfLines = 0;
    s_label.font = [UIFont monospacedDigitSystemFontOfSize:TARGET_OS_TV ? 26 : 12 weight:UIFontWeightSemibold];
    s_label.textColor = UIColor.whiteColor;
    [s_box addSubview:s_label];
    [s_host addSubview:s_box];

    s_saved_applied = saved_mode();
    const char* e = getenv("PERF_STATS");
    const long m = (e && *e) ? strtol(e, NULL, 10) : s_saved_applied;
    set_mode(m <= 0 ? 0 : m >= 2 ? 2 : 1);
}
