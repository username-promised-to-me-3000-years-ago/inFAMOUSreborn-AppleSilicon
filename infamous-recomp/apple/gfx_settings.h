/* Graphics settings the player picks (Apple port only).
 *   iOS / iPadOS: the Settings app, inFamous page (ios/Settings.bundle).
 *   macOS: the Graphics menu (mac/mac_app.mm); saved in the app bundle only.
 * Both keep the choice in NSUserDefaults. At start it becomes environment,
 * before launch.env and settings.ini are read; a value already in the
 * environment (a launcher, a test run) wins. A change while the game runs
 * takes effect at once (port_gfx_apply_live).
 *
 * "Shadows": 2 on (default), 1 near only, 0 off. The sun's shadow is four
 * depth maps a frame, ~40% of all draws (rsx_draw_engine.c, SHADOWS /
 * SHADOW_MAPS). Near only keeps the first map, the one around the player.
 *
 * "RenderScale": percent of the PS3's 720p the game draws at (100 default;
 * 87.5, 75, 62.5, 50 = 630p, 540p, 450p, 360p), upscaled to the screen
 * (rsx_draw_engine.c RENDER_SCALE). Changes at once: the app runs with
 * RENDER_SCALE_LIVE=1 (NFS port #9; not with RENDER_SCALE_PHASE, an A/B
 * test of its own), and the display-size targets are remade at the new size
 * at the next frame. RENDER_SCALE_LIVE=0 in the environment: read at start
 * only, as before.
 *
 * "Upscaling": 1 MetalFX (default on iOS), 0 plain linear (METALFX).
 *
 * "FrameRate": frame cap in fps, 0 unlocked (default), 40 or 30. The game's
 * own frame cap (infamous_clock_probe.h, g_ui_fps_cap, UI_FPS_CAP; the same
 * value the Windows settings menu sets) plus even presents
 * (rsx_metal_backend.m eng_present_drawable). Changes at once. */
#pragma once
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>

extern "C" void rsx_engine_set_shadow_maps(int n);
extern "C" int  rsx_engine_shadow_maps(void);
extern "C" void rsx_metal_set_metalfx(int on);
extern "C" void rsx_engine_set_render_scale(double percent);
extern "C" int  rsx_engine_render_scale_live(void);
extern "C" double rsx_engine_render_scale_pc(void);
extern "C" volatile int g_ui_fps_cap;   /* rsx_ui_overlay.c: -2 unset, 0 off, else fps */

enum { PORT_GFX_SHADOWS_OFF = 0, PORT_GFX_SHADOWS_NEAR = 1, PORT_GFX_SHADOWS_ON = 2 };
#define PORT_GFX_NEAR_MAPS 1

/* Shadow maps drawn per frame for a setting: -1 all. */
static inline int port_gfx_shadow_maps(long shadows)
{
    return shadows <= PORT_GFX_SHADOWS_OFF ? 0 : shadows == PORT_GFX_SHADOWS_NEAR ? PORT_GFX_NEAR_MAPS : -1;
}

/* The engine's current maps per frame as a setting. */
static inline long port_gfx_shadows_now(void)
{
    const int n = rsx_engine_shadow_maps();
    return n < 0 ? PORT_GFX_SHADOWS_ON : n == 0 ? PORT_GFX_SHADOWS_OFF : PORT_GFX_SHADOWS_NEAR;
}

static inline const char* port_gfx_shadows_name(long shadows)
{
    return shadows <= PORT_GFX_SHADOWS_OFF ? "off" : shadows == PORT_GFX_SHADOWS_NEAR ? "near only" : "on";
}

/* The saved choice, or -1 when the player never changed it. */
static inline long port_gfx_saved_shadows(void)
{
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"Shadows"];
    if (![v respondsToSelector:@selector(integerValue)]) return -1;
    const long s = (long)[v integerValue];
    return s < PORT_GFX_SHADOWS_OFF ? PORT_GFX_SHADOWS_OFF : s > PORT_GFX_SHADOWS_ON ? PORT_GFX_SHADOWS_ON : s;
}

/* The saved resolution in percent, or -1 when never changed. */
static inline double port_gfx_saved_render_scale(void)
{
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"RenderScale"];
    if (![v respondsToSelector:@selector(doubleValue)]) return -1;
    const double s = [v doubleValue];
    return s < 25.0 ? 25.0 : s > 100.0 ? 100.0 : s;
}

/* The saved upscaler, 1 MetalFX / 0 plain, or -1 when never changed. */
static inline long port_gfx_saved_upscaling(void)
{
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"Upscaling"];
    if (![v respondsToSelector:@selector(integerValue)]) return -1;
    return [v integerValue] ? 1 : 0;
}

/* The saved frame cap in fps (0 unlocked), or -1 when never changed. */
static inline long port_gfx_saved_frame_rate(void)
{
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"FrameRate"];
    if (![v respondsToSelector:@selector(integerValue)]) return -1;
    const long r = (long)[v integerValue];
    return r <= 0 ? 0 : r < 20 ? 20 : r > 120 ? 120 : r;
}

static long s_port_gfx_fr_applied = -1;
static long s_port_gfx_applied = -1;
static long s_port_gfx_up_applied = -1;
static double s_port_gfx_rs_applied = -1;

/* Resolution changes in game (rsx_draw_engine.c RENDER_SCALE_LIVE). At
 * start, before the engine reads its settings; a value in the environment
 * wins. */
static inline void port_gfx_live_env(void)
{
    if (!getenv("RENDER_SCALE_PHASE")) setenv("RENDER_SCALE_LIVE", "1", 0);
}

/* At start, before launch.env. */
static inline void port_gfx_apply_env(void)
{
    port_gfx_live_env();
    const double rs = port_gfx_saved_render_scale();
    s_port_gfx_rs_applied = rs;
    if (rs > 0 && rs < 100.0 && !getenv("RENDER_SCALE")) {
        char b[16];
        snprintf(b, sizeof b, "%g", rs);
        setenv("RENDER_SCALE", b, 0);
        fprintf(stderr, "[gfx] Resolution: %g%% of 720p (saved setting)\n", rs);
    }
    const long up = port_gfx_saved_upscaling();
    s_port_gfx_up_applied = up;
    if (up >= 0 && !getenv("METALFX") && !getenv("METALFX_PHASE") && !getenv("UPSCALER")) {
        setenv("METALFX", up ? "1" : "0", 0);
        fprintf(stderr, "[gfx] Upscaling: %s (saved setting)\n", up ? "MetalFX" : "plain");
    }
    const long fr = port_gfx_saved_frame_rate();
    s_port_gfx_fr_applied = fr;
    if (fr > 0 && !getenv("UI_FPS_CAP")) {   /* before launch.env, so its UI_FPS_CAP=0 does not win */
        char b[16];
        snprintf(b, sizeof b, "%ld", fr);
        setenv("UI_FPS_CAP", b, 0);
        fprintf(stderr, "[gfx] Frame rate: %ld fps (saved setting)\n", fr);
    }
    const long sh = port_gfx_saved_shadows();
    s_port_gfx_applied = sh;
    if (sh < 0 || sh == PORT_GFX_SHADOWS_ON) return;
    if (getenv("SHADOW_MAPS") || getenv("SHADOWS_PHASE")) return;   /* a test run's own choice */
    if (sh == PORT_GFX_SHADOWS_OFF) {
        setenv("SHADOWS", "0", 0);   /* before launch.env, so its SHADOWS=1 does not win */
    } else {
        char b[8];
        snprintf(b, sizeof b, "%d", PORT_GFX_NEAR_MAPS);
        setenv("SHADOW_MAPS", b, 0);
    }
    fprintf(stderr, "[gfx] Shadows: %s (saved setting)\n", port_gfx_shadows_name(sh));
}

/* While the game runs: apply a choice saved since the last call. */
static inline void port_gfx_apply_live(void)
{
    const long up = port_gfx_saved_upscaling();
    if (up >= 0 && up != s_port_gfx_up_applied) {
        s_port_gfx_up_applied = up;
        rsx_metal_set_metalfx((int)up);
    }
    const long fr = port_gfx_saved_frame_rate();
    if (fr >= 0 && fr != s_port_gfx_fr_applied) {
        s_port_gfx_fr_applied = fr;
        g_ui_fps_cap = (int)fr;
        if (fr) fprintf(stderr, "[gfx] Frame rate: %ld fps (changed)\n", fr);
        else fprintf(stderr, "[gfx] Frame rate: unlocked (changed)\n");
    }
    const double rs = port_gfx_saved_render_scale();
    if (rs != s_port_gfx_rs_applied) {
        s_port_gfx_rs_applied = rs;
        if (rsx_engine_render_scale_live()) {
            rsx_engine_set_render_scale(rs > 0 ? rs : 100.0);
            fprintf(stderr, "[gfx] Resolution: %g%% of 720p (changed)\n", rs > 0 ? rs : 100.0);
        } else
            fprintf(stderr, "[gfx] Resolution: %g%% saved; applies at the next start\n", rs);
    }
    const long sh = port_gfx_saved_shadows();
    if (sh < 0 || sh == s_port_gfx_applied) return;
    s_port_gfx_applied = sh;
    rsx_engine_set_shadow_maps(port_gfx_shadow_maps(sh));
    fprintf(stderr, "[gfx] Shadows: %s (changed)\n", port_gfx_shadows_name(sh));
}

/* macOS menu: apply now and save (save = false outside the app bundle). */
static inline void port_gfx_set_shadows(long sh, bool save)
{
    if (save) [NSUserDefaults.standardUserDefaults setInteger:sh forKey:@"Shadows"];
    s_port_gfx_applied = sh;
    rsx_engine_set_shadow_maps(port_gfx_shadow_maps(sh));
    fprintf(stderr, "[gfx] Shadows: %s (menu)\n", port_gfx_shadows_name(sh));
}

/* macOS menu: frame cap now and save (0 = unlocked). */
static inline void port_gfx_set_frame_rate(long fr, bool save)
{
    if (save) [NSUserDefaults.standardUserDefaults setInteger:fr forKey:@"FrameRate"];
    s_port_gfx_fr_applied = fr;
    g_ui_fps_cap = (int)fr;
    if (fr) fprintf(stderr, "[gfx] Frame rate: %ld fps (menu)\n", fr);
    else fprintf(stderr, "[gfx] Frame rate: unlocked (menu)\n");
}

/* macOS menu: resolution now (when it can change in game) and save. */
static inline void port_gfx_set_render_scale(double rs, bool save)
{
    if (save) [NSUserDefaults.standardUserDefaults setDouble:rs forKey:@"RenderScale"];
    s_port_gfx_rs_applied = rs;
    rsx_engine_set_render_scale(rs);
    fprintf(stderr, "[gfx] Resolution: %g%% of 720p (menu)\n", rs);
}

/* The frame cap the game runs with, in fps (0 = unlocked). */
static inline long port_gfx_frame_rate_now(void) { return g_ui_fps_cap > 0 ? g_ui_fps_cap : 0; }
