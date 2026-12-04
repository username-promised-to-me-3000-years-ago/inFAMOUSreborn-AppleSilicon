/* Apple TV (tvOS) build only: stand-ins for the iPhone/iPad pieces tvOS has no use for.
 *   - touch_pad.mm: no touch screen on a TV; a controller is required.
 *   - ios_import.mm: no Files app or document picker. Until a TV import route exists
 *     (TVOS-PLAN "Still open"), the game is copied into the app's Documents by hand
 *     (simctl / devicectl), or the Simulator passes a host path. */
#import <UIKit/UIKit.h>
#include <stdio.h>

extern "C" void port_touch_pad_attach(void*) {}
extern "C" void port_touch_pad_gamepads(int) {}
extern "C" void port_touch_pad_menu(int) {}
extern "C" double port_touch_pad_clear_y(void) { return 0; }

extern "C" void port_ios_import_show(void* uiwindow, const char* dest_root, void (^done)(void))
{
    (void)done;
    fprintf(stderr, "[tv] no game in %s: copy BCES00220 into the app's Documents (no import screen on tvOS yet)\n", dest_root);
    UIWindow* w = (__bridge UIWindow*)uiwindow;
    UILabel* l = [[UILabel alloc] initWithFrame:w.bounds];
    l.text = @"No game found.\nCopy the game folder into the app's Documents.";
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.textColor = UIColor.whiteColor;
    l.backgroundColor = UIColor.blackColor;
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [w addSubview:l];
}
