/*
 * ps3recomp - RSX -> Metal backend (macOS / Apple Silicon)
 *
 * The first non-Windows render path in the project. It implements the subset
 * of the rsx_backend vtable needed to drive a guest clear/draw/flip loop:
 * `clear` captures the colour written by NV4097_CLEAR_SURFACE,
 * `set_render_target` tracks the guest's surface dimensions, the draw
 * callbacks record draws with their vertices fetched out of guest memory, and
 * present replays them into a drawable. Every dispatch site in rsx_commands.c
 * is guarded (`if (s_backend && s_backend->x)`), so a partial vtable is the
 * intended way to bring a backend up incrementally.
 *
 * Guest shaders. A draw runs the guest's own vertex and fragment programs
 * when both translate: the NV40 microcode goes through the RSX decompilers
 * (HLSL), then rsx_hlsl_to_msl (glslang + spirv-cross), then
 * -newLibraryWithSource:. What the D3D12 backend does with those programs is
 * mirrored here field for field -- where the vertex program starts, how the
 * fragment program is located and keyed, the viewport epilogue, the per-draw
 * constant blocks -- because that is the path real titles have exercised.
 * With no vertex program loaded, or with the translator compiled out, a draw
 * falls back to the built-in fixed-function shader, which is what the
 * clear/draw host checks use.
 *
 * Guest textures. A guest-program draw binds the enabled texture units the
 * way the D3D12 backend does: SET_TEXTURE_FORMAT's location bits say where
 * the bytes are, rsx_texture_layout says what shape they are,
 * rsx_texture_decode turns them into host rows, and the TEXTURE_CONTROL1
 * crossbar becomes the texture's swizzle. Every mip level the register says
 * is there is uploaded, and the sampler's mip filter and LOD range come from
 * SET_TEXTURE_FILTER and SET_TEXTURE_CONTROL0. A unit SET_TEXTURE_FORMAT
 * bit 2 marks as a cube map becomes an MTLTextureTypeCube of six faces, and
 * the fragment program is compiled against that so it samples with a
 * direction. NV4097_SET_VERTEX_TEXTURE_* units go through the same path and
 * bind to the vertex stage, so a transform program's TXL samples.
 *
 * Render targets. SET_SURFACE_COLOR_TARGET picks colour surface A, B or one of
 * the MRT sets, and a colour offset that is not a registered display buffer is
 * an offscreen surface: a texture in a registry keyed by that raw offset, kept
 * across frames because a surface rendered in one frame is sampled in the next.
 * Each record carries the target it was recorded against, and present walks the
 * records opening one render pass per contiguous run with the same target. A
 * texture unit bound at a registered surface's offset then samples that surface
 * rather than guest memory, which is what render-to-texture is.
 *
 * Why Metal rather than SDL_Renderer: SDL2's renderer is a 2D sprite API with
 * no route to a custom vertex program, depth/stencil, MRT or render-to-texture,
 * so it cannot grow into the real pipeline.
 */
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <os/lock.h>
#include <dirent.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <unistd.h>
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define PS3RECOMP_HAVE_METALFX 1
#else
#define PS3RECOMP_HAVE_METALFX 0
#endif
#if !TARGET_OS_IPHONE
#  import <AppKit/AppKit.h>
#endif

#include "rsx_commands.h"
#include "rsx_metal_backend.h"
#include "../../runtime/platform/host_clock.h"   /* ps3_host_mono_ts */
#include "rsx_vertex_fetch.h"
#include "rsx_primitives.h"
#include "rsx_vp_decompiler.h"
#include "rsx_fp_decompiler.h"
#include "rsx_shader_msl.h"
#include "rsx_texture_layout.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#include <strings.h>
#include <pthread.h>

/* ------------------------------------------------------------------------- */

static id<MTLDevice>       s_dev;
static id<MTLCommandQueue> s_queue;
static CAMetalLayer*       s_layer;      /* windowed only   */
void rsx_metal_set_display_hz(int hz);   /* even frame pacing (eng_present_drawable) */
static id<MTLTexture>      s_offscreen;  /* headless only   */
static id<MTLTexture>      s_depth;      /* depth + stencil, both surfaces  */
#if !TARGET_OS_IPHONE
static NSWindow*           s_window;
#else
static CAMetalLayer*       s_ext_layer;  /* iOS: the app's view layer (rsx_metal_backend_set_layer) */
#endif
static int                 s_headless;
static int                 s_eng_hl_sync;  /* engine: headless presents wait (eng_init) */
static int                 s_closed;
static int                 s_ready;
static u32                 s_width  = 1280;
static u32                 s_height = 720;

/* ---- vertex layout ----------------------------------------------------------
 * Every draw carries all 16 RSX vertex attributes as float4, fetched on the
 * CPU by rsx_fetch_attrib: 256 bytes per vertex, attribute i at offset i*16.
 * That is the layout a decompiled vertex program expects (ATTRn arrives at
 * [[attribute(n)]]), and the built-in shader reads slots 0, 3 and 8 of the
 * same layout, so one staging buffer and one vertex descriptor serve both.
 * --------------------------------------------------------------------------*/

#define MTL_ATTRIBS        16
#define MTL_MAX_RECORDS    4096
#define MTL_MAX_VERTS      (256u * 1024u)
#define MTL_VB_INDEX       30      /* buffer(0) and buffer(1) are the constant blocks */

typedef struct { float a[MTL_ATTRIBS][4]; } MtlVertex;

/* ---- the frame's record stream ----------------------------------------------
 * RSX work arrives while the guest builds its frame; the flip comes later. So
 * draws are recorded with their vertices already fetched out of guest memory,
 * then replayed at present time. This mirrors the D3D12 backend's
 * D3D12DrawRecord / render_frame split.
 *
 * Clears are records in the same ordered stream, because a clear in the middle
 * of a frame is something a title really does -- it draws the world, clears
 * depth, and draws the first-person weapon over it. Replaying every draw into
 * one pass that clears once at the top loses that clear entirely. So a clear
 * record ends the open render pass and starts a new one whose flagged
 * attachments load-action Clear and whose others load-action Load.
 *
 * Render targets hang off the same stream: a target change is one more reason
 * to end the pass and open the next one somewhere else.
 * --------------------------------------------------------------------------*/

/* NV4097_CLEAR_SURFACE flags: 0x01 depth, 0x02 stencil, and one bit per colour
 * channel in 0xF0 (nouveau's NV30_3D_CLEAR_BUFFERS layout). A title clears the
 * four colour channels together, so 0xF0 is treated as one colour bit here,
 * exactly as the old clear callback did. */
#define MTL_CLEAR_DEPTH    0x01u
#define MTL_CLEAR_STENCIL  0x02u
#define MTL_CLEAR_COLOR    0xF0u

/* Which surfaces a record is aimed at, latched when the record is made because
 * the guest retargets several times inside a frame and present replays it long
 * after the registers moved on. Every record carries one, draws and clears
 * alike: a clear belongs to a surface as much as a draw does. */
typedef struct {
    u32 off;                  /* 0 = a display buffer (the drawable); else the
                               * raw RSX offset an offscreen surface is keyed by */
    u32 mrt[3];               /* colour targets B, C, D, 0 = none  */
    u32 w, h;                 /* the surface's size at record time */
    u32 fmt;                  /* SET_SURFACE_FORMAT                */
    u32 zeta_off;             /* SET_SURFACE_ZETA_OFFSET           */
    /* The guest viewport rect in target pixels. Only draws use it; a clear is
     * a load action over the whole attachment. */
    u32 vp_x, vp_y, vp_w, vp_h;
} MtlTarget;

typedef struct {
    u32 base;        /* first vertex in s_verts               */
    u32 count;       /* vertex count after primitive expansion */
    MTLPrimitiveType topology;
    int blend_enable;
    u32 blend_sfactor, blend_dfactor, blend_equation;
    u32 color_mask;  /* NV4097_SET_COLOR_MASK word              */
    MTLCullMode cull;
    MTLWinding  winding;
    int ds_idx;      /* slot in s_ds_cache, or -1 for no test / no writes */
    u32 stencil_ref; /* SET_STENCIL_FUNC_REF; encoder state, not pipeline */
    /* Guest programs: cache slots, or -1 when the draw uses the built-in
     * shader. Slots are stable for the whole frame (see s_caches_full). */
    int vs_idx, fs_idx;
    u32 vp_cb_off;            /* VPConst block in s_cb                  */
    u32 fp_cb_off, fp_cb_len; /* PSConstants block in s_cb              */
    /* Per texture unit: texture and sampler cache slots, or -1 for the
     * zero texture / default sampler. Guest-program draws only. */
    int tex[RSX_MAX_TEXTURES];
    int samp[RSX_MAX_TEXTURES];
    /* The same, for the four vertex-texture units a transform program's TXL
     * samples. They share the caches with the fragment units. */
    int vtex[RSX_MAX_VERTEX_TEXTURES];
    int vsamp[RSX_MAX_VERTEX_TEXTURES];
    /* Render-to-texture: the surface-view slot a unit samples, -1 = none. It
     * takes precedence over tex[], which is the guest-memory upload. */
    int tex_rt[RSX_MAX_TEXTURES];
    MtlTarget rt;
    float mvp[16];   /* built-in path: 4 rows of the RSX vertex-constant matrix */
} MtlDraw;

/* One NV4097_CLEAR_SURFACE, with the values rsx_commands.c decoded out of
 * SET_COLOR_CLEAR_VALUE and SET_ZSTENCIL_CLEAR_VALUE. */
typedef struct {
    u32   flags;     /* CLEAR_SURFACE mask                     */
    u32   color;     /* ARGB8888                               */
    float depth;     /* [0,1]                                  */
    u8    stencil;
    MtlTarget rt;
} MtlClear;

typedef enum { MTL_REC_DRAW, MTL_REC_CLEAR } MtlRecordKind;

typedef struct {
    MtlRecordKind kind;
    union { MtlDraw draw; MtlClear clear; } u;
} MtlRecord;

static MtlVertex* s_verts;
static u32        s_vert_count;
static MtlRecord  s_records[MTL_MAX_RECORDS];
static u32        s_rec_count;
static u32        s_dropped_records;
static u32        s_guest_draws;       /* draws through guest programs this frame */
static u32        s_last_guest_draws;  /* ... in the last presented frame        */

static id<MTLLibrary> s_shader_lib;    /* built-in fixed-function shaders */

/* ---- per-draw constant blocks -----------------------------------------------
 * VPConst is the 512 float4 transform constants plus the viewport epilogue's
 * posscale/posoffset (8224 bytes); PSConstants is the fragment program's
 * inline constants plus fp_alpha. Constants change between draws in a frame,
 * so each draw snapshots its own blocks -- the D3D12 backend keeps a per-draw
 * VP_CB_STRIDE slot for the same reason. Both blocks are past the 4 KB limit
 * of setVertexBytes:, and Metal wants setVertexBuffer:offset: 256-aligned,
 * so they are appended here at record time and uploaded once per frame in
 * one buffer, exactly like the vertices.
 * --------------------------------------------------------------------------*/

#define MTL_VP_CB_BYTES  ((RSX_MAX_VERTEX_CONSTANTS + 2) * 16)
#define MTL_CB_ALIGN     256u
#define MTL_CB_MAX       (256u << 20)
static u8* s_cb;
static u32 s_cb_used, s_cb_cap;

/* ---- guest shader caches ----------------------------------------------------
 * Vertex programs are keyed on their microcode bytes, fragment programs on
 * rsx_fp_structural_hash (the code, not the inline constants, which live in
 * PSConstants and change per draw) plus the export width and the alpha test
 * that gets patched into the source. A slot with a nil function is a program
 * that failed to translate: it is remembered so the draw does not retry the
 * whole pipeline on every frame.
 *
 * Draw records hold slot indices, so slots must not move while a frame is
 * being recorded. When a cache fills, translation stops for the rest of the
 * frame (those draws use the built-in shader) and every cache is emptied
 * after the frame presents, rather than evicting under a live record.
 * --------------------------------------------------------------------------*/

#define MTL_VP_CACHE     1024
#define MTL_FP_CACHE     2048
#define MTL_PSO_CACHE    2048
#define MTL_FP_MAX_BYTES 4096u     /* bound on a fragment program, as D3D12 */

typedef struct { u32 hash; id<MTLFunction> fn; } MtlVpEntry;
typedef struct { u64 key;  id<MTLFunction> fn; u32 nconst; } MtlFpEntry;
/* A pipeline state is bound inside a render pass, so the pass's colour format
 * and target count are part of what identifies it: the same shaders against a
 * float surface and against the drawable are two pipelines. The depth format
 * is not, because every pass binds MTL_DEPTH_FORMAT. */
typedef struct {
    int vs, fs; u32 blend; u32 cmask;
    u32 color_pf, nrt;
} MtlPsoKey;
typedef struct { MtlPsoKey key; id<MTLRenderPipelineState> pso; } MtlPsoEntry;

static MtlVpEntry  s_vp_cache[MTL_VP_CACHE];
static MtlFpEntry  s_fp_cache[MTL_FP_CACHE];
static MtlPsoEntry s_pso_cache[MTL_PSO_CACHE];
static u32 s_vp_count, s_fp_count, s_pso_count;
static int s_caches_full;
static int s_guest_shaders;            /* translator present and not disabled */
static rsx_fp_constant_block s_fp_consts;

/* The decompilers' HLSL and the MSL made from it. The VP decompiler builds
 * bodies up to 192 KB, and the legalized MSL runs longer than its HLSL. */
static char s_hlsl[512 * 1024];
static char s_msl[512 * 1024];
static char s_log[8192];

/* What a fragment program samples before guest textures are bound (task:
 * textures). A D3D12 null SRV reads zero; Metal validation rejects a nil
 * texture on use, so zero is a real 1x1 texture here. */
static id<MTLTexture>      s_null_tex;
static id<MTLSamplerState> s_default_sampler;
/* What a draw gets when the depth/stencil cache is full: no test, no writes. */
static id<MTLDepthStencilState> s_ds_default;

/* ---- guest textures ---------------------------------------------------------
 * Keyed on where the bytes are and what the register says they are, plus a
 * sparse checksum of the bytes themselves, because titles animate textures
 * in place (the D3D12 backend's tex_csum exists for the same reason). A
 * changed checksum gets a fresh MTLTexture rather than an in-place write: a
 * frame in flight may still be sampling the old one. The checksum covers the
 * whole mip chain, not just level 0, so a title animating a lower level is
 * noticed. Same slot-stability rule as the shader caches. Samplers are keyed
 * on the wrap, filter and LOD registers.
 * --------------------------------------------------------------------------*/

#define MTL_TEX_CACHE   1024
#define MTL_SAMP_CACHE  64

typedef struct {
    u32 ea, w, h, format, control1, control3, csum;
    id<MTLTexture> tex;
} MtlTexEntry;
typedef struct { u64 key; id<MTLSamplerState> samp; } MtlSampEntry;

static MtlTexEntry  s_tex_cache[MTL_TEX_CACHE];
static MtlSampEntry s_samp_cache[MTL_SAMP_CACHE];
static u32 s_tex_count, s_samp_count;
static u8* s_tex_staging;
static u32 s_tex_staging_cap;

/* Frames the CPU may run ahead of the GPU.
 *
 * Presenting used to end in -waitUntilCompleted unconditionally, which is the
 * one pattern where a translation layer or a driver cannot hide its encoding
 * work: the CPU stalls on every frame instead of preparing the next one.
 * Dolphin measured exactly this shape (their bounding-box path) as the single
 * largest CPU-side penalty in their Metal/MoltenVK comparison.
 *
 * Windowed presents now bound in-flight frames with a semaphore released from
 * the command buffer's completion handler, so the CPU keeps working while the
 * GPU drains. Headless still waits, because the readback has to observe a
 * finished frame -- there the stall is the point. */
#define MTL_MAX_INFLIGHT 3
static dispatch_semaphore_t s_inflight;

/* RSX clear colour, ARGB8888, as written by NV4097_SET_COLOR_CLEAR_VALUE. */
static u32 s_clear_argb = 0xFF000000u;
static u32 s_last_present_bgra;

/* ---- rsx_backend vtable -------------------------------------------------- */

/* The draw callbacks are not handed the state, so it is latched here. Every
 * state setter caches it; set_vertex_attribs in particular always fires before
 * a draw. The D3D12 backend does the same via s_d3d.current_rsx_state. */
static const rsx_state* s_state;

/* Which surfaces the live state is aimed at; see the guest surfaces section. */
static void target_for(const rsx_state* st, MtlTarget* t);

static void mtl_clear(void* ud, u32 flags, u32 color, float depth, u8 stencil)
{
    (void)ud;
    /* The debug hook reports the last colour the guest asked for, whether or
     * not the record stream had room for the clear itself. */
    if (flags & MTL_CLEAR_COLOR) s_clear_argb = color;
    if (!s_ready) return;
    if (!(flags & (MTL_CLEAR_COLOR | MTL_CLEAR_DEPTH | MTL_CLEAR_STENCIL))) return;
    if (s_rec_count >= MTL_MAX_RECORDS) { s_dropped_records++; return; }

    MtlRecord* r = &s_records[s_rec_count++];
    r->kind = MTL_REC_CLEAR;
    r->u.clear.flags   = flags;
    r->u.clear.color   = color;
    r->u.clear.depth   = depth;
    r->u.clear.stencil = stencil;
    /* A clear belongs to a surface as much as a draw does: a title clears its
     * shadow map, renders into it, then clears the display. */
    target_for(s_state, &r->u.clear.rt);
}

static int create_depth(void);
static void eng_enc_drain(void);

/* Is this raw RSX offset one of the buffers cellGcmSetDisplayBuffer
 * registered? The D3D12 backend takes the same private hook to tell a draw
 * aimed at the scanout from one aimed at an offscreen surface. */
extern int cellGcmOffsetIsDisplay(u32 offset);

static void mtl_set_render_target(void* ud, const rsx_state* state)
{
    (void)ud;
    if (state) s_state = state;
    if (!state) return;
    /* The surface clip is the size of whatever surface is bound, so only a
     * display buffer's clip says anything about the window: a title that
     * renders a 256x256 effect into an offscreen surface would otherwise
     * shrink the drawable to it, and never grow it back. */
    if (!cellGcmOffsetIsDisplay(state->surface_color_offset[
            state->color_target == CELL_GCM_SURFACE_TARGET_1 ? 1 : 0]))
        return;
    u32 w = state->surface_clip_w, h = state->surface_clip_h;
    if (!w || !h || (w == s_width && h == s_height)) return;
    s_width = w; s_height = h;
#if !TARGET_OS_IPHONE
    /* On iOS the drawable follows the app's view; the present letterboxes.
     * The encoder thread (ENC_THREAD) may be asking the layer for a drawable:
     * let it finish first. */
    eng_enc_drain();
    if (s_layer) s_layer.drawableSize = CGSizeMake((CGFloat)w, (CGFloat)h);
#endif
    if (s_depth && create_depth() != 0)
        fprintf(stderr, "[RSX metal] depth/stencil resize to %ux%u failed; "
                        "the old buffer stays bound\n", w, h);
}

static void mtl_latch_state(void* ud, const rsx_state* state)
{ (void)ud; if (state) s_state = state; }

static void mtl_draw_arrays(void*, u32, u32, u32);
static void mtl_draw_indexed(void*, u32, u32, u32);

static rsx_backend s_backend_vtable = {
    .userdata           = NULL,
    .clear              = mtl_clear,
    .set_render_target  = mtl_set_render_target,
    .set_vertex_attribs = mtl_latch_state,
    .set_blend          = mtl_latch_state,
    .set_depth_stencil  = mtl_latch_state,
    .set_viewport       = mtl_latch_state,
    .set_color_mask     = mtl_latch_state,
    .set_alpha_test     = mtl_latch_state,
    /* Programs are resolved when the draw is recorded, from the live state:
     * SET_SHADER_PROGRAM, the transform program words and SHADER_CONTROL
     * all land there before BEGIN_END fires this. */
    .set_shader         = mtl_latch_state,
    .draw_arrays        = mtl_draw_arrays,
    .draw_indexed       = mtl_draw_indexed,
};

/* ---- helpers ------------------------------------------------------------- */

static MTLClearColor clear_color_from_argb(u32 argb)
{
    /* ARGB8888 -> normalised RGBA. sRGB conversion is deliberately skipped:
     * the D3D12 backend treats the guest value as raw UNORM too, so both
     * backends agree pixel-for-pixel. */
    const double a = (double)((argb >> 24) & 0xFF) / 255.0;
    const double r = (double)((argb >> 16) & 0xFF) / 255.0;
    const double g = (double)((argb >>  8) & 0xFF) / 255.0;
    const double b = (double)( argb        & 0xFF) / 255.0;
    return MTLClearColorMake(r, g, b, a);
}

static u32 fnv1a32(const u8* p, u32 n)
{
    u32 h = 2166136261u;
    for (u32 i = 0; i < n; i++) { h ^= p[i]; h *= 16777619u; }
    return h;
}

static u64 fnv1a64(const void* data, u32 n, u64 h)
{
    const u8* p = (const u8*)data;
    for (u32 i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ull; }
    return h;
}

/* One depth/stencil texture for the display target, sized like the colour
 * attachment, shared by every pass the frame opens -- the D3D12 backend shares
 * one depth buffer the same way, because a PS3 title typically uses a single
 * zeta surface. Zeta offsets and per-target depth belong with render targets.
 *
 * D24S8 is not a format Apple GPUs have, so the depth is 32-bit float. Both
 * hold the guest's [0,1] window z, with more precision than the RSX's 24 bits
 * rather than less. The texture is never read back, so it is private.
 *
 * Assigned only on success: a failed resize keeps the old texture bound rather
 * than leaving passes and pipelines disagreeing about whether depth exists. */
#define MTL_DEPTH_FORMAT   MTLPixelFormatDepth32Float_Stencil8

static int create_depth(void)
{
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTL_DEPTH_FORMAT
                                                           width:s_width
                                                          height:s_height
                                                       mipmapped:NO];
    td.usage       = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [s_dev newTextureWithDescriptor:td];
    if (!t) return -1;
    s_depth = t;
    return 0;
}

static int create_offscreen(void)
{
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:s_width
                                                          height:s_height
                                                       mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    s_offscreen = [s_dev newTextureWithDescriptor:td];
    return s_offscreen ? 0 : -1;
}

#if !TARGET_OS_IPHONE
static int create_window_impl(const char* title)
{
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    NSRect frame = NSMakeRect(0, 0, (CGFloat)s_width, (CGFloat)s_height);
    s_window = [[NSWindow alloc]
        initWithContentRect:frame
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    if (!s_window) return -1;

    [s_window setTitle:[NSString stringWithUTF8String:(title ? title : "ps3recomp")]];
    [s_window center];

    s_layer = [CAMetalLayer layer];
    s_layer.device          = s_dev;
    s_layer.pixelFormat     = MTLPixelFormatBGRA8Unorm;
    s_layer.framebufferOnly = YES;
    s_layer.drawableSize    = CGSizeMake((CGFloat)s_width, (CGFloat)s_height);
    /* PS3RECOMP_METAL_DISPLAY_SYNC=0: present without waiting for the
     * display's refresh (frame rate above the refresh rate; may tear in
     * full screen). Default: synced, as CAMetalLayer comes. */
    {
        const char* ds = getenv("PS3RECOMP_METAL_DISPLAY_SYNC");
        if (ds && *ds == '0') {
            s_layer.displaySyncEnabled = NO;
            fprintf(stderr, "[rsx metal] display sync off (PS3RECOMP_METAL_DISPLAY_SYNC=0)\n");
        }
    }

    NSView* view = [s_window contentView];
    [view setWantsLayer:YES];
    [view setLayer:s_layer];
    if (@available(macOS 12.0, *)) {   /* even frame pacing: the refresh grid (eng_present_drawable) */
        NSScreen* scr = [s_window screen] ? [s_window screen] : [NSScreen mainScreen];
        if (scr) rsx_metal_set_display_hz((int)scr.maximumFramesPerSecond);
    }

    [s_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    return 0;
}

static int create_window(const char* title)
{
    if ([NSThread isMainThread])
        return create_window_impl(title);
    __block int result = 0;
    NSString* t = title ? [NSString stringWithUTF8String:title] : nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = create_window_impl(t ? [t UTF8String] : NULL);
    });
    return result;
}
#endif

static int create_placeholders(void)
{
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:1 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    s_null_tex = [s_dev newTextureWithDescriptor:td];
    if (!s_null_tex) return -1;
    u32 zero = 0;
    [s_null_tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0
                    withBytes:&zero bytesPerRow:4];

    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    s_default_sampler = [s_dev newSamplerStateWithDescriptor:sd];
    if (!s_default_sampler) return -1;

    MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled    = NO;
    s_ds_default = [s_dev newDepthStencilStateWithDescriptor:dd];
    return s_ds_default ? 0 : -1;
}

/* ---- guest vertex fetch --------------------------------------------------
 * rsx_vertex_fetch.c holds the one definition of how a vertex comes out of
 * guest memory (this file used to carry a drifted copy). Every attribute is
 * fetched, used or not: a disabled array yields the constant attribute
 * register, which is what the hardware feeds a program that reads it.
 * --------------------------------------------------------------------------*/

static void fetch_vertex(const rsx_state* st, u32 vi, MtlVertex* out)
{
    for (int i = 0; i < MTL_ATTRIBS; i++)
        rsx_fetch_attrib(st, i, vi, out->a[i]);
}

/* ---- primitive conversion -------------------------------------------------
 * Metal, like D3D12, has no quads, quad strips, triangle fans or polygons, so
 * those are expanded to triangle lists on the CPU while the vertices are being
 * fetched. Everything else maps directly.
 * --------------------------------------------------------------------------*/

/* Which primitives need CPU expansion, and what they end up drawn as, both
 * come from rsx_primitives.h now -- this file used to answer the first
 * question with its own list, which disagreed with the one in that header
 * about LINE_LOOP and POLYGON. Only the Metal enum mapping stays here. */
static MTLPrimitiveType topo_to_metal(rsx_topology t)
{
    switch (t) {
    case RSX_TOPOLOGY_POINTS:         return MTLPrimitiveTypePoint;
    case RSX_TOPOLOGY_LINES:          return MTLPrimitiveTypeLine;
    case RSX_TOPOLOGY_LINE_STRIP:     return MTLPrimitiveTypeLineStrip;
    case RSX_TOPOLOGY_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
    default:                          return MTLPrimitiveTypeTriangle;
    }
}

/* Emit `count` vertices starting at `first`, expanding fans/quads/polygons.
 * `resolve` maps a sequence position to a guest vertex index, so the same code
 * serves both array and indexed draws. Returns vertices written. */
typedef u32 (*IndexResolver)(const rsx_state*, u32 /*seq*/, void* /*ctx*/);

static u32 emit_vertices(const rsx_state* st, u32 prim, u32 count,
                         IndexResolver resolve, void* ctx)
{
    u32 wrote = 0;
    #define PUSH(seq) do {                                                     \
        if (s_vert_count >= MTL_MAX_VERTS) return wrote;                       \
        fetch_vertex(st, resolve(st, (seq), ctx), &s_verts[s_vert_count++]);   \
        wrote++;                                                               \
    } while (0)

    if (prim == RSX_PRIMITIVE_QUADS) {
        for (u32 q = 0; q + 3 < count; q += 4) {
            PUSH(q); PUSH(q+1); PUSH(q+2);
            PUSH(q); PUSH(q+2); PUSH(q+3);
        }
    } else if (prim == RSX_PRIMITIVE_QUAD_STRIP) {
        for (u32 q = 0; q + 3 < count; q += 2) {
            PUSH(q); PUSH(q+1); PUSH(q+2);
            PUSH(q+1); PUSH(q+3); PUSH(q+2);
        }
    } else if (prim == RSX_PRIMITIVE_TRIANGLE_FAN || prim == RSX_PRIMITIVE_POLYGON) {
        for (u32 t = 1; t + 1 < count; t++) { PUSH(0); PUSH(t); PUSH(t+1); }
    } else {
        for (u32 v = 0; v < count; v++) PUSH(v);
    }
    #undef PUSH
    return wrote;
}

static u32 resolve_linear(const rsx_state* st, u32 seq, void* ctx)
{
    (void)st; return *(u32*)ctx + seq;
}

static u32 resolve_indexed(const rsx_state* st, u32 seq, void* ctx)
{
    u32 base = *(u32*)ctx;
    /* index_array_offset bits [7:4] select the type: 0 = u32, 1 = u16. */
    int u16type = ((st->index_array_offset >> 4) & 0xFu) == 1;
    u32 off = st->index_array_offset & ~0xFFu;
    u32 ea  = cellGcmResolveOffset(off) + (base + seq) * (u16type ? 2u : 4u);
    if (!vm_base) return 0;
    const u8* p = vm_base + ea;
    return u16type ? (u32)((p[0] << 8) | p[1])
                   : (u32)((p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]);
}

/* ---- guest shader translation -------------------------------------------- */

/* PS3RECOMP_METAL_SHADER_DUMP=<dir>: write every translated program's HLSL and
 * MSL there, named by the cache key. The first thing to look at when a title
 * draws wrong. */
static void dump_shader(const char* name, const char* text)
{
    static const char* dir = (const char*)1;
    if (dir == (const char*)1) dir = getenv("PS3RECOMP_METAL_SHADER_DUMP");
    if (!dir || !*dir) return;
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE* f = fopen(path, "w");
    if (!f) return;
    fputs(text, f);
    fclose(f);
}

/* PS3RECOMP_METAL_MATH=relaxed|fast (Apple port, test; default safe): the
 * math mode for guest fragment programs. Relaxed lets the compiler reorder
 * and fuse float math but keeps NaN and Inf rules, so the `x == x` and
 * isunordered checks below still hold. Fast drops those too. Vertex programs
 * always stay safe: two programs that compute the same position must get the
 * same bits, or depth-equal passes flicker. */
static int guest_math_mode(void)
{
    static int m = -1;
    if (m < 0) {
        const char* e = getenv("PS3RECOMP_METAL_MATH");
        m = (e && e[0] == 'r') ? 1 : (e && e[0] == 'f') ? 2 : 0;
        if (m) fprintf(stderr, "[rsx metal] fragment programs: %s math\n", m == 2 ? "fast" : "relaxed");
    }
    return m;
}

static MTLCompileOptions* guest_compile_options(int frag)
{
    MTLCompileOptions* o = [MTLCompileOptions new];
    const int m = frag ? guest_math_mode() : 0;
#if (defined(__MAC_OS_X_VERSION_MAX_ALLOWED) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000) || \
    (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 180000)
    if (m) {
        if (@available(macOS 15.0, iOS 18.0, *)) {
            o.mathMode = (m == 2) ? MTLMathModeFast : MTLMathModeRelaxed;
            return o;
        }
    }
#endif
    /* IEEE comparisons. The decompilers flush a NaN result to zero with
     * `x == x`, and the alpha test compares with isunordered; Metal's default
     * fast math is free to fold both away. */
#if defined(MAC_OS_VERSION_15_0) && MAC_OS_X_VERSION_MAX_ALLOWED >= MAC_OS_VERSION_15_0
    if (@available(macOS 15.0, *)) {
        o.mathMode = MTLMathModeSafe;
        return o;
    }
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    o.fastMathEnabled = NO;
#pragma clang diagnostic pop
    return o;
}

/* MSL_SALT=<text> (test): a comment line in front of every guest program,
 * so a new salt makes each compile a miss in Metal's own compiler cache
 * (a cold start, as after a new build). Output is the same. */
static const char* s_msl_salt;

static NSString* guest_msl_source(const char* msl)
{
    NSString* s = [NSString stringWithUTF8String:msl];
    if (s_msl_salt && *s_msl_salt)
        s = [[NSString stringWithFormat:@"// salt %@\n", [NSString stringWithUTF8String:s_msl_salt]]
                stringByAppendingString:s];
    return s;
}

static id<MTLLibrary> pw_take(const char* msl, int frag);

/* MSL source -> its `main0` function, or nil with the compiler's diagnostic
 * on stderr. */
static id<MTLFunction> compile_guest_function(const char* msl, const char* what, int frag)
{
    NSError* err = nil;
    id<MTLLibrary> lib = pw_take(msl, frag);
    if (!lib)
        lib = [s_dev newLibraryWithSource:guest_msl_source(msl)
                                  options:guest_compile_options(frag)
                                    error:&err];
    if (!lib) {
        fprintf(stderr, "[RSX metal] %s: MSL compile failed: %s\n", what,
                [[err localizedDescription] UTF8String]);
        return nil;
    }
    id<MTLFunction> fn = [lib newFunctionWithName:@"main0"];
    if (!fn) fprintf(stderr, "[RSX metal] %s: no main0 in the compiled MSL\n", what);
    return fn;
}

/* The vertex program the draw would run: a slot in s_vp_cache, or -1 when
 * there is none, it could not be translated, or the cache is full. Follows
 * the D3D12 backend's vp_get_vs: the program starts at the instruction
 * SET_TRANSFORM_PROGRAM_START selects (the store holds every resident
 * program), falling back to 0 when that lies past what was uploaded. */
static int vp_slot_for(const rsx_state* st, u32 vtex_mask)
{
    if (st->vp_ucode_bytes < 16) return -1;
    u32 vstart = st->transform_program_start * 16u;
    if (vstart >= st->vp_ucode_bytes) vstart = 0;
    const u8* uc = st->vp_ucode + vstart;
    const u32 avail = st->vp_ucode_bytes - vstart;
    /* Hash the program's own bytes, to its end bit, not everything after it
     * in the store: another program uploaded behind it must not miss. */
    const u32 instrs = rsx_vp_program_size_instrs(uc, avail);
    const u32 len = instrs ? instrs * 16u : avail;
    /* The bound vertex-texture units are part of the key: an unbound unit's
     * TXL decompiles to a defined zero and declares no sampler at all, so the
     * same microcode with a different mask is a different program. */
    const u32 hash = fnv1a32(uc, len) ^ (vtex_mask * 0x9E3779B9u);

    for (u32 i = 0; i < s_vp_count; i++)
        if (s_vp_cache[i].hash == hash) return s_vp_cache[i].fn ? (int)i : -1;
    if (s_vp_count >= MTL_VP_CACHE) { s_caches_full = 1; return -1; }

    char name[64];
    snprintf(name, sizeof name, "vertex program %08X", hash);
    id<MTLFunction> fn = nil;
    const int ni = rsx_vp_decompile_ex(uc, len, vtex_mask, s_hlsl, sizeof s_hlsl);
    if (ni <= 0) {
        fprintf(stderr, "[RSX metal] %s: decompile failed (%d)\n", name, ni);
    } else {
        snprintf(name, sizeof name, "vp_%08x.hlsl", hash); dump_shader(name, s_hlsl);
        if (rsx_hlsl_to_msl(s_hlsl, RSX_SHADER_STAGE_VERTEX, s_msl, sizeof s_msl,
                            s_log, sizeof s_log) != 0) {
            fprintf(stderr, "[RSX metal] vertex program %08X: %s\n", hash, s_log);
        } else {
            snprintf(name, sizeof name, "vp_%08x.msl", hash); dump_shader(name, s_msl);
            snprintf(name, sizeof name, "vertex program %08X", hash);
            fn = compile_guest_function(s_msl, name, 0);
        }
    }
    { static int n = 0; if (n++ < 32)
        fprintf(stderr, "[RSX metal] vertex program %08X: %d instrs -> %s\n",
                hash, ni, fn ? "ok" : "FAILED (built-in shader instead)"); }

    const int slot = (int)s_vp_count++;
    s_vp_cache[slot].hash = hash;
    s_vp_cache[slot].fn   = fn;
    return fn ? slot : -1;
}

/* Which texture units are cube maps, and which vertex-texture units are
 * bound. Defined with the rest of the texture code below; declared here
 * because the guest programs are compiled against them. */
static u32 cube_mask_for(const rsx_state* st);
static u32 vtex_mask_for(const rsx_state* st);

/* The fragment program the draw would run, resolved as the D3D12 backend's
 * vp_get_fp_pso does: SET_SHADER_PROGRAM's low bits are the location (1 =
 * local, 2 = main), the rest the offset. Keyed on the program's structure
 * (its inline constants are hoisted into PSConstants, so the compiled shader
 * is invariant under constant changes), the export width from
 * SHADER_CONTROL, and the alpha test patched into the source. Returns the
 * slot or -1; `*uc` receives the program bytes for the constant collection.
 * `cube_mask` says which units are cube maps: those are declared TextureCube
 * and sampled with a direction rather than a 2D coordinate, so it changes the
 * compiled program and belongs in the key -- the D3D12 backend's PSO key
 * carries cube_mask for the same reason. */
static int fp_slot_for(const rsx_state* st, const u8** uc, u32 cube_mask)
{
    if (!vm_base || st->shader_program == 0) return -1;
    const u32 off = cellGcmResolveLocated((st->shader_program & 3u) == 1u,
                                          st->shader_program & ~3u);
    if (off == 0xFFFFFFFFu) return -1;
    *uc = vm_base + off;

    u64 key = rsx_fp_structural_hash(*uc, MTL_FP_MAX_BYTES, 1469598103934665603ull);
    if (!key) return -1;                    /* malformed or unterminated */
    const u32 ctrl      = st->shader_control;
    const u32 ctrl_key  = ctrl & CELL_GCM_SHADER_CONTROL_32_BITS_EXPORTS;
    const u32 alpha_en  = (st->alpha_test_enable && st->alpha_func != 0x0207u) ? 1u : 0u;
    const u32 alpha_fn  = alpha_en ? st->alpha_func : 0u;
    key = fnv1a64(&ctrl_key, sizeof ctrl_key, key);
    key = fnv1a64(&alpha_en, sizeof alpha_en, key);
    key = fnv1a64(&alpha_fn, sizeof alpha_fn, key);
    key = fnv1a64(&cube_mask, sizeof cube_mask, key);

    for (u32 i = 0; i < s_fp_count; i++)
        if (s_fp_cache[i].key == key) return s_fp_cache[i].fn ? (int)i : -1;
    if (s_fp_count >= MTL_FP_CACHE) { s_caches_full = 1; return -1; }

    char name[64];
    id<MTLFunction> fn = nil;
    u32 nconst = 0;
    int ni = rsx_fp_decompile_buffered_ex(*uc, MTL_FP_MAX_BYTES, ctrl, cube_mask,
                                          s_hlsl, sizeof s_hlsl, &nconst);
    if (ni > 0 && alpha_en &&
        rsx_fp_apply_alpha_test_buffered(s_hlsl, sizeof s_hlsl, st->alpha_func) < 0)
        ni = -1;
    if (ni <= 0) {
        fprintf(stderr, "[RSX metal] fragment program %016llX: decompile failed (%d)\n",
                (unsigned long long)key, ni);
    } else {
        snprintf(name, sizeof name, "fp_%016llx.hlsl", (unsigned long long)key);
        dump_shader(name, s_hlsl);
        if (rsx_hlsl_to_msl(s_hlsl, RSX_SHADER_STAGE_FRAGMENT, s_msl, sizeof s_msl,
                            s_log, sizeof s_log) != 0) {
            fprintf(stderr, "[RSX metal] fragment program %016llX: %s\n",
                    (unsigned long long)key, s_log);
        } else {
            snprintf(name, sizeof name, "fp_%016llx.msl", (unsigned long long)key);
            dump_shader(name, s_msl);
            snprintf(name, sizeof name, "fragment program %016llX", (unsigned long long)key);
            fn = compile_guest_function(s_msl, name, 1);
        }
    }
    { static int n = 0; if (n++ < 32)
        fprintf(stderr, "[RSX metal] fragment program %016llX: %d instrs, %u constants -> %s\n",
                (unsigned long long)key, ni, nconst,
                fn ? "ok" : "FAILED (built-in shader instead)"); }

    const int slot = (int)s_fp_count++;
    s_fp_cache[slot].key    = key;
    s_fp_cache[slot].fn     = fn;
    s_fp_cache[slot].nconst = nconst;
    return fn ? slot : -1;
}

/* Reserve `bytes` of constant staging at a 256-byte boundary. */
static int cb_alloc(u32 bytes, u32* off)
{
    const u32 start = (s_cb_used + MTL_CB_ALIGN - 1u) & ~(MTL_CB_ALIGN - 1u);
    if (start + bytes > s_cb_cap) {
        u32 cap = s_cb_cap ? s_cb_cap : (4u << 20);
        while (start + bytes > cap) {
            if (cap >= MTL_CB_MAX) return 0;
            cap *= 2u;
        }
        u8* n = (u8*)realloc(s_cb, cap);
        if (!n) return 0;
        s_cb = n; s_cb_cap = cap;
    }
    *off = start;
    s_cb_used = start + bytes;
    return 1;
}

/* Resolve both guest programs for a draw and snapshot their constant blocks.
 * Returns 1 with the record's shader fields filled in, 0 when the draw must
 * use the built-in shader (no vertex program loaded, a translation failure,
 * or a full cache). Both programs or neither: a guest vertex program's
 * outputs do not link with the built-in fragment shader's inputs. */
static int guest_programs_for(const rsx_state* st, MtlDraw* d)
{
    const int vs = vp_slot_for(st, vtex_mask_for(st));
    if (vs < 0) return 0;
    const u8* fp_uc = NULL;
    const int fs = fp_slot_for(st, &fp_uc, cube_mask_for(st));
    if (fs < 0) return 0;

    /* PSConstants: the program's inline constants as host-order bit patterns,
     * one float4 per slot, then fp_alpha. The count must match what the
     * shader was compiled against. */
    if (rsx_fp_collect_constants(fp_uc, MTL_FP_MAX_BYTES, &s_fp_consts) < 0 ||
        s_fp_consts.count != s_fp_cache[fs].nconst)
        return 0;
    const u32 nslots = s_fp_consts.count ? s_fp_consts.count : 1u;
    const u32 fp_len = (nslots + 1u) * 16u;

    u32 vp_off, fp_off;
    if (!cb_alloc(MTL_VP_CB_BYTES, &vp_off)) return 0;
    if (!cb_alloc(fp_len, &fp_off)) return 0;

    /* VPConst: the 512 transform constants, then the viewport epilogue
     * (see the D3D12 backend's vp_record_cb): x/y identity, and the z lane
     * remaps GL clip z to [0,1] when the guest programmed a z scale. Metal
     * clip space matches D3D's here, so the mapping transfers unchanged. */
    u8* vp = s_cb + vp_off;
    memcpy(vp, st->vertex_constants, RSX_MAX_VERTEX_CONSTANTS * 16);
    float* vpx = (float*)(vp + RSX_MAX_VERTEX_CONSTANTS * 16);
    vpx[0] = vpx[1] = vpx[3] = 1.0f;
    vpx[4] = vpx[5] = vpx[7] = 0.0f;
    if (st->viewport_scale[2] != 0.0f) { vpx[2] = st->viewport_scale[2]; vpx[6] = st->viewport_offset[2]; }
    else                                { vpx[2] = 1.0f;                  vpx[6] = 0.0f; }

    u8* fp = s_cb + fp_off;
    memset(fp, 0, fp_len);
    if (s_fp_consts.count)
        memcpy(fp, s_fp_consts.values, s_fp_consts.count * 16u);
    float* alpha = (float*)(fp + nslots * 16u);
    alpha[0] = rsx_fp_alpha_ref(st->alpha_ref, st->surface_format & 0x1Fu);
    alpha[1] = alpha[2] = alpha[3] = 0.0f;

    d->vs_idx = vs; d->fs_idx = fs;
    d->vp_cb_off = vp_off;
    d->fp_cb_off = fp_off; d->fp_cb_len = fp_len;
    return 1;
}

/* ---- guest textures ------------------------------------------------------ */

/* BC (DXT) fallback (Apple port). Apple-silicon Macs sample BC1/2/3 natively;
 * the iOS Simulator and older iOS GPUs do not (Metal rejects the texture
 * descriptor). There the texture is made RGBA8 and its blocks are decoded on
 * the CPU at upload, as the standard S3TC rules define them. The D3D12
 * backend has no equivalent because every D3D12 GPU samples BC natively.
 * PS3RECOMP_METAL_BC_DECODE=1 forces the decode (to test it on a Mac),
 * =0 never decodes. */
static int bc_decode_needed(void)
{
    static int v = -1;
    if (v >= 0) return v;
    const char* e = getenv("PS3RECOMP_METAL_BC_DECODE");
    int hw = 0;
    if (@available(macOS 11.0, iOS 16.4, *)) hw = s_dev && [s_dev supportsBCTextureCompression];
    if (e && *e) v = (*e != '0');
    else         v = !hw;
    fprintf(stderr, "[rsx metal] BC textures: GPU %s, %s\n", hw ? "samples them" : "cannot sample them",
            v ? "decoded to RGBA8 on the CPU" : "uploaded as BC");
    return v;
}

static void bc_rgb565(u32 c, u8* o)
{
    const u32 r = (c >> 11) & 31u, g = (c >> 5) & 63u, b = c & 31u;
    o[0] = (u8)((r << 3) | (r >> 2));
    o[1] = (u8)((g << 2) | (g >> 4));
    o[2] = (u8)((b << 3) | (b >> 2));
    o[3] = 255;
}

/* One 8-byte colour block into 16 RGBA texels. `four` forces the 4-colour
 * mode (BC2/BC3 colour blocks); BC1 picks it from c0 > c1. */
static void bc_color_block(const u8* b, u8 px[16][4], int four)
{
    const u32 c0 = (u32)b[0] | ((u32)b[1] << 8), c1 = (u32)b[2] | ((u32)b[3] << 8);
    u8 pal[4][4];
    bc_rgb565(c0, pal[0]);
    bc_rgb565(c1, pal[1]);
    if (four || c0 > c1) {
        for (int k = 0; k < 3; k++) {
            pal[2][k] = (u8)((2u * pal[0][k] + pal[1][k]) / 3u);
            pal[3][k] = (u8)((pal[0][k] + 2u * pal[1][k]) / 3u);
        }
        pal[2][3] = pal[3][3] = 255;
    } else {
        for (int k = 0; k < 3; k++) pal[2][k] = (u8)((pal[0][k] + pal[1][k]) / 2u);
        pal[2][3] = 255;
        pal[3][0] = pal[3][1] = pal[3][2] = pal[3][3] = 0;
    }
    const u32 idx = (u32)b[4] | ((u32)b[5] << 8) | ((u32)b[6] << 16) | ((u32)b[7] << 24);
    for (int i = 0; i < 16; i++) memcpy(px[i], pal[(idx >> (2 * i)) & 3u], 4);
}

/* `bc` 1, 2 or 3. `src` holds rows of 4x4 blocks `row_bytes` apart; `dst`
 * gets w x h RGBA8 texels, `dst_row` bytes per row. */
static void bc_decode_rgba8(int bc, const u8* src, u32 row_bytes, u32 w, u32 h,
                            u8* dst, u32 dst_row)
{
    const u32 bw = (w + 3u) / 4u, bh = (h + 3u) / 4u, bsz = (bc == 1) ? 8u : 16u;
    for (u32 by = 0; by < bh; by++) {
        const u8* row = src + (size_t)by * row_bytes;
        for (u32 bx = 0; bx < bw; bx++) {
            const u8* b = row + (size_t)bx * bsz;
            u8 px[16][4];
            if (bc == 1) {
                bc_color_block(b, px, 0);
            } else {
                bc_color_block(b + 8, px, 1);
                if (bc == 2) {
                    for (int i = 0; i < 16; i++) {
                        const u32 a = (b[i >> 1] >> ((i & 1) * 4)) & 15u;
                        px[i][3] = (u8)(a * 17u);
                    }
                } else {
                    const u32 a0 = b[0], a1 = b[1];
                    u8 al[8];
                    al[0] = (u8)a0; al[1] = (u8)a1;
                    if (a0 > a1) {
                        for (u32 k = 1; k < 7; k++) al[k + 1] = (u8)(((7u - k) * a0 + k * a1) / 7u);
                    } else {
                        for (u32 k = 1; k < 5; k++) al[k + 1] = (u8)(((5u - k) * a0 + k * a1) / 5u);
                        al[6] = 0; al[7] = 255;
                    }
                    u64 bits = 0;
                    for (int k = 0; k < 6; k++) bits |= (u64)b[2 + k] << (8 * k);
                    for (int i = 0; i < 16; i++) px[i][3] = al[(bits >> (3 * i)) & 7u];
                }
            }
            for (u32 y = 0; y < 4; y++) {
                const u32 ty = by * 4u + y;
                if (ty >= h) break;
                for (u32 x = 0; x < 4; x++) {
                    const u32 tx = bx * 4u + x;
                    if (tx >= w) break;
                    memcpy(dst + (size_t)ty * dst_row + (size_t)tx * 4u, px[y * 4 + x], 4);
                }
            }
        }
    }
}

static int texfmt_bc(rsx_texfmt f)
{
    return f == RSX_TEXFMT_BC1 ? 1 : f == RSX_TEXFMT_BC2 ? 2 : f == RSX_TEXFMT_BC3 ? 3 : 0;
}

static MTLPixelFormat texfmt_to_metal(rsx_texfmt f)
{
    switch (f) {
    case RSX_TEXFMT_R8G8:     return MTLPixelFormatRG8Unorm;
    case RSX_TEXFMT_R8G8B8A8: return MTLPixelFormatRGBA8Unorm;
    case RSX_TEXFMT_BC1:      return MTLPixelFormatBC1_RGBA;
    case RSX_TEXFMT_BC2:      return MTLPixelFormatBC2_RGBA;
    case RSX_TEXFMT_BC3:      return MTLPixelFormatBC3_RGBA;
    case RSX_TEXFMT_R16:      return MTLPixelFormatR16Unorm;
    case RSX_TEXFMT_R16G16:   return MTLPixelFormatRG16Unorm;
    case RSX_TEXFMT_R16G16F:  return MTLPixelFormatRG16Float;
    case RSX_TEXFMT_R16G16B16A16F: return MTLPixelFormatRGBA16Float;
    case RSX_TEXFMT_R32F:     return MTLPixelFormatR32Float;
    case RSX_TEXFMT_R32G32B32A32F: return MTLPixelFormatRGBA32Float;
    default:                  return MTLPixelFormatR8Unorm;
    }
}

/* A crossbar selector (0..3 = the uploaded R,G,B,A; RSX_REMAP_ZERO/ONE) as
 * a Metal swizzle source. */
static MTLTextureSwizzle swizzle_sel(u8 sel)
{
    switch (sel) {
    case 0: return MTLTextureSwizzleRed;
    case 1: return MTLTextureSwizzleGreen;
    case 2: return MTLTextureSwizzleBlue;
    case 3: return MTLTextureSwizzleAlpha;
    case RSX_REMAP_ONE: return MTLTextureSwizzleOne;
    default: return MTLTextureSwizzleZero;
    }
}

/* Sparse FNV-1a over a texture's source bytes: enough to notice an animated
 * surface changing, cheap enough to run on every draw that binds it. */
static u32 tex_csum(const u8* base, u32 nbytes)
{
    u32 h = 2166136261u;
    const u32 step = nbytes > 4096u ? nbytes / 1024u : 4u;
    for (u32 i = 0; i + 3 < nbytes; i += step) {
        u32 w32; memcpy(&w32, base + i, sizeof w32);
        h ^= w32; h *= 16777619u;
    }
    return h;
}

/* A unit is a cube map when SET_TEXTURE_FORMAT bit 2 says so. A cube face is
 * square by construction, so a non-square image cannot be one. The check
 * lives in one place because two things read it and they must not disagree:
 * the fragment program is compiled against a cube unit's sampler, and a
 * `texturecube` slot filled with a 2D texture is a validation failure, not a
 * wrong pixel. */
static int texture_is_cube(const rsx_texture_state* t)
{
    const u32 w = (t->image_rect >> 16) & 0xFFFFu, h = t->image_rect & 0xFFFFu;
    return (t->format & 4u) && w && w == h;
}

/* The enabled cube units as a bit mask, which is what the fragment program is
 * decompiled against. Built from the registers rather than from the resolved
 * textures, as the D3D12 backend's dr_cube_mask is, so a unit whose bytes
 * could not be uploaded still compiles to the sampler type the register
 * asked for. */
static u32 cube_mask_for(const rsx_state* st)
{
    u32 m = 0;
    for (u32 u = 0; u < RSX_MAX_TEXTURES; u++)
        if ((st->textures[u].control0 & 0x80000000u) && texture_is_cube(&st->textures[u]))
            m |= 1u << u;
    return m;
}

/* The enabled vertex-texture units. The vertex program is decompiled against
 * this: an unmasked unit's TXL becomes a defined zero and declares nothing,
 * so a program compiled with the wrong mask samples the wrong thing or reads
 * a slot the backend never bound. */
static u32 vtex_mask_for(const rsx_state* st)
{
    u32 m = 0;
    for (u32 u = 0; u < RSX_MAX_VERTEX_TEXTURES; u++)
        if (st->vertex_textures[u].control0 & 0x80000000u)
            m |= 1u << u;
    return m;
}

/* How many guest bytes a texture occupies: the whole mip chain, times six for
 * a cube map. That is what the checksum has to cover -- a title that animates
 * only a lower level, or only one face, would otherwise keep the stale
 * upload. */
static u32 texture_source_span(u32 fmt, u32 w, u32 h, u32 levels, u32 pitch,
                               int cube)
{
    if (cube) return rsx_texture_cube_face_stride(fmt, w, h, levels, pitch) * 6u;
    rsx_tex_level lv[RSX_MAX_TEXTURE_LEVELS];
    const u32 n = rsx_texture_mip_chain(fmt, w, h, levels, pitch, lv);
    if (!n) return 0;
    return lv[n - 1].offset + lv[n - 1].tl.face_bytes;
}

/* Room for one decoded level. Levels shrink as the chain descends, so the
 * buffer is sized once by level 0 and reused. */
static int tex_staging_reserve(u32 bytes)
{
    if (s_tex_staging_cap >= bytes) return 1;
    u8* n = (u8*)realloc(s_tex_staging, bytes);
    if (!n) return 0;
    s_tex_staging = n; s_tex_staging_cap = bytes;
    return 1;
}

/* Decode a guest texture out of guest memory into a new texture whose swizzle
 * applies the TEXTURE_CONTROL1 crossbar. `fmt` is the format byte with its
 * LN/UN flags, `levels` SET_TEXTURE_FORMAT's level count, `pitch`
 * SET_TEXTURE_CONTROL3's row pitch, and `cube` its bit 2. */
static id<MTLTexture> upload_texture(const u8* src, u32 w, u32 h, u32 fmt,
                                     u32 control1, u32 levels, u32 pitch,
                                     int cube)
{
    rsx_tex_level lv[RSX_MAX_TEXTURE_LEVELS];
    const u32 nlv = rsx_texture_mip_chain(fmt, w, h, levels, pitch, lv);
    if (!nlv || lv[0].tl.face_bytes == 0) return nil;
    /* Faces are stored face-major, each one a whole mip pyramid rather than a
     * single image, so the stride between them is the pyramid rounded up to
     * 128 bytes. */
    const u32 nfaces = cube ? 6u : 1u;
    const u32 face_stride = cube ? rsx_texture_cube_face_stride(fmt, w, h, levels, pitch) : 0u;

    MTLTextureDescriptor* td = [MTLTextureDescriptor new];
    td.textureType       = cube ? MTLTextureTypeCube : MTLTextureType2D;
    const int bc = bc_decode_needed() ? texfmt_bc(lv[0].tl.fmt) : 0;
    td.pixelFormat       = bc ? MTLPixelFormatRGBA8Unorm : texfmt_to_metal(lv[0].tl.fmt);
    td.width             = w;
    td.height            = h;
    td.mipmapLevelCount  = nlv;
    td.usage             = MTLTextureUsageShaderRead;
    /* The crossbar's selectors arrive in its own field order A,R,G,B; the
     * D3D12 backend maps them to destR = out[1], destG = out[2],
     * destB = out[3], destA = out[0], and so does this. */
    u8 remap[4];
    rsx_texture_component_remap(control1, fmt & 0x9Fu, remap);
    td.swizzle = MTLTextureSwizzleChannelsMake(swizzle_sel(remap[1]), swizzle_sel(remap[2]),
                                               swizzle_sel(remap[3]), swizzle_sel(remap[0]));
    id<MTLTexture> tex = [s_dev newTextureWithDescriptor:td];
    if (!tex) return nil;

    for (u32 f = 0; f < nfaces; f++) {
        const u8* face = src + (size_t)f * face_stride;
        for (u32 m = 0; m < nlv; m++) {
            const rsx_tex_layout* tl = &lv[m].tl;
            if (!tex_staging_reserve(tl->dst_row_bytes * tl->rows)) return nil;
            /* TEX_RGBA is consulted unconditionally, as the D3D12 backend
             * does: the decode only reads it for the two formats whose bytes
             * are A,R,G,B. */
            rsx_texture_decode(s_tex_staging, tl->dst_row_bytes,
                               face + lv[m].offset, lv[m].w, lv[m].h, tl,
                               rsx_texture_argb_is_rgba());
            const void* bytes = s_tex_staging;
            u32 bpr = tl->dst_row_bytes;
            u8* rgba = NULL;
            if (bc) {
                bpr = lv[m].w * 4u;
                rgba = (u8*)malloc((size_t)bpr * lv[m].h);
                if (!rgba) return nil;
                bc_decode_rgba8(bc, s_tex_staging, tl->dst_row_bytes, lv[m].w, lv[m].h, rgba, bpr);
                bytes = rgba;
            }
            /* bytesPerImage is for 3D textures only; a cube face is a slice. */
            [tex replaceRegion:MTLRegionMake2D(0, 0, lv[m].w, lv[m].h)
                   mipmapLevel:m
                         slice:f
                     withBytes:bytes
                   bytesPerRow:bpr
                 bytesPerImage:0];
            free(rgba);
        }
    }
    return tex;
}

/* The texture a unit samples: a slot in s_tex_cache, or -1 for the zero
 * texture (unit disabled, unresolvable, or a full cache). Resolved as the
 * D3D12 backend's bind_texture does it: the location is SET_TEXTURE_FORMAT's
 * low two bits (1 = local, 2 = main), the format byte its bits [15:8]. */
static int tex_slot_for(const rsx_texture_state* t)
{
    if (!(t->control0 & 0x80000000u) || !vm_base) return -1;
    const u32 w = (t->image_rect >> 16) & 0xFFFFu, h = t->image_rect & 0xFFFFu;
    if (!w || !h || w > 4096u || h > 4096u) return -1;
    const u32 ea = cellGcmResolveLocated((t->format & 3u) == 1u, t->offset);
    if (ea == 0xFFFFFFFFu) return -1;
    const u32 fmt = (t->format >> 8) & 0xFFu;
    /* SET_TEXTURE_FORMAT's level count. gcm packs it into bits [19:16], but
     * the D3D12 backend and the method dispatcher both read the whole field
     * above bit 15; rsx_texture_mip_chain clamps whatever comes out to the
     * levels the dimensions allow, so the two readings agree. */
    const u32 levels = (t->format >> 16) & 0xFFFFu;
    const u32 pitch  = t->control3 & 0xFFFFFu;
    const int cube   = texture_is_cube(t);
    const u32 span   = texture_source_span(fmt, w, h, levels, pitch, cube);
    if (!span) return -1;
    const u32 csum = tex_csum(vm_base + ea, span);

    for (u32 i = 0; i < s_tex_count; i++) {
        MtlTexEntry* e = &s_tex_cache[i];
        /* `format` carries the level count and the cube bit as well as the
         * format byte, so the key covers both; the pitch has its own
         * register and has to be compared on its own. */
        if (e->ea != ea || e->w != w || e->h != h || e->format != t->format ||
            e->control1 != t->control1 || e->control3 != t->control3)
            continue;
        if (e->csum != csum) {
            id<MTLTexture> fresh = upload_texture(vm_base + ea, w, h, fmt,
                                                  t->control1, levels, pitch, cube);
            if (!fresh) return -1;
            e->tex = fresh; e->csum = csum;
        }
        return e->tex ? (int)i : -1;
    }
    if (s_tex_count >= MTL_TEX_CACHE) { s_caches_full = 1; return -1; }

    id<MTLTexture> tex = upload_texture(vm_base + ea, w, h, fmt, t->control1,
                                        levels, pitch, cube);
    { static int n = 0; if (n++ < 16)
        fprintf(stderr, "[RSX metal] texture %ux%u fmt 0x%02X %u level(s)%s at 0x%08X (%s) -> %s\n",
                w, h, fmt, levels ? levels : 1u, cube ? " cube" : "", ea,
                (t->format & 3u) == 1u ? "local" : "main",
                tex ? "ok" : "FAILED"); }
    const int slot = (int)s_tex_count++;
    MtlTexEntry* e = &s_tex_cache[slot];
    e->ea = ea; e->w = w; e->h = h; e->format = t->format; e->control1 = t->control1;
    e->control3 = t->control3; e->csum = csum; e->tex = tex;
    return tex ? slot : -1;
}

/* NV4097_SET_TEXTURE_ADDRESS wrap field (one per axis): 1 = WRAP, 2 =
 * MIRROR, 3 = CLAMP_TO_EDGE, 4 = BORDER, 5 = CLAMP, 6..8 = the MIRROR_ONCE
 * family. The same table the live draw engine's gcm_wrap uses. */
static MTLSamplerAddressMode gcm_wrap_to_metal(u32 w)
{
    switch (w & 0xFu) {
    case 1:  return MTLSamplerAddressModeRepeat;
    case 2:  return MTLSamplerAddressModeMirrorRepeat;
    case 4:  return MTLSamplerAddressModeClampToBorderColor;
    case 6: case 7: case 8:
             return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeClampToEdge;   /* 3, 5, unset */
    }
}

/* Sampler from the unit's wrap, filter and LOD registers, as the live draw
 * engine's decode_sampler reads them: SET_TEXTURE_FILTER min at [18:16]
 * (1 NEAREST, 2 LINEAR, then 3..6, which are the four combinations of a
 * nearest/linear minification with a nearest/linear mip filter), mag at
 * [26:24], and SET_TEXTURE_CONTROL0's max LOD at [18:7] and min LOD at
 * [30:19], both 4.8 fixed point.
 *
 * RSX's LOD bias is SET_TEXTURE_FILTER [12:0] and is not applied: Metal has
 * no sampler-side bias -- it is an argument to the sampling call, which means
 * patching the fragment program rather than the sampler -- and the live draw
 * engine leaves MipLODBias at zero too. */
static int samp_slot_for(const rsx_texture_state* t)
{
    const u32 minf = (t->filter >> 16) & 7u, magf = (t->filter >> 24) & 7u;
    const u32 lod  = (t->control0 >> 7) & 0xFFFFFFu;   /* max then min LOD */
    const u64 key = (u64)minf | ((u64)magf << 3)
                  | ((u64)(t->address & 0x000F0F0Fu) << 6)
                  | ((u64)lod << 26);
    for (u32 i = 0; i < s_samp_count; i++)
        if (s_samp_cache[i].key == key) return (int)i;
    if (s_samp_count >= MTL_SAMP_CACHE) return -1;

    const int mip_present = (minf >= 3);
    const int mip_linear  = (minf == 5 || minf == 6);

    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = (minf == 2 || minf == 4 || minf == 6) ? MTLSamplerMinMagFilterLinear
                                                         : MTLSamplerMinMagFilterNearest;
    sd.magFilter = (magf == 2) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = !mip_present ? MTLSamplerMipFilterNotMipmapped
                 : mip_linear   ? MTLSamplerMipFilterLinear
                                : MTLSamplerMipFilterNearest;
    /* A min filter with no mip term samples level 0 only, which is what
     * pinning the LOD range to the minimum says. */
    const float min_lod = (float)((t->control0 >> 19) & 0xFFFu) / 256.0f;
    float max_lod = mip_present ? (float)((t->control0 >> 7) & 0xFFFu) / 256.0f : 0.0f;
    if (max_lod < min_lod) max_lod = min_lod;
    sd.lodMinClamp = min_lod;
    sd.lodMaxClamp = max_lod;
    sd.sAddressMode = gcm_wrap_to_metal(t->address);
    sd.tAddressMode = gcm_wrap_to_metal(t->address >> 8);
    sd.rAddressMode = gcm_wrap_to_metal(t->address >> 16);
    sd.borderColor  = MTLSamplerBorderColorTransparentBlack;
    id<MTLSamplerState> samp = [s_dev newSamplerStateWithDescriptor:sd];
    if (!samp) return -1;
    const int slot = (int)s_samp_count++;
    s_samp_cache[slot].key  = key;
    s_samp_cache[slot].samp = samp;
    return slot;
}

/* ---- guest surfaces ---------------------------------------------------------
 * A title does not render into the scanout. It renders into its own colour
 * surfaces, samples them, and composites the result; SET_SURFACE_COLOR_TARGET
 * says which of A, B or an MRT set is bound, and the offsets in
 * SET_SURFACE_COLOR_[ABCD]OFFSET say where they are.
 *
 * A surface is keyed by its RAW RSX offset, as the D3D12 backend's
 * current_rt_off keys them: surface and texture registers share the offset
 * space, so a texture bound at a surface's offset is that same buffer, and
 * matching on the raw value sidesteps guessing which context DMA the surface
 * lives in. An offset cellGcmSetDisplayBuffer registered is the display and
 * still draws into the drawable.
 *
 * Surfaces outlive the frame that created them -- a surface rendered in one
 * frame is sampled in the next -- so they are not part of clear_caches. A size
 * or format change gets a fresh texture; replacing the reference is safe
 * because a command buffer retains what it uses.
 * --------------------------------------------------------------------------*/

#define MTL_MAX_SURFACES  32
#define MTL_MAX_ZETA      16
#define MTL_RTVIEW_CACHE  64

typedef struct {
    u32 off;               /* raw RSX colour offset: the key      */
    u32 w, h, fmt;
    u32 gen;               /* bumped whenever the texture is replaced */
    id<MTLTexture> tex;
} MtlSurface;
typedef struct { u32 off, w, h; id<MTLTexture> tex; } MtlZeta;
typedef struct { int surf; u32 gen, control1, format; id<MTLTexture> view; } MtlRtView;

static MtlSurface s_surf[MTL_MAX_SURFACES];
static MtlZeta    s_zeta[MTL_MAX_ZETA];
static MtlRtView  s_rtview[MTL_RTVIEW_CACHE];
static u32 s_surf_count, s_zeta_count, s_rtview_count;

/* RSX surface colour format (SET_SURFACE_FORMAT bits [4:0]) -> Metal, as the
 * D3D12 backend's rsx_surface_dxgi maps it. The float targets are the reason
 * this is not one format: a title's height fields and differential planes hold
 * signed values that an 8-bit target clamps to zero. Everything else is the
 * drawable's BGRA8Unorm, so the clear colour and the headless readback keep
 * the conventions they already have. */
static MTLPixelFormat surface_format_to_metal(u32 fmt)
{
    switch (fmt & 0x1Fu) {
    case 0x0B: return MTLPixelFormatRGBA16Float;   /* F_W16Z16Y16X16 */
    case 0x0C: return MTLPixelFormatRGBA32Float;   /* F_W32Z32Y32X32 */
    case 0x0D: return MTLPixelFormatR32Float;      /* F_X32          */
    default:   return MTLPixelFormatBGRA8Unorm;
    }
}

/* Which colour surface the current state renders to, as current_rt_off decides
 * it: 0 for a display buffer, else the surface's raw offset, with the MRT set
 * and the surface size alongside. */
static u32 current_rt_off(const rsx_state* st, u32* out_w, u32* out_h, u32 out_mrt[3])
{
    *out_w = 0; *out_h = 0;
    out_mrt[0] = out_mrt[1] = out_mrt[2] = 0;
    if (!st) return 0;
    /* SET_SURFACE_COLOR_TARGET: 1 = A, 2 = B, 0x13 = MRT1 (A+B), 0x17 = MRT2
     * (A+B+C), 0x1F = MRT3 (A+B+C+D). */
    const int sel = (st->color_target == CELL_GCM_SURFACE_TARGET_1) ? 1 : 0;
    const u32 raw = st->surface_color_offset[sel];
    if (st->color_target >= CELL_GCM_SURFACE_TARGET_MRT1) out_mrt[0] = st->surface_color_offset[1];
    if (st->color_target >= CELL_GCM_SURFACE_TARGET_MRT2) out_mrt[1] = st->surface_color_offset[2];
    if (st->color_target >= CELL_GCM_SURFACE_TARGET_MRT3) out_mrt[2] = st->surface_color_offset[3];
    if (cellGcmOffsetIsDisplay(raw)) return 0;
    /* The clip dims are the surface's size when they are sane, else the window.
     * Any size works, since passes draw normalised full-surface geometry; this
     * only picks the resolution. */
    u32 w = st->surface_clip_w, h = st->surface_clip_h;
    if (w < 16 || w > 2048 || h < 16 || h > 2048) { w = 0; h = 0; }
    *out_w = w; *out_h = h;
    return raw;
}

/* The registry slot holding a live texture for this raw offset, or -1. */
static int surface_find(u32 off)
{
    if (!off) return -1;
    for (u32 i = 0; i < s_surf_count; i++)
        if (s_surf[i].tex && s_surf[i].off == off) return (int)i;
    return -1;
}

/* Make sure a surface exists for this offset at this size and format, and
 * return its slot. */
static int surface_get(u32 off, u32 w, u32 h, u32 fmt)
{
    if (!off || !s_dev) return -1;
    if (!w) w = s_width;
    if (!h) h = s_height;
    const MTLPixelFormat pf = surface_format_to_metal(fmt);

    int slot = -1;
    for (u32 i = 0; i < s_surf_count; i++)
        if (s_surf[i].off == off) { slot = (int)i; break; }
    if (slot >= 0) {
        MtlSurface* s = &s_surf[slot];
        if (s->tex && s->w == w && s->h == h &&
            surface_format_to_metal(s->fmt) == pf)
            return slot;
    } else {
        if (s_surf_count >= MTL_MAX_SURFACES) return -1;
        slot = (int)s_surf_count++;
    }

    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                           width:w height:h mipmapped:NO];
    /* PixelFormatView because a draw that samples the surface wears the unit's
     * TEXTURE_CONTROL1 crossbar as a view swizzle. */
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsagePixelFormatView;
    id<MTLTexture> tex = [s_dev newTextureWithDescriptor:td];
    { static int n = 0; if (n++ < 16)
        fprintf(stderr, "[RSX metal] surface 0x%08X %ux%u fmt 0x%02X -> %s\n",
                off, w, h, fmt & 0x1Fu, tex ? "ok" : "FAILED"); }

    MtlSurface* s = &s_surf[slot];
    s->off = off; s->w = w; s->h = h; s->fmt = fmt;
    s->gen++;               /* invalidates the views cut from the old texture */
    s->tex = tex;
    return tex ? slot : -1;
}

/* The depth/stencil texture an offscreen surface renders against: one per
 * zeta offset and size, since a title points several surfaces of one size at
 * the same zeta buffer. Only the attachment is set up here; the compare and
 * write state belong to the depth/stencil path. */
static id<MTLTexture> zeta_get(u32 off, u32 w, u32 h)
{
    if (!s_dev || !w || !h) return nil;
    for (u32 i = 0; i < s_zeta_count; i++)
        if (s_zeta[i].off == off && s_zeta[i].w == w && s_zeta[i].h == h)
            return s_zeta[i].tex;
    if (s_zeta_count >= MTL_MAX_ZETA) return nil;

    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                           width:w height:h mipmapped:NO];
    td.usage       = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [s_dev newTextureWithDescriptor:td];
    if (!tex) return nil;
    const u32 slot = s_zeta_count++;
    s_zeta[slot].off = off; s_zeta[slot].w = w; s_zeta[slot].h = h;
    s_zeta[slot].tex = tex;
    return tex;
}

/* A view of a surface carrying the sampling unit's TEXTURE_CONTROL1 crossbar
 * as its swizzle, so a render-to-texture bind reads the channels the guest
 * asked for. Cached per (surface, generation, crossbar, format) and, like the
 * shader and texture caches, slot-stable for the whole frame, because a draw
 * record holds the slot index. A recreated surface bumps its generation, so
 * the views cut from the old texture simply stop matching. */
static int rtview_for(int surf, u32 control1, u32 format)
{
    MtlSurface* s = &s_surf[surf];
    if (!s->tex) return -1;
    for (u32 i = 0; i < s_rtview_count; i++) {
        const MtlRtView* v = &s_rtview[i];
        if (v->surf == surf && v->gen == s->gen &&
            v->control1 == control1 && v->format == format)
            return v->view ? (int)i : -1;
    }
    if (s_rtview_count >= MTL_RTVIEW_CACHE) { s_caches_full = 1; return -1; }

    /* Same field order as an uploaded texture's swizzle: the crossbar's own
     * A,R,G,B order becomes destR = out[1] .. destA = out[0]. Its selectors
     * index the sampled vector as R,G,B,A, which is what a surface reads back
     * as whatever byte order it stores. */
    u8 remap[4];
    rsx_texture_component_remap(control1, (format >> 8) & 0x9Fu, remap);
    id<MTLTexture> view =
        [s->tex newTextureViewWithPixelFormat:[s->tex pixelFormat]
                                  textureType:MTLTextureType2D
                                       levels:NSMakeRange(0, 1)
                                       slices:NSMakeRange(0, 1)
                                      swizzle:MTLTextureSwizzleChannelsMake(
                                                  swizzle_sel(remap[1]), swizzle_sel(remap[2]),
                                                  swizzle_sel(remap[3]), swizzle_sel(remap[0]))];
    const int slot = (int)s_rtview_count++;
    s_rtview[slot].surf     = surf;
    s_rtview[slot].gen      = s->gen;
    s_rtview[slot].control1 = control1;
    s_rtview[slot].format   = format;
    s_rtview[slot].view     = view;
    return view ? slot : -1;
}

/* Is this offset one of the colour targets the record itself renders into?
 * Reading a surface a pass is writing is undefined on any API. */
static int rt_is_own_target(const MtlDraw* d, u32 off)
{
    if (!off) return 0;
    if (off == d->rt.off) return 1;
    for (int m = 0; m < 3; m++) if (off == d->rt.mrt[m]) return 1;
    return 0;
}

/* Fill in the colour target, MRT set, zeta and viewport a record was made
 * against, and make sure the surfaces it names exist. Registering here rather
 * than at present time is what lets a draw later in the same frame find the
 * surface an earlier draw rendered into (the D3D12 backend gets the same
 * effect from its render-to-texture pre-pass). */
static void target_for(const rsx_state* st, MtlTarget* t)
{
    memset(t, 0, sizeof *t);
    if (!st) return;
    t->off      = current_rt_off(st, &t->w, &t->h, t->mrt);
    t->fmt      = st->surface_format;
    t->zeta_off = st->surface_zeta_offset;
    t->vp_x = st->viewport_x; t->vp_y = st->viewport_y;
    t->vp_w = st->viewport_w; t->vp_h = st->viewport_h;
    if (!t->off) return;
    surface_get(t->off, t->w, t->h, t->fmt);
    for (int m = 0; m < 3; m++)
        if (t->mrt[m]) surface_get(t->mrt[m], t->w, t->h, t->fmt);
}

/* Resolve every enabled texture unit for a guest-program draw. */
static void textures_for(const rsx_state* st, MtlDraw* d)
{
    for (u32 u = 0; u < RSX_MAX_TEXTURES; u++) {
        const rsx_texture_state* t = &st->textures[u];
        if (!(t->control0 & 0x80000000u)) continue;
        /* Render-to-texture, the D3D12 backend's tex_rt rule: a unit whose raw
         * offset is a registered surface samples that surface. Uploading from
         * guest memory instead would read a buffer the pass that produced the
         * image never wrote, which is how a reflection or a shadow map comes
         * out black. */
        const int surf = surface_find(t->offset);
        if (surf >= 0) {
            d->samp[u] = samp_slot_for(t);
            if (rt_is_own_target(d, t->offset)) {
                { static int n = 0; if (n++ < 1)
                    fprintf(stderr, "[RSX metal] unit %u samples the surface the pass "
                                    "draws into (0x%08X); reading the zero texture\n",
                            u, t->offset); }
                continue;                 /* leaves the unit on the zero texture */
            }
            d->tex_rt[u] = rtview_for(surf, t->control1, t->format);
            continue;
        }
        d->tex[u]  = tex_slot_for(t);
        d->samp[u] = samp_slot_for(t);
    }
    /* Vertex textures go through the same resolve, upload and caches: a
     * vertex unit's registers are decoded into the same rsx_texture_state,
     * with no crossbar, so nothing below here knows the difference. */
    for (u32 u = 0; u < RSX_MAX_VERTEX_TEXTURES; u++) {
        const rsx_texture_state* t = &st->vertex_textures[u];
        if (!(t->control0 & 0x80000000u)) continue;
        d->vtex[u]  = tex_slot_for(t);
        d->vsamp[u] = samp_slot_for(t);
    }
}

/* Guest face culling, packed as the D3D12 backend's rsx_cull_key reads it:
 * CULL_FACE FRONT=0x0404 BACK=0x0405 FRONT_AND_BACK=0x0408 (FRONT here, as
 * there); FRONT_FACE CW=0x0900 CCW=0x0901. rsx_commands seeds cull_face and
 * front_face with plain 1/0 before any register arrives, which reads as
 * BACK/CW. Metal's default winding is clockwise, so the mapping is direct. */
static void cull_from_state(const rsx_state* st, MtlDraw* d)
{
    d->cull = MTLCullModeNone;
    if (st->cull_face_enable)
        d->cull = (st->cull_face == 0x0404u || st->cull_face == 0x0408u)
                      ? MTLCullModeFront : MTLCullModeBack;
    d->winding = (st->front_face == 0x0901u) ? MTLWindingCounterClockwise
                                             : MTLWindingClockwise;
}

/* ---- depth/stencil state -------------------------------------------------
 * The NV4097 comparison functions are the GL enums, 0x200 NEVER .. 0x207
 * ALWAYS, and the stencil ops are GL's too. Both tables are copied from the
 * live draw engine's gcm_cmp / gcm_stencil_op, which is what a title has
 * actually run through.
 *
 * Note that rsx_state_init seeds depth_func with 1 and calls it LESS, which is
 * not the GL enum for anything; like the reference, an unrecognised function
 * decodes as ALWAYS. Nothing reaches the depth test with that value unless the
 * guest enabled the test without programming SET_DEPTH_FUNC.
 * --------------------------------------------------------------------------*/

static MTLCompareFunction gcm_compare_to_metal(u32 f)
{
    switch (f) {
    case 0x0200: return MTLCompareFunctionNever;
    case 0x0201: return MTLCompareFunctionLess;
    case 0x0202: return MTLCompareFunctionEqual;
    case 0x0203: return MTLCompareFunctionLessEqual;
    case 0x0204: return MTLCompareFunctionGreater;
    case 0x0205: return MTLCompareFunctionNotEqual;
    case 0x0206: return MTLCompareFunctionGreaterEqual;
    default:     return MTLCompareFunctionAlways;
    }
}

/* GL_ZERO is 0, which is also what the register reads before a title ever
 * writes it -- and GL_KEEP is the value that leaves such a stream alone, so
 * zero maps to ZERO only because the guest asked for it explicitly; an
 * unrecognised op keeps, as in the reference. */
static MTLStencilOperation gcm_stencil_op_to_metal(u32 op)
{
    switch (op) {
    case 0x0000: return MTLStencilOperationZero;              /* GL_ZERO       */
    case 0x1E01: return MTLStencilOperationReplace;
    case 0x1E02: return MTLStencilOperationIncrementClamp;    /* GL_INCR       */
    case 0x1E03: return MTLStencilOperationDecrementClamp;    /* GL_DECR       */
    case 0x150A: return MTLStencilOperationInvert;
    case 0x8507: return MTLStencilOperationIncrementWrap;
    case 0x8508: return MTLStencilOperationDecrementWrap;
    default:     return MTLStencilOperationKeep;              /* GL_KEEP 0x1E00 */
    }
}

/* MTLDepthStencilState objects are immutable, so one is built per distinct
 * combination of the registers and kept for the frame, exactly like the
 * pipeline states. The stencil reference value is not part of the object --
 * Metal sets it on the encoder -- so it is not part of the key either. */
#define MTL_DS_CACHE 256

typedef struct {
    u8  depth_test, depth_mask, stencil_test;
    u32 depth_func;
    u32 stencil_func, stencil_mask;
    u32 op_fail, op_zfail, op_zpass;
} MtlDsKey;
typedef struct { MtlDsKey key; id<MTLDepthStencilState> state; } MtlDsEntry;

static MtlDsEntry s_ds_cache[MTL_DS_CACHE];
static u32        s_ds_count;

static int ds_slot_for(const rsx_state* st)
{
    MtlDsKey key;
    memset(&key, 0, sizeof key);
    key.depth_test   = (u8)(st->depth_test_enable ? 1 : 0);
    key.depth_mask   = (u8)(st->depth_mask ? 1 : 0);
    key.stencil_test = (u8)(st->stencil_test_enable ? 1 : 0);
    key.depth_func   = st->depth_func;
    key.stencil_func = st->stencil_func;
    key.stencil_mask = st->stencil_mask;
    key.op_fail      = st->stencil_op_fail;
    key.op_zfail     = st->stencil_op_zfail;
    key.op_zpass     = st->stencil_op_zpass;

    for (u32 i = 0; i < s_ds_count; i++)
        if (memcmp(&s_ds_cache[i].key, &key, sizeof key) == 0) return (int)i;
    if (s_ds_count >= MTL_DS_CACHE) { s_caches_full = 1; return -1; }

    MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
    /* The attachment is always bound, so "depth test off" is compare Always
     * with writes off -- which is also what the hardware does: with the test
     * disabled the RSX writes no depth, whatever SET_DEPTH_MASK says. */
    dd.depthCompareFunction = key.depth_test ? gcm_compare_to_metal(key.depth_func)
                                             : MTLCompareFunctionAlways;
    dd.depthWriteEnabled    = (key.depth_test && key.depth_mask) ? YES : NO;
    if (key.stencil_test) {
        MTLStencilDescriptor* sd = [MTLStencilDescriptor new];
        sd.stencilCompareFunction    = gcm_compare_to_metal(key.stencil_func);
        sd.stencilFailureOperation   = gcm_stencil_op_to_metal(key.op_fail);
        sd.depthFailureOperation     = gcm_stencil_op_to_metal(key.op_zfail);
        sd.depthStencilPassOperation = gcm_stencil_op_to_metal(key.op_zpass);
        sd.readMask                  = key.stencil_mask & 0xFFu;
        /* SET_STENCIL_FUNC_MASK is the read mask. The write mask lives in
         * NV4097_SET_STENCIL_MASK (0x032C), which rsx_commands.c does not
         * decode and rsx_state has no field for, so every plane is writable
         * here. It reads back wrong for a title that masks stencil planes;
         * fixing it means adding the register upstream, not guessing here. */
        sd.writeMask                 = 0xFFu;
        /* Two-sided stencil (SET_BACK_STENCIL_*) is not decoded upstream
         * either; nv40 applies the front state to both faces when it is off,
         * which is what this does. */
        dd.frontFaceStencil = sd;
        dd.backFaceStencil  = sd;
    } else {
        dd.frontFaceStencil = nil;
        dd.backFaceStencil  = nil;
    }

    id<MTLDepthStencilState> state = [s_dev newDepthStencilStateWithDescriptor:dd];
    if (!state) return -1;
    const int slot = (int)s_ds_count++;
    s_ds_cache[slot].key   = key;
    s_ds_cache[slot].state = state;
    return slot;
}

/* ---- draw recording ------------------------------------------------------ */

static void record_draw(const rsx_state* st, u32 prim, u32 base, u32 count,
                        IndexResolver resolve)
{
    if (!s_ready || !s_verts || !st || count == 0) return;
    if (s_rec_count >= MTL_MAX_RECORDS) { s_dropped_records++; return; }

    MtlRecord* r = &s_records[s_rec_count];
    r->kind = MTL_REC_DRAW;
    MtlDraw* d = &r->u.draw;
    memset(d, 0, sizeof *d);
    d->vs_idx = d->fs_idx = d->ds_idx = -1;
    for (u32 u = 0; u < RSX_MAX_TEXTURES; u++)
        d->tex[u] = d->samp[u] = d->tex_rt[u] = -1;
    for (u32 u = 0; u < RSX_MAX_VERTEX_TEXTURES; u++) d->vtex[u] = d->vsamp[u] = -1;

    /* The target before anything else: the surfaces it names have to be
     * registered before the textures are resolved against them. */
    target_for(st, &d->rt);

    /* Programs first: their translation is what can fail, and a draw that
     * drops to the built-in shader must still fetch its vertices the same
     * way. Constant staging reserved here for a draw that then fails on
     * vertices is simply left unused until the frame resets it. */
    const int guest = s_guest_shaders && guest_programs_for(st, d);
    if (guest) textures_for(st, d);

    u32 first_vert = s_vert_count;
    u32 wrote = emit_vertices(st, prim, count, resolve, &base);
    if (wrote == 0) { s_dropped_records++; return; }
    s_rec_count++;
    if (guest) s_guest_draws++;

    d->base  = first_vert;
    d->count = wrote;
    /* Expanded primitives always come out as a triangle list. */
    d->topology = rsx_primitive_needs_expansion(prim) ? MTLPrimitiveTypeTriangle
                                             : topo_to_metal(rsx_primitive_topology(prim));
    d->blend_enable   = st->blend_enable;
    d->blend_sfactor  = st->blend_sfactor;
    d->blend_dfactor  = st->blend_dfactor;
    d->blend_equation = st->blend_equation;
    d->color_mask     = st->color_mask;
    d->ds_idx         = ds_slot_for(st);
    d->stencil_ref    = st->stencil_ref;
    cull_from_state(st, d);

    /* Built-in path: RSX vertex constant slots 0..3 hold the MVP rows when no
     * vertex program has been translated. An all-zero matrix would collapse
     * every vertex to the origin, so fall back to identity. */
    int nonzero = 0;
    for (int r = 0; r < 4; r++)
        for (int c = 0; c < 4; c++) {
            float v = st->vertex_constants[r][c];
            d->mvp[r * 4 + c] = v;
            if (v != 0.0f) nonzero = 1;
        }
    if (!nonzero) {
        memset(d->mvp, 0, sizeof(d->mvp));
        d->mvp[0] = d->mvp[5] = d->mvp[10] = d->mvp[15] = 1.0f;
    }
}

static void mtl_draw_arrays(void* ud, u32 primitive, u32 first, u32 count)
{
    (void)ud;
    record_draw(s_state, primitive, first, count, resolve_linear);
}

static void mtl_draw_indexed(void* ud, u32 primitive, u32 index_offset, u32 count)
{
    (void)ud;
    record_draw(s_state, primitive, index_offset, count, resolve_indexed);
}

/* ---- pipeline state ------------------------------------------------------ */

static MTLBlendFactor blend_factor_to_metal(u32 f)
{
    switch (f) {
    case 0x0000: return MTLBlendFactorZero;
    case 0x0001: return MTLBlendFactorOne;
    case 0x0300: return MTLBlendFactorSourceColor;
    case 0x0301: return MTLBlendFactorOneMinusSourceColor;
    case 0x0302: return MTLBlendFactorSourceAlpha;
    case 0x0303: return MTLBlendFactorOneMinusSourceAlpha;
    case 0x0304: return MTLBlendFactorDestinationAlpha;
    case 0x0305: return MTLBlendFactorOneMinusDestinationAlpha;
    case 0x0306: return MTLBlendFactorDestinationColor;
    case 0x0307: return MTLBlendFactorOneMinusDestinationColor;
    case 0x0308: return MTLBlendFactorSourceAlphaSaturated;
    default:     return MTLBlendFactorOne;
    }
}

static MTLBlendOperation blend_equation_to_metal(u32 e)
{
    switch (e) {
    case 0x8007: return MTLBlendOperationMin;
    case 0x8008: return MTLBlendOperationMax;
    case 0x800A: return MTLBlendOperationSubtract;
    case 0x800B: return MTLBlendOperationReverseSubtract;
    default:     return MTLBlendOperationAdd;
    }
}

/* NV4097_SET_COLOR_MASK: bit 0 = B, 8 = G, 16 = R, 24 = A. */
static MTLColorWriteMask color_mask_to_metal(u32 m)
{
    MTLColorWriteMask w = MTLColorWriteMaskNone;
    if (m & 0x00010000u) w |= MTLColorWriteMaskRed;
    if (m & 0x00000100u) w |= MTLColorWriteMaskGreen;
    if (m & 0x00000001u) w |= MTLColorWriteMaskBlue;
    if (m & 0x01000000u) w |= MTLColorWriteMaskAlpha;
    return w;
}

/* Built-in shaders: transform by the RSX vertex-constant matrix and interpolate
 * the diffuse colour. The rows are dotted explicitly rather than using float4x4
 * so there is no column-major/row-major ambiguity with the guest's layout.
 * Reads position, diffuse colour and texcoord0 from RSX attribute slots 0, 3
 * and 8 of the shared vertex layout. The guest-shader path replaces this, it
 * does not extend it. */
static NSString* const kBuiltinMSL = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VIn  { float4 pos [[attribute(0)]]; float4 col [[attribute(3)]]; float4 tc [[attribute(8)]]; };\n"
"struct VOut { float4 pos [[position]]; float4 col; float4 tc; };\n"
"struct VU   { float4 mvp[4]; };\n"
"vertex VOut vs_main(VIn v [[stage_in]], constant VU& u [[buffer(0)]]) {\n"
"    VOut o;\n"
"    o.pos = float4(dot(u.mvp[0], v.pos), dot(u.mvp[1], v.pos),\n"
"                   dot(u.mvp[2], v.pos), dot(u.mvp[3], v.pos));\n"
"    o.col = v.col; o.tc = v.tc;\n"
"    return o;\n"
"}\n"
"fragment float4 fs_main(VOut in [[stage_in]]) { return in.col; }\n";

static u32 blend_key(const MtlDraw* d)
{
    if (!d->blend_enable) return 0u;
    return 1u | ((d->blend_sfactor & 0xFFFu) << 1)
              | ((d->blend_dfactor & 0xFFFu) << 13)
              | ((d->blend_equation & 0x7u) << 25);
}

/* All 16 RSX attributes as float4 at i*16, stride 256, from MTL_VB_INDEX.
 * A guest program declares only the attributes it reads; Metal ignores the
 * rest of the descriptor. */
static MTLVertexDescriptor* vertex_descriptor(void)
{
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    for (int i = 0; i < MTL_ATTRIBS; i++) {
        vd.attributes[i].format      = MTLVertexFormatFloat4;
        vd.attributes[i].offset      = (NSUInteger)(i * 16);
        vd.attributes[i].bufferIndex = MTL_VB_INDEX;
    }
    vd.layouts[MTL_VB_INDEX].stride = sizeof(MtlVertex);
    return vd;
}

static id<MTLRenderPipelineState> pso_for(const MtlDraw* d, MTLPixelFormat color_pf,
                                          u32 nrt)
{
    MtlPsoKey key;
    memset(&key, 0, sizeof key);
    key.vs = d->vs_idx; key.fs = d->fs_idx;
    key.blend = blend_key(d); key.cmask = d->color_mask;
    key.color_pf = (u32)color_pf; key.nrt = nrt;
    for (u32 i = 0; i < s_pso_count; i++)
        if (memcmp(&s_pso_cache[i].key, &key, sizeof key) == 0) return s_pso_cache[i].pso;
    if (s_pso_count >= MTL_PSO_CACHE) { s_caches_full = 1; return nil; }

    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    if (d->vs_idx >= 0) {
        pd.vertexFunction   = s_vp_cache[d->vs_idx].fn;
        pd.fragmentFunction = s_fp_cache[d->fs_idx].fn;
    } else {
        pd.vertexFunction   = [s_shader_lib newFunctionWithName:@"vs_main"];
        pd.fragmentFunction = [s_shader_lib newFunctionWithName:@"fs_main"];
    }
    pd.vertexDescriptor = vertex_descriptor();
    /* A depth/stencil attachment is bound on every pass -- the shared one for
     * the display, the target's own zeta for an offscreen surface, both
     * MTL_DEPTH_FORMAT -- so every pipeline declares it; whether a draw tests
     * or writes is the MTLDepthStencilState's business, not the pipeline's. */
    pd.depthAttachmentPixelFormat   = MTL_DEPTH_FORMAT;
    pd.stencilAttachmentPixelFormat = MTL_DEPTH_FORMAT;
    /* Every bound colour target takes target A's blend and colour mask, which
     * is what the D3D12 backend does with RTVFormats[1..]: a zero-initialised
     * secondary attachment writes nothing at all, and a deferred pass would
     * come back with only its first G-buffer plane filled in. The fragment
     * decompiler feeds them now -- a program writing r2/r3/r4 (or h4/h6/h8)
     * returns that many SV_TARGETs. The two counts need not agree: Metal
     * accepts a function with fewer outputs than the pipeline has attachments
     * AND one with more, discarding the surplus, which is how the guest's own
     * hardware behaves when a program exports past the bound set. */
    for (u32 r = 0; r < nrt; r++) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = pd.colorAttachments[r];
        ca.pixelFormat = color_pf;
        ca.writeMask   = color_mask_to_metal(d->color_mask);
        if (d->blend_enable) {
            ca.blendingEnabled             = YES;
            ca.sourceRGBBlendFactor        = blend_factor_to_metal(d->blend_sfactor);
            ca.destinationRGBBlendFactor   = blend_factor_to_metal(d->blend_dfactor);
            ca.sourceAlphaBlendFactor      = blend_factor_to_metal(d->blend_sfactor);
            ca.destinationAlphaBlendFactor = blend_factor_to_metal(d->blend_dfactor);
            ca.rgbBlendOperation           = blend_equation_to_metal(d->blend_equation);
            ca.alphaBlendOperation         = blend_equation_to_metal(d->blend_equation);
        }
    }

    NSError* err = nil;
    id<MTLRenderPipelineState> pso =
        [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "[RSX metal] pipeline state failed (vs %d, fs %d): %s\n",
                d->vs_idx, d->fs_idx, [[err localizedDescription] UTF8String]);
        return nil;
    }
    s_pso_cache[s_pso_count].key = key;
    s_pso_cache[s_pso_count].pso = pso;
    s_pso_count++;
    return pso;
}

/* ---- replay --------------------------------------------------------------
 * Everything a render pass has to bind before its first draw. Encoder state
 * does not outlive endEncoding, so a clear in the middle of a frame -- or a
 * switch to another render target -- pays for this again on the pass it opens.
 * --------------------------------------------------------------------------*/

typedef struct {
    id<MTLBuffer> vb;
    id<MTLBuffer> cbuf;
    int tex[RSX_MAX_TEXTURES];    /* what each unit currently holds, or -1 */
    int samp[RSX_MAX_TEXTURES];
    int vtex[RSX_MAX_VERTEX_TEXTURES];
    int vsamp[RSX_MAX_VERTEX_TEXTURES];
    /* The target this pass is aimed at, and what the attachments turned out
     * to be. A record whose target differs ends the pass and opens the next. */
    MtlTarget rt;
    double w, h;                  /* the target's size, for the viewport */
    MTLPixelFormat color_pf;
    u32 nrt;                      /* bound colour attachments */
} MtlPassState;

/* Do two records belong in the same pass? Only the colour targets decide it:
 * everything else about a record is encoder or pipeline state. */
static int target_same(const MtlTarget* a, const MtlTarget* b)
{
    return a->off == b->off && memcmp(a->mrt, b->mrt, sizeof a->mrt) == 0;
}

/* What a unit binds, as one identity covering both sources: a surface view, an
 * uploaded texture, or the zero texture. Surface views are numbered above the
 * texture cache so the "already bound?" test stays a single compare. */
static int tex_binding_id(const MtlDraw* d, int u)
{
    return d->tex_rt[u] >= 0 ? MTL_TEX_CACHE + d->tex_rt[u] : d->tex[u];
}

static id<MTLTexture> tex_binding(const MtlDraw* d, int u)
{
    if (d->tex_rt[u] >= 0 && s_rtview[d->tex_rt[u]].view)
        return s_rtview[d->tex_rt[u]].view;
    if (d->tex[u] >= 0) return s_tex_cache[d->tex[u]].tex;
    return s_null_tex;
}

/* Where a vertex texture binds. The VP decompiler declares unit N's texture
 * at HLSL register t(16+N) and its sampler at sN, and spirv-cross carries
 * both numbers into the vertex function -- so the two do NOT share an index.
 * test_shader_msl asserts exactly that. */
#define MTL_VTEX_INDEX(n) ((NSUInteger)(16u + (n)))
#define MTL_VSAMP_INDEX(n) ((NSUInteger)(n))

/* Open a render pass on the record's target: the drawable for a display
 * buffer, else the offscreen surface registered at that raw offset, with its
 * MRT set and its own zeta in place of the shared depth buffer. The
 * attachments `clear` flags name load-action Clear with its values; the rest
 * load-action Load, so what an earlier pass in the same frame left behind
 * survives -- which is how a title fills one surface across several runs of
 * records. */
static id<MTLRenderCommandEncoder> begin_pass(id<MTLCommandBuffer> cb,
                                              id<MTLTexture> display,
                                              const MtlTarget* t,
                                              const MtlClear* clear,
                                              MtlPassState* ps)
{
    /* Latched before anything can fail, so a target that cannot be bound is
     * still this pass's target: the rest of its run is skipped rather than
     * reopened once per record. */
    ps->rt = *t;

    const int surf = surface_find(t->off);
    id<MTLTexture> color = (surf >= 0) ? s_surf[surf].tex : display;
    if (!color) return nil;

    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture     = color;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (clear->flags & MTL_CLEAR_COLOR) {
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = clear_color_from_argb(clear->color);
    } else {
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    }

    /* MRT B, C and D, up to the first one that is not a registered surface --
     * the D3D12 backend stops at the same gap. Metal wants every attachment
     * the same size, and surfaces are registered at target A's size, so a set
     * whose members disagree is one this frame cannot honour. */
    ps->nrt = 1;
    for (int m = 0; m < 3 && t->mrt[m]; m++) {
        const int ms = surface_find(t->mrt[m]);
        if (ms < 0 || [s_surf[ms].tex width]  != [color width]
                   || [s_surf[ms].tex height] != [color height]) break;
        rp.colorAttachments[ps->nrt].texture     = s_surf[ms].tex;
        rp.colorAttachments[ps->nrt].storeAction = MTLStoreActionStore;
        if (clear->flags & MTL_CLEAR_COLOR) {
            rp.colorAttachments[ps->nrt].loadAction = MTLLoadActionClear;
            rp.colorAttachments[ps->nrt].clearColor = clear_color_from_argb(clear->color);
        } else {
            rp.colorAttachments[ps->nrt].loadAction = MTLLoadActionLoad;
        }
        ps->nrt++;
    }

    /* Both halves of one Depth32Float_Stencil8 texture: the shared one for the
     * display, the surface's own zeta otherwise, so an offscreen pass does not
     * trample the depth the display pass is building. Stored rather than
     * discarded: a later pass in the same frame loads what this one wrote. */
    id<MTLTexture> depth = s_depth;
    if (surf >= 0) {
        id<MTLTexture> z = zeta_get(t->zeta_off, s_surf[surf].w, s_surf[surf].h);
        if (z) depth = z;
    }
    rp.depthAttachment.texture       = depth;
    rp.depthAttachment.storeAction   = MTLStoreActionStore;
    rp.depthAttachment.loadAction    = (clear->flags & MTL_CLEAR_DEPTH)
                                           ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.depthAttachment.clearDepth    = (double)clear->depth;
    rp.stencilAttachment.texture     = depth;
    rp.stencilAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.loadAction  = (clear->flags & MTL_CLEAR_STENCIL)
                                           ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.stencilAttachment.clearStencil = clear->stencil;

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (!enc) return nil;
    ps->w        = (double)[color width];
    ps->h        = (double)[color height];
    ps->color_pf = [color pixelFormat];

    if (ps->vb) [enc setVertexBuffer:ps->vb offset:0 atIndex:MTL_VB_INDEX];
    /* Every fragment texture unit starts on the zero texture -- a guest
     * program may sample a unit nothing was bound to, and Metal validation
     * rejects a nil texture on use. Units are then rebound per draw only where
     * the draw's slot differs. */
    for (int u = 0; u < RSX_MAX_TEXTURES; u++) {
        [enc setFragmentTexture:s_null_tex atIndex:(NSUInteger)u];
        [enc setFragmentSamplerState:s_default_sampler atIndex:(NSUInteger)u];
        ps->tex[u] = ps->samp[u] = -1;
    }
    /* The vertex stage's units get the same treatment, for the same reason. */
    for (int u = 0; u < RSX_MAX_VERTEX_TEXTURES; u++) {
        [enc setVertexTexture:s_null_tex atIndex:MTL_VTEX_INDEX(u)];
        [enc setVertexSamplerState:s_default_sampler atIndex:MTL_VSAMP_INDEX(u)];
        ps->vtex[u] = ps->vsamp[u] = -1;
    }
    /* The target's own size, which is not the window's once a title renders
     * into a surface of its own. Each draw narrows it to the guest rect. */
    MTLViewport vp = { 0.0, 0.0, ps->w, ps->h, 0.0, 1.0 };
    [enc setViewport:vp];
    return enc;
}

static void encode_draw(id<MTLRenderCommandEncoder> enc, const MtlDraw* d,
                        MtlPassState* ps)
{
    id<MTLRenderPipelineState> pso = pso_for(d, ps->color_pf, ps->nrt);
    if (!pso) return;
    [enc setRenderPipelineState:pso];
    [enc setCullMode:d->cull];
    [enc setFrontFacingWinding:d->winding];
    [enc setDepthStencilState:(d->ds_idx >= 0 ? s_ds_cache[d->ds_idx].state
                                              : s_ds_default)];
    [enc setStencilReferenceValue:d->stencil_ref];
    /* The guest viewport rect when it fits inside the target, else the whole
     * target -- render_frame's rule. Sub-viewport layouts place their quads
     * with this rect and nothing else, so a forced full-target viewport draws
     * every one of them target-sized. The scissor tracks it. */
    MTLViewport vp = { 0.0, 0.0, ps->w, ps->h, 0.0, 1.0 };
    if (d->rt.vp_w >= 2 && d->rt.vp_h >= 2 &&
        (double)(d->rt.vp_x + d->rt.vp_w) <= ps->w + 0.5 &&
        (double)(d->rt.vp_y + d->rt.vp_h) <= ps->h + 0.5) {
        vp.originX = (double)d->rt.vp_x; vp.originY = (double)d->rt.vp_y;
        vp.width   = (double)d->rt.vp_w; vp.height  = (double)d->rt.vp_h;
    }
    [enc setViewport:vp];
    [enc setScissorRect:(MTLScissorRect){
        (NSUInteger)vp.originX, (NSUInteger)vp.originY,
        (NSUInteger)vp.width,   (NSUInteger)vp.height }];
    if (d->vs_idx >= 0 && ps->cbuf) {
        [enc setVertexBuffer:ps->cbuf offset:d->vp_cb_off atIndex:0];
        [enc setFragmentBuffer:ps->cbuf offset:d->fp_cb_off atIndex:1];
        for (int u = 0; u < RSX_MAX_TEXTURES; u++) {
            const int want = tex_binding_id(d, u);
            if (want != ps->tex[u]) {
                [enc setFragmentTexture:tex_binding(d, u) atIndex:(NSUInteger)u];
                ps->tex[u] = want;
            }
            if (d->samp[u] != ps->samp[u]) {
                [enc setFragmentSamplerState:(d->samp[u] >= 0 ? s_samp_cache[d->samp[u]].samp
                                                              : s_default_sampler)
                                     atIndex:(NSUInteger)u];
                ps->samp[u] = d->samp[u];
            }
        }
        for (int u = 0; u < RSX_MAX_VERTEX_TEXTURES; u++) {
            if (d->vtex[u] != ps->vtex[u]) {
                [enc setVertexTexture:(d->vtex[u] >= 0 ? s_tex_cache[d->vtex[u]].tex
                                                       : s_null_tex)
                              atIndex:MTL_VTEX_INDEX(u)];
                ps->vtex[u] = d->vtex[u];
            }
            if (d->vsamp[u] != ps->vsamp[u]) {
                [enc setVertexSamplerState:(d->vsamp[u] >= 0 ? s_samp_cache[d->vsamp[u]].samp
                                                             : s_default_sampler)
                                   atIndex:MTL_VSAMP_INDEX(u)];
                ps->vsamp[u] = d->vsamp[u];
            }
        }
    } else {
        [enc setVertexBytes:d->mvp length:sizeof(d->mvp) atIndex:0];
    }
    [enc drawPrimitives:d->topology vertexStart:d->base vertexCount:d->count];
}

static void clear_caches(void)
{
    for (u32 i = 0; i < s_vp_count;   i++) s_vp_cache[i].fn     = nil;
    for (u32 i = 0; i < s_fp_count;   i++) s_fp_cache[i].fn     = nil;
    for (u32 i = 0; i < s_pso_count;  i++) s_pso_cache[i].pso   = nil;
    for (u32 i = 0; i < s_tex_count;  i++) s_tex_cache[i].tex   = nil;
    for (u32 i = 0; i < s_samp_count; i++) s_samp_cache[i].samp = nil;
    for (u32 i = 0; i < s_ds_count;   i++) s_ds_cache[i].state  = nil;
    for (u32 i = 0; i < s_rtview_count; i++) s_rtview[i].view   = nil;
    s_vp_count = s_fp_count = s_pso_count = s_tex_count = s_samp_count = 0;
    s_ds_count = s_rtview_count = 0;
    s_caches_full = 0;
}

/* Surfaces survive a cache clear -- they hold rendered pixels a later frame
 * still samples -- so they are released only on the way out. */
static void release_surfaces(void)
{
    for (u32 i = 0; i < s_surf_count; i++) s_surf[i].tex = nil;
    for (u32 i = 0; i < s_zeta_count; i++) s_zeta[i].tex = nil;
    s_surf_count = s_zeta_count = 0;
}


/* ---- the register-file draw engine's backend --------------------------------
 * rsx_draw_engine.c implements rsx_dispatch_sink over the whole NV4097
 * register file and drives a backend through rsx_draw_backend. Everything
 * below is this file's implementation of that interface. It is a second
 * record stream rather than a reworking of the one above, because the two
 * front ends are different -- the vtable one is fed rsx_state and resolves a
 * draw's programs and textures itself, while the engine hands over resolved
 * handles -- and the vtable path stays the default until they have parity.
 *
 * What is shared is everything below the front end: the device and queue, the
 * shader translation, the texture decode, the sampler decode tables and the
 * blend, compare and stencil translations.
 *
 * Handles are indices into one object table, because the engine binds colour
 * targets, depth snapshots and uploaded textures through the same array and a
 * bind cannot tell them apart. Pipelines have their own table: only
 * bind_pipeline ever names one.
 * --------------------------------------------------------------------------*/

#include "rsx_draw_engine.h"

#define ENG_MAX_OBJECTS  4096
#define ENG_MAX_PIPES    4096
#define ENG_MAX_RECORDS  32768
#define ENG_MAX_VIEWS    256
#define ENG_MAX_FUNCS    4096
#define ENG_MAX_SAMPLERS 256
#define ENG_ALIGN        256u
/* One frame's staging. Past it the backend submits and waits rather than
 * dropping the rest of the frame: dropping "discarded 181/184 sampled a010
 * groups" once the orphanage workload filled the D3D12 engine's ring. */
#define ENG_STAGE_MAX    (384u << 20)

static int s_eng_active;

static id<MTLTexture> s_eng_obj[ENG_MAX_OBJECTS];
static u32 s_eng_obj_count;
static u32 s_eng_obj_free[ENG_MAX_OBJECTS];
static u32 s_eng_obj_free_count;
static u8 s_eng_obj_retired[ENG_MAX_OBJECTS];

/* Presents do not wait for the GPU, so a frame can still be running while
 * the next one is recorded. replaceRegion writes a texture at once, which
 * would change what that earlier frame samples. Every commit carries a
 * serial, every object the serial of the last commit that encoded it, and
 * an upload into an object an unfinished commit reads waits for that commit
 * first. Commits on the one queue finish in order. */
#define ENG_FLIGHT 8u
static u32 s_eng_obj_use[ENG_MAX_OBJECTS];
/* RT_POOL / RT_FRESH_STATS: 1 = a new colour target nothing has written yet,
 * 2 = the same taken from the texture pool (it holds an older target's pixels).
 * Cleared by the first pass that stores into it. */
static u8  s_eng_obj_fresh[ENG_MAX_OBJECTS];
static int s_rt_fresh_stats = -1;
static u64 s_rtf_made[3], s_rtf_load[3], s_rtf_samp[3], s_rtf_copy[3], s_rtf_cpu[3],
           s_rtf_present[3], s_rtf_zero;
static u8  s_eng_obj_bc[ENG_MAX_OBJECTS];   /* 1-3: a BC1-3 texture held as RGBA8 (bc_decode_needed) */
/* The X32_Stencil8 view of a depth object, made on its first depth-as-colour
 * resolve (ENC_THREAD) and kept until the slot is dropped (eng_obj_drop_tex runs
 * only after the encoder is past every batch that names it). NFS port:
 * metal-stencil-view. PS3RECOMP_METAL_SV_CACHE=0: a new view each resolve. */
static id<MTLTexture> s_eng_stencil_view[ENG_MAX_OBJECTS];
/* A view handle (eng_surface_view): the surface it was cut from. A GPU read of the
 * view also keeps the parent's texture busy for the pool (NFS port:
 * metal-surface-views), so a pooled parent is never handed out while a commit
 * still reads it through a view. 0 for a texture that is not a view. */
static u32 s_eng_view_parent[ENG_MAX_OBJECTS];
static u32 s_eng_serial = 1;              /* the commit being recorded */
static _Atomic u32 s_eng_done_serial;     /* last commit known finished */
static id<MTLCommandBuffer> s_eng_flight_cb[ENG_FLIGHT];
static u32 s_eng_flight_serial[ENG_FLIGHT];
/* The serial of the commit being encoded, for eng_obj_enc. Only the thread
 * that encodes touches it: the RSX thread, or the encoder thread (ENC_THREAD). */
static u32 s_eng_enc_serial;
static u32 s_eng_obj_born[ENG_MAX_OBJECTS];      /* s_eng_serial when the slot was filled */
static u32 s_eng_obj_retire_sn[ENG_MAX_OBJECTS]; /* ENC_THREAD: last commit that may name it */
static u32 s_eng_obj_retired_n;                  /* ENC_THREAD: retired slots not yet free */

/* The geometry memo's ring (rsx_draw_engine.c arena_create), one shared
 * buffer that memo hits draw from instead of being copied into the stage.
 * Each commit notes the lowest ring position its draws read, so the engine
 * can overwrite old positions without waiting on newer work. */
static id<MTLBuffer> s_eng_arena;
static u64 s_eng_arena_size;
static u64 s_eng_rec_minpos = UINT64_MAX;       /* the commit being recorded */
static u64 s_eng_flight_minpos[ENG_FLIGHT];

/* Completion handlers can run after a later waited commit returned. */
static void eng_note_done(u32 serial)
{
    u32 cur = atomic_load_explicit(&s_eng_done_serial, memory_order_relaxed);
    while (cur < serial &&
           !atomic_compare_exchange_weak_explicit(&s_eng_done_serial, &cur, serial,
                                                  memory_order_release,
                                                  memory_order_relaxed)) {}
}

typedef struct {
    id<MTLRenderPipelineState> pso;
    id<MTLDepthStencilState>   ds;
    MTLCullMode cull;
    MTLWinding  winding;
    u8 zuse;    /* PASS_TRIM: tests or writes depth/stencil */
    u8 cwrite;  /* PASS_TRIM: writes any colour channel */
    u8 blend;   /* PASS_DUMP: blending on */
    u8 zwrite;  /* PASS_DUMP: writes depth */
    u64 fph;    /* PASS_DUMP: fragment program (HLSL) hash */
    u32 vstride; /* ENC_VERIFY: the vertex layout stride */
} EngPipeline;
static EngPipeline s_eng_pipe[ENG_MAX_PIPES];
static u32 s_eng_pipe_count;

/* Compiled MSL functions, keyed on the HLSL the decompilers emitted: one
 * program is translated and compiled once however many pipeline variants
 * reference it. */
typedef struct { u64 hash; id<MTLFunction> fn; } EngFunc;
static EngFunc s_eng_func[ENG_MAX_FUNCS];
static u32 s_eng_func_count;

typedef struct { u64 key; id<MTLSamplerState> samp; } EngSampler;
static EngSampler s_eng_samp[ENG_MAX_SAMPLERS];
static u32 s_eng_samp_count;

typedef struct { u32 surface, swizzle, view; } EngView;   /* swizzle: the 4 selectors, one byte each */
static EngView s_eng_view[ENG_MAX_VIEWS];
static u32 s_eng_view_count;

typedef enum {
    ENG_REC_DRAW, ENG_REC_CLEAR_COLOR, ENG_REC_CLEAR_DS, ENG_REC_DEPTH_RESOLVE,
    ENG_REC_COPY
} EngRecKind;

/* A draw's texture units: fragment then vertex, handles and sampler slots. */
typedef struct {
    u32 tex[RSX_BE_MAX_TEXTURES];
    int samp[RSX_BE_MAX_TEXTURES];
    u32 vtex[RSX_BE_MAX_VERTEX_TEXTURES];
    int vsamp[RSX_BE_MAX_VERTEX_TEXTURES];
} EngUnits;

/* Field order: what a draw reads first (the head, up to `u`), then its units,
 * then what only clear / resolve / copy records read. REC_UNITS copies only
 * the head of a draw whose units did not change (see eng_rec_draw_fill). */
typedef struct {
    EngRecKind kind;
    /* The colour targets a draw writes, A first, and how many of them; a
     * colour clear names one, in rt[0]. */
    u32 rt[RSX_BE_MAX_COLOR_TARGETS];
    u32 nrt;
    u32 depth;
    u32 pipeline;
    MTLPrimitiveType topology;
    /* Draw: the units it binds, its own `u` or an earlier record's of the
     * same record buffer and commit (REC_UNITS). NULL in other records. */
    const EngUnits* units;
    u32 vb_off, stride, vertex_count;
    u32 ib_off, index_count;
    u32 vs_cb_off, vs_cb_bytes;
    u32 ps_cb_off, ps_cb_bytes;
    float vp[4];
    u32   sc[4];
    u32   stencil_ref;
    u8    arena;                /* draw: vb_off/ib_off are in s_eng_arena, not the stage */
    u8    clear_stencil;
    u16   umask;                /* draw: fragment units with a texture or a sampler (ENC_UNIT_MASK) */
    EngUnits u;
    float clear_rgba[4];
    u32   clear_flags;
    float clear_depth;
    u32   resolve_dst;          /* ENG_REC_DEPTH_RESOLVE target texture */
    u32   resolve_color;        /* 1: the A8R8G8B8 colour copy, not R32F */
    u32   copy_src;             /* ENG_REC_COPY: copy_src -> resolve_dst */
} EngRecord;

/* The units a record binds (a record without units reads its own, zeroed). */
static inline const EngUnits* eng_rec_u(const EngRecord* r)
{
    return r->units ? r->units : &r->u;
}

static EngRecord s_eng_rec0[ENG_MAX_RECORDS] __attribute__((aligned(64)));
static EngRecord* s_eng_rec = s_eng_rec0;   /* the buffer being recorded */
static u32 s_eng_rec_count;
static u32 s_eng_dropped;

/* Staging arena: s_eng_stage points into the contents of a persistent shared
 * MTLBuffer from a small ring, so a commit binds it as it is instead of
 * copying the whole arena into a new buffer (newBufferWithBytes was ~8% of
 * the RSX thread). A slot is only reused once the last command buffer that
 * read it has completed; a waited commit keeps its slot. */
#define ENG_STAGE_RING 4u
typedef struct {
    id<MTLBuffer>        buf;
    id<MTLCommandBuffer> last_cb;
    u32                  cap;
    u32                  last_serial;   /* ENC_THREAD: the last commit that read it */
} EngStageSlot;
static EngStageSlot s_eng_ring[ENG_STAGE_RING];
static u32 s_eng_ring_cur;
static u8* s_eng_stage;
static u32 s_eng_stage_used, s_eng_stage_cap;
/* The last transform constant block staged in this commit (VCB_DEDUP). */
static int s_eng_vcb_valid;
static u64 s_eng_vcb_gen;
static u32 s_eng_vcb_off, s_eng_vcb_bytes, s_eng_vcb_tail_bytes;
static u8  s_eng_vcb_tail[64];
/* The last fragment constant block staged in this commit (FCB_DEDUP). */
static int s_eng_fcb_valid;
static u32 s_eng_fcb_off, s_eng_fcb_bytes;

/* What the bind_* calls have accumulated for the next draw. */
static EngRecord s_eng_pending = { .umask = 0xFFFFu };   /* all units visited until the first bind */
/* BIND_TEX_SAME: the last eng_bind_textures inputs (see there). */
static struct {
    int valid; u32 mask;
    u32 tex[RSX_BE_MAX_TEXTURES];
    rsx_be_sampler_desc samp[RSX_BE_MAX_TEXTURES];
} s_btm;
static void eng_rec_units_forget(void);

/* ---- encoder thread (Apple port) ------------------------------------------
 * PS3RECOMP_METAL_ENC_THREAD=1 moves the Metal side of each commit -- the
 * replay of the records into a command buffer, the present and the commit --
 * off the RSX thread onto a thread of its own. On an iPad Pro (M4) a quarter
 * of the RSX thread's time was inside the Metal driver, encoding.
 *
 * The RSX thread records into one of ENG_ENC_BUFS record buffers and hands
 * the buffer over at each commit; it only waits when every buffer is still
 * queued. Serials are given out at the handoff, so every wait on the GPU
 * (waited commits, stage slot reuse, geometry memo wraps, uploads) becomes a
 * wait on s_eng_done_serial, and the RSX thread never touches a command
 * buffer. PS3RECOMP_METAL_ENC_QOS=ui|in|ut|0 sets the thread's QoS (default:
 * the RSX thread's). */
#define ENG_ENC_BUFS 3u
typedef struct {
    const EngRecord* recs;
    u32              count;
    u32              serial;
    int              pipelined;
    id<MTLBuffer>    stage;
    id<MTLTexture>   present;     /* the surface to show, or nil: no present */
    id<MTLTexture>   zfallback;   /* s_depth at the handoff */
} EngBatch;
static int s_enc_on;
static int s_enc_started;
static EngRecord* s_enc_bufs[ENG_ENC_BUFS];
static EngBatch s_enc_q[ENG_ENC_BUFS];
static u32 s_enc_head, s_enc_tail;                              /* under s_enc_mu */
static pthread_mutex_t s_enc_mu   = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  s_enc_work = PTHREAD_COND_INITIALIZER;   /* a batch was queued */
static pthread_cond_t  s_enc_cv   = PTHREAD_COND_INITIALIZER;   /* a batch encoded, a commit done */
static _Atomic u32 s_eng_encoded_serial;                        /* last batch fully encoded */

/* PS3RECOMP_METAL_ENC_STATS=1: every 10 s, where each side waited (ms). */
enum { ENC_W_ROOM, ENC_W_COMMIT, ENC_W_STAGE, ENC_W_FLIGHT, ENC_W_MEMO, ENC_W_UPLOAD,
       ENC_W_DRAIN, ENC_E_ENCODE, ENC_E_INFLIGHT, ENC_E_DRAWABLE, ENC_E_IDLE, ENC_N };
static int s_enc_stats;
static u64 s_enc_t[ENC_N];
static u32 s_enc_n[ENC_N];
static u64 eng_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

/* PS3RECOMP_METAL_GPU_STATS=1 (Apple port): every 10 s, how long the GPU ran our command buffers
 * (sum of GPUEndTime - GPUStartTime; buffers that overlap count twice) and how many there were.
 * The iPad shares one power budget between CPU and GPU: GPU time costs CPU clock there. */
static int s_gpu_stats = -1;
static _Atomic u64 s_gpu_busy_ns, s_gpu_next_ns;
static _Atomic u32 s_gpu_cbs;
/* Pass stats (same switch), counted by the thread that encodes: render passes, blit copies, depth
 * resolves, draws, and the attachment pixels each pass loads from / stores to memory. On a tile GPU
 * (all Apple GPUs) every loaded or stored pixel is memory traffic. */
static _Atomic u64 s_gs_pass, s_gs_copy, s_gs_resolve, s_gs_draw, s_gs_load_px, s_gs_store_px;
static _Atomic u64 s_gs_zload_px, s_gs_zstore_px;  /* the depth share of the two above */
static _Atomic u64 s_gs_zfb;   /* passes on the shared depth (no guest zeta) */
static os_unfair_lock s_gpu_ulock = OS_UNFAIR_LOCK_INIT;
static double s_gpu_last_end;  /* latest GPUEndTime seen (under s_gpu_ulock) */
static u64    s_gpu_union_ns;  /* GPU time with overlap counted once (under s_gpu_ulock) */
static void eng_gs_pass(MTLRenderPassDescriptor* rp, u32 ncolor)
{
    if (s_gpu_stats != 1) return;
    u64 ld = 0, st = 0;
    for (u32 k = 0; k < ncolor; k++) {
        id<MTLTexture> t = rp.colorAttachments[k].texture;
        if (!t) continue;
        const u64 px = (u64)[t width] * [t height];
        if (rp.colorAttachments[k].loadAction == MTLLoadActionLoad) ld += px;
        if (rp.colorAttachments[k].storeAction == MTLStoreActionStore) st += px;
    }
    id<MTLTexture> z = rp.depthAttachment.texture;
    if (z) {
        const u64 px = (u64)[z width] * [z height];
        if (rp.depthAttachment.loadAction == MTLLoadActionLoad) {
            ld += px; atomic_fetch_add(&s_gs_zload_px, px);
        }
        if (rp.depthAttachment.storeAction == MTLStoreActionStore) {
            st += px; atomic_fetch_add(&s_gs_zstore_px, px);
        }
    }
    atomic_fetch_add(&s_gs_pass, 1);
    atomic_fetch_add(&s_gs_load_px, ld);
    atomic_fetch_add(&s_gs_store_px, st);
}
/* NFS port #11: a failed command buffer (GPU hang, page fault, work dropped
 * after an earlier fault) is reported by Metal only to the system log, so a
 * freeze on the phone left nothing in ours. Log the first 16, then every
 * 64th. METAL_GPU_ERRORS=0 turns the check off. */
static int s_gpu_err_on = -1;
static _Atomic u32 s_gpu_err_n;
static void eng_gpu_error(id<MTLCommandBuffer> c)
{
    const u32 n = atomic_fetch_add(&s_gpu_err_n, 1u) + 1u;
    if (n > 16 && (n % 64u) != 0) return;
    NSError* e = c.error;
    const double ms = (c.GPUEndTime - c.GPUStartTime) * 1000.0;
    fprintf(stderr, "[rsx metal] GPU error #%u: %s %ld: %s (GPU %.1f ms)\n", n,
            e ? e.domain.UTF8String : "?", e ? (long)e.code : 0L,
            e ? e.localizedDescription.UTF8String : "no error object", ms > 0 ? ms : 0.0);
}
/* Performance stats overlay (Apple port, ios/perf_stats.mm): game frames, the longest
 * frame, and GPU time (overlap counted once) since the last rsx_metal_perf_take. Counted
 * only while the overlay is on (rsx_metal_perf_enable). */
static _Atomic int s_perf_on;
static os_unfair_lock s_perf_lock = OS_UNFAIR_LOCK_INIT;
static u64    s_perf_last_ns, s_perf_max_ns, s_perf_gpu_ns;   /* under s_perf_lock */
static u32    s_perf_frames;                                  /* under s_perf_lock */
static double s_perf_gpu_end;                                 /* under s_perf_lock */
static void eng_perf_frame(void)
{
    if (!atomic_load_explicit(&s_perf_on, memory_order_relaxed)) return;
    const u64 now = eng_now_ns();
    os_unfair_lock_lock(&s_perf_lock);
    if (s_perf_last_ns && now - s_perf_last_ns > s_perf_max_ns) s_perf_max_ns = now - s_perf_last_ns;
    s_perf_last_ns = now;
    s_perf_frames++;
    os_unfair_lock_unlock(&s_perf_lock);
}
static void eng_perf_gpu(double s0, double e0)
{
    if (!(e0 > s0)) return;
    os_unfair_lock_lock(&s_perf_lock);
    const double from = s0 > s_perf_gpu_end ? s0 : s_perf_gpu_end;
    if (e0 > from) s_perf_gpu_ns += (u64)((e0 - from) * 1e9);
    if (e0 > s_perf_gpu_end) s_perf_gpu_end = e0;
    os_unfair_lock_unlock(&s_perf_lock);
}
void rsx_metal_perf_enable(int on)
{
    os_unfair_lock_lock(&s_perf_lock);
    s_perf_last_ns = s_perf_max_ns = s_perf_gpu_ns = 0;
    s_perf_frames = 0;
    os_unfair_lock_unlock(&s_perf_lock);
    atomic_store(&s_perf_on, on ? 1 : 0);
}
/* Since the last call: game frames presented, the longest gap between two (ms), GPU time (ms).
 * A gap that spans a whole call with no frame is not counted. */
void rsx_metal_perf_take(unsigned* frames, double* max_ms, double* gpu_ms)
{
    os_unfair_lock_lock(&s_perf_lock);
    *frames = s_perf_frames;
    *max_ms = (double)s_perf_max_ns / 1e6;
    *gpu_ms = (double)s_perf_gpu_ns / 1e6;
    /* A whole period with no frame (in-game menu, background, a long load): the next
     * frame starts a new gap instead of reporting the pause as one long frame. */
    if (!s_perf_frames) s_perf_last_ns = 0;
    s_perf_frames = 0;
    s_perf_max_ns = s_perf_gpu_ns = 0;
    os_unfair_lock_unlock(&s_perf_lock);
}

static void eng_gpu_commit(id<MTLCommandBuffer> cb)
{
    if (atomic_load_explicit(&s_perf_on, memory_order_relaxed))
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { eng_perf_gpu(c.GPUStartTime, c.GPUEndTime); }];
    if (s_gpu_stats < 0) {
        const char* e = getenv("PS3RECOMP_METAL_GPU_STATS");
        s_gpu_stats = (e && *e == '1');
        atomic_store(&s_gpu_next_ns, eng_now_ns() + 10000000000ull);
        e = getenv("METAL_GPU_ERRORS");
        s_gpu_err_on = !(e && *e == '0');
    }
    if (s_gpu_err_on)
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
            if (c.status == MTLCommandBufferStatusError) eng_gpu_error(c);
        }];
    if (s_gpu_stats) {
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
            const double s0 = c.GPUStartTime, e0 = c.GPUEndTime, d = e0 - s0;
            if (d > 0) {
                atomic_fetch_add(&s_gpu_busy_ns, (u64)(d * 1e9));
                /* Union of the buffers' GPU intervals: time the GPU had any of
                 * our work, overlap counted once. */
                os_unfair_lock_lock(&s_gpu_ulock);
                const double from = s0 > s_gpu_last_end ? s0 : s_gpu_last_end;
                if (e0 > from) s_gpu_union_ns += (u64)((e0 - from) * 1e9);
                if (e0 > s_gpu_last_end) s_gpu_last_end = e0;
                os_unfair_lock_unlock(&s_gpu_ulock);
            }
            atomic_fetch_add(&s_gpu_cbs, 1u);
            const u64 now = eng_now_ns();
            u64 due = atomic_load(&s_gpu_next_ns);
            if (now >= due && atomic_compare_exchange_strong(&s_gpu_next_ns, &due, now + 10000000000ull)) {
                const u64 b = atomic_exchange(&s_gpu_busy_ns, 0);
                const u32 n = atomic_exchange(&s_gpu_cbs, 0u);
                const double win = 10e9 + (double)(now - due);
                os_unfair_lock_lock(&s_gpu_ulock);
                const u64 un = s_gpu_union_ns; s_gpu_union_ns = 0;
                os_unfair_lock_unlock(&s_gpu_ulock);
                fprintf(stderr, "[rsx metal] GPU busy %.0f%% (%.0f%% with overlap counted once) over %.1f s, "
                                "%u command buffers, %.2f ms each\n",
                        100.0 * (double)b / win, 100.0 * (double)un / win, win / 1e9, n,
                        n ? (double)b / 1e6 / n : 0.0);
                const double sec = win / 1e9;
                fprintf(stderr, "[rsx metal] per second: %.0f passes (%.0f on the shared depth), %.0f copies, "
                                "%.0f depth resolves, %.0f draws, %.0f Mpx loaded, %.0f Mpx stored "
                                "(depth: %.0f loaded, %.0f stored)\n",
                        atomic_exchange(&s_gs_pass, 0) / sec, atomic_exchange(&s_gs_zfb, 0) / sec,
                        atomic_exchange(&s_gs_copy, 0) / sec,
                        atomic_exchange(&s_gs_resolve, 0) / sec, atomic_exchange(&s_gs_draw, 0) / sec,
                        atomic_exchange(&s_gs_load_px, 0) / sec / 1e6, atomic_exchange(&s_gs_store_px, 0) / sec / 1e6,
                        atomic_exchange(&s_gs_zload_px, 0) / sec / 1e6, atomic_exchange(&s_gs_zstore_px, 0) / sec / 1e6);
            }
        }];
    }
    [cb commit];
}
static void eng_enc_stat(int k, u64 t0)
{
    if (!s_enc_stats) return;
    __atomic_fetch_add(&s_enc_t[k], eng_now_ns() - t0, __ATOMIC_RELAXED);
    __atomic_fetch_add(&s_enc_n[k], 1u, __ATOMIC_RELAXED);
}

/* Wait until commit `serial` has finished on the GPU. Only for serials
 * already handed to the encoder thread. */
static void eng_wait_done_k(u32 serial, int k)
{
    if (atomic_load_explicit(&s_eng_done_serial, memory_order_acquire) >= serial) return;
    const u64 t0 = s_enc_stats ? eng_now_ns() : 0;
    pthread_mutex_lock(&s_enc_mu);
    while (atomic_load_explicit(&s_eng_done_serial, memory_order_acquire) < serial)
        pthread_cond_wait(&s_enc_cv, &s_enc_mu);
    pthread_mutex_unlock(&s_enc_mu);
    eng_enc_stat(k, t0);
}
#define eng_wait_done(sn) eng_wait_done_k((sn), ENC_W_COMMIT)

/* Wait until every batch handed over has been encoded and committed. */
static void eng_enc_drain(void)
{
    if (!s_enc_started) return;
    const u64 t0 = s_enc_stats ? eng_now_ns() : 0;
    pthread_mutex_lock(&s_enc_mu);
    while (s_enc_head != s_enc_tail) pthread_cond_wait(&s_enc_cv, &s_enc_mu);
    pthread_mutex_unlock(&s_enc_mu);
    eng_enc_stat(ENC_W_DRAIN, t0);
}

/* The blit and depth-resolve helpers, and their sampler. */
static id<MTLLibrary>             s_eng_helper_lib;
static id<MTLRenderPipelineState> s_eng_blit_pso;
static MTLPixelFormat             s_eng_blit_pso_fmt;
static id<MTLRenderPipelineState> s_eng_depth_pso;
static id<MTLRenderPipelineState> s_eng_zcolor_pso;
static id<MTLSamplerState>        s_eng_point_sampler;
static id<MTLSamplerState>        s_eng_linear_sampler;   /* letterboxed present (a screen of another size) */
#if PS3RECOMP_HAVE_METALFX
static id<MTLFXSpatialScaler>     s_mfx;                  /* METALFX: game image -> screen size */
static id<MTLTexture>             s_mfx_out;
static int                        s_mfx_on = -1;
#endif

static NSString* const kEngHelperMSL = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct BOut { float4 pos [[position]]; float2 uv; };\n"
"vertex BOut eng_fullscreen_vs(uint vid [[vertex_id]]) {\n"
"    float2 p = float2((vid << 1) & 2, vid & 2);\n"
"    BOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
"    o.uv = float2(p.x, 1.0 - p.y);\n"
"    return o;\n"
"}\n"
"fragment float4 eng_blit_fs(BOut i [[stage_in]],\n"
"                            texture2d<float> src [[texture(0)]],\n"
"                            sampler s [[sampler(0)]]) {\n"
"    return src.sample(s, i.uv);\n"
"}\n"
"fragment float eng_depth_fs(BOut i [[stage_in]],\n"
"                            depth2d<float> src [[texture(0)]],\n"
"                            sampler s [[sampler(0)]]) {\n"
"    return src.read(uint2(i.pos.xy));\n"   /* texel for texel: a smaller copy is the top-left region */
"}\n"
/* The D3D12 backend's zconv_ps: the bytes an A8R8G8B8 fetch of a D24S8 word
 * returns, A = depth[23:16], R = depth[15:8], G = depth[7:0], B = stencil. */
"fragment float4 eng_zcolor_fs(BOut i [[stage_in]],\n"
"                              depth2d<float> z [[texture(0)]],\n"
"                              texture2d<uint> st [[texture(1)]]) {\n"
"    uint2 p = uint2(i.pos.xy);\n"
"    uint v = uint(rint(saturate(z.read(p)) * 16777215.0));\n"
"    float s = float(st.read(p).r & 255u);\n"
"    return float4(float((v >> 8) & 255u), float(v & 255u), s, float((v >> 16) & 255u)) / 255.0;\n"
"}\n";

static u32 eng_obj_add(id<MTLTexture> t)
{
    if (!t) return 0;
    u32 slot;
    if (s_eng_obj_free_count) {
        slot = s_eng_obj_free[--s_eng_obj_free_count];
    } else {
        if (s_eng_obj_count >= ENG_MAX_OBJECTS) return 0;
        slot = __atomic_fetch_add(&s_eng_obj_count, 1u, __ATOMIC_RELAXED);
    }
    s_eng_obj[slot] = t;
    s_eng_obj_use[slot] = 0;
    s_eng_obj_fresh[slot] = 0;
    s_eng_view_parent[slot] = 0;
    s_eng_obj_born[slot] = s_eng_serial;
    s_eng_obj_bc[slot] = 0;
    return slot + 1;
}

static id<MTLTexture> eng_obj(u32 handle)
{
    if (!handle || handle > s_eng_obj_count) return nil;
    return s_eng_obj[handle - 1];
}

/* The commit being encoded reads this object (and the surface a view was cut from). */
static inline void eng_note_read(u32 handle)
{
    s_eng_obj_use[handle - 1] = s_eng_enc_serial;
    const u32 parent = s_eng_view_parent[handle - 1];
    if (parent) s_eng_obj_use[parent - 1] = s_eng_enc_serial;
}

/* eng_obj for the encode: notes that the commit being encoded reads it. */
static id<MTLTexture> eng_obj_enc(u32 handle)
{
    if (!handle || handle > __atomic_load_n(&s_eng_obj_count, __ATOMIC_RELAXED)) return nil;
    eng_note_read(handle);
    return s_eng_obj[handle - 1];
}

/* Wait until no unfinished commit reads this object. */
static void eng_obj_wait_idle(u32 handle)
{
    if (!handle || handle > s_eng_obj_count) return;
    if (s_enc_on) {
        /* Nothing handed over can name an object made since the last
         * handoff. Otherwise let the encoder catch up, then wait for the
         * last commit that read it. */
        if (s_eng_obj_born[handle - 1] == s_eng_serial) return;
        eng_enc_drain();
        const u32 u = s_eng_obj_use[handle - 1];
        if (!u || u <= atomic_load_explicit(&s_eng_done_serial, memory_order_acquire)) return;
        static u32 m;
        if (m++ < 3)
            fprintf(stderr, "[rsx engine/metal] upload into a texture frame %u still reads:"
                            " waiting\n", u);
        eng_wait_done_k(u, ENC_W_UPLOAD);
        return;
    }
    const u32 use = s_eng_obj_use[handle - 1];
    if (!use || use >= s_eng_serial ||
        use <= atomic_load_explicit(&s_eng_done_serial, memory_order_acquire)) return;
    const u32 i = use % ENG_FLIGHT;
    if (s_eng_flight_cb[i] && s_eng_flight_serial[i] == use) {
        static u32 n;
        if (n++ < 3)
            fprintf(stderr, "[rsx engine/metal] upload into a texture frame %u still reads:"
                            " waiting\n", use);
        [s_eng_flight_cb[i] waitUntilCompleted];
    }
}

/* RSX thread trim 3 switches (Apple, Metal encode). NAME=0 is the old path,
 * NAME=1 the new one; with neither, `def` (all three on since the iPad A/B
 * of 12-04: +0.37 +- 0.11 fps paired). NAME_PHASE=0|1 (A/B test): on only
 * in PS3_AB phases of that parity. Read where each takes effect: per bind for
 * FCB_DEDUP, once per render encoder for the encode switches. */
extern volatile int g_ab_phase;
typedef struct { const char* name; int on, ph; } EngSw;
static int eng_sw(EngSw* s, int def)
{
    if (__builtin_expect(s->on == -2, 0)) {
        char pn[64];
        snprintf(pn, sizeof pn, "%s_PHASE", s->name);
        const char* e = getenv(s->name);
        const char* p = getenv(pn);
        s->ph = (p && (*p == '0' || *p == '1')) ? *p - '0' : -1;
        s->on = (s->ph >= 0) ? 1 : (e && *e) ? (*e != '0') : def;
        fprintf(stderr, "[rsx metal] %s %s%s\n", s->name, s->on ? "on" : "off",
                s->ph < 0 ? "" : (s->ph ? " (odd A/B phases)" : " (even A/B phases)"));
    }
    return s->on && (s->ph < 0 || (g_ab_phase & 1) == s->ph);
}
/* Texture pool. Depth snapshots, depth colour copies and feedback copies are
 * made and dropped many times a frame; each was a new Metal texture (AGX
 * texture init ~3% of the RSX thread) and a dealloc. The GPU writes all of
 * such a texture before anything reads it (a full-screen resolve with
 * DontCare, or a whole-texture blit), so a dropped one can be handed out
 * again once its slot is free and the last commit that read it has finished
 * on the GPU. (Taking one that is still being read would be correct through
 * Metal's hazard tracking, but makes the new frame's pass wait for the old
 * frame on the GPU: Mac -2%.) No CPU write ever goes into a pooled texture.
 * The pool mostly holds textures the in-flight commits retain anyway.
 * Off with ENC_THREAD (slots are freed off the RSX thread there).
 * PS3RECOMP_METAL_TEX_POOL=0 off, =2 logs hits. */
#define ENG_POOL_MAX    64
#define ENG_POOL_BYTES  (192u << 20)
#define ENG_POOL_FRAMES 120u
typedef struct { u32 fmt, w, h, use; } eng_pool_key;
static id<MTLTexture> s_pool_tex[ENG_POOL_MAX];
/* NFS port metal-surface-views: the last swizzled view of a pooled texture goes
 * into the pool with it and back out with it, so a texture recycled every frame
 * (feedback copy, depth colour copy) does not need a new view every frame. A view
 * aliases the texture's storage; it holds no pixels of its own.
 * PS3RECOMP_METAL_VIEW_POOL=0: no carried views and no identity shortcut
 * (eng_surface_view). PS3RECOMP_METAL_VIEW_STATS=1 logs [view] counts. */
typedef struct { id<MTLTexture> tex; u32 swizzle; } EngPoolView;
static EngPoolView s_pool_view[ENG_POOL_MAX];
static EngPoolView s_eng_obj_view[ENG_MAX_OBJECTS];   /* by slot: the view carried with a pooled texture */
static int s_view_pool = -1, s_view_stats;
static u64 s_view_identity, s_view_live, s_view_pooled, s_view_new;
static int eng_view_pool_on(void)
{
    if (s_view_pool < 0) {
        const char* e = getenv("PS3RECOMP_METAL_VIEW_POOL");
        const char* st = getenv("PS3RECOMP_METAL_VIEW_STATS");
        s_view_stats = st && *st == '1';
        s_view_pool = !(e && *e == '0');
    }
    return s_view_pool;
}
static eng_pool_key s_pool_key[ENG_POOL_MAX];
static u32 s_pool_bytes_at[ENG_POOL_MAX], s_pool_frame_at[ENG_POOL_MAX];
static u32 s_pool_use_at[ENG_POOL_MAX];                /* last commit that read it */
static u32 s_pool_n, s_pool_bytes, s_pool_frame, s_pool_hit, s_pool_miss, s_pool_busy;
static u8 s_eng_obj_pool[ENG_MAX_OBJECTS];             /* the slot's texture may be pooled */
static eng_pool_key s_eng_obj_pkey[ENG_MAX_OBJECTS];
static int s_pool_cfg = -1;
static u32 eng_format_bytes(MTLPixelFormat f);

static int eng_pool_on(void)
{
    if (s_pool_cfg < 0) {
        const char* e = getenv("PS3RECOMP_METAL_TEX_POOL");
        s_pool_cfg = (e && e[0] == '0') ? 0 : (e && e[0] == '2') ? 2 : 1;
        fprintf(stderr, "[rsx engine/metal] texture pool: %s (PS3RECOMP_METAL_TEX_POOL)\n",
                s_pool_cfg ? "ON" : "off");
    }
    return s_pool_cfg && !s_enc_on;
}

static void eng_pool_drop_at(u32 k)
{
    s_pool_bytes -= s_pool_bytes_at[k];
    s_pool_n--;
    s_pool_tex[k] = s_pool_tex[s_pool_n];
    s_pool_view[k] = s_pool_view[s_pool_n];
    s_pool_view[s_pool_n].tex = nil;
    s_pool_key[k] = s_pool_key[s_pool_n];
    s_pool_bytes_at[k] = s_pool_bytes_at[s_pool_n];
    s_pool_frame_at[k] = s_pool_frame_at[s_pool_n];
    s_pool_use_at[k] = s_pool_use_at[s_pool_n];
    s_pool_tex[s_pool_n] = nil;
}

static eng_pool_key eng_pool_key_of(MTLTextureDescriptor* td)
{
    eng_pool_key k = { (u32)td.pixelFormat, (u32)td.width, (u32)td.height,
                       (u32)td.usage | (u32)td.storageMode << 16 };
    return k;
}

/* A new texture for a resolve or copy target that the GPU writes whole. */
static u32 eng_pool_new(MTLTextureDescriptor* td)
{
    const int on = eng_pool_on();
    const eng_pool_key key = eng_pool_key_of(td);
    id<MTLTexture> t = nil;
    const u32 done = atomic_load_explicit(&s_eng_done_serial, memory_order_acquire);
    int busy = 0;
    EngPoolView view = { nil, 0 };
    for (u32 k = 0; on && k < s_pool_n; k++)
        if (!memcmp(&s_pool_key[k], &key, sizeof key)) {
            if (s_pool_use_at[k] > done) { busy = 1; continue; }
            t = s_pool_tex[k];
            view = s_pool_view[k];
            eng_pool_drop_at(k);
            break;
        }
    if (t) s_pool_hit++; else { s_pool_miss++; s_pool_busy += busy; }
    if (!t) t = [s_dev newTextureWithDescriptor:td];
    const u32 h = eng_obj_add(t);
    if (h && on) {
        s_eng_obj_pool[h - 1] = 1;
        s_eng_obj_pkey[h - 1] = key;
        s_eng_obj_view[h - 1] = view;
    }
    return h;
}

/* GTEX_POOL (Apple): guest textures from a pool of their own. The engine
 * makes a new texture for every guest texture whose bytes change (and for
 * every new one), uploads every face and level of it whole, then releases
 * the old one: AGX texture init + dealloc ~1.3% of the RSX thread. A dropped
 * guest texture is handed out again for the same format, size, levels,
 * faces and swizzle once its slot is free and the last commit that read it
 * has finished on the GPU, as eng_pool_new does; the uploads then overwrite
 * all of it before anything reads it. Kept apart from the resolve pool so
 * neither evicts the other. GTEX_POOL=0 old (a new texture each time),
 * GTEX_POOL_PHASE=0|1, GTEX_POOL_VERIFY=1 checks at the first bind of each
 * pooled texture that every face and level was uploaded whole.
 * PS3RECOMP_METAL_TEX_POOL=2 logs its hits too. */
#define ENG_GTP_MAX    48
#define ENG_GTP_BYTES  (32u << 20)
#define ENG_GTP_FRAMES 120u
typedef struct { u32 fmt, w, h, mt, swz, bc; } eng_gtex_key;
static EngSw s_sw_gtex = { "GTEX_POOL", -2, -1 };
static id<MTLTexture> s_gtp_tex[ENG_GTP_MAX];
static eng_gtex_key s_gtp_key[ENG_GTP_MAX];
static u32 s_gtp_bytes_at[ENG_GTP_MAX], s_gtp_frame_at[ENG_GTP_MAX], s_gtp_use_at[ENG_GTP_MAX];
static u32 s_gtp_n, s_gtp_bytes, s_gtp_hit, s_gtp_miss, s_gtp_busy;
static u8 s_eng_obj_gpool[ENG_MAX_OBJECTS];             /* a guest texture that may be pooled */
static eng_gtex_key s_eng_obj_gkey[ENG_MAX_OBJECTS];
static u16 s_eng_obj_gneed[ENG_MAX_OBJECTS];            /* verify: subresources not yet uploaded whole */
static u8 s_eng_obj_gchk[ENG_MAX_OBJECTS];              /* verify: from the pool, not yet bound */
static int s_gtv = -1;
static u32 s_gtv_pending;
static u64 s_gtv_n, s_gtv_bad;

static int eng_gtv_on(void)
{
    if (__builtin_expect(s_gtv < 0, 0)) {
        const char* e = getenv("GTEX_POOL_VERIFY");
        s_gtv = (e && *e) ? *e != '0' : 0;
    }
    return s_gtv;
}

static u32 eng_gtex_bytes(const eng_gtex_key* k)
{
    u64 b;
    const MTLPixelFormat f = (MTLPixelFormat)k->fmt;
    if (f == MTLPixelFormatBC1_RGBA || f == MTLPixelFormatBC2_RGBA || f == MTLPixelFormatBC3_RGBA)
        b = (u64)((k->w + 3u) / 4u) * ((k->h + 3u) / 4u) * (f == MTLPixelFormatBC1_RGBA ? 8u : 16u);
    else
        b = (u64)k->w * k->h * eng_format_bytes(f);
    if ((k->mt & 0xFFu) > 1u) b += b / 3u;
    b *= (k->mt >> 8) ? (k->mt >> 8) : 1u;
    return b > 0xFFFFFFFFull ? 0u : (u32)b;
}

static void eng_gtp_drop_at(u32 k)
{
    s_gtp_bytes -= s_gtp_bytes_at[k];
    s_gtp_n--;
    s_gtp_tex[k] = s_gtp_tex[s_gtp_n];
    s_gtp_key[k] = s_gtp_key[s_gtp_n];
    s_gtp_bytes_at[k] = s_gtp_bytes_at[s_gtp_n];
    s_gtp_frame_at[k] = s_gtp_frame_at[s_gtp_n];
    s_gtp_use_at[k] = s_gtp_use_at[s_gtp_n];
    s_gtp_tex[s_gtp_n] = nil;
}

/* A guest texture's slot is free: keep the texture for eng_gtp_take. */
static void eng_gtp_put(u32 i)
{
    if (!eng_pool_on() || !eng_sw(&s_sw_gtex, 1)) return;
    const eng_gtex_key key = s_eng_obj_gkey[i];
    const u32 bytes = eng_gtex_bytes(&key);
    if (!bytes || bytes > ENG_GTP_BYTES / 4) return;
    while (s_gtp_n && (s_gtp_n >= ENG_GTP_MAX || s_gtp_bytes + bytes > ENG_GTP_BYTES)) {
        u32 old = 0;
        for (u32 k = 1; k < s_gtp_n; k++)
            if (s_pool_frame - s_gtp_frame_at[k] > s_pool_frame - s_gtp_frame_at[old]) old = k;
        eng_gtp_drop_at(old);
    }
    s_gtp_tex[s_gtp_n] = s_eng_obj[i];
    s_gtp_key[s_gtp_n] = key;
    s_gtp_bytes_at[s_gtp_n] = bytes;
    s_gtp_frame_at[s_gtp_n] = s_pool_frame;
    s_gtp_use_at[s_gtp_n] = s_eng_obj_use[i];
    s_gtp_n++;
    s_gtp_bytes += bytes;
}

/* A pooled guest texture for this key whose last reader has finished, or nil. */
static id<MTLTexture> eng_gtp_take(const eng_gtex_key* key)
{
    const u32 done = atomic_load_explicit(&s_eng_done_serial, memory_order_acquire);
    int busy = 0;
    for (u32 k = 0; k < s_gtp_n; k++)
        if (!memcmp(&s_gtp_key[k], key, sizeof *key)) {
            if (s_gtp_use_at[k] > done) { busy = 1; continue; }
            id<MTLTexture> t = s_gtp_tex[k];
            eng_gtp_drop_at(k);
            s_gtp_hit++;
            return t;
        }
    s_gtp_miss++; s_gtp_busy += busy;
    return nil;
}

/* GTEX_POOL_VERIFY: the first bind of a texture taken from the pool. */
static void eng_gtv_bind(u32 handle)
{
    if (!handle || handle > s_eng_obj_count || !s_eng_obj_gchk[handle - 1]) return;
    s_eng_obj_gchk[handle - 1] = 0;
    s_gtv_pending--;
    ++s_gtv_n;
    if (s_eng_obj_gneed[handle - 1]) ++s_gtv_bad;
    if (s_gtv_n >= 1024u && (s_gtv_n & (s_gtv_n - 1u)) == 0)
        fprintf(stderr, "[rsx metal] GTEX_POOL_VERIFY: %llu checked, %llu differ\n",
                (unsigned long long)s_gtv_n, (unsigned long long)s_gtv_bad);
}

/* A slot is free: keep its texture for eng_pool_new if it came from there. */
static void eng_obj_drop_tex(u32 i)
{
    if (s_eng_obj_gpool[i] && s_eng_obj[i]) eng_gtp_put(i);
    s_eng_obj_gpool[i] = 0;
    if (s_eng_obj_gchk[i]) { s_eng_obj_gchk[i] = 0; s_gtv_pending--; }
    if (s_eng_obj_pool[i] && s_eng_obj[i] && eng_pool_on()) {
        const eng_pool_key key = s_eng_obj_pkey[i];
        const u32 bytes = key.w * key.h * eng_format_bytes((MTLPixelFormat)key.fmt);
        if (bytes && bytes <= ENG_POOL_BYTES / 4) {
            while (s_pool_n && (s_pool_n >= ENG_POOL_MAX || s_pool_bytes + bytes > ENG_POOL_BYTES)) {
                u32 old = 0;
                for (u32 k = 1; k < s_pool_n; k++)
                    if (s_pool_frame - s_pool_frame_at[k] > s_pool_frame - s_pool_frame_at[old]) old = k;
                eng_pool_drop_at(old);
            }
            s_pool_tex[s_pool_n] = s_eng_obj[i];
            s_pool_view[s_pool_n] = s_eng_obj_view[i];
            s_pool_key[s_pool_n] = key;
            s_pool_bytes_at[s_pool_n] = bytes;
            s_pool_frame_at[s_pool_n] = s_pool_frame;
            s_pool_use_at[s_pool_n] = s_eng_obj_use[i];
            s_pool_n++;
            s_pool_bytes += bytes;
        }
    }
    s_eng_obj_pool[i] = 0;
    s_eng_stencil_view[i] = nil;
    s_eng_obj_view[i].tex = nil;
    s_eng_obj[i] = nil;
}

/* Once a frame: let go of what nobody took for ENG_POOL_FRAMES frames. */
static void eng_pool_tick(void)
{
    if (s_view_stats && s_pool_frame % 300u == 0) {
        fprintf(stderr, "[view] 300 frames: %llu identity (no view), %llu live, %llu from the pool, %llu new\n",
                (unsigned long long)s_view_identity, (unsigned long long)s_view_live,
                (unsigned long long)s_view_pooled, (unsigned long long)s_view_new);
        s_view_identity = s_view_live = s_view_pooled = s_view_new = 0;
    }
    s_pool_frame++;
    if (s_rt_fresh_stats > 0 && s_pool_frame % 600u == 0)
        fprintf(stderr, "[rtfresh] f%u made %llu new %llu pooled; read before written (new/pooled):"
                        " load %llu/%llu sample %llu/%llu copy %llu/%llu cpu %llu/%llu present %llu/%llu;"
                        " pooled loads cleared %llu\n", s_pool_frame,
                (unsigned long long)s_rtf_made[1], (unsigned long long)s_rtf_made[2],
                (unsigned long long)s_rtf_load[1], (unsigned long long)s_rtf_load[2],
                (unsigned long long)s_rtf_samp[1], (unsigned long long)s_rtf_samp[2],
                (unsigned long long)s_rtf_copy[1], (unsigned long long)s_rtf_copy[2],
                (unsigned long long)s_rtf_cpu[1], (unsigned long long)s_rtf_cpu[2],
                (unsigned long long)s_rtf_present[1], (unsigned long long)s_rtf_present[2],
                (unsigned long long)s_rtf_zero);
    for (u32 k = 0; k < s_pool_n;) {
        if (s_pool_frame - s_pool_frame_at[k] > ENG_POOL_FRAMES) eng_pool_drop_at(k);
        else k++;
    }
    for (u32 k = 0; k < s_gtp_n;) {
        if (s_pool_frame - s_gtp_frame_at[k] > ENG_GTP_FRAMES) eng_gtp_drop_at(k);
        else k++;
    }
    if (s_pool_cfg == 2 && s_pool_frame % 600 == 0) {
        fprintf(stderr, "[rsx engine/metal] texture pool: %u hits, %u new (%u with a match"
                        " the GPU still reads) in 600 frames; holds %u (%u KB)\n",
                s_pool_hit, s_pool_miss, s_pool_busy, s_pool_n, s_pool_bytes >> 10);
        s_pool_hit = s_pool_miss = s_pool_busy = 0;
        fprintf(stderr, "[rsx engine/metal] guest texture pool: %u hits, %u new (%u with a match"
                        " the GPU still reads) in 600 frames; holds %u (%u KB)\n",
                s_gtp_hit, s_gtp_miss, s_gtp_busy, s_gtp_n, s_gtp_bytes >> 10);
        s_gtp_hit = s_gtp_miss = s_gtp_busy = 0;
    }
}

/* Recorded commands resolve numeric handles during encoding. Do not recycle
 * a released slot until those commands have acquired their Metal resources.
 * Submitted command buffers retain the objects for the GPU's remaining work. */
static void eng_collect_retired_objects(void)
{
    if (s_enc_on) {
        /* A slot is free once the encoder has resolved every batch that
         * could name it. */
        if (!s_eng_obj_retired_n) return;
        const u32 enc = atomic_load_explicit(&s_eng_encoded_serial, memory_order_acquire);
        for (u32 i = 0; i < s_eng_obj_count; ++i) {
            if (!s_eng_obj_retired[i] || s_eng_obj_retire_sn[i] > enc) continue;
            s_eng_obj_retired[i] = 0;
            eng_obj_drop_tex(i);
            s_eng_obj_free[s_eng_obj_free_count++] = i;
            s_eng_obj_retired_n--;
        }
        return;
    }
    if (s_eng_rec_count) return;
    for (u32 i = 0; i < s_eng_obj_count; ++i) {
        if (!s_eng_obj_retired[i]) continue;
        s_eng_obj_retired[i] = 0;
        eng_obj_drop_tex(i);
        s_eng_obj_free[s_eng_obj_free_count++] = i;
    }
}

static void eng_obj_release(void* user, u32 handle)
{
    (void)user;
    if (!handle || handle > s_eng_obj_count || !s_eng_obj[handle - 1] ||
        s_eng_obj_retired[handle - 1]) return;
    s_eng_obj_retired[handle - 1] = 1;
    if (s_enc_on) {
        /* The batch being recorded may name it; else the last one handed over. */
        s_eng_obj_retire_sn[handle - 1] = s_eng_rec_count ? s_eng_serial : s_eng_serial - 1u;
        s_eng_obj_retired_n++;
    }
    /* Any view cut from this object stops being valid with it. */
    for (u32 i = 0; i < s_eng_view_count; i++)
        if (s_eng_view[i].surface == handle) {
            eng_obj_release(NULL, s_eng_view[i].view);
            s_eng_view[i] = s_eng_view[--s_eng_view_count];
            i--;
        }
    eng_collect_retired_objects();
}

static MTLPixelFormat eng_pixel_format(rsx_be_format f)
{
    switch (f) {
    case RSX_BE_FMT_R8:              return MTLPixelFormatR8Unorm;
    case RSX_BE_FMT_R8G8:            return MTLPixelFormatRG8Unorm;
    case RSX_BE_FMT_R8G8B8A8:        return MTLPixelFormatRGBA8Unorm;
    case RSX_BE_FMT_BC1:             return MTLPixelFormatBC1_RGBA;
    case RSX_BE_FMT_BC2:             return MTLPixelFormatBC2_RGBA;
    case RSX_BE_FMT_BC3:             return MTLPixelFormatBC3_RGBA;
    case RSX_BE_FMT_R16:             return MTLPixelFormatR16Unorm;
    case RSX_BE_FMT_R16G16:          return MTLPixelFormatRG16Unorm;
    case RSX_BE_FMT_R16G16F:         return MTLPixelFormatRG16Float;
    case RSX_BE_FMT_R16G16B16A16F:   return MTLPixelFormatRGBA16Float;
    case RSX_BE_FMT_R32F:            return MTLPixelFormatR32Float;
    case RSX_BE_FMT_R32G32B32A32F:   return MTLPixelFormatRGBA32Float;
    default:                         return MTLPixelFormatR8Unorm;
    }
}

/* ---- staging ------------------------------------------------------------- */

static void eng_encode_and_commit_ex(id<MTLTexture> present_dst, int nowait);
#define eng_encode_and_commit(dst) eng_encode_and_commit_ex((dst), 0)

/* Room for one more record. A full stream is submitted (and waited on) rather
 * than dropping the rest of the frame, as eng_stage_reserve does for the
 * staging arena: a city frame in gameplay records more than any fixed cap,
 * and every record dropped was a draw missing from it. Call it before
 * staging anything for the record, since a submit recycles the arena. */
static int eng_rec_room(void)
{
    if (s_eng_rec_count < ENG_MAX_RECORDS) return 1;
    { static int n = 0; if ((n < 4 && n++ < 4))
        fprintf(stderr, "[rsx engine/metal] record stream full (%d): submitting mid-frame\n",
                ENG_MAX_RECORDS); }
    eng_encode_and_commit(nil);
    return s_eng_rec_count < ENG_MAX_RECORDS;
}

/* Size of one ring slot. A gameplay frame stages 150-240 MB (a full
 * transform constant block per draw, plus its vertices and indices); a ring
 * of slots that each grow to the largest frame held ~1 GB, plus the buffers
 * each growth step freed. Instead a frame that fills a slot is split into
 * several commits (eng_stage_flush_point), so the ring stays at
 * ENG_STAGE_RING x this. PS3RECOMP_METAL_STAGE_MB=<n> (8-384, default 64). */
static u32 eng_slot_bytes(void)
{
    static u32 bytes;
    if (!bytes) {
        const char* e = getenv("PS3RECOMP_METAL_STAGE_MB");
        long mb = (e && *e) ? strtol(e, NULL, 10) : 64;
        if (mb < 8) mb = 8;
        if (mb > (long)(ENG_STAGE_MAX >> 20)) mb = (long)(ENG_STAGE_MAX >> 20);
        bytes = (u32)mb << 20;
    }
    return bytes;
}

/* Called where a draw starts staging (its transform constants), so nothing
 * staged so far belongs to the draw being set up. Past three quarters of a
 * slot, commit what is recorded without waiting and carry on in the next
 * slot; the ring and the in-flight bound pace it like a present. */
static void eng_stage_flush_point(void)
{
    const u32 slot = eng_slot_bytes();
    if (s_eng_stage_used >= slot - slot / 4u)
        eng_encode_and_commit_ex(nil, 1);
}

static int eng_stage_reserve(u32 bytes, u32* out_off)
{
    const u32 start = (s_eng_stage_used + ENG_ALIGN - 1u) & ~(ENG_ALIGN - 1u);
    if ((u64)start + bytes > ENG_STAGE_MAX) {
        /* Submit and wait rather than drop the rest of the frame; everything
         * already recorded has been encoded, so the arena is free again. */
        eng_encode_and_commit(nil);
        return eng_stage_reserve(bytes, out_off);
    }
    if (start + bytes > s_eng_stage_cap) {
        /* A slot is made at full size on first use. It only grows when one
         * draw overruns the quarter left past the flush point; nothing
         * committed has read it since it was made current, so the old buffer
         * can go once its bytes are copied. */
        EngStageSlot* sl = &s_eng_ring[s_eng_ring_cur];
        u64 cap64 = eng_slot_bytes();
        if (cap64 < (u64)start + bytes) {
            cap64 = (u64)start + bytes;
            cap64 = (cap64 + (4u << 20) - 1u) & ~(u64)((4u << 20) - 1u);
            if (cap64 > ENG_STAGE_MAX) cap64 = ENG_STAGE_MAX;
            fprintf(stderr, "[rsx engine/metal] stage slot %u grows to %u MB for one draw\n",
                    s_eng_ring_cur, (u32)(cap64 >> 20));
        }
        const u32 cap = (u32)cap64;
        id<MTLBuffer> nb = [s_dev newBufferWithLength:cap
                                              options:MTLResourceStorageModeShared];
        if (!nb) return 0;
        if (s_eng_stage_used) memcpy([nb contents], s_eng_stage, s_eng_stage_used);
        sl->buf = nb;
        sl->cap = cap;
        s_eng_stage = (u8*)[nb contents];
        s_eng_stage_cap = cap;
    }
    *out_off = start;
    s_eng_stage_used = start + bytes;
    return 1;
}

static int eng_stage_copy(const void* src, u32 bytes, u32* out_off)
{
    if (!bytes) { *out_off = 0; return 1; }
    if (!eng_stage_reserve(bytes, out_off)) return 0;
    memcpy(s_eng_stage + *out_off, src, bytes);
    return 1;
}

/* ---- lifecycle ----------------------------------------------------------- */

static int eng_init(void* user, u32 width, u32 height)
{
    (void)user; (void)width; (void)height;
    if (!s_dev) return -1;
    {   /* Headless presents pipeline like windowed ones unless asked to wait
         * for the GPU every frame (PS3RECOMP_METAL_HEADLESS_SYNC=1, the old
         * behaviour). Frame dumps fence either way. */
        const char* e = getenv("PS3RECOMP_METAL_HEADLESS_SYNC");
        s_eng_hl_sync = (e && *e && *e != '0');
    }
    if (!s_enc_started) {   /* ENC_THREAD; the thread starts at the first commit */
        const char* e = getenv("PS3RECOMP_METAL_ENC_THREAD");
        s_enc_on = (e && *e && *e != '0');
        s_enc_bufs[0] = s_eng_rec0;
        for (u32 i = 1; i < ENG_ENC_BUFS && s_enc_on; i++)
            if (!s_enc_bufs[i] &&
                !(s_enc_bufs[i] = (EngRecord*)calloc(ENG_MAX_RECORDS, sizeof(EngRecord))))
                s_enc_on = 0;
        s_eng_rec = s_eng_rec0;
    }
    NSError* err = nil;
    s_eng_helper_lib = [s_dev newLibraryWithSource:kEngHelperMSL options:nil error:&err];
    if (!s_eng_helper_lib) {
        fprintf(stderr, "[rsx engine/metal] helper shader compile failed: %s\n",
                [[err localizedDescription] UTF8String]);
        return -1;
    }
    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    s_eng_point_sampler = [s_dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    s_eng_linear_sampler = [s_dev newSamplerStateWithDescriptor:sd];
    return (s_eng_point_sampler && s_eng_linear_sampler) ? 0 : -1;
}

static void eng_shutdown(void* user)
{
    (void)user;
    if (s_enc_on) {
        eng_enc_drain();
        if (s_eng_serial > 1) eng_wait_done(s_eng_serial - 1u);
        for (u32 i = 0; i < ENG_STAGE_RING; i++) s_eng_ring[i].last_serial = 0;
        s_eng_obj_retired_n = 0;
    }
    for (u32 i = 0; i < s_eng_obj_count; i++) {
        s_eng_obj[i] = nil;
        s_eng_stencil_view[i] = nil;
        s_eng_obj_view[i].tex = nil;
    }
    memset(s_eng_obj_pool, 0, sizeof s_eng_obj_pool);
    while (s_pool_n) eng_pool_drop_at(s_pool_n - 1u);
    memset(s_eng_obj_gpool, 0, sizeof s_eng_obj_gpool);
    memset(s_eng_obj_gchk, 0, sizeof s_eng_obj_gchk);
    s_gtv_pending = 0;
    while (s_gtp_n) eng_gtp_drop_at(s_gtp_n - 1u);
    for (u32 i = 0; i < s_eng_pipe_count; i++) {
        s_eng_pipe[i].pso = nil;
        s_eng_pipe[i].ds = nil;
    }
    for (u32 i = 0; i < s_eng_func_count; i++) s_eng_func[i].fn = nil;
    for (u32 i = 0; i < s_eng_samp_count; i++) s_eng_samp[i].samp = nil;
    s_eng_obj_count = s_eng_obj_free_count = 0;
    memset(s_eng_obj_retired, 0, sizeof s_eng_obj_retired);
    s_eng_pipe_count = s_eng_func_count = s_eng_samp_count = s_eng_view_count = 0;
    s_btm.valid = 0;   /* BIND_TEX_SAME: sampler slots are gone */
    s_eng_rec_count = 0; eng_rec_units_forget();
    for (u32 i = 0; i < ENG_STAGE_RING; i++) {
        if (s_eng_ring[i].last_cb) [s_eng_ring[i].last_cb waitUntilCompleted];
        s_eng_ring[i].last_cb = nil;
        s_eng_ring[i].buf = nil;
        s_eng_ring[i].cap = 0;
    }
    for (u32 i = 0; i < ENG_FLIGHT; i++) {
        if (s_eng_flight_cb[i]) [s_eng_flight_cb[i] waitUntilCompleted];
        s_eng_flight_cb[i] = nil;
        s_eng_flight_serial[i] = 0;
        s_eng_flight_minpos[i] = UINT64_MAX;
    }
    /* s_eng_arena stays: the engine keeps writing to it across a reset. */
    s_eng_rec_minpos = UINT64_MAX;
    memset(s_eng_obj_use, 0, sizeof s_eng_obj_use);
    s_eng_ring_cur = 0;
    s_eng_stage = NULL;
    s_eng_stage_used = s_eng_stage_cap = 0;
    s_eng_vcb_valid = 0;
    s_eng_fcb_valid  = 0;
    s_eng_helper_lib = nil;
    s_eng_blit_pso = nil;
    s_eng_depth_pso = nil;
    s_eng_zcolor_pso = nil;
    s_eng_point_sampler = nil;
    s_eng_linear_sampler = nil;
#if PS3RECOMP_HAVE_METALFX
    s_mfx = nil;
    s_mfx_out = nil;
#endif
    s_eng_active = 0;
}

static void eng_submit_and_wait(void* user, u32 reason)
{
    (void)user; (void)reason;
    eng_encode_and_commit(nil);
}

/* ---- resources ----------------------------------------------------------- */

static u32 eng_texture_create(void* user, rsx_be_format fmt, u32 w, u32 h,
                              u32 mips, u32 faces, u32 remap, u32 rsx_fmt)
{
    (void)user;
    if (!s_dev || !w || !h) return 0;
    MTLTextureDescriptor* td = [MTLTextureDescriptor new];
    const int bc = !bc_decode_needed() ? 0 :
        fmt == RSX_BE_FMT_BC1 ? 1 : fmt == RSX_BE_FMT_BC2 ? 2 : fmt == RSX_BE_FMT_BC3 ? 3 : 0;
    td.textureType      = (faces == 6) ? MTLTextureTypeCube : MTLTextureType2D;
    td.pixelFormat      = bc ? MTLPixelFormatRGBA8Unorm : eng_pixel_format(fmt);
    td.width            = w;
    td.height           = h;
    td.mipmapLevelCount = mips ? mips : 1;
    td.usage            = MTLTextureUsageShaderRead;
    /* The crossbar's selectors arrive in its own A,R,G,B field order; destR is
     * out[1] .. destA is out[0], as everywhere else in this file. */
    u8 sel[4];
    rsx_texture_component_remap(remap, rsx_fmt & 0x9Fu, sel);
    td.swizzle = MTLTextureSwizzleChannelsMake(
        swizzle_sel(sel[1]), swizzle_sel(sel[2]),
        swizzle_sel(sel[3]), swizzle_sel(sel[0]));
    if (eng_pool_on() && eng_sw(&s_sw_gtex, 1)) {
        eng_gtex_key key = { (u32)td.pixelFormat, w, h,
                             (u32)td.mipmapLevelCount | (faces == 6 ? 6u : 1u) << 8, 0, (u32)bc };
        const MTLTextureSwizzleChannels sw = td.swizzle;
        key.swz = (u32)sw.red | (u32)sw.green << 8 | (u32)sw.blue << 16 | (u32)sw.alpha << 24;
        id<MTLTexture> t = eng_gtp_take(&key);
        const int pooled = t != nil;
        if (!t) t = [s_dev newTextureWithDescriptor:td];
        const u32 handle = eng_obj_add(t);
        if (handle) {
            s_eng_obj_bc[handle - 1] = (u8)bc;
            s_eng_obj_gpool[handle - 1] = 1;
            s_eng_obj_gkey[handle - 1] = key;
            if (pooled && eng_gtv_on()) {
                s_eng_obj_gneed[handle - 1] = (u16)(td.mipmapLevelCount * (faces == 6 ? 6u : 1u));
                s_eng_obj_gchk[handle - 1] = 1;
                s_gtv_pending++;
            }
        }
        return handle;
    }
    const u32 handle = eng_obj_add([s_dev newTextureWithDescriptor:td]);
    if (handle) s_eng_obj_bc[handle - 1] = (u8)bc;
    return handle;
}

static void eng_texture_upload(void* user, u32 handle, u32 face, u32 mip,
                               u32 w, u32 h, const void* src, u32 row_bytes,
                               u32 rows)
{
    (void)user; (void)rows;
    id<MTLTexture> t = eng_obj(handle);
    if (!t || !src || !row_bytes) return;
    eng_obj_wait_idle(handle);
    if (__builtin_expect(s_eng_obj_gchk[handle - 1], 0) && s_eng_obj_gneed[handle - 1] &&
        w == MAX(1u, (u32)t.width >> mip) && h == MAX(1u, (u32)t.height >> mip))
        s_eng_obj_gneed[handle - 1]--;
    if (s_eng_obj_bc[handle - 1]) {
        const u32 bpr = w * 4u;
        u8* rgba = (u8*)malloc((size_t)bpr * h);
        if (!rgba) return;
        bc_decode_rgba8(s_eng_obj_bc[handle - 1], (const u8*)src, row_bytes, w, h, rgba, bpr);
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:mip slice:face
               withBytes:rgba bytesPerRow:bpr bytesPerImage:0];
        free(rgba);
        return;
    }
    [t replaceRegion:MTLRegionMake2D(0, 0, w, h)
         mipmapLevel:mip
               slice:face
           withBytes:src
         bytesPerRow:row_bytes
       bytesPerImage:0];
}

/* PS3RECOMP_METAL_RT_PRIVATE=1: colour targets in GPU-only (Private) memory and
 * without PixelFormatView. A target the CPU can map (the default storage mode:
 * Shared on iOS, Managed on macOS) or one that may be viewed as another format
 * gets no lossless framebuffer compression on Apple GPUs, so every pass that
 * loads or stores it moves the full uncompressed bytes. The views this file
 * makes of a colour target only change the swizzle, which needs no
 * PixelFormatView. The CPU then reaches the target through a blit: the seed on
 * creation and eng_readback. */
static int eng_rt_private(void)
{
    static int on = -1;
    if (on < 0) {
        const char* e = getenv("PS3RECOMP_METAL_RT_PRIVATE");
        on = (e && e[0] == '1') ? 1 : 0;
        if (on) fprintf(stderr, "[rsx engine/metal] colour targets: private, compressible\n");
    }
    return on;
}

static u32 eng_format_bytes(MTLPixelFormat f)
{
    switch (f) {
    case MTLPixelFormatR8Unorm:     return 1;
    case MTLPixelFormatRG8Unorm:    return 2;
    case MTLPixelFormatR16Unorm:    return 2;
    case MTLPixelFormatRGBA8Unorm:  return 4;
    case MTLPixelFormatBGRA8Unorm:  return 4;
    case MTLPixelFormatRG16Unorm:   return 4;
    case MTLPixelFormatRG16Float:   return 4;
    case MTLPixelFormatR32Float:    return 4;
    case MTLPixelFormatRGBA16Float: return 8;
    case MTLPixelFormatRGBA32Float: return 16;
    default:                        return 0;
    }
}

/* RT_POOL (Apple): the engine makes a new colour target whenever a surface
 * address changes size; inFamous does that 9 times a frame (1280x720 <->
 * 1280x180, 320x180, 256x256, 512x288 at four addresses), each a new Metal
 * texture (AGX texture init) and a dealloc. With it on, a colour target with no
 * CPU seed comes from the texture pool and goes back there when released, under
 * the pool's rules (taken only once the last commit that read it has finished).
 * A new Metal texture's contents are undefined; a pooled one holds an older
 * target's pixels, so the first pass that loads a pooled one clears it to 0
 * instead (RT_POOL_ZERO=0: load it). RT_FRESH_STATS=1 (test) counts reads of a
 * colour target before anything wrote it (pass loads, samples, copies, CPU
 * reads, presents) and logs [rtfresh] every 600 frames. Measured (Mac 270 s,
 * iPad 210 s): every read before a write is a pass load; no sample, copy, CPU
 * read or present of a pooled one. A new shared Metal texture reads as 0, so
 * the clear keeps the output as before. On by default since the iPad A/B of
 * 12-04 (+0.63 +- 0.11 fps paired, +1.1 %). RT_POOL=0 off, RT_POOL_PHASE=0|1 (A/B). */
static EngSw s_sw_rt_pool = { "RT_POOL", -2, -1 };
static int s_rt_pool_zero = -1;

static u32 eng_color_target_create(void* user, rsx_be_format fmt, u32 w, u32 h,
                                   const void* seed, u32 seed_row_bytes)
{
    (void)user;
    if (!s_dev || !w || !h) return 0;
    if (__builtin_expect(s_rt_fresh_stats < 0, 0)) {
        const char* e = getenv("RT_FRESH_STATS");
        const char* z = getenv("RT_POOL_ZERO");
        s_rt_fresh_stats = e && *e == '1';
        s_rt_pool_zero = !(z && *z == '0');
    }
    const int seeded = seed && seed_row_bytes;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:eng_pixel_format(fmt)
                                                           width:w height:h
                                                       mipmapped:NO];
    /* PixelFormatView because a unit sampling this target wears its own
     * TEXTURE_CONTROL1 crossbar as a view swizzle. */
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsagePixelFormatView;
    const int priv = eng_rt_private();
    if (priv) {
        td.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
    }
    if (!seeded && eng_sw(&s_sw_rt_pool, 1) && eng_pool_on()) {
        const u32 hits = s_pool_hit;
        const u32 h2 = eng_pool_new(td);
        if (!h2) return 0;
        const u8 fr = s_pool_hit != hits ? 2 : 1;
        s_eng_obj_fresh[h2 - 1] = fr;
        s_rtf_made[fr]++;
        return h2;
    }
    id<MTLTexture> t = [s_dev newTextureWithDescriptor:td];
    if (!t) return 0;
    if (seed && seed_row_bytes && priv) {
        /* Committed now, so it runs ahead of every pass recorded after it. */
        id<MTLBuffer> sb = [s_dev newBufferWithBytes:seed length:(NSUInteger)seed_row_bytes * h
                                             options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = sb ? [s_queue commandBuffer] : nil;
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        if (b) {
            [b copyFromBuffer:sb sourceOffset:0 sourceBytesPerRow:seed_row_bytes
                sourceBytesPerImage:(NSUInteger)seed_row_bytes * h
                         sourceSize:MTLSizeMake(w, h, 1)
                          toTexture:t destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];
            [b endEncoding];
            [cb commit];
        }
    } else if (seed && seed_row_bytes) {
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0
               withBytes:seed bytesPerRow:seed_row_bytes];
    }
    const u32 h1 = eng_obj_add(t);
    if (h1 && !seeded) { s_eng_obj_fresh[h1 - 1] = 1; s_rtf_made[1]++; }
    return h1;
}

/* getBytes for any texture: a GPU-only one goes through a blit into a shared
 * buffer. The caller has already drained the queue. */
static void eng_tex_read(id<MTLTexture> t, u32 x, u32 y, u32 w, u32 h, void* out, u32 out_pitch)
{
    if ([t storageMode] != MTLStorageModePrivate) {
        [t getBytes:out bytesPerRow:out_pitch fromRegion:MTLRegionMake2D(x, y, w, h)
        mipmapLevel:0];
        return;
    }
    const u32 bpp = eng_format_bytes([t pixelFormat]);
    if (!bpp) return;
    const NSUInteger row = (NSUInteger)w * bpp;
    id<MTLBuffer> rb = [s_dev newBufferWithLength:row * h options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = rb ? [s_queue commandBuffer] : nil;
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    if (!b) return;
    [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0)
            sourceSize:MTLSizeMake(w, h, 1) toBuffer:rb destinationOffset:0
destinationBytesPerRow:row destinationBytesPerImage:row * h];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const u8* src = (const u8*)[rb contents];
    for (u32 r = 0; r < h; r++)
        memcpy((u8*)out + (size_t)r * out_pitch, src + (size_t)r * row, row);
}

static u32 eng_surface_view(void* user, u32 surface, u32 remap, u32 rsx_format)
{
    (void)user;
    id<MTLTexture> t = eng_obj(surface);
    if (!t) return 0;
    const int pool = eng_view_pool_on();
    u8 sel[4];
    rsx_texture_component_remap(remap, rsx_format & 0x9Fu, sel);
    /* Surfaces, feedback copies and depth colour copies are one-level, one-slice 2D
     * textures, so an identity crossbar reads the texture itself: no view. */
    if (pool && sel[0] == 3 && sel[1] == 0 && sel[2] == 1 && sel[3] == 2) {
        if (s_view_stats) s_view_identity++;
        return 0;   /* the engine binds the surface itself */
    }
    const u32 swz = (u32)sel[0] | (u32)sel[1] << 8 | (u32)sel[2] << 16 | (u32)sel[3] << 24;
    for (u32 i = 0; i < s_eng_view_count; i++)
        if (s_eng_view[i].surface == surface && s_eng_view[i].swizzle == swz) {
            if (s_view_stats) s_view_live++;
            return s_eng_view[i].view;
        }
    if (s_eng_view_count >= ENG_MAX_VIEWS) return 0;
    EngPoolView* carried = &s_eng_obj_view[surface - 1];
    id<MTLTexture> v = nil;
    if (pool && carried->tex && carried->swizzle == swz && [carried->tex parentTexture] == t) {
        v = carried->tex;
        if (s_view_stats) s_view_pooled++;
    } else {
        v = [t newTextureViewWithPixelFormat:[t pixelFormat]
                                 textureType:MTLTextureType2D
                                      levels:NSMakeRange(0, 1)
                                      slices:NSMakeRange(0, 1)
                                     swizzle:MTLTextureSwizzleChannelsMake(
                                                 swizzle_sel(sel[1]), swizzle_sel(sel[2]),
                                                 swizzle_sel(sel[3]), swizzle_sel(sel[0]))];
        if (s_view_stats) s_view_new++;
        if (pool && v && s_eng_obj_pool[surface - 1]) { carried->tex = v; carried->swizzle = swz; }
    }
    const u32 handle = eng_obj_add(v);
    if (!handle) return 0;
    s_eng_view_parent[handle - 1] = surface;
    s_eng_view[s_eng_view_count].surface = surface;
    s_eng_view[s_eng_view_count].swizzle = swz;
    s_eng_view[s_eng_view_count].view    = handle;
    s_eng_view_count++;
    return handle;
}

static u32 eng_depth_target_create(void* user, u32 w, u32 h)
{
    (void)user;
    if (!s_dev || !w || !h) return 0;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTL_DEPTH_FORMAT
                                                           width:w height:h
                                                       mipmapped:NO];
    /* ShaderRead as well as RenderTarget: depth-as-texture resolves through a
     * pass that samples this as a depth2d, so it cannot be write-only. */
    td.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                     MTLTextureUsagePixelFormatView;   /* the X32_Stencil8 view of the colour copy */
    td.storageMode = MTLStorageModePrivate;
    return eng_obj_add([s_dev newTextureWithDescriptor:td]);
}

/* The sampleable copy of a depth target. The copy is a record in the stream,
 * not an immediate blit, because it has to observe the depth the passes
 * recorded so far actually wrote. */
static u32 eng_depth_snapshot(void* user, u32 depth, u32 w, u32 h)
{
    (void)user;
    if (!eng_obj(depth) || !s_eng_helper_lib) return 0;
    if (!eng_rec_room()) { s_eng_dropped++; return 0; }
    if (!s_eng_depth_pso) {
        MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction   = [s_eng_helper_lib newFunctionWithName:@"eng_fullscreen_vs"];
        pd.fragmentFunction = [s_eng_helper_lib newFunctionWithName:@"eng_depth_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        NSError* err = nil;
        s_eng_depth_pso = [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!s_eng_depth_pso) {
            fprintf(stderr, "[rsx engine/metal] depth resolve pipeline failed: %s\n",
                    [[err localizedDescription] UTF8String]);
            return 0;
        }
    }
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                           width:w height:h
                                                       mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    const u32 dst = eng_pool_new(td);
    if (!dst) return 0;

    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    memset(r, 0, sizeof *r);
    r->kind = ENG_REC_DEPTH_RESOLVE;
    r->depth = depth;
    r->resolve_dst = dst;
    return dst;
}

/* The A8R8G8B8 colour copy of a depth target (depth and stencil), recorded
 * like the snapshot above. RGBA8 with a view-capable usage, because the unit
 * sampling it wears its crossbar as a view swizzle like any colour target. */
static u32 eng_depth_color_copy(void* user, u32 depth, u32 w, u32 h)
{
    (void)user;
    if (!eng_obj(depth) || !s_eng_helper_lib) return 0;
    if (!eng_rec_room()) { s_eng_dropped++; return 0; }
    if (!s_eng_zcolor_pso) {
        MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction   = [s_eng_helper_lib newFunctionWithName:@"eng_fullscreen_vs"];
        pd.fragmentFunction = [s_eng_helper_lib newFunctionWithName:@"eng_zcolor_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        NSError* err = nil;
        s_eng_zcolor_pso = [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!s_eng_zcolor_pso) {
            fprintf(stderr, "[rsx engine/metal] depth colour copy pipeline failed: %s\n",
                    [[err localizedDescription] UTF8String]);
            return 0;
        }
    }
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:w height:h
                                                       mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsagePixelFormatView;
    const u32 dst = eng_pool_new(td);
    if (!dst) return 0;

    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    memset(r, 0, sizeof *r);
    r->kind = ENG_REC_DEPTH_RESOLVE;
    r->depth = depth;
    r->resolve_dst = dst;
    r->resolve_color = 1;
    return dst;
}

/* A colour target's copy, for a draw that samples what it writes. `dst` is
 * reused while it still matches, so a run of such draws costs one texture;
 * Metal's hazard tracking orders each copy after the reads of the last. */
static u32 eng_surface_copy(void* user, u32 surface, u32 dst)
{
    (void)user;
    id<MTLTexture> src = eng_obj(surface);
    if (!src) return 0;
    if (!eng_rec_room()) { s_eng_dropped++; return 0; }
    id<MTLTexture> d = eng_obj(dst);
    if (!d || [d width] != [src width] || [d height] != [src height] ||
        [d pixelFormat] != [src pixelFormat]) {
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:[src pixelFormat]
                                                               width:[src width]
                                                              height:[src height]
                                                           mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        td.storageMode = MTLStorageModePrivate;
        if (dst) eng_obj_release(NULL, dst);
        dst = eng_pool_new(td);
        if (!dst) return 0;
    }
    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    memset(r, 0, sizeof *r);
    r->kind = ENG_REC_COPY;
    r->copy_src = surface;
    r->resolve_dst = dst;
    return dst;
}

/* ---- pipelines ----------------------------------------------------------- */

/* PS3RECOMP_METAL_COMPILE_STATS=1 (test): time spent making guest shaders and
 * pipelines on the render thread (HLSL -> MSL, MSL compile, pipeline state).
 * Totals every 10 s (at the next compile), and each step of 16 ms or more. */
static int    s_cst_on = -1;
static double s_cst_ms[3], s_cst_max[3], s_cst_last;
static unsigned s_cst_n[3];
static double cst_now_ms(void)
{
    struct timespec ts;
    ps3_host_mono_ts(&ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec * 1e-6;
}
static int cst_on(void)
{
    if (s_cst_on < 0) {
        const char* e = getenv("PS3RECOMP_METAL_COMPILE_STATS");
        s_cst_on = e && *e == '1';
    }
    return s_cst_on;
}
static void cst_add(int k, double t0, const char* what)
{
    static const char* const kn[3] = { "translate", "msl", "pso" };
    const double now = cst_now_ms(), ms = now - t0;
    s_cst_ms[k] += ms;
    s_cst_n[k]++;
    if (ms > s_cst_max[k]) s_cst_max[k] = ms;
    if (ms >= 16.0) fprintf(stderr, "[mcompile] slow %s %.1f ms %s\n", kn[k], ms, what ? what : "");
    if (now - s_cst_last < 10000.0) return;
    s_cst_last = now;
    fprintf(stderr, "[mcompile] totals: translate %u / %.0f ms (max %.1f), msl %u / %.0f ms (max %.1f), "
                    "pso %u / %.0f ms (max %.1f)\n",
            s_cst_n[0], s_cst_ms[0], s_cst_max[0], s_cst_n[1], s_cst_ms[1], s_cst_max[1],
            s_cst_n[2], s_cst_ms[2], s_cst_max[2]);
}

/* Translated MSL on disk (from the NFS port's shader cache). HLSL -> MSL
 * (glslang + SPIRV-Cross) is the slow step of a new program: ~14 ms each on
 * the render thread (Mac M1 Max: 200 programs, 2.7 s in the first 4 minutes,
 * up to 50 ms for one). Metal's own cache already makes the MSL compile
 * cheap (0.25 ms). This keeps the MSL text by the HLSL's hash, in a folder
 * named after the translator (see mc_on): a new translator never reads an
 * old translation, a new build with the same translator keeps them (the
 * first run of a new build translated every program on the frame clock
 * again: iPhone 179 programs, 2.1 s). The other folders are removed at
 * start, but for the newest one (prewarm). MSL_CACHE_XKEY=0: a folder per
 * build (LC_UUID), as before.
 * On by default in the iOS/tvOS app and the Mac .app (Library/Caches);
 * a terminal run only with MSL_CACHE_DIR=<dir>. MSL_CACHE=0 off.
 * MSL_CACHE_VERIFY=1 (test): translate anyway and compare with the file. */
static int  s_mc_on = -1, s_mc_verify;
static char s_mc_dir[1024], s_mc_prev[1400];
static char s_mc_buf[512 * 1024];
static unsigned s_mc_hit, s_mc_miss, s_mc_checked, s_mc_differ;

static void mc_rmtree_files(const char* dir)
{
    DIR* d = opendir(dir);
    if (!d) return;
    struct dirent* de;
    char p[1400];
    while ((de = readdir(d))) {
        if (de->d_name[0] == '.') continue;
        snprintf(p, sizeof p, "%s/%s", dir, de->d_name);
        unlink(p);
    }
    closedir(d);
    rmdir(dir);
}

/* 1 and the image's LC_UUID in `out`. */
static int mc_image_uuid(const struct mach_header* mh, u8 out[16])
{
    const struct mach_header_64* h = (const struct mach_header_64*)mh;
    if (!h || h->magic != MH_MAGIC_64) return 0;
    const struct load_command* lc = (const struct load_command*)(h + 1);
    for (u32 i = 0; i < h->ncmds; i++) {
        if (lc->cmd == LC_UUID) { memcpy(out, ((const struct uuid_command*)lc)->uuid, 16); return 1; }
        lc = (const struct load_command*)((const u8*)lc + lc->cmdsize);
    }
    return 0;
}

static int mc_on(void)
{
    if (s_mc_on >= 0) return s_mc_on;
    s_mc_on = 0;
    const char* e = getenv("MSL_CACHE");
    if (e && *e == '0') return 0;
    const char* v = getenv("MSL_CACHE_VERIFY");
    s_mc_verify = v && *v == '1';
    char base[900];
    const char* d = getenv("MSL_CACHE_DIR");
    if (d && *d) {
        snprintf(base, sizeof base, "%s", d);
    } else {
        NSString* bid = [[NSBundle mainBundle] bundleIdentifier];
        if (!bid) return 0;   /* a terminal run: no cache unless asked for */
        NSString* c = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        if (!c) return 0;
        snprintf(base, sizeof base, "%s/%s/msl-cache", c.fileSystemRepresentation, bid.UTF8String);
    }
    /* The folder: the translator's key (rsx_hlsl_to_msl_key: its source and
     * static libraries) plus the LC_UUID of any translator dylib (Homebrew
     * glslang / SPIRV-Tools on a Mac), so a new build of anything else keeps
     * the cached MSL. Without a key, or with MSL_CACHE_XKEY=0, this build's
     * LC_UUID (every new build starts empty). */
    char id[40];
    const char* xk = rsx_hlsl_to_msl_key();
    const char* xe = getenv("MSL_CACHE_XKEY");
    unsigned ndyl = 0;
    const int xkey = xk && *xk && !(xe && *xe == '0');
    if (xkey) {
        u64 hk = fnv1a64(xk, (u32)strlen(xk), 1469598103934665603ull);
        const u32 nimg = _dyld_image_count();
        for (u32 i = 1; i < nimg; i++) {
            const char* nm = _dyld_get_image_name(i);
            if (!nm || !(strstr(nm, "glslang") || strstr(nm, "SPIRV") || strstr(nm, "spirv-cross"))) continue;
            u8 du[16];
            if (!mc_image_uuid(_dyld_get_image_header(i), du)) continue;
            hk = fnv1a64(du, 16, hk);
            ndyl++;
        }
        snprintf(id, sizeof id, "x%016llx", (unsigned long long)hk);
    } else {
        u8 uuid[16] = {0};
        mc_image_uuid(_dyld_get_image_header(0), uuid);
        for (int i = 0; i < 16; i++) snprintf(id + i * 2, 3, "%02x", uuid[i]);
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:[NSString stringWithUTF8String:base]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    DIR* dir = opendir(base);
    if (!dir) { fprintf(stderr, "[msl-cache] cannot open %s: off\n", base); return 0; }
    struct dirent* de;
    char old[1400];
    /* The newest other build folder stays for the shader prewarm (its
     * programs are compiled, never used as this build's translation). */
    time_t prev_t = 0;
    s_mc_prev[0] = 0;
    while ((de = readdir(dir))) {
        if (de->d_name[0] == '.' || !strcmp(de->d_name, id)) continue;
        struct stat sb;
        snprintf(old, sizeof old, "%s/%s", base, de->d_name);
        if (stat(old, &sb) == 0 && S_ISDIR(sb.st_mode) && sb.st_mtime >= prev_t) {
            prev_t = sb.st_mtime;
            snprintf(s_mc_prev, sizeof s_mc_prev, "%s", old);
        }
    }
    rewinddir(dir);
    while ((de = readdir(dir))) {
        if (de->d_name[0] == '.' || !strcmp(de->d_name, id)) continue;
        snprintf(old, sizeof old, "%s/%s", base, de->d_name);
        if (!strcmp(old, s_mc_prev)) continue;
        mc_rmtree_files(old);
    }
    closedir(dir);
    snprintf(s_mc_dir, sizeof s_mc_dir, "%s/%s", base, id);
    mkdir(s_mc_dir, 0755);
    s_mc_on = 1;
    if (xkey)
        fprintf(stderr, "[msl-cache] %s%s (translator key %.12s, %u dylibs)\n", s_mc_dir,
                s_mc_verify ? " (verify)" : "", xk, ndyl);
    else
        fprintf(stderr, "[msl-cache] %s%s (this build only)\n", s_mc_dir, s_mc_verify ? " (verify)" : "");
    return 1;
}

/* The file of one program and its second hash (checked on read). */
static void mc_key(const char* hlsl, int stage, char* path, size_t pn, u64* h2, u32* len)
{
    *len = (u32)strlen(hlsl);
    const u64 h1 = fnv1a64(hlsl, *len, 1469598103934665603ull);
    *h2 = fnv1a64(hlsl, *len, 0x9E3779B97F4A7C15ull ^ ((u64)*len << 32) ^ (u64)stage);
    snprintf(path, pn, "%s/%c%016llx.msl", s_mc_dir, stage == RSX_SHADER_STAGE_FRAGMENT ? 'f' : 'v',
             (unsigned long long)h1);
}

/* 1 and the MSL in buf when this program's translation is on disk. Any
 * thread (MSL_LOOKAHEAD workers pass their own buffer). */
static int mc_read(const char* hlsl, int stage, char* buf, size_t cap)
{
    char path[1200];
    u64 h2; u32 len;
    mc_key(hlsl, stage, path, sizeof path, &h2, &len);
    FILE* f = fopen(path, "rb");
    if (!f) return 0;
    unsigned long long fh2 = 0; unsigned flen = 0;
    char head[64];
    int ok = fgets(head, sizeof head, f) && sscanf(head, "//mc %u %llx", &flen, &fh2) == 2 &&
             flen == len && fh2 == h2;
    size_t n = ok ? fread(buf, 1, cap - 1, f) : 0;
    fclose(f);
    if (!ok || n == 0 || n >= cap - 1) return 0;
    buf[n] = 0;
    return 1;
}

/* 1 and the MSL in s_mc_buf when this program's translation is on disk. */
static int mc_get(const char* hlsl, int stage)
{
    return mc_read(hlsl, stage, s_mc_buf, sizeof s_mc_buf);
}

static void mc_put(const char* hlsl, int stage, const char* msl)
{
    char path[1200], tmp[1300];
    u64 h2; u32 len;
    mc_key(hlsl, stage, path, sizeof path, &h2, &len);
    /* The thread in the name too: lookahead workers write in parallel. */
    snprintf(tmp, sizeof tmp, "%s.%d.%llx.tmp", path, (int)getpid(),
             (unsigned long long)(uintptr_t)pthread_self());
    FILE* f = fopen(tmp, "wb");
    if (!f) return;
    fprintf(f, "//mc %u %llx\n", len, (unsigned long long)h2);
    const size_t n = strlen(msl);
    const int ok = fwrite(msl, 1, n, f) == n;
    if (fclose(f) == 0 && ok) rename(tmp, path);
    else unlink(tmp);
}

static void mc_log(void)
{
    const unsigned all = s_mc_hit + s_mc_miss;
    if (all != 1 && all % 50) return;
    if (s_mc_verify)
        fprintf(stderr, "[msl-cache] %u hits, %u misses; verify: %u checked, %u differ\n",
                s_mc_hit, s_mc_miss, s_mc_checked, s_mc_differ);
    else
        fprintf(stderr, "[msl-cache] %u hits, %u misses\n", s_mc_hit, s_mc_miss);
}

/* Shader prewarm (Apple). compile_guest_function runs on the frame clock
 * thread. With Metal's own compiler cache warm it costs ~0.3 ms, but a miss
 * there (a new build, other compile options) is a real compile in
 * MTLCompilerService: 50 ms to seconds for one program on a busy device. A
 * cold Mac soak spent 133 s in it (6 s for one program), and every long
 * flip stall had the frame clock in it (PORT_LOG 12-04, freeze hunt).
 * At start, MSL_PREWARM_THREADS (default 2) background threads at utility
 * QoS compile every program of the MSL cache: this build's folder first,
 * oldest file first (the order the last run met them), then what only the
 * previous build's folder has. compile_guest_function takes a prewarmed
 * library only for the same source text and kind, so the output is exact.
 * A program not started yet is dropped from the list and compiled there as
 * before; one being compiled is not waited for (the worker runs at a lower
 * QoS), the frame clock compiles it too and the worker's copy is dropped.
 * MSL_PREWARM=0 off. Logs [prewarm]. */
typedef struct {
    u64     h;       /* fnv1a64 of the MSL text */
    char*   msl;     /* malloc'd; freed once the entry is done with */
    void*   lib;     /* CFBridgingRetain'd id<MTLLibrary> */
    time_t  mt;
    u8      frag;
    u8      cur;     /* from this build's folder */
    u8      state;   /* PW_* */
} pw_entry;
enum { PW_QUEUED, PW_BUSY, PW_READY, PW_DONE, PW_DROP };
static pw_entry*       s_pw;
static u32             s_pw_n, s_pw_cap, s_pw_next, s_pw_live, s_pw_threads;
static int             s_pw_on;
static pthread_mutex_t s_pw_lk = PTHREAD_MUTEX_INITIALIZER;
static unsigned        s_pw_hit, s_pw_early, s_pw_busy, s_pw_built, s_pw_fail, s_pw_ncur;
static double          s_pw_t0;

static void pw_log(const char* why)
{
    fprintf(stderr, "[prewarm] %s: %u programs (%u this build, %u previous), %u compiled, "
            "%u failed, %.0f ms; used %u, not started %u, busy %u\n",
            why, s_pw_n, s_pw_ncur, s_pw_n - s_pw_ncur, s_pw_built, s_pw_fail,
            cst_now_ms() - s_pw_t0, s_pw_hit, s_pw_early, s_pw_busy);
}

static int pw_cmp(const void* a, const void* b)
{
    const pw_entry* x = (const pw_entry*)a;
    const pw_entry* y = (const pw_entry*)b;
    if (x->cur != y->cur) return x->cur ? -1 : 1;
    return (x->mt > y->mt) - (x->mt < y->mt);
}

static void pw_load_dir(const char* dirpath, int cur)
{
    DIR* d = opendir(dirpath);
    if (!d) return;
    struct dirent* de;
    char p[1600];
    while ((de = readdir(d))) {
        const char k = de->d_name[0];
        const size_t nl = strlen(de->d_name);
        if ((k != 'f' && k != 'v') || nl < 5 || strcmp(de->d_name + nl - 4, ".msl")) continue;
        snprintf(p, sizeof p, "%s/%s", dirpath, de->d_name);
        FILE* f = fopen(p, "rb");
        if (!f) continue;
        struct stat sb;
        char head[64];
        if (fstat(fileno(f), &sb) != 0 || sb.st_size <= 0 || sb.st_size > (off_t)sizeof s_mc_buf ||
            !fgets(head, sizeof head, f) || strncmp(head, "//mc ", 5)) { fclose(f); continue; }
        char* msl = (char*)malloc((size_t)sb.st_size + 1);
        const size_t n = msl ? fread(msl, 1, (size_t)sb.st_size, f) : 0;
        fclose(f);
        if (!n) { free(msl); continue; }
        msl[n] = 0;
        const u64 h = fnv1a64(msl, (u32)n, 1469598103934665603ull);
        const u8 frag = k == 'f';
        int dup = 0;
        for (u32 i = 0; i < s_pw_n && !dup; i++)
            dup = s_pw[i].h == h && s_pw[i].frag == frag && !strcmp(s_pw[i].msl, msl);
        if (dup) { free(msl); continue; }
        if (s_pw_n == s_pw_cap) {
            const u32 nc = s_pw_cap ? s_pw_cap * 2 : 256;
            pw_entry* ne = (pw_entry*)realloc(s_pw, nc * sizeof *ne);
            if (!ne) { free(msl); break; }
            s_pw = ne; s_pw_cap = nc;
        }
        pw_entry* e = &s_pw[s_pw_n++];
        memset(e, 0, sizeof *e);
        e->h = h; e->msl = msl; e->mt = sb.st_mtime; e->frag = frag; e->cur = (u8)cur;
        if (cur) s_pw_ncur++;
    }
    closedir(d);
}

static void* pw_worker(void* arg)
{
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    pthread_setname_np("msl-prewarm");
    for (;;) {
        pthread_mutex_lock(&s_pw_lk);
        while (s_pw_next < s_pw_n && s_pw[s_pw_next].state != PW_QUEUED) s_pw_next++;
        if (s_pw_next >= s_pw_n) {
            if (--s_pw_live == 0) pw_log("done");
            pthread_mutex_unlock(&s_pw_lk);
            return NULL;
        }
        pw_entry* e = &s_pw[s_pw_next++];
        e->state = PW_BUSY;
        const char* msl = e->msl;
        const int frag = e->frag;
        pthread_mutex_unlock(&s_pw_lk);
        @autoreleasepool {
            NSError* err = nil;
            id<MTLLibrary> lib = [s_dev newLibraryWithSource:guest_msl_source(msl)
                                                     options:guest_compile_options(frag)
                                                       error:&err];
            pthread_mutex_lock(&s_pw_lk);
            if (lib) s_pw_built++; else s_pw_fail++;
            if (lib && e->state == PW_BUSY) {
                e->lib = (void*)CFBridgingRetain(lib);
                e->state = PW_READY;
            } else {
                free(e->msl);
                e->msl = NULL;
                e->state = PW_DONE;
            }
            pthread_mutex_unlock(&s_pw_lk);
        }
    }
}

/* A prewarmed library of exactly this source, or nil (compile it here). */
static id<MTLLibrary> pw_take(const char* msl, int frag)
{
    if (!s_pw_on) return nil;
    const u64 h = fnv1a64(msl, (u32)strlen(msl), 1469598103934665603ull);
    id<MTLLibrary> lib = nil;
    int log = 0;
    pthread_mutex_lock(&s_pw_lk);
    for (u32 i = 0; i < s_pw_n; i++) {
        pw_entry* e = &s_pw[i];
        if (e->h != h || e->frag != (u8)!!frag || !e->msl || e->state == PW_DONE ||
            e->state == PW_DROP || strcmp(e->msl, msl)) continue;
        if (e->state == PW_BUSY) {
            e->state = PW_DROP;      /* the worker frees it when it is done */
            s_pw_busy++;
        } else {
            if (e->state == PW_READY) {
                lib = (id<MTLLibrary>)CFBridgingRelease(e->lib);
                e->lib = NULL;
                s_pw_hit++;
            } else {
                s_pw_early++;
            }
            free(e->msl);
            e->msl = NULL;
            e->state = PW_DONE;
        }
        const unsigned all = s_pw_hit + s_pw_early + s_pw_busy;
        log = all == 1 || all % 50 == 0;
        break;
    }
    if (log) pw_log("use");
    pthread_mutex_unlock(&s_pw_lk);
    return lib;
}

static void pw_start(void)
{
    static int started;
    if (started) return;
    started = 1;
    const char* e = getenv("MSL_PREWARM");
    if ((e && *e == '0') || !mc_on()) return;
    s_pw_t0 = cst_now_ms();
    pw_load_dir(s_mc_dir, 1);
    if (s_mc_prev[0]) pw_load_dir(s_mc_prev, 0);
    if (!s_pw_n) { fprintf(stderr, "[prewarm] nothing in the MSL cache yet\n"); return; }
    qsort(s_pw, s_pw_n, sizeof *s_pw, pw_cmp);
    /* Settle the lazy statics the workers read before they start. */
    (void)guest_compile_options(0);
    (void)guest_compile_options(1);
    const char* t = getenv("MSL_PREWARM_THREADS");
    s_pw_threads = (t && *t) ? (u32)atoi(t) : 2;
    if (s_pw_threads < 1) s_pw_threads = 1;
    if (s_pw_threads > 8) s_pw_threads = 8;
    s_pw_on = 1;
    s_pw_live = s_pw_threads;
    fprintf(stderr, "[prewarm] %u programs (%u this build, %u previous), %u threads\n",
            s_pw_n, s_pw_ncur, s_pw_n - s_pw_ncur, s_pw_threads);
    for (u32 i = 0; i < s_pw_threads; i++) {
        pthread_t th;
        pthread_attr_t a;
        pthread_attr_init(&a);
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &a, pw_worker, NULL) != 0) {
            pthread_mutex_lock(&s_pw_lk);
            s_pw_live--;
            pthread_mutex_unlock(&s_pw_lk);
        }
        pthread_attr_destroy(&a);
    }
}

/* MSL_LOOKAHEAD (Apple; engine side in rsx_draw_engine.c, FIFO scan in
 * cellGcmSys.c). On a pipeline miss the engine walks the FIFO between GET
 * and PUT, predicts the programs the next draws bind and hands their HLSL
 * here. MSL_LOOKAHEAD_THREADS (1-8; default 4 with 8+ CPUs, else 2) workers at user-initiated
 * QoS translate (or read the MSL cache) and compile each one to its main0
 * function. eng_function takes a worker's function only for the same HLSL
 * text and stage (strcmp), so the output is the same as compiling it on the
 * frame clock. A program still queued is compiled there as before; one a
 * worker has started is waited for. A wrong guess costs only worker time.
 * MSL_LOOKAHEAD_VERIFY=1 (test): translate again on the frame clock and
 * compare the MSL; must log 0 differ. Logs [lookahead]. */
typedef struct {
    u64    h;        /* fnv1a64 of the HLSL, as eng_function */
    char*  hlsl;     /* malloc'd; freed when the entry is done with */
    char*  msl;      /* kept for VERIFY / SHADER_DUMP only */
    void*  fn;       /* CFBridgingRetain'd id<MTLFunction>, or NULL (failed) */
    float  tr_ms, msl_ms;
    u8     stage, state, cached, pad;
    pthread_t owner; /* the worker while BUSY (QoS override when the frame clock waits) */
} la_entry;
enum { LA_QUEUED, LA_BUSY, LA_READY, LA_DEAD };
#define LA_CAP   16384u
#define LA_SLOTS 32768u
static la_entry*       s_la;
static u32*            s_la_idx;      /* entry + 1, 0 = empty slot */
static u32             s_la_n, s_la_next, s_la_threads, s_la_full;
static int             s_la_on, s_la_verify, s_la_keep_msl, s_la_started, s_la_boost;
static pthread_mutex_t s_la_lk = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  s_la_work = PTHREAD_COND_INITIALIZER;
static pthread_cond_t  s_la_done = PTHREAD_COND_INITIALIZER;
static unsigned        s_la_used, s_la_waited, s_la_early, s_la_failed, s_la_built;
static unsigned        s_la_vchecked, s_la_vdiffer, s_la_mc_checked, s_la_mc_differ, s_la_dropped;
static double          s_la_wait_ms, s_la_tr_ms, s_la_msl_ms, s_la_wait_max;

static void la_log(const char* why)
{
    /* Caller holds s_la_lk. */
    unsigned pend = 0, ready = 0;
    for (u32 i = 0; i < s_la_n; i++) {
        if (s_la[i].state == LA_QUEUED || s_la[i].state == LA_BUSY) pend++;
        else if (s_la[i].state == LA_READY) ready++;
    }
    fprintf(stderr, "[lookahead] %s: %u queued, %u built (%u failed), worker translate %.0f ms, "
            "msl %.0f ms; used %u (waited %u, %.0f ms, max %.1f), not started %u, "
            "pending %u, unused %u%s",
            why, s_la_n, s_la_built, s_la_failed, s_la_tr_ms, s_la_msl_ms, s_la_used,
            s_la_waited, s_la_wait_ms, s_la_wait_max, s_la_early, pend, ready,
            s_la_full ? ", table full" : "");
    if (s_la_verify) fprintf(stderr, "; verify %u checked, %u differ", s_la_vchecked, s_la_vdiffer);
    if (s_mc_verify) fprintf(stderr, "; cache verify %u checked, %u differ", s_la_mc_checked, s_la_mc_differ);
    if (s_la_dropped) fprintf(stderr, "; %u unused dropped", s_la_dropped);
    fputc('\n', stderr);
}

/* The live entry of this program, or NULL. Caller holds s_la_lk. */
static la_entry* la_find(const char* hlsl, u64 h, int stage)
{
    if (!s_la_idx) return NULL;
    for (u32 s = (u32)(h ^ (h >> 29)) & (LA_SLOTS - 1u), k = 0; k < LA_SLOTS; k++, s = (s + 1u) & (LA_SLOTS - 1u)) {
        const u32 v = s_la_idx[s];
        if (!v) return NULL;
        la_entry* e = &s_la[v - 1u];
        if (e->h == h && e->stage == (u8)stage && e->state != LA_DEAD && e->hlsl && !strcmp(e->hlsl, hlsl))
            return e;
    }
    return NULL;
}

static void* la_worker(void* arg)
{
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    pthread_setname_np("msl-lookahead");
    const size_t cap = sizeof s_msl;
    char* msl = (char*)malloc(cap);
    char* old = s_mc_verify ? (char*)malloc(cap) : NULL;   /* MSL_CACHE_VERIFY: the file, to compare */
    char log[2048];
    if (!msl) return NULL;
    for (;;) {
        pthread_mutex_lock(&s_la_lk);
        for (;;) {
            while (s_la_next < s_la_n && s_la[s_la_next].state != LA_QUEUED) s_la_next++;
            if (s_la_next < s_la_n) break;
            pthread_cond_wait(&s_la_work, &s_la_lk);
        }
        la_entry* e = &s_la[s_la_next++];
        e->state = LA_BUSY;
        e->owner = pthread_self();
        const char* hlsl = e->hlsl;          /* stays while BUSY */
        const int stage = e->stage;
        pthread_mutex_unlock(&s_la_lk);
        @autoreleasepool {
            double t0 = cst_now_ms();
            int cached = s_mc_on > 0 && !s_mc_verify && mc_read(hlsl, stage, msl, cap);
            int tr = 0;
            if (!cached) {
                tr = rsx_hlsl_to_msl(hlsl, stage, msl, (u32)cap, log, sizeof log);
                if (tr == 0 && s_mc_on > 0) {
                    /* Verify as the frame clock does: compare with the file, write only a new one. */
                    if (s_mc_verify && old && mc_read(hlsl, stage, old, cap)) {
                        const int differ = strcmp(old, msl) != 0;
                        pthread_mutex_lock(&s_la_lk);
                        s_la_mc_checked++;
                        if (differ) s_la_mc_differ++;
                        pthread_mutex_unlock(&s_la_lk);
                        if (differ)
                            fprintf(stderr, "[msl-cache] lookahead %016llx: file differs from a new translation\n",
                                    (unsigned long long)e->h);
                    } else {
                        mc_put(hlsl, stage, msl);
                    }
                }
            }
            const double t1 = cst_now_ms();
            id<MTLFunction> fn = nil;
            if (tr == 0) {
                const int frag = stage == RSX_SHADER_STAGE_FRAGMENT;
                id<MTLLibrary> lib = pw_take(msl, frag);
                if (!lib) {
                    NSError* err = nil;
                    lib = [s_dev newLibraryWithSource:guest_msl_source(msl)
                                              options:guest_compile_options(frag)
                                                error:&err];
                }
                if (lib) fn = [lib newFunctionWithName:@"main0"];
            }
            const double t2 = cst_now_ms();
            char* keep = (tr == 0 && s_la_keep_msl) ? strdup(msl) : NULL;
            pthread_mutex_lock(&s_la_lk);
            e->tr_ms = (float)(t1 - t0);
            e->msl_ms = (float)(t2 - t1);
            e->cached = (u8)cached;
            s_la_tr_ms += t1 - t0;
            s_la_msl_ms += t2 - t1;
            e->fn = fn ? (void*)CFBridgingRetain(fn) : NULL;
            e->msl = keep;
            if (fn) s_la_built++; else s_la_failed++;
            e->state = LA_READY;
            pthread_cond_broadcast(&s_la_done);
            pthread_mutex_unlock(&s_la_lk);
        }
    }
}

/* Frame thread, the first time the engine hands over a program. */
static int la_start(void)
{
    static int started;
    if (started) return s_la_on;
    started = 1;
    s_la_started = 1;
    s_la = (la_entry*)calloc(LA_CAP, sizeof *s_la);
    s_la_idx = (u32*)calloc(LA_SLOTS, sizeof *s_la_idx);
    if (!s_la || !s_la_idx || !s_dev || !rsx_hlsl_to_msl_available()) {
        fprintf(stderr, "[lookahead] backend: off (no translator or memory)\n");
        return 0;
    }
    /* Settle every lazy static the workers read: glslang's process init
     * (a plain bool in the translator), the compile options, the cache. */
    (void)rsx_hlsl_to_msl("float4 main() : SV_Target { return 0; }", RSX_SHADER_STAGE_FRAGMENT,
                          s_msl, sizeof s_msl, s_log, sizeof s_log);
    (void)guest_compile_options(0);
    (void)guest_compile_options(1);
    (void)mc_on();
    const char* v = getenv("MSL_LOOKAHEAD_VERIFY");
    s_la_verify = v && *v == '1';
    const char* d = getenv("PS3RECOMP_METAL_SHADER_DUMP");
    s_la_keep_msl = s_la_verify || (d && *d);
    /* MSL_LA_BOOST=0: the frame clock waits on a worker at the worker's own
     * QoS (old). On: a waiter above user-initiated (iOS RSX thread, user-
     * interactive) lends its QoS to that worker until it is done. */
    const char* bo = getenv("MSL_LA_BOOST");
    s_la_boost = !(bo && *bo == '0');
    const char* t = getenv("MSL_LOOKAHEAD_THREADS");
    /* default: 4 workers with 8+ CPUs (Mac, iPad: frame-clock waits ~halve
     * vs 2 on the Mac), 2 on a 6-core phone (the game's own threads) */
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    s_la_threads = (t && *t) ? (u32)atoi(t) : (ncpu >= 8 ? 4u : 2u);
    if (s_la_threads < 1) s_la_threads = 1;
    if (s_la_threads > 8) s_la_threads = 8;
    u32 ok = 0;
    for (u32 i = 0; i < s_la_threads; i++) {
        pthread_t th;
        pthread_attr_t a;
        pthread_attr_init(&a);
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&th, &a, la_worker, NULL) == 0) ok++;
        pthread_attr_destroy(&a);
    }
    s_la_on = ok > 0;
    fprintf(stderr, "[lookahead] backend: %u workers%s\n", ok, s_la_verify ? " (verify)" : "");
    return s_la_on;
}

static int eng_func_known(u64 h)
{
    for (u32 i = 0; i < s_eng_func_count; i++)
        if (s_eng_func[i].hash == h) return 1;
    return 0;
}

/* 1 when the frame clock would still have to make one of the two. */
static int eng_shader_missing(void* user, const char* vs_hlsl, const char* ps_hlsl)
{
    (void)user;
    const char* src[2] = { vs_hlsl, ps_hlsl };
    const int st[2] = { RSX_SHADER_STAGE_VERTEX, RSX_SHADER_STAGE_FRAGMENT };
    for (int k = 0; k < 2; k++) {
        if (!src[k]) continue;
        const u64 h = fnv1a64(src[k], (u32)strlen(src[k]), 1469598103934665603ull);
        if (eng_func_known(h)) continue;
        /* Backend off (start failed) or table full: nothing more is taken, so
         * no scan (0); before the first start 1, so the first prefetch starts it. */
        if (s_la_started && (!s_la_on || s_la_full)) return 0;
        if (!s_la_on) return 1;
        pthread_mutex_lock(&s_la_lk);
        const int live = la_find(src[k], h, st[k]) != NULL;
        pthread_mutex_unlock(&s_la_lk);
        if (!live) return 1;
    }
    return 0;
}

static void eng_shader_prefetch(void* user, const char* vs_hlsl, const char* ps_hlsl)
{
    (void)user;
    if (!la_start()) return;
    const char* src[2] = { vs_hlsl, ps_hlsl };
    const int st[2] = { RSX_SHADER_STAGE_VERTEX, RSX_SHADER_STAGE_FRAGMENT };
    int added = 0;
    for (int k = 0; k < 2; k++) {
        if (!src[k]) continue;
        const u32 len = (u32)strlen(src[k]);
        const u64 h = fnv1a64(src[k], len, 1469598103934665603ull);
        if (eng_func_known(h)) continue;
        pthread_mutex_lock(&s_la_lk);
        if (!la_find(src[k], h, st[k])) {
            if (s_la_n >= LA_CAP) {
                if (!s_la_full) { s_la_full = 1; la_log("table full, no more lookahead"); }
            } else {
                char* c = (char*)malloc(len + 1u);
                if (c) {
                    memcpy(c, src[k], len + 1u);
                    la_entry* e = &s_la[s_la_n];
                    memset(e, 0, sizeof *e);
                    e->h = h; e->hlsl = c; e->stage = (u8)st[k]; e->state = LA_QUEUED;
                    u32 s = (u32)(h ^ (h >> 29)) & (LA_SLOTS - 1u);
                    while (s_la_idx[s]) s = (s + 1u) & (LA_SLOTS - 1u);
                    s_la_idx[s] = ++s_la_n;
                    added++;
                }
            }
        }
        pthread_mutex_unlock(&s_la_lk);
    }
    if (added) {
        pthread_mutex_lock(&s_la_lk);
        pthread_cond_broadcast(&s_la_work);
        pthread_mutex_unlock(&s_la_lk);
    }
}

/* BG_TRIM: let go of built programs nothing asked for yet (wrong guesses
 * are never taken, so they would stay for the whole run). A program asked
 * for later is compiled on the frame clock as before. */
static unsigned la_drop_unused(void)
{
    if (!s_la_on) return 0;
    unsigned n = 0;
    pthread_mutex_lock(&s_la_lk);
    for (u32 i = 0; i < s_la_n; i++) {
        la_entry* e = &s_la[i];
        if (e->state != LA_READY) continue;
        if (e->fn) CFRelease(e->fn);
        e->fn = NULL;
        free(e->msl); e->msl = NULL;
        free(e->hlsl); e->hlsl = NULL;
        e->state = LA_DEAD;
        n++;
    }
    s_la_dropped += n;
    pthread_mutex_unlock(&s_la_lk);
    return n;
}

/* eng_function's lookahead step: 1 and *out when a worker made this
 * program, 0 to make it here as before (not queued, not started yet, or the
 * worker's translate or compile failed: eng_function repeats it and logs
 * why). */
static int la_take(const char* hlsl, u64 h, int stage, const char* what, id<MTLFunction>* out)
{
    if (!s_la_on) return 0;
    double tw = 0.0;
    pthread_mutex_lock(&s_la_lk);
    la_entry* e = la_find(hlsl, h, stage);
    if (!e) { pthread_mutex_unlock(&s_la_lk); return 0; }
    if (e->state == LA_QUEUED) {
        e->state = LA_DEAD;          /* no worker has it: make it here */
        free(e->hlsl); e->hlsl = NULL;
        s_la_early++;
        const unsigned all = s_la_used + s_la_early;
        if (all == 1 || all % 50 == 0) la_log("use");
        pthread_mutex_unlock(&s_la_lk);
        return 0;
    }
    if (e->state == LA_BUSY) {
        const double t0 = cst_now_ms();
        pthread_override_t ov = NULL;
        if (s_la_boost) {
            const qos_class_t q = qos_class_self();
            if (q > QOS_CLASS_USER_INITIATED) ov = pthread_override_qos_class_start_np(e->owner, q, 0);
        }
        while (e->state == LA_BUSY) pthread_cond_wait(&s_la_done, &s_la_lk);
        if (ov) pthread_override_qos_class_end_np(ov);
        tw = cst_now_ms() - t0;
        s_la_waited++;
        s_la_wait_ms += tw;
        if (tw > s_la_wait_max) s_la_wait_max = tw;
    }
    id<MTLFunction> fn = e->fn ? (id<MTLFunction>)CFBridgingRelease(e->fn) : nil;
    e->fn = NULL;
    char* msl = e->msl;
    e->msl = NULL;
    const int cached = e->cached;
    e->state = LA_DEAD;
    free(e->hlsl); e->hlsl = NULL;
    if (!fn) { pthread_mutex_unlock(&s_la_lk); free(msl); return 0; }
    s_la_used++;
    const unsigned all = s_la_used + s_la_early;
    const int log = all == 1 || all % 50 == 0;
    pthread_mutex_unlock(&s_la_lk);

    /* Frame-clock time: only the wait (COMPILE_STATS msl bucket). */
    if (tw > 0.0 && cst_on()) cst_add(1, cst_now_ms() - tw, what);
    if (s_mc_on > 0) { if (cached) s_mc_hit++; else s_mc_miss++; mc_log(); }
    char name[64];
    snprintf(name, sizeof name, "%s_%016llx.hlsl", what, (unsigned long long)h);
    dump_shader(name, hlsl);
    if (msl) {
        snprintf(name, sizeof name, "%s_%016llx.msl", what, (unsigned long long)h);
        dump_shader(name, msl);
    }
    if (s_la_verify) {
        const int tr = rsx_hlsl_to_msl(hlsl, stage, s_msl, sizeof s_msl, s_log, sizeof s_log);
        pthread_mutex_lock(&s_la_lk);
        s_la_vchecked++;
        if (tr != 0 || !msl || strcmp(msl, s_msl)) {
            s_la_vdiffer++;
            fprintf(stderr, "[lookahead] verify %s %016llx: worker MSL differs\n", what,
                    (unsigned long long)h);
        }
        pthread_mutex_unlock(&s_la_lk);
    }
    free(msl);
    if (log) {
        pthread_mutex_lock(&s_la_lk);
        la_log("use");
        pthread_mutex_unlock(&s_la_lk);
    }
    *out = fn;
    return 1;
}

static id<MTLFunction> eng_function(const char* hlsl, int stage,
                                    const char* what)
{
    const u64 hash = fnv1a64(hlsl, (u32)strlen(hlsl), 1469598103934665603ull);
    for (u32 i = 0; i < s_eng_func_count; i++)
        if (s_eng_func[i].hash == hash) return s_eng_func[i].fn;
    if (s_eng_func_count >= ENG_MAX_FUNCS) return nil;

    id<MTLFunction> fn = nil;
    if (la_take(hlsl, hash, stage, what, &fn)) {
        s_eng_func[s_eng_func_count].hash = hash;
        s_eng_func[s_eng_func_count].fn   = fn;
        s_eng_func_count++;
        return fn;
    }
    char name[64];
    snprintf(name, sizeof name, "%s_%016llx.hlsl", what, (unsigned long long)hash);
    dump_shader(name, hlsl);
    double t0 = cst_on() ? cst_now_ms() : 0.0;
    const int cached = mc_on() && mc_get(hlsl, stage);
    int tr = 0;
    if (cached && !s_mc_verify) {
        memcpy(s_msl, s_mc_buf, strlen(s_mc_buf) + 1);
    } else {
        tr = rsx_hlsl_to_msl(hlsl, stage, s_msl, sizeof s_msl, s_log, sizeof s_log);
        if (tr == 0 && s_mc_on > 0) {
            if (cached) {
                s_mc_checked++;
                if (strcmp(s_mc_buf, s_msl)) {
                    s_mc_differ++;
                    fprintf(stderr, "[msl-cache] %s %016llx: file differs from a new translation\n",
                            what, (unsigned long long)hash);
                }
            } else {
                mc_put(hlsl, stage, s_msl);
            }
        }
    }
    if (s_mc_on > 0) { if (cached) s_mc_hit++; else s_mc_miss++; mc_log(); }
    if (t0 > 0.0) cst_add(0, t0, what);
    if (tr != 0) {
        fprintf(stderr, "[rsx engine/metal] %s %016llx: %s\n", what,
                (unsigned long long)hash, s_log);
    } else {
        snprintf(name, sizeof name, "%s_%016llx.msl", what, (unsigned long long)hash);
        dump_shader(name, s_msl);
        snprintf(name, sizeof name, "%s %016llx", what, (unsigned long long)hash);
        if (t0 > 0.0) t0 = cst_now_ms();
        fn = compile_guest_function(s_msl, name, stage == RSX_SHADER_STAGE_FRAGMENT);
        if (t0 > 0.0) cst_add(1, t0, what);
    }
    s_eng_func[s_eng_func_count].hash = hash;
    s_eng_func[s_eng_func_count].fn   = fn;
    s_eng_func_count++;
    return fn;
}

static u32 eng_pipeline_create(void* user, const char* vs_hlsl, const char* ps_hlsl,
                               const rsx_be_render_state* rs,
                               const rsx_vertex_layout_plan* layout,
                               u32 vertex_stride, rsx_be_format rt_fmt,
                               u32 rt_count)
{
    (void)user;
    if (!s_dev || !s_guest_shaders || !vertex_stride) return 0;
    if (!rt_count) rt_count = 1;
    if (rt_count > RSX_BE_MAX_COLOR_TARGETS) rt_count = RSX_BE_MAX_COLOR_TARGETS;
    if (s_eng_pipe_count >= ENG_MAX_PIPES) return 0;
    id<MTLFunction> vs = eng_function(vs_hlsl, RSX_SHADER_STAGE_VERTEX, "vp");
    if (!vs) return 0;
    id<MTLFunction> fs = eng_function(ps_hlsl, RSX_SHADER_STAGE_FRAGMENT, "fp");
    if (!fs) return 0;

    /* Attribute index is the layout SLOT, not the guest's ATTRn number.
     * glslang numbers an HLSL input struct's members in DECLARATION order --
     * a compact VSInput declaring ATTR0 and ATTR3 puts a3 at location 1 --
     * and spirv-cross carries those locations into [[attribute(n)]]. The two
     * agree for the all-sixteen layout, where slot is the attribute number,
     * which is why the vtable path above can index by either. */
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    for (u32 slot = 0; slot < layout->count; slot++) {
        vd.attributes[slot].format      = MTLVertexFormatFloat4;
        vd.attributes[slot].offset      = (NSUInteger)(slot * 16u);
        vd.attributes[slot].bufferIndex = MTL_VB_INDEX;
    }
    vd.layouts[MTL_VB_INDEX].stride = vertex_stride;

    MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction   = vs;
    pd.fragmentFunction = fs;
    pd.vertexDescriptor = vd;
    pd.depthAttachmentPixelFormat   = MTL_DEPTH_FORMAT;
    pd.stencilAttachmentPixelFormat = MTL_DEPTH_FORMAT;
    /* nv40 COLOR_MASK byte layout: B=[0:7] G=[8:15] R=[16:23] A=[24:31], any
     * nonzero byte turning that channel on. */
    MTLColorWriteMask wm = MTLColorWriteMaskNone;
    if ((rs->color_mask >>  0) & 0xFF) wm |= MTLColorWriteMaskBlue;
    if ((rs->color_mask >>  8) & 0xFF) wm |= MTLColorWriteMaskGreen;
    if ((rs->color_mask >> 16) & 0xFF) wm |= MTLColorWriteMaskRed;
    if ((rs->color_mask >> 24) & 0xFF) wm |= MTLColorWriteMaskAlpha;
    /* Every attachment of an MRT set takes target A's blend and colour mask,
     * as the vtable path's pso_for does with RTVFormats[1..]: a
     * zero-initialised secondary attachment writes nothing at all. The count
     * is rt_count, the set the engine resolved, and the fragment function's
     * own output count is whatever its program exports; Metal accepts either
     * side being the larger one, so the two do not have to agree. */
    /* MRT_MASKS (rs->mrt_on, rsx_draw_engine_decode_render_state): targets
     * B, C and D take their own SET_COLOR_MASK_MRT nibble (a=bit0 r g b) and
     * SET_BLEND_ENABLE_MRT bit, with target A's blend factors, as the D3D12
     * backend's v90/v91 does. */
    MTLColorWriteMask any_wm = MTLColorWriteMaskNone;
    int any_blend = 0;
    for (u32 r = 0; r < rt_count; r++) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = pd.colorAttachments[r];
        ca.pixelFormat = eng_pixel_format(rt_fmt);
        MTLColorWriteMask m = wm;
        int bl = rs->blend_enable ? 1 : 0;
        if (r > 0 && rs->mrt_on) {
            const u32 n = (rs->color_mask_mrt >> (4u * r)) & 0xFu;
            m = MTLColorWriteMaskNone;
            if (n & 1u) m |= MTLColorWriteMaskAlpha;
            if (n & 2u) m |= MTLColorWriteMaskRed;
            if (n & 4u) m |= MTLColorWriteMaskGreen;
            if (n & 8u) m |= MTLColorWriteMaskBlue;
            bl = (int)((rs->blend_enable_mrt >> r) & 1u);
        }
        ca.writeMask = m;
        any_wm |= m;
        any_blend |= bl;
        if (bl) {
            ca.blendingEnabled             = YES;
            ca.sourceRGBBlendFactor        = blend_factor_to_metal(rs->sf_rgb);
            ca.destinationRGBBlendFactor   = blend_factor_to_metal(rs->df_rgb);
            ca.sourceAlphaBlendFactor      = blend_factor_to_metal(rs->sf_a);
            ca.destinationAlphaBlendFactor = blend_factor_to_metal(rs->df_a);
            ca.rgbBlendOperation           = blend_equation_to_metal(rs->eq_rgb);
            ca.alphaBlendOperation         = blend_equation_to_metal(rs->eq_a);
        }
    }

    NSError* err = nil;
    const double pt0 = cst_on() ? cst_now_ms() : 0.0;
    id<MTLRenderPipelineState> pso =
        [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (pt0 > 0.0) cst_add(2, pt0, NULL);
    if (!pso) {
        fprintf(stderr, "[rsx engine/metal] pipeline state failed: %s\n",
                [[err localizedDescription] UTF8String]);
        return 0;
    }

    /* Depth and stencil are pipeline state in D3D12 and an encoder object in
     * Metal, so the engine's render state splits here rather than upstream. */
    MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = rs->depth_test ? gcm_compare_to_metal(rs->depth_func)
                                             : MTLCompareFunctionAlways;
    dd.depthWriteEnabled    = (rs->depth_test && rs->depth_write) ? YES : NO;
    if (rs->stencil_enable) {
        MTLStencilDescriptor* fsd = [MTLStencilDescriptor new];
        fsd.stencilCompareFunction    = gcm_compare_to_metal(rs->s_func);
        fsd.stencilFailureOperation   = gcm_stencil_op_to_metal(rs->s_fail);
        fsd.depthFailureOperation     = gcm_stencil_op_to_metal(rs->s_zfail);
        fsd.depthStencilPassOperation = gcm_stencil_op_to_metal(rs->s_zpass);
        fsd.readMask                  = rs->s_func_mask & 0xFFu;
        fsd.writeMask                 = rs->s_write_mask & 0xFFu;
        dd.frontFaceStencil = fsd;
        if (rs->stencil_two_sided) {
            MTLStencilDescriptor* bsd = [MTLStencilDescriptor new];
            bsd.stencilCompareFunction    = gcm_compare_to_metal(rs->bs_func);
            bsd.stencilFailureOperation   = gcm_stencil_op_to_metal(rs->bs_fail);
            bsd.depthFailureOperation     = gcm_stencil_op_to_metal(rs->bs_zfail);
            bsd.depthStencilPassOperation = gcm_stencil_op_to_metal(rs->bs_zpass);
            bsd.readMask                  = rs->s_func_mask & 0xFFu;
            bsd.writeMask                 = rs->s_write_mask & 0xFFu;
            dd.backFaceStencil = bsd;
        } else {
            /* Two-sided off: nv40 applies the front state to both faces. */
            dd.backFaceStencil = fsd;
        }
    }
    id<MTLDepthStencilState> ds = [s_dev newDepthStencilStateWithDescriptor:dd];
    if (!ds) return 0;

    const u32 slot = __atomic_fetch_add(&s_eng_pipe_count, 1u, __ATOMIC_RELAXED);
    s_eng_pipe[slot].pso = pso;
    s_eng_pipe[slot].ds  = ds;
    /* Depth writes need the depth test here (dd above); stencil writes need
     * the stencil test. */
    s_eng_pipe[slot].zuse   = (rs->depth_test || rs->stencil_enable) ? 1 : 0;
    s_eng_pipe[slot].cwrite = (any_wm != MTLColorWriteMaskNone) ? 1 : 0;
    s_eng_pipe[slot].blend  = any_blend ? 1 : 0;
    s_eng_pipe[slot].zwrite = (rs->depth_test && rs->depth_write) ? 1 : 0;
    s_eng_pipe[slot].fph    = fnv1a64(ps_hlsl, (u32)strlen(ps_hlsl), 1469598103934665603ull);
    s_eng_pipe[slot].vstride = vertex_stride;
    /* CULL_FACE FRONT=0x0404 BACK=0x0405 FRONT_AND_BACK=0x0408 (front here,
     * as in the D3D12 engine); FRONT_FACE CW=0x0900 CCW=0x0901. */
    s_eng_pipe[slot].cull = MTLCullModeNone;
    if (rs->cull_enable && rs->cull_face)
        s_eng_pipe[slot].cull = (rs->cull_face == 0x0404u || rs->cull_face == 0x0408u)
                                    ? MTLCullModeFront
                                    : (rs->cull_face == 0x0405u ? MTLCullModeBack
                                                                : MTLCullModeNone);
    s_eng_pipe[slot].winding = (rs->front_face == 0x0901u)
                                   ? MTLWindingCounterClockwise
                                   : MTLWindingClockwise;
    return slot + 1;
}

static void eng_pipeline_release(void* user, u32 pipeline)
{
    (void)user;
    if (pipeline && pipeline <= s_eng_pipe_count) {
        s_eng_pipe[pipeline - 1].pso = nil;
        s_eng_pipe[pipeline - 1].ds  = nil;
    }
}

/* ---- per-draw binding ---------------------------------------------------- */

static EngSw s_sw_fcb      = { "FCB_DEDUP", -2, -1 };
static EngSw s_sw_tex_same = { "ENC_TEX_SAME", -2, -1 };
static EngSw s_sw_vb_base  = { "ENC_VB_BASE", -2, -1 };
static EngSw s_sw_rec_units = { "REC_UNITS", -2, -1 };
/* ENC_UNIT_MASK (RSX trim 7): a draw's fragment unit loop visits only the
 * units the record uses (a texture or a sampler; EngRecord.umask, set by
 * eng_bind_textures) and the units this encoder has left at something other
 * than (null texture, default sampler). Every other unit resolves to exactly
 * that pair with no side effect (handle 0 notes no read), so the loop would
 * set nothing there. ENC_UNIT_MASK=0: all 16 units every time (old);
 * ENC_UNIT_MASK_PHASE=0|1; ENC_UNIT_MASK_VERIFY=1 (or ENC_VERIFY=1) resolves the
 * skipped units too and logs "N checked, M differ" (M must be 0). */
static EngSw s_sw_umask = { "ENC_UNIT_MASK", -2, -1 };
static int eng_vb_base_ok(void);

/* REC_UNITS (RSX trim 6): a draw record was a copy of the whole pending
 * record (320 bytes; memmove ~2.4% of the Mac RSX thread, the record buffer
 * a 5-10 MB write stream a frame). The texture units (160 bytes) change for
 * far fewer draws than they are copied for. A draw whose units equal the
 * last ones recorded in this record buffer and commit copies only the head
 * of the pending record and points at that earlier record's units; the
 * encoder reads the units through the pointer. The record buffer is only
 * reused after it is encoded, and every reset of it forgets the earlier
 * record (eng_rec_units_forget). s_eng_units_dirty is set by any bind that
 * changes a unit value. REC_UNITS=0: every draw copies the whole record (old
 * path); REC_UNITS_PHASE=0|1 (A/B test); REC_UNITS_VERIFY=1 compares the
 * pending units with the pointed-at ones on every head-only draw and logs
 * "N checked, M differ" (M must be 0). */
static int s_eng_units_dirty = 1;
static const EngUnits* s_eng_units_ref;     /* last full record's units, this buffer */
static void eng_rec_units_forget(void) { s_eng_units_ref = NULL; }
static int eng_rec_units_verify_on(void)
{
    static int v = -1;
    if (v < 0) { const char* e = getenv("REC_UNITS_VERIFY"); v = (e && *e) ? *e != '0' : 0; }
    return v;
}
static inline EngRecord* eng_rec_draw_fill(void)
{
    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    if (eng_sw(&s_sw_rec_units, 1) && !s_eng_units_dirty && s_eng_units_ref) {
        memcpy(r, &s_eng_pending, offsetof(EngRecord, u));
        r->units = s_eng_units_ref;
        if (__builtin_expect(eng_rec_units_verify_on(), 0)) {
            static u64 n, bad;
            ++n;
            if (memcmp(&s_eng_pending.u, s_eng_units_ref, sizeof(EngUnits)) != 0) ++bad;
            if (n >= 1024u && (n & (n - 1u)) == 0)
                fprintf(stderr, "[rsx metal] REC_UNITS_VERIFY: %llu checked, %llu differ\n",
                        (unsigned long long)n, (unsigned long long)bad);
        }
        return r;
    }
    *r = s_eng_pending;
    r->units = &r->u;
    s_eng_units_ref = &r->u;
    s_eng_units_dirty = 0;
    return r;
}

static int eng_sampler_slot(const rsx_be_sampler_desc* d)
{
    const u64 key = (u64)d->min_linear | ((u64)d->mag_linear << 1)
                  | ((u64)d->mip_linear << 2) | ((u64)d->mip_present << 3)
                  | ((u64)d->wrap_s << 4) | ((u64)d->wrap_t << 8)
                  | ((u64)d->wrap_r << 12)
                  | ((u64)(u32)(d->min_lod * 256.0f) << 16)
                  | ((u64)(u32)(d->max_lod * 256.0f) << 32);
    /* Hint table: the slot a key was last found in, checked against the key,
     * so a miss falls back to the scan (same slot either way). The scan over
     * every sampler for each bound unit of each draw was ~2% of the iPad
     * RSX thread. */
    static u16 hint[64];   /* slot + 1 */
    const u32 h = (u32)((key * 0x9E3779B97F4A7C15ull) >> 58);
    { const u32 s = hint[h];
      if (s && s - 1u < s_eng_samp_count && s_eng_samp[s - 1u].key == key) return (int)(s - 1u); }
    for (u32 i = 0; i < s_eng_samp_count; i++)
        if (s_eng_samp[i].key == key) { hint[h] = (u16)(i + 1u); return (int)i; }
    if (s_eng_samp_count >= ENG_MAX_SAMPLERS) return -1;
    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = d->min_linear ? MTLSamplerMinMagFilterLinear
                                 : MTLSamplerMinMagFilterNearest;
    sd.magFilter = d->mag_linear ? MTLSamplerMinMagFilterLinear
                                 : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = !d->mip_present ? MTLSamplerMipFilterNotMipmapped
                 : d->mip_linear   ? MTLSamplerMipFilterLinear
                                   : MTLSamplerMipFilterNearest;
    sd.lodMinClamp = d->min_lod;
    sd.lodMaxClamp = d->max_lod;
    sd.sAddressMode = gcm_wrap_to_metal(d->wrap_s);
    sd.tAddressMode = gcm_wrap_to_metal(d->wrap_t);
    sd.rAddressMode = gcm_wrap_to_metal(d->wrap_r);
    sd.borderColor  = MTLSamplerBorderColorTransparentBlack;
    id<MTLSamplerState> s = [s_dev newSamplerStateWithDescriptor:sd];
    if (!s) return -1;
    const int slot = (int)s_eng_samp_count++;
    s_eng_samp[slot].key  = key;
    s_eng_samp[slot].samp = s;
    return slot;
}

static void eng_bind_targets(void* user, const u32* surfaces, u32 count,
                             u32 depth)
{
    (void)user;
    if (count > RSX_BE_MAX_COLOR_TARGETS) count = RSX_BE_MAX_COLOR_TARGETS;
    for (u32 i = 0; i < RSX_BE_MAX_COLOR_TARGETS; i++)
        s_eng_pending.rt[i] = (i < count) ? surfaces[i] : 0;
    s_eng_pending.nrt   = count;
    s_eng_pending.depth = depth;
}

static void eng_bind_pipeline(void* user, u32 pipeline)
{ (void)user; s_eng_pending.pipeline = pipeline; }

/* The constants are the first thing a draw stages, so a full record stream
 * is submitted here: submitting later, in eng_draw, recycles the arena under
 * offsets this draw already holds. */
static void eng_bind_vs_constants(void* user, const void* data, u32 bytes)
{
    (void)user;
    (void)eng_rec_room();
    eng_stage_flush_point();
    if (!eng_stage_copy(data, bytes, &s_eng_pending.vs_cb_off)) bytes = 0;
    s_eng_pending.vs_cb_bytes = bytes;
}

/* VCB_DEDUP (rsx_d3d12_backend.c:7392): a draw whose transform constants
 * and epilogue equal the last block staged in this commit binds that block
 * again. Every constant change bumps a_gen (a rewrite of the same value
 * does not); a commit forgets the block, since it recycles the arena. ~13k draws a frame each staged 8 KB, most of a
 * frame's staging. VCB_DEDUP=0 stages every draw's block, as before. */
/* VCB_PARTIAL (rsx_d3d12_backend.c:7433): with a_use, only the entries the
 * shader reads are copied, run by run; the rest of the slot keeps whatever
 * the arena held, which nothing reads. Mac profile: the full 8 KB copy per
 * draw was ~6.5% of the RSX thread. The staged block remembers which entries
 * it holds, and a dedup hit needs them to cover this draw's.
 * PS3RECOMP_METAL_VCB_POISON=1 fills the skipped entries with NaN, so a
 * shader reading one shows up as broken geometry (a check, not for play). */
static u32 s_eng_vcb_have[16];
static void eng_vcb_copy_used(u8* dst, const u8* src, u32 n, const u32* use)
{
    static int poison = -1;
    if (poison < 0) {
        const char* e = getenv("PS3RECOMP_METAL_VCB_POISON");
        poison = (e && *e && *e != '0') ? 1 : 0;
    }
    if (poison) memset(dst, 0xFF, (size_t)n * 16u);
    u32 i = 0;
    while (i < n) {
        const u32 w = use[i >> 5] >> (i & 31u);
        if (!w) { i = (i | 31u) + 1u; continue; }
        i += (u32)__builtin_ctz(w);
        u32 j = i + 1u;
        while (j < n) {
            const u32 z = ~use[j >> 5] >> (j & 31u);
            if (z) { j += (u32)__builtin_ctz(z); break; }
            j = (j | 31u) + 1u;
        }
        if (j > n) j = n;
        memcpy(dst + (size_t)i * 16u, src + (size_t)i * 16u, (size_t)(j - i) * 16u);
        i = j;
    }
}

static void eng_bind_vs_constants_split(void* user, const void* a, u32 a_bytes,
                                        const void* b, u32 b_bytes, u64 a_gen,
                                        const u32* a_use)
{
    (void)user;
    static int dedup = -1;
    if (dedup < 0) {
        const char* e = getenv("VCB_DEDUP");
        dedup = (e && *e == '0') ? 0 : 1;
    }
    if (a_bytes > 512u * 16u || (a_bytes & 15u)) a_use = NULL;
    (void)eng_rec_room();
    eng_stage_flush_point();
    u32 off = 0, bytes = a_bytes + b_bytes;
    if (dedup && s_eng_vcb_valid && a_gen == s_eng_vcb_gen &&
        bytes == s_eng_vcb_bytes && b_bytes == s_eng_vcb_tail_bytes &&
        !memcmp(b, s_eng_vcb_tail, b_bytes)) {
        int covered = 1;
        for (u32 k = 0; k < 16u && covered; k++)
            if ((a_use ? a_use[k] : 0xFFFFFFFFu) & ~s_eng_vcb_have[k]) covered = 0;
        if (covered) {
            s_eng_pending.vs_cb_off = s_eng_vcb_off;
            s_eng_pending.vs_cb_bytes = bytes;
            return;
        }
    }
    if (bytes && eng_stage_reserve(bytes, &off)) {
        if (a_use) {
            eng_vcb_copy_used(s_eng_stage + off, (const u8*)a, a_bytes / 16u, a_use);
            memcpy(s_eng_vcb_have, a_use, sizeof s_eng_vcb_have);
        } else {
            memcpy(s_eng_stage + off, a, a_bytes);
            memset(s_eng_vcb_have, 0xFF, sizeof s_eng_vcb_have);
        }
        memcpy(s_eng_stage + off + a_bytes, b, b_bytes);
        s_eng_vcb_valid = b_bytes <= sizeof s_eng_vcb_tail;
        s_eng_vcb_gen = a_gen;
        s_eng_vcb_off = off;
        s_eng_vcb_bytes = bytes;
        s_eng_vcb_tail_bytes = b_bytes;
        if (s_eng_vcb_valid) memcpy(s_eng_vcb_tail, b, b_bytes);
    } else {
        bytes = 0;
    }
    s_eng_pending.vs_cb_off = off;
    s_eng_pending.vs_cb_bytes = bytes;
}

/* FCB_DEDUP (RSX trim 3): a draw whose fragment constant block (constants +
 * fp_alpha) has the same bytes as the last block staged in this commit binds
 * that block again: no copy, and the encoder keeps the bound offset (no
 * setFragmentBufferOffset). The compare reads the staged bytes themselves.
 * A commit forgets the block, as for VCB_DEDUP. FCB_DEDUP=0: stage every
 * draw's block (old path). */
static void eng_bind_ps_constants(void* user, const void* data, u32 bytes)
{
    (void)user;
    (void)eng_rec_room();
    if (bytes && s_eng_fcb_valid && bytes == s_eng_fcb_bytes && s_eng_stage &&
        eng_sw(&s_sw_fcb, 1) && !memcmp(s_eng_stage + s_eng_fcb_off, data, bytes)) {
        s_eng_pending.ps_cb_off   = s_eng_fcb_off;
        s_eng_pending.ps_cb_bytes = bytes;
        return;
    }
    if (!eng_stage_copy(data, bytes, &s_eng_pending.ps_cb_off)) bytes = 0;
    s_eng_pending.ps_cb_bytes = bytes;
    s_eng_fcb_valid = bytes != 0;
    s_eng_fcb_off   = s_eng_pending.ps_cb_off;
    s_eng_fcb_bytes = bytes;
}

/* BIND_TEX_SAME (RSX trim 7): the engine passes the same mask, handles and
 * sampler descriptions as on the last call (consecutive draws of one
 * material), so the unit loop would write the values already pending: the
 * sampler slot of a description never changes once made (the table only
 * grows; a description is added once). Not taken after a call where a used
 * unit got no sampler slot (-1, table full), or after the engine's teardown.
 * BIND_TEX_SAME=0: the loop every call (old); _PHASE; BIND_TEX_SAME_VERIFY=1
 * runs the loop on every skip and compares. */
static EngSw s_sw_btex = { "BIND_TEX_SAME", -2, -1 };
static void eng_bind_textures(void* user, const u32* textures,
                              const rsx_be_sampler_desc* samplers, u32 mask)
{
    (void)user;
    EngUnits* pu = &s_eng_pending.u;
    const int memo = eng_sw(&s_sw_btex, 1);
    if (memo && s_btm.valid && s_btm.mask == mask &&
        !memcmp(s_btm.tex, textures, sizeof s_btm.tex) &&
        !memcmp(s_btm.samp, samplers, sizeof s_btm.samp)) {
        static int vf = -1;
        if (__builtin_expect(vf < 0, 0)) {
            const char* e = getenv("BIND_TEX_SAME_VERIFY"); vf = (e && *e) ? *e != '0' : 0;
        }
        if (__builtin_expect(vf, 0)) {
            static u64 n, bad;
            int d = 0; u32 used = 0;
            for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
                const u32 t = ((mask >> u) & 1u) ? textures[u] : 0;
                const int sl = ((mask >> u) & 1u) ? eng_sampler_slot(&samplers[u]) : -1;
                d |= pu->tex[u] != t || pu->samp[u] != sl;
                used |= (u32)(t != 0 || sl >= 0) << u;
            }
            d |= s_eng_pending.umask != (u16)used;
            ++n; if (d) ++bad;
            if (n >= 1024u && (n & (n - 1u)) == 0)
                fprintf(stderr, "[rsx metal] BIND_TEX_SAME_VERIFY: %llu checked, %llu differ\n",
                        (unsigned long long)n, (unsigned long long)bad);
        }
        return;
    }
    u32 diff = 0, used = 0;
    int nok = 0;
    for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
        const u32 t = ((mask >> u) & 1u) ? textures[u] : 0;
        const int sl = ((mask >> u) & 1u) ? eng_sampler_slot(&samplers[u]) : -1;
        nok |= ((mask >> u) & 1u) && sl < 0;
        diff |= (pu->tex[u] ^ t) | (u32)(pu->samp[u] ^ sl);
        used |= (u32)(t != 0 || sl >= 0) << u;
        if (__builtin_expect(s_gtv_pending != 0, 0)) eng_gtv_bind(t);
        pu->tex[u]  = t;
        pu->samp[u] = sl;
    }
    s_eng_pending.umask = (u16)used;
    if (diff) s_eng_units_dirty = 1;
    if (memo) {
        s_btm.valid = !nok;
        s_btm.mask = mask;
        memcpy(s_btm.tex, textures, sizeof s_btm.tex);
        memcpy(s_btm.samp, samplers, sizeof s_btm.samp);
    } else {
        s_btm.valid = 0;
    }
}

static void eng_bind_vertex_textures(void* user, const u32* textures,
                                     const rsx_be_sampler_desc* samplers, u32 mask)
{
    (void)user;
    EngUnits* pu = &s_eng_pending.u;
    u32 diff = 0;
    for (u32 u = 0; u < RSX_BE_MAX_VERTEX_TEXTURES; u++) {
        const u32 t = ((mask >> u) & 1u) ? textures[u] : 0;
        const int sl = ((mask >> u) & 1u) ? eng_sampler_slot(&samplers[u]) : -1;
        diff |= (pu->vtex[u] ^ t) | (u32)(pu->vsamp[u] ^ sl);
        if (__builtin_expect(s_gtv_pending != 0, 0)) eng_gtv_bind(t);
        pu->vtex[u]  = t;
        pu->vsamp[u] = sl;
    }
    if (diff) s_eng_units_dirty = 1;
}

static void eng_set_viewport(void* user, float x, float y, float w, float h)
{
    (void)user;
    s_eng_pending.vp[0] = x; s_eng_pending.vp[1] = y;
    s_eng_pending.vp[2] = w; s_eng_pending.vp[3] = h;
}

static void eng_set_scissor(void* user, u32 x, u32 y, u32 w, u32 h)
{
    (void)user;
    s_eng_pending.sc[0] = x; s_eng_pending.sc[1] = y;
    s_eng_pending.sc[2] = w; s_eng_pending.sc[3] = h;
}

static void eng_set_stencil_ref(void* user, u32 ref)
{ (void)user; s_eng_pending.stencil_ref = ref; }

static void eng_draw(void* user, rsx_topology topology, const void* vertices,
                     u32 vertex_count, u32 stride, const u32* indices,
                     u32 index_count)
{
    (void)user;
    if (!vertex_count || !stride) return;
    if (!eng_rec_room()) { s_eng_dropped++; return; }
    u32 vb_off = 0, ib_off = 0;
    if (eng_sw(&s_sw_vb_base, 1) && eng_vb_base_ok()) {
        /* ENC_VB_BASE: start the vertices on a multiple of the stride, so
         * every staged draw binds the stage at offset 0 (up to one stride of
         * padding per draw). Only the layout of the stage changes. */
        if (!eng_stage_reserve(vertex_count * stride + stride, &vb_off)) return;
        vb_off += (stride - vb_off % stride) % stride;
        memcpy(s_eng_stage + vb_off, vertices, (size_t)vertex_count * stride);
    } else if (!eng_stage_copy(vertices, vertex_count * stride, &vb_off)) return;
    if (indices && index_count &&
        !eng_stage_copy(indices, index_count * (u32)sizeof(u32), &ib_off))
        return;

    EngRecord* r = eng_rec_draw_fill();
    r->kind         = ENG_REC_DRAW;
    r->topology     = topo_to_metal(topology);
    r->vb_off       = vb_off;
    r->stride       = stride;
    r->vertex_count = vertex_count;
    r->ib_off       = ib_off;
    r->index_count  = indices ? index_count : 0;
    r->arena        = 0;
}

static void* eng_arena_create(void* user, u64 bytes)
{
    (void)user;
    if (!s_dev || !bytes || bytes > 0xFFFFFFF0ull || bytes > [s_dev maxBufferLength])
        return NULL;
    if (!s_eng_arena) {
        s_eng_arena = [s_dev newBufferWithLength:(NSUInteger)bytes
                                         options:MTLResourceStorageModeShared];
        if (!s_eng_arena) return NULL;
        s_eng_arena.label = @"geometry memo";
        s_eng_arena_size = bytes;
    }
    return s_eng_arena_size == bytes ? [s_eng_arena contents] : NULL;
}

/* The engine is about to overwrite ring positions below `below`. */
static int eng_arena_retire(void* user, u64 below)
{
    (void)user;
    if (s_eng_rec_minpos < below) return 0;     /* the batch not yet committed reads one */
    const u32 done = atomic_load_explicit(&s_eng_done_serial, memory_order_acquire);
    if (s_enc_on) {     /* the flight table is filled at the handoff */
        u32 wait_serial = 0;
        for (u32 i = 0; i < ENG_FLIGHT; i++) {
            const u32 sn = s_eng_flight_serial[i];
            if (!sn || sn <= done || sn >= s_eng_serial) continue;
            if (s_eng_flight_minpos[i] < below && sn > wait_serial) wait_serial = sn;
        }
        if (wait_serial) {
            static u32 m;
            if (m++ < 3)
                fprintf(stderr, "[rsx engine/metal] geometry memo wraps onto frame %u: waiting\n",
                        wait_serial);
            eng_wait_done_k(wait_serial, ENC_W_MEMO);
        }
        return 1;
    }
    id<MTLCommandBuffer> wait = nil;
    u32 wait_serial = 0;
    for (u32 i = 0; i < ENG_FLIGHT; i++) {
        const u32 sn = s_eng_flight_serial[i];
        if (!s_eng_flight_cb[i] || sn <= done || sn >= s_eng_serial) continue;
        if (s_eng_flight_minpos[i] < below && sn > wait_serial) {
            wait = s_eng_flight_cb[i]; wait_serial = sn;
        }
    }
    if (wait) {         /* commits finish in order: the newest one covers the rest */
        static u32 n;
        if (n++ < 3)
            fprintf(stderr, "[rsx engine/metal] geometry memo wraps onto frame %u: waiting\n",
                    wait_serial);
        [wait waitUntilCompleted];
    }
    return 1;
}

static void eng_draw_arena(void* user, rsx_topology topology, u64 vb_pos, u32 vertex_count,
                           u32 stride, u64 ib_pos, u32 index_count)
{
    (void)user;
    if (!vertex_count || !stride || !s_eng_arena) return;
    if (!eng_rec_room()) { s_eng_dropped++; return; }
    EngRecord* r = eng_rec_draw_fill();
    r->kind         = ENG_REC_DRAW;
    r->topology     = topo_to_metal(topology);
    r->vb_off       = (u32)(vb_pos % s_eng_arena_size);
    r->stride       = stride;
    r->vertex_count = vertex_count;
    r->ib_off       = index_count ? (u32)(ib_pos % s_eng_arena_size) : 0;
    r->index_count  = index_count;
    r->arena        = 1;
    if (vb_pos < s_eng_rec_minpos) s_eng_rec_minpos = vb_pos;
}

static void eng_clear_color(void* user, u32 surface, const float rgba[4])
{
    (void)user;
    /* The debug hook reports the last colour the guest asked for whether or
     * not the record stream had room for the clear. */
    s_clear_argb = ((u32)(rgba[3] * 255.0f + 0.5f) << 24) |
                   ((u32)(rgba[0] * 255.0f + 0.5f) << 16) |
                   ((u32)(rgba[1] * 255.0f + 0.5f) <<  8) |
                    (u32)(rgba[2] * 255.0f + 0.5f);
    if (!eng_rec_room()) { s_eng_dropped++; return; }
    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    memset(r, 0, sizeof *r);
    r->kind  = ENG_REC_CLEAR_COLOR;
    r->rt[0] = surface;
    r->nrt   = 1;
    memcpy(r->clear_rgba, rgba, sizeof r->clear_rgba);
}

static void eng_clear_depth_stencil(void* user, u32 depth, u32 flags,
                                    float depth_value, u8 stencil)
{
    (void)user;
    if (!eng_rec_room()) { s_eng_dropped++; return; }
    EngRecord* r = &s_eng_rec[s_eng_rec_count++];
    memset(r, 0, sizeof *r);
    r->kind = ENG_REC_CLEAR_DS;
    r->depth = depth;
    r->clear_flags = flags;
    r->clear_depth = depth_value;
    r->clear_stencil = stencil;
}

/* ---- replay -------------------------------------------------------------- */

/* What the current encoder already has bound. A draw used to set all of it
 * again -- 16 textures and 16 samplers even when unused, ~45 calls -- and a
 * gameplay frame has thousands of draws. Reset with every new encoder. */
typedef struct {
    const void* pso; const void* ds; int ds_set;
    int cull, wind;
    u32 sref; int sref_set;
    MTLViewport vp; int vp_set;
    MTLScissorRect sc; int sc_set;
    int vb_set, vcb_set, fcb_set;
    u32 vb_off, vcb_off, fcb_off;
    const void* vb_buf;         /* the stage, or s_eng_arena for a memo hit */
    const void* ftex[RSX_BE_MAX_TEXTURES];
    const void* fsamp[RSX_BE_MAX_TEXTURES];
    const void* vtex[RSX_BE_MAX_VERTEX_TEXTURES];
    const void* vsamp[RSX_BE_MAX_VERTEX_TEXTURES];
    const EngRecord* last;      /* ENC_TEX_SAME: the last record whose units were set */
    int tex_same, vb_base;      /* the switches, fixed for the whole encoder */
    int umask_on, umask_verify; /* ENC_UNIT_MASK, fixed for the whole encoder */
    u32 fnd;                    /* ENC_UNIT_MASK: fragment units not at (null texture, default sampler) */
} EngEncState;

/* ENC_TEX_SAME (RSX trim 3): the record's units (tex, samp, vtex, vsamp,
 * contiguous) equal those of the last draw of this encoder, so the 20-unit
 * resolve-and-compare loop would set nothing and note nothing new (same
 * handles, same commit serial). ENC_TEX_SAME=0: run the loop every draw.
 * ENC_VB_BASE (RSX trim 3): the vertex buffer is bound at vb_off % stride and
 * the draw starts at vertex vb_off / stride (baseVertex for an indexed draw),
 * so the bound offset rarely moves: the same bytes are fetched without a
 * setVertexBufferOffset per draw. eng_draw also starts staged vertices on a
 * multiple of the stride, so every staged draw binds offset 0 (memo hits keep
 * their arena offsets). ENC_VB_BASE=0: offset per draw, no padding. */
static int eng_vb_base_ok(void)
{
    static int ok = -1;
    if (ok < 0) ok = [s_dev supportsFamily:MTLGPUFamilyApple3] ||
                     [s_dev supportsFamily:MTLGPUFamilyMetal3];
    return ok;
}

/* ENC_VERIFY=1 (test, slow-ish): each draw whose unit loop ENC_TEX_SAME skips
 * resolves its 20 units anyway and counts any that differ from what is bound;
 * each ENC_VB_BASE draw checks the pipeline's vertex stride is the record's
 * (baseVertex x stride must land on vb_off). Logs "N checked, M differ" at
 * 1k, 2k, 4k ... draws; M must be 0. */
static int eng_enc_verify_on(void)
{
    static int v = -1;
    if (v < 0) { const char* e = getenv("ENC_VERIFY"); v = (e && *e) ? *e != '0' : 0; }
    return v;
}
static void eng_enc_verify_note(const char* what, u64* checked, u64* differ, int bad)
{
    ++*checked;
    if (bad) ++*differ;
    if (*checked >= 1024u && (*checked & (*checked - 1u)) == 0)
        fprintf(stderr, "[rsx metal] ENC_VERIFY %s: %llu checked, %llu differ\n", what,
                (unsigned long long)*checked, (unsigned long long)*differ);
}

static void eng_enc_state_reset(EngEncState* st)
{
    memset(st, 0, sizeof *st);
    st->cull = st->wind = -1;
    st->tex_same = eng_sw(&s_sw_tex_same, 1);
    st->vb_base  = eng_sw(&s_sw_vb_base, 1) && eng_vb_base_ok();
    st->umask_on = eng_sw(&s_sw_umask, 1);
    static int uv = -1;
    if (uv < 0) { const char* e = getenv("ENC_UNIT_MASK_VERIFY"); uv = (e && *e) ? *e != '0' : 0; }
    st->umask_verify = uv || eng_enc_verify_on();
    st->fnd = (1u << RSX_BE_MAX_TEXTURES) - 1u;   /* nothing bound yet */
}

/* eng_obj_enc without ARC traffic, for eng_encode_draw. */
static inline const void* eng_obj_enc_raw(u32 handle)
{
    if (!handle || handle > __atomic_load_n(&s_eng_obj_count, __ATOMIC_RELAXED)) return NULL;
    eng_note_read(handle);
    return (__bridge const void*)s_eng_obj[handle - 1];
}

/* Every object here is unretained: the object, sampler and pipeline tables
 * and the caller own them for the whole encode, and the encoder retains what
 * it is given. Strong locals cost a retain and a release per texture and
 * sampler slot per draw -- ~80 atomic calls a draw, ~5-7% of the iPad RSX
 * thread -- even when the state filter then sets nothing. */
/* RT_FRESH_STATS: a draw binds a colour target (or a view of one) nothing has written yet. */
static void eng_rtf_draw(const EngRecord* r)
{
    const u32 n = __atomic_load_n(&s_eng_obj_count, __ATOMIC_RELAXED);
    for (u32 u = 0; u < RSX_BE_MAX_TEXTURES + RSX_BE_MAX_VERTEX_TEXTURES; u++) {
        u32 h = u < RSX_BE_MAX_TEXTURES ? eng_rec_u(r)->tex[u]
                                        : eng_rec_u(r)->vtex[u - RSX_BE_MAX_TEXTURES];
        if (!h || h > n) continue;
        if (s_eng_view_parent[h - 1]) h = s_eng_view_parent[h - 1];
        if (s_eng_obj_fresh[h - 1]) s_rtf_samp[s_eng_obj_fresh[h - 1]]++;
    }
}

static void eng_encode_draw(__unsafe_unretained id<MTLRenderCommandEncoder> enc,
                            const EngRecord* r,
                            __unsafe_unretained id<MTLBuffer> stage, EngEncState* st)
{
    if (__builtin_expect(s_rt_fresh_stats > 0, 0)) eng_rtf_draw(r);
    if (!r->pipeline || r->pipeline > __atomic_load_n(&s_eng_pipe_count, __ATOMIC_RELAXED)) return;
    const EngPipeline* p = &s_eng_pipe[r->pipeline - 1];
    if (!p->pso) return;
    const void* pso = (__bridge const void*)p->pso;
    if (st->pso != pso) { [enc setRenderPipelineState:p->pso]; st->pso = pso; }
    const void* ds = (__bridge const void*)p->ds;
    if (!st->ds_set || st->ds != ds) {
        [enc setDepthStencilState:p->ds]; st->ds = ds; st->ds_set = 1;
    }
    if (st->cull != (int)p->cull) { [enc setCullMode:p->cull]; st->cull = (int)p->cull; }
    if (st->wind != (int)p->winding) {
        [enc setFrontFacingWinding:p->winding]; st->wind = (int)p->winding;
    }
    if (!st->sref_set || st->sref != r->stencil_ref) {
        [enc setStencilReferenceValue:r->stencil_ref];
        st->sref = r->stencil_ref; st->sref_set = 1;
    }
    MTLViewport vp = { r->vp[0], r->vp[1], r->vp[2], r->vp[3], 0.0, 1.0 };
    if (!st->vp_set || memcmp(&st->vp, &vp, sizeof vp) != 0) {
        [enc setViewport:vp]; st->vp = vp; st->vp_set = 1;
    }
    if (r->sc[2] && r->sc[3]) {
        MTLScissorRect sc = { r->sc[0], r->sc[1], r->sc[2], r->sc[3] };
        if (!st->sc_set || memcmp(&st->sc, &sc, sizeof sc) != 0) {
            [enc setScissorRect:sc]; st->sc = sc; st->sc_set = 1;
        }
    }
    /* One staging buffer per encoder: bind it once, then move the offset.
     * Memo hits read the memo's own buffer instead. */
    __unsafe_unretained id<MTLBuffer> vbuf = r->arena ? s_eng_arena : stage;
    const void* vbp = (__bridge const void*)vbuf;
    u32 vb_bind = r->vb_off, vb_first = 0;
    if (st->vb_base) {
        vb_first = r->vb_off / r->stride;
        vb_bind  = r->vb_off - vb_first * r->stride;
        if (__builtin_expect(eng_enc_verify_on(), 0)) {
            static u64 n, bad;
            eng_enc_verify_note("ENC_VB_BASE", &n, &bad,
                                p->vstride != r->stride || vb_bind + vb_first * r->stride != r->vb_off);
        }
    }
    if (!st->vb_set || st->vb_buf != vbp) {
        [enc setVertexBuffer:vbuf offset:vb_bind atIndex:MTL_VB_INDEX];
        st->vb_set = 1; st->vb_off = vb_bind; st->vb_buf = vbp;
    } else if (st->vb_off != vb_bind) {
        [enc setVertexBufferOffset:vb_bind atIndex:MTL_VB_INDEX];
        st->vb_off = vb_bind;
    }
    if (r->vs_cb_bytes) {
        if (!st->vcb_set) {
            [enc setVertexBuffer:stage offset:r->vs_cb_off atIndex:0];
            st->vcb_set = 1; st->vcb_off = r->vs_cb_off;
        } else if (st->vcb_off != r->vs_cb_off) {
            [enc setVertexBufferOffset:r->vs_cb_off atIndex:0];
            st->vcb_off = r->vs_cb_off;
        }
    }
    if (r->ps_cb_bytes) {
        if (!st->fcb_set) {
            [enc setFragmentBuffer:stage offset:r->ps_cb_off atIndex:1];
            st->fcb_set = 1; st->fcb_off = r->ps_cb_off;
        } else if (st->fcb_off != r->ps_cb_off) {
            [enc setFragmentBufferOffset:r->ps_cb_off atIndex:1];
            st->fcb_off = r->ps_cb_off;
        }
    }
    /* Units shared through REC_UNITS are one block: equal without a compare. */
    const EngUnits* ru = eng_rec_u(r);
    const EngUnits* lu = st->last ? eng_rec_u(st->last) : NULL;
    if (!st->tex_same || !lu ||
        (lu != ru && memcmp(lu, ru, sizeof *ru) != 0)) {
    if (st->umask_on) {
        const void* const np = (__bridge const void*)s_null_tex;
        const void* const dp = (__bridge const void*)s_default_sampler;
        u32 m = (u32)r->umask | st->fnd, nd = 0;
        if (__builtin_expect(st->umask_verify, 0)) {
            static u64 n, bad;
            int d = 0;
            for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
                if ((m >> u) & 1u) continue;
                const void* tp = eng_obj_enc_raw(ru->tex[u]);
                if (!tp) tp = np;
                const void* sp = (__bridge const void*)(ru->samp[u] >= 0 ? s_eng_samp[ru->samp[u]].samp
                                                                         : s_default_sampler);
                d |= st->ftex[u] != tp || st->fsamp[u] != sp;
            }
            eng_enc_verify_note("ENC_UNIT_MASK", &n, &bad, d);
        }
        while (m) {
            const u32 u = (u32)__builtin_ctz(m);
            m &= m - 1u;
            const void* tp = eng_obj_enc_raw(ru->tex[u]);
            if (!tp) tp = np;
            if (st->ftex[u] != tp) {
                [enc setFragmentTexture:(__bridge id<MTLTexture>)tp atIndex:(NSUInteger)u];
                st->ftex[u] = tp;
            }
            __unsafe_unretained id<MTLSamplerState> sm =
                ru->samp[u] >= 0 ? s_eng_samp[ru->samp[u]].samp : s_default_sampler;
            const void* sp = (__bridge const void*)sm;
            if (st->fsamp[u] != sp) {
                [enc setFragmentSamplerState:sm atIndex:(NSUInteger)u]; st->fsamp[u] = sp;
            }
            nd |= (u32)(tp != np || sp != dp) << u;
        }
        st->fnd = nd;
    } else
    for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
        const void* tp = eng_obj_enc_raw(ru->tex[u]);
        if (!tp) tp = (__bridge const void*)s_null_tex;
        if (st->ftex[u] != tp) {
            [enc setFragmentTexture:(__bridge id<MTLTexture>)tp atIndex:(NSUInteger)u];
            st->ftex[u] = tp;
        }
        __unsafe_unretained id<MTLSamplerState> sm =
            ru->samp[u] >= 0 ? s_eng_samp[ru->samp[u]].samp : s_default_sampler;
        const void* sp = (__bridge const void*)sm;
        if (st->fsamp[u] != sp) {
            [enc setFragmentSamplerState:sm atIndex:(NSUInteger)u]; st->fsamp[u] = sp;
        }
    }
    for (u32 u = 0; u < RSX_BE_MAX_VERTEX_TEXTURES; u++) {
        const void* tp = eng_obj_enc_raw(ru->vtex[u]);
        if (!tp) tp = (__bridge const void*)s_null_tex;
        if (st->vtex[u] != tp) {
            [enc setVertexTexture:(__bridge id<MTLTexture>)tp atIndex:MTL_VTEX_INDEX(u)];
            st->vtex[u] = tp;
        }
        __unsafe_unretained id<MTLSamplerState> sm =
            ru->vsamp[u] >= 0 ? s_eng_samp[ru->vsamp[u]].samp : s_default_sampler;
        const void* sp = (__bridge const void*)sm;
        if (st->vsamp[u] != sp) {
            [enc setVertexSamplerState:sm atIndex:MTL_VSAMP_INDEX(u)]; st->vsamp[u] = sp;
        }
    }
    } else if (__builtin_expect(eng_enc_verify_on(), 0)) {
        static u64 n, bad;
        int d = 0;
        for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
            const void* tp = eng_obj_enc_raw(ru->tex[u]);
            if (!tp) tp = (__bridge const void*)s_null_tex;
            const void* sp = (__bridge const void*)(ru->samp[u] >= 0 ? s_eng_samp[ru->samp[u]].samp
                                                                     : s_default_sampler);
            d |= st->ftex[u] != tp || st->fsamp[u] != sp;
        }
        for (u32 u = 0; u < RSX_BE_MAX_VERTEX_TEXTURES; u++) {
            const void* tp = eng_obj_enc_raw(ru->vtex[u]);
            if (!tp) tp = (__bridge const void*)s_null_tex;
            const void* sp = (__bridge const void*)(ru->vsamp[u] >= 0 ? s_eng_samp[ru->vsamp[u]].samp
                                                                      : s_default_sampler);
            d |= st->vtex[u] != tp || st->vsamp[u] != sp;
        }
        eng_enc_verify_note("ENC_TEX_SAME", &n, &bad, d);
    }
    st->last = r;
    /* An indexed draw is really indexed here: the index buffer is what keeps a
     * strip's shared vertices from being fetched and uploaded per triangle.
     * Only a rebuilt triangle list is ever indexed; points and lines arrive as
     * the guest issued them. */
    if (r->index_count && vb_first)
        [enc drawIndexedPrimitives:r->topology
                        indexCount:r->index_count
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:vbuf
                 indexBufferOffset:r->ib_off
                     instanceCount:1
                        baseVertex:(NSInteger)vb_first
                      baseInstance:0];
    else if (r->index_count)
        [enc drawIndexedPrimitives:r->topology
                        indexCount:r->index_count
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:vbuf
                 indexBufferOffset:r->ib_off];
    else
        [enc drawPrimitives:r->topology
                vertexStart:vb_first vertexCount:r->vertex_count];
}

/* Is this record aimed at exactly these colour attachments, in this order? */
static int eng_record_targets_are(const EngRecord* r, const u32* rt, u32 nrt)
{
    if (r->nrt != nrt) return 0;
    for (u32 k = 0; k < nrt; k++) if (r->rt[k] != rt[k]) return 0;
    return 1;
}

/* One pass per contiguous run of draws against the same attachments, with any
 * clears immediately ahead of it folded into its load actions. A clear whose
 * targets the following draw does not share becomes a pass of its own, which
 * is what keeps a mid-frame clear ordered against the draws around it. */
/* PS3RECOMP_METAL_PASS_TRIM (Apple GPUs; default on, 0 = off): an attachment that no draw of
 * the pass touches -- depth/stencil with every draw's depth and stencil
 * tests off, colour with every draw's write mask empty -- and that the pass
 * does not clear is swapped for a memoryless stand-in of the same format and
 * size. The real surface is then neither loaded into tile memory nor stored
 * back: it keeps exactly what it held, as it would have after a load and an
 * unchanged store. Pipelines see the same formats. iPhone 16 Pro at
 * thermal "Serious": +0.83 +- 0.18 flips/s (+2.9%); Mac: -31% load/store.
 * PS3RECOMP_METAL_PASS_TRIM_PHASE=0|1 (A/B test only): on only in PS3_AB
 * phases of that parity. */
extern volatile int g_ab_phase;
static int eng_pass_trim_on(void)
{
    static int on = -2, ph = -1;
    if (__builtin_expect(on == -2, 0)) {
        const char* e = getenv("PS3RECOMP_METAL_PASS_TRIM");
        const char* p = getenv("PS3RECOMP_METAL_PASS_TRIM_PHASE");
        ph = (p && (*p == '0' || *p == '1')) ? *p - '0' : -1;
        on = (ph >= 0 || !(e && *e == '0')) ? 1 : 0;   /* default on (iPhone: +2.9% flips/s) */
        if (on && ![s_dev supportsFamily:MTLGPUFamilyApple1]) on = 0;
        if (on) fprintf(stderr, "[rsx metal] PASS_TRIM: untouched attachments memoryless%s\n",
                        ph >= 0 ? (ph ? " (odd A/B phases)" : " (even A/B phases)") : "");
    }
    return on && (ph < 0 || (g_ab_phase & 1) == ph);
}
/* A memoryless render target of that shape, kept for reuse (encoding thread
 * only: the RSX thread, or the ENC_THREAD encoder). */
static id<MTLTexture> eng_memoryless(MTLPixelFormat fmt, NSUInteger w, NSUInteger h)
{
    enum { N = 16 };
    static struct { MTLPixelFormat fmt; NSUInteger w, h; id<MTLTexture> t; } c[N];
    static u32 n, next;
    for (u32 k = 0; k < n; k++)
        if (c[k].fmt == fmt && c[k].w == w && c[k].h == h) return c[k].t;
    MTLTextureDescriptor* d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    if (@available(macOS 11.0, iOS 10.0, *)) d.storageMode = MTLStorageModeMemoryless;
    else return nil;
    id<MTLTexture> t = [s_dev newTextureWithDescriptor:d];
    if (!t) return nil;
    const u32 k = (n < N) ? n++ : (next++ % N);
    c[k].fmt = fmt; c[k].w = w; c[k].h = h; c[k].t = t;
    return t;
}

/* PS3RECOMP_METAL_PASS_DUMP=<sec> (Apple port, debug; default off): from
 * the first commit <sec> s after the first one, log every pass of the next
 * PS3RECOMP_METAL_PASS_DUMP_N (default 4) commits to stderr as "[pass]"
 * lines -- targets (handle:Metal pixel format:size), clears, draw count,
 * what the draws do to colour and depth, their fragment programs and the
 * textures they sample. Used to map passes to effects (shadow maps, bloom,
 * blur, particles). Nothing else changes. */
static int s_pd_left = -1;
static double s_pd_at;
static u32 s_pd_commit;
static int eng_pass_dump_begin(u32 count)
{
    if (s_pd_left == -1) {
        const char* e = getenv("PS3RECOMP_METAL_PASS_DUMP");
        const char* n = getenv("PS3RECOMP_METAL_PASS_DUMP_N");
        s_pd_at = (e && *e) ? atof(e) : -1.0;
        s_pd_left = (s_pd_at >= 0.0) ? ((n && *n) ? atoi(n) : 4) : 0;
    }
    if (s_pd_left <= 0) return 0;
    static double t0;
    struct timespec ts;
    ps3_host_mono_ts(&ts);
    const double now = (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
    if (t0 == 0.0) t0 = now;
    if (now - t0 < s_pd_at) return 0;
    s_pd_left--;
    s_pd_commit++;
    fprintf(stderr, "[pass] c=%u begin recs=%u t=%.1f\n", s_pd_commit, count, now - t0);
    return 1;
}
static void eng_pd_tex(char* b, size_t cap, size_t* o, u32 h)
{
    if (*o >= cap) return;
    id<MTLTexture> t = eng_obj_enc(h);
    int w = t ? snprintf(b + *o, cap - *o, " %u:%u:%ux%u", h, (unsigned)[t pixelFormat],
                         (unsigned)[t width], (unsigned)[t height])
              : snprintf(b + *o, cap - *o, " %u:-", h);
    if (w > 0) *o += (size_t)w;
}
static void eng_pass_dump(const EngRecord* recs, u32 first, u32 end, u32 pass,
                          const u32* rt, u32 nrt, u32 depth, int zfb_used,
                          u32 n_cc, int clear_ds, int p_cwrite, int p_zuse)
{
    char b[4096];
    size_t o = 0;
    const size_t cap = sizeof b;
#define PD(...) do { if (o < cap) { int w_ = snprintf(b + o, cap - o, __VA_ARGS__); if (w_ > 0) o += (size_t)w_; } } while (0)
    PD("[pass] c=%u p=%u n=%u cc=%u cz=%d cw=%d zu=%d rt=", s_pd_commit, pass, end - first,
       n_cc, clear_ds, p_cwrite, p_zuse);
    for (u32 k = 0; k < nrt; k++) eng_pd_tex(b, cap, &o, rt[k]);
    PD(" z=");
    if (zfb_used) PD(" zfb"); else eng_pd_tex(b, cap, &o, depth);
    u64 fp[8]; u32 nfp = 0;
    u32 tx[16]; u32 ntx = 0;
    u32 nblend = 0, nzw = 0, verts = 0;
    const u32 npipe = __atomic_load_n(&s_eng_pipe_count, __ATOMIC_RELAXED);
    for (u32 j = first; j < end; j++) {
        const EngRecord* r = &recs[j];
        verts += r->index_count ? r->index_count : r->vertex_count;
        if (r->pipeline && r->pipeline <= npipe) {
            const EngPipeline* p = &s_eng_pipe[r->pipeline - 1];
            nblend += p->blend;
            nzw    += p->zwrite;
            u32 f = 0;
            while (f < nfp && fp[f] != p->fph) f++;
            if (f == nfp && nfp < 8) fp[nfp++] = p->fph;
        }
        for (u32 u = 0; u < RSX_BE_MAX_TEXTURES; u++) {
            const u32 h = eng_rec_u(r)->tex[u];
            if (!h) continue;
            u32 k = 0;
            while (k < ntx && tx[k] != h) k++;
            if (k == ntx && ntx < 16) tx[ntx++] = h;
        }
    }
    PD(" blend=%u zw=%u v=%u fp=", nblend, nzw, verts);
    for (u32 f = 0; f < nfp; f++) PD("%s%016llx", f ? "," : "", (unsigned long long)fp[f]);
    PD(" tex=");
    for (u32 k = 0; k < ntx; k++) eng_pd_tex(b, cap, &o, tx[k]);
#undef PD
    if (o >= cap) o = cap - 1;
    b[o] = 0;
    fprintf(stderr, "%s\n", b);
}

/* ENC_THREAD, with a live handle eng_obj_enc just resolved. */
static id<MTLTexture> eng_stencil_view(u32 depth, id<MTLTexture> source)
{
    static int on = -1;
    if (on < 0) { const char* e = getenv("PS3RECOMP_METAL_SV_CACHE"); on = !(e && *e == '0'); }
    if (!on) return [source newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    id<MTLTexture> v = s_eng_stencil_view[depth - 1];
    if (!v || [v parentTexture] != source) {
        v = [source newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        s_eng_stencil_view[depth - 1] = v;
    }
    return v;
}

static void eng_encode_records(id<MTLCommandBuffer> cb, id<MTLBuffer> stage,
                               const EngRecord* recs, u32 count, id<MTLTexture> zfb)
{
    u32 i = 0;
    const int pd = eng_pass_dump_begin(count);
    u32 pd_pass = 0;
    while (i < count) {
        if (recs[i].kind == ENG_REC_COPY) {
            /* Back-to-back copies share one blit encoder. */
            id<MTLBlitCommandEncoder> b = nil;
            while (i < count && recs[i].kind == ENG_REC_COPY) {
                const EngRecord* r = &recs[i++];
                id<MTLTexture> src = eng_obj_enc(r->copy_src);
                id<MTLTexture> dst = eng_obj_enc(r->resolve_dst);
                if (!src || !dst) continue;
                if (s_eng_obj_fresh[r->copy_src - 1]) s_rtf_copy[s_eng_obj_fresh[r->copy_src - 1]]++;
                if (!b) b = [cb blitCommandEncoder];
                if (!b) break;
                if (pd) fprintf(stderr, "[pass] c=%u p=%u copy %u -> %u (%ux%u fmt %u)\n", s_pd_commit,
                                pd_pass++, r->copy_src, r->resolve_dst, (unsigned)[src width],
                                (unsigned)[src height], (unsigned)[src pixelFormat]);
                [b copyFromTexture:src toTexture:dst];
                if (s_gpu_stats == 1) atomic_fetch_add(&s_gs_copy, 1);
            }
            if (b) [b endEncoding];
            continue;
        }
        if (recs[i].kind == ENG_REC_DEPTH_RESOLVE) {
            const EngRecord* r = &recs[i++];
            id<MTLTexture> src = eng_obj_enc(r->depth);
            id<MTLTexture> dst = eng_obj_enc(r->resolve_dst);
            id<MTLRenderPipelineState> pso = r->resolve_color ? s_eng_zcolor_pso : s_eng_depth_pso;
            if (!src || !dst || !pso) continue;
            id<MTLTexture> sv = r->resolve_color ? eng_stencil_view(r->depth, src) : nil;
            if (r->resolve_color && !sv) continue;
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture     = dst;
            rp.colorAttachments[0].loadAction  = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
            if (!e) continue;
            if (s_gpu_stats == 1) { atomic_fetch_add(&s_gs_resolve, 1); eng_gs_pass(rp, 1); }
            if (pd) fprintf(stderr, "[pass] c=%u p=%u resolve%s %u -> %u (%ux%u)\n", s_pd_commit,
                            pd_pass++, r->resolve_color ? "-color" : "", r->depth, r->resolve_dst,
                            (unsigned)[src width], (unsigned)[src height]);
            [e setRenderPipelineState:pso];
            [e setFragmentTexture:src atIndex:0];
            if (sv) [e setFragmentTexture:sv atIndex:1];
            [e setFragmentSamplerState:s_eng_point_sampler atIndex:0];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
            continue;
        }

        /* The clears queued ahead of this pass. A colour clear names one
         * surface and an MRT set arrives as one clear per target, so they are
         * collected rather than compared: they become load actions on the
         * pass below when the draw that follows writes the same targets. */
        u32 n_cc = 0;
        u32 cc_surf[RSX_BE_MAX_COLOR_TARGETS];
        float cc_rgba[RSX_BE_MAX_COLOR_TARGETS][4];
        int have_clear_ds = 0;
        u32 cd = 0, ds_flags = 0;
        float cdepth = 1.0f;
        u8 cstencil = 0;
        while (i < count && (recs[i].kind == ENG_REC_CLEAR_COLOR ||
                                       recs[i].kind == ENG_REC_CLEAR_DS)) {
            const EngRecord* r = &recs[i];
            if (r->kind == ENG_REC_CLEAR_COLOR) {
                u32 k = 0;
                while (k < n_cc && cc_surf[k] != r->rt[0]) k++;
                if (k == n_cc) {
                    if (n_cc == RSX_BE_MAX_COLOR_TARGETS) break;
                    cc_surf[n_cc++] = r->rt[0];
                }
                memcpy(cc_rgba[k], r->clear_rgba, sizeof cc_rgba[k]);
            } else {
                if (have_clear_ds && r->depth != cd) break;
                cd = r->depth;
                ds_flags |= r->clear_flags;
                cdepth = r->clear_depth;
                cstencil = r->clear_stencil;
                have_clear_ds = 1;
            }
            i++;
        }

        /* What the pass attaches: the following draw's targets when it writes
         * every surface the clears named, else the cleared surfaces on their
         * own -- which is what keeps a mid-frame clear ordered against the
         * draws around it. */
        u32 rt[RSX_BE_MAX_COLOR_TARGETS];
        u32 nrt = n_cc;
        for (u32 k = 0; k < n_cc; k++) rt[k] = cc_surf[k];
        u32 depth = have_clear_ds ? cd : 0;
        if (i < count && recs[i].kind == ENG_REC_DRAW &&
            (!have_clear_ds || recs[i].depth == cd)) {
            const EngRecord* d = &recs[i];
            int covered = 1;
            for (u32 k = 0; k < n_cc && covered; k++) {
                int found = 0;
                for (u32 j = 0; j < d->nrt; j++)
                    if (d->rt[j] == cc_surf[k]) found = 1;
                covered = found;
            }
            if (covered) {
                nrt = d->nrt;
                for (u32 k = 0; k < nrt; k++) rt[k] = d->rt[k];
                depth = d->depth;
            }
        }

        /* Metal wants every attachment the same size, and the engine registers
         * an MRT set's members at target A's, so a set whose members disagree
         * is one this frame cannot honour: it stops at the gap, as the vtable
         * path's begin_pass does. */
        id<MTLTexture> tex[RSX_BE_MAX_COLOR_TARGETS];
        u32 attach = 0;
        for (u32 k = 0; k < nrt; k++) {
            id<MTLTexture> t = eng_obj_enc(rt[k]);
            if (!t) break;
            if (attach && ([t width]  != [tex[0] width] ||
                           [t height] != [tex[0] height])) break;
            tex[attach++] = t;
        }
        id<MTLTexture> zbuf = eng_obj_enc(depth);
        if (!attach && !zbuf) { if (i < count && recs[i].kind == ENG_REC_DRAW) i++; continue; }
        /* A pipeline always declares the depth attachment, so a draw pass
         * always has to have one; the display's shared buffer is the fallback
         * for a guest that never declared a zeta. */
        if (attach && !zbuf) zbuf = zfb;

        /* PASS_TRIM: what the draws this pass will encode (the loop below)
         * do to depth/stencil and colour. A draw that will not encode
         * (no live pipeline) touches nothing. */
        int p_zuse = 1, p_cwrite = 1;
        if (eng_pass_trim_on()) {
            p_zuse = p_cwrite = 0;
            const u32 npipe = __atomic_load_n(&s_eng_pipe_count, __ATOMIC_RELAXED);
            for (u32 j = i; j < count && recs[j].kind == ENG_REC_DRAW &&
                            eng_record_targets_are(&recs[j], rt, nrt) &&
                            (recs[j].depth == depth || (!recs[j].depth && zbuf == zfb)); j++) {
                const u32 pl = recs[j].pipeline;
                if (!pl || pl > npipe || !s_eng_pipe[pl - 1].pso) continue;
                p_zuse   |= s_eng_pipe[pl - 1].zuse;
                p_cwrite |= s_eng_pipe[pl - 1].cwrite;
                if (p_zuse && p_cwrite) break;
            }
        }

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        for (u32 k = 0; k < attach; k++) {
            rp.colorAttachments[k].texture     = tex[k];
            rp.colorAttachments[k].storeAction = MTLStoreActionStore;
            int cleared = -1;
            for (u32 c = 0; c < n_cc; c++) if (cc_surf[c] == rt[k]) cleared = (int)c;
            id<MTLTexture> ml = (!p_cwrite && cleared < 0)
                ? eng_memoryless([tex[k] pixelFormat], [tex[k] width], [tex[k] height]) : nil;
            if (ml) {
                rp.colorAttachments[k].texture     = ml;
                rp.colorAttachments[k].loadAction  = MTLLoadActionDontCare;
                rp.colorAttachments[k].storeAction = MTLStoreActionDontCare;
            } else if (cleared >= 0) {
                rp.colorAttachments[k].loadAction = MTLLoadActionClear;
                rp.colorAttachments[k].clearColor =
                    MTLClearColorMake(cc_rgba[cleared][0], cc_rgba[cleared][1],
                                      cc_rgba[cleared][2], cc_rgba[cleared][3]);
            } else if (s_eng_obj_fresh[rt[k] - 1] == 2 && s_rt_pool_zero) {
                /* RT_POOL: a pooled target nothing has written yet holds an
                 * older target's pixels, not a new texture's. */
                rp.colorAttachments[k].loadAction = MTLLoadActionClear;
                rp.colorAttachments[k].clearColor = MTLClearColorMake(0, 0, 0, 0);
                s_rtf_zero++;
            } else {
                rp.colorAttachments[k].loadAction = MTLLoadActionLoad;
            }
            if (!ml && s_eng_obj_fresh[rt[k] - 1]) {
                if (cleared < 0) s_rtf_load[s_eng_obj_fresh[rt[k] - 1]]++;
                s_eng_obj_fresh[rt[k] - 1] = 0;
            }
        }
        if (zbuf) {
            const int clear_here = have_clear_ds && depth == cd;
            const int cl_d = clear_here && (ds_flags & RSX_BE_CLEAR_DEPTH);
            const int cl_s = clear_here && (ds_flags & RSX_BE_CLEAR_STENCIL);
            /* PS3RECOMP_METAL_ZFB_CLEAR (default 1; 0 = load and store it):
             * a pass with no guest zeta borrows the shared buffer. D3D12
             * clears that buffer (1.0 / 0) on every target switch and never
             * reads it back, so do the same here: clear on load, discard on
             * store. On a tile GPU that saves a full depth load + store per
             * such pass. */
            static int s_zfb_clear = -1;
            if (s_zfb_clear < 0) {
                const char* e = getenv("PS3RECOMP_METAL_ZFB_CLEAR");
                s_zfb_clear = !(e && *e == '0');
                fprintf(stderr, "[rsx metal] passes without a zeta: shared depth %s (PS3RECOMP_METAL_ZFB_CLEAR)\n",
                        s_zfb_clear ? "cleared, not stored (as D3D12)" : "loaded and stored");
            }
            const int zfb_tmp = s_zfb_clear && zbuf == zfb;
            if (zbuf == zfb && s_gpu_stats == 1) atomic_fetch_add(&s_gs_zfb, 1);
            rp.depthAttachment.texture       = zbuf;
            rp.depthAttachment.storeAction   = zfb_tmp ? MTLStoreActionDontCare : MTLStoreActionStore;
            rp.depthAttachment.loadAction    = (cl_d || zfb_tmp) ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.depthAttachment.clearDepth    = cl_d ? (double)cdepth : 1.0;
            rp.stencilAttachment.texture     = zbuf;
            rp.stencilAttachment.storeAction = zfb_tmp ? MTLStoreActionDontCare : MTLStoreActionStore;
            rp.stencilAttachment.loadAction  = (cl_s || zfb_tmp) ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.stencilAttachment.clearStencil = cl_s ? cstencil : 0;
            id<MTLTexture> zml = (!p_zuse && !clear_here && !zfb_tmp)
                ? eng_memoryless(MTL_DEPTH_FORMAT, [zbuf width], [zbuf height]) : nil;
            if (zml) {
                rp.depthAttachment.texture       = zml;
                rp.depthAttachment.loadAction    = MTLLoadActionDontCare;
                rp.depthAttachment.storeAction   = MTLStoreActionDontCare;
                rp.stencilAttachment.texture     = zml;
                rp.stencilAttachment.loadAction  = MTLLoadActionDontCare;
                rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
            }
        }
        if (!attach) {
            rp.renderTargetWidth  = [zbuf width];
            rp.renderTargetHeight = [zbuf height];
        }

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        /* A draw's pipeline declares as many colour attachments as its record
         * named, so a pass that could not bind them all takes its clears and
         * skips those draws rather than encoding a mismatch. */
        if (!enc || attach != nrt) {
            if (enc) [enc endEncoding];
            while (i < count && recs[i].kind == ENG_REC_DRAW &&
                   eng_record_targets_are(&recs[i], rt, nrt)) i++;
            continue;
        }
        eng_gs_pass(rp, attach);
        const u32 i_first = i;
        EngEncState st;
        eng_enc_state_reset(&st);
        while (i < count && recs[i].kind == ENG_REC_DRAW &&
               eng_record_targets_are(&recs[i], rt, nrt) &&
               (recs[i].depth == depth ||
                (!recs[i].depth && zbuf == zfb))) {
            eng_encode_draw(enc, &recs[i], stage, &st);
            i++;
        }
        if (s_gpu_stats == 1) atomic_fetch_add(&s_gs_draw, i - i_first);
        if (pd) eng_pass_dump(recs, i_first, i, pd_pass++, rt, nrt, depth, zbuf == zfb,
                              n_cc, have_clear_ds, p_cwrite, p_zuse);
        [enc endEncoding];
    }
    if (pd) fprintf(stderr, "[pass] c=%u end passes=%u\n", s_pd_commit, pd_pass);
}

/* Put a surface on the drawable. A straight blit would need matching formats
 * and sizes; a full-screen sample needs neither, and the guest's surfaces are
 * routinely a different size from the window. */
#if PS3RECOMP_HAVE_METALFX
/* METALFX (Apple port): MetalFX spatial upscaling of the finished game image
 * to the size it is shown at, for a screen much larger than the game surface
 * (an iPhone or iPad: 720p shown at 1200-1600 lines). The Windows build's
 * equivalent is FSR / DLSS upscaling (UPSCALER in settings.ini). Only the
 * letterboxed present uses it, so a game-sized window or headless output is
 * unchanged. METALFX=1/0 wins; else UPSCALER=off turns it off and any other
 * UPSCALER value on; else it is on for iOS and off for macOS. */
static int eng_metalfx_on(void)
{
    if (s_mfx_on >= 0) return s_mfx_on;
    const char* e = getenv("METALFX");
    const char* u = getenv("UPSCALER");
    if (e && *e)      s_mfx_on = (*e != '0');
    else if (u && *u) s_mfx_on = (strcasecmp(u, "off") != 0);
    else              s_mfx_on = TARGET_OS_IPHONE ? 1 : 0;
    if (s_mfx_on && ![MTLFXSpatialScalerDescriptor supportsDevice:s_dev]) {
        fprintf(stderr, "[metalfx] spatial scaler not supported on this GPU; plain scaling\n");
        s_mfx_on = 0;
    }
    return s_mfx_on;
}

/* The player's Upscaling setting while the game runs (gfx_settings.h). */
void rsx_metal_set_metalfx(int on)
{
    s_mfx_on = (on && [MTLFXSpatialScalerDescriptor supportsDevice:s_dev]) ? 1 : 0;
    fprintf(stderr, "[metalfx] upscaling %s (setting)\n", s_mfx_on ? "MetalFX" : "plain");
}

/* Upscaling in use for a screen larger than the game image: 1 MetalFX, 0 plain, -1 not known yet. */
int rsx_metal_metalfx_now(void)
{
    return s_dev ? eng_metalfx_on() : -1;
}

/* METALFX_PHASE=0|1 (A/B test only): MetalFX only in PS3_AB phases of that parity (ppu_loader.cpp
 * phase clock), plain linear scaling in the others. Unset = always as eng_metalfx_on() says. */
extern volatile int g_ab_phase;
static int eng_metalfx_phase_ok(void)
{
    static int ph = -2;
    if (ph == -2) { const char* e = getenv("METALFX_PHASE"); ph = (e && (*e == '0' || *e == '1')) ? *e - '0' : -1; }
    return ph < 0 || (g_ab_phase & 1) == ph;
}

/* Upscale src towards ow x oh; returns the scaled image, or nil to fall back
 * to the plain blit. Kept within 2x per axis (the final blit, linear, scales
 * whatever is left). */
static id<MTLTexture> eng_metalfx_upscale(id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                          NSUInteger ow, NSUInteger oh)
{
    const NSUInteger iw = [src width], ih = [src height];
    if (ow > iw * 2) { oh = oh * iw * 2 / ow; ow = iw * 2; }
    if (oh > ih * 2) { ow = ow * ih * 2 / oh; oh = ih * 2; }
    if (ow <= iw || oh <= ih) return nil;
    if (!s_mfx || s_mfx.inputWidth != iw || s_mfx.inputHeight != ih ||
        s_mfx.outputWidth != ow || s_mfx.outputHeight != oh ||
        s_mfx.colorTextureFormat != [src pixelFormat]) {
        MTLFXSpatialScalerDescriptor* d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth  = iw; d.inputHeight  = ih;
        d.outputWidth = ow; d.outputHeight = oh;
        d.colorTextureFormat  = [src pixelFormat];
        d.outputTextureFormat = [src pixelFormat];
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        s_mfx = [d newSpatialScalerWithDevice:s_dev];
        s_mfx_out = nil;
        if (s_mfx) {
            MTLTextureDescriptor* td = [MTLTextureDescriptor
                texture2DDescriptorWithPixelFormat:[src pixelFormat] width:ow height:oh mipmapped:NO];
            td.usage = s_mfx.outputTextureUsage | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            s_mfx_out = [s_dev newTextureWithDescriptor:td];
        }
        if (!s_mfx || !s_mfx_out) {
            fprintf(stderr, "[metalfx] could not make a %lux%lu -> %lux%lu scaler (format %lu); plain scaling\n",
                    (unsigned long)iw, (unsigned long)ih, (unsigned long)ow, (unsigned long)oh,
                    (unsigned long)[src pixelFormat]);
            s_mfx = nil; s_mfx_on = 0;
            return nil;
        }
        fprintf(stderr, "[metalfx] spatial upscaling %lux%lu -> %lux%lu\n",
                (unsigned long)iw, (unsigned long)ih, (unsigned long)ow, (unsigned long)oh);
    }
    if (([src usage] & s_mfx.colorTextureUsage) != s_mfx.colorTextureUsage) {
        fprintf(stderr, "[metalfx] game surface lacks the usage the scaler needs; plain scaling\n");
        s_mfx = nil; s_mfx_out = nil; s_mfx_on = 0;
        return nil;
    }
    s_mfx.colorTexture  = src;
    s_mfx.outputTexture = s_mfx_out;
    s_mfx.inputContentWidth  = iw;
    s_mfx.inputContentHeight = ih;
    [s_mfx encodeToCommandBuffer:cb];
    return s_mfx_out;
}
#else
void rsx_metal_set_metalfx(int on) { (void)on; }
int rsx_metal_metalfx_now(void) { return s_dev ? 0 : -1; }
#endif

/* ---- Even frame pacing (NFS port #7) ---------------------------------------
 * With a frame cap on (g_ui_fps_cap > 0: the Frame rate setting, UI_FPS_CAP),
 * the game already starts each frame one period after the last
 * (infamous_clock_probe.h cap_pace). Here each present asks for the same
 * spacing (presentDrawable:atTime:), half a refresh before a refresh, so
 * timing noise cannot move a frame onto the next refresh: at 30 fps on a
 * 60 Hz screen every frame stays up for exactly 2 refreshes. A frame that
 * misses its time restarts the spacing from now (no burst to catch up).
 * Unlocked: plain present, as before. PRESENT_PACE=0 turns the display side
 * off; PRESENT_LEAD_MS (default 20) is the GPU's head start;
 * PRESENT_PACE_LOG=1 logs every 5 s. */
extern volatile int g_ui_fps_cap;   /* rsx_ui_overlay.c */
static _Atomic double s_pace_vsync_ref;      /* a past refresh (presentedTime), media clock */
static _Atomic int    s_pace_display_hz = 60;
static _Atomic unsigned s_pace_hold[5];        /* PRESENT_PACE_LOG: frames held 1, 2, 3, 4, 5+ refreshes */
void rsx_metal_set_display_hz(int hz)
{
    if (hz < 24 || hz > 480 || hz == atomic_load(&s_pace_display_hz)) return;
    atomic_store(&s_pace_display_hz, hz);
    fprintf(stderr, "[rsx metal] display %d Hz\n", hz);
}
static void eng_present_drawable(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable)
{
    static int s_on = -1, s_log = 0, s_rate = 0;
    static double s_lead = 0.020, s_last_due = 0, s_win = 0;
    static unsigned s_shown = 0, s_late = 0;
    if (__builtin_expect(s_on < 0, 0)) {
        const char* e = getenv("PRESENT_PACE");
        const char* l = getenv("PRESENT_LEAD_MS");
        s_on = !(e && *e == '0');
        if (l && *l && atof(l) >= 0) s_lead = atof(l) / 1000.0;
        s_log = getenv("PRESENT_PACE_LOG") != NULL;
        if (!s_on) fprintf(stderr, "[rsx metal] even present off (PRESENT_PACE=0)\n");
    }
    const int r = g_ui_fps_cap;
    if (!s_on || r <= 0) {
        if (s_rate) { s_rate = 0; fprintf(stderr, "[rsx metal] even present off (unlocked)\n"); }
        [cb presentDrawable:drawable];
        return;
    }
    if (r != s_rate) {
        s_rate = r; s_last_due = 0;
        fprintf(stderr, "[rsx metal] even present at %d fps on a %d Hz display (lead %.0f ms)\n",
                r, atomic_load(&s_pace_display_hz), s_lead * 1000.0);
    }
    const double period = 1.0 / r, now = CACurrentMediaTime();
    const double tick = 1.0 / atomic_load(&s_pace_display_hz), ref = atomic_load(&s_pace_vsync_ref);
    double due = s_last_due > 0 ? s_last_due + period : 0;   /* s_last_due: the ideal time, unsnapped */
    if (due < now + s_lead || due > now + s_lead + 3 * period) {   /* late, or queued too far ahead */
        if (s_last_due > 0) s_late++;
        due = now + s_lead;
    }
    s_last_due = due;
    /* Show it at the middle of the refresh interval it falls in, measured from
     * the latest presented frame. When the rate divides the refresh rate (30
     * or 60 on 60 Hz, 40 on 120 Hz) every frame stays up equally long, and the
     * chain follows the real refreshes (they drift from the nominal rate;
     * without this the chain would walk onto a refresh within seconds). Other
     * rates (30 on 50 Hz) keep the ideal chain and so the average rate. */
    if (ref > 0) {
        due = ref + (floor((due - ref) / tick) + 0.5) * tick;
        if (due < now + s_lead * 0.5) due += tick;
        const double k = period / tick;
        if (fabs(k - round(k)) < 0.02) s_last_due = due;
    }
#if !TARGET_OS_SIMULATOR   /* the simulator has no presented time */
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        const CFTimeInterval t = d.presentedTime;
        if (t <= 0) return;
        if (s_log) {   /* how many refreshes each frame stayed up */
            const double prev = atomic_exchange(&s_pace_vsync_ref, t);
            if (prev > 0) {
                const int k = (int)lround((t - prev) * atomic_load(&s_pace_display_hz));
                atomic_fetch_add(&s_pace_hold[k < 1 ? 0 : k > 4 ? 4 : k - 1], 1);
            }
        } else
            atomic_store(&s_pace_vsync_ref, t);
    }];
#endif
    [cb presentDrawable:drawable atTime:due];
    s_shown++;
    if (s_log) {
        if (!s_win) s_win = now;
        if (now - s_win >= 5.0) {
            unsigned h[5];
            for (int i = 0; i < 5; i++) h[i] = atomic_exchange(&s_pace_hold[i], 0);
            fprintf(stderr, "[pace] %u frames shown, %u restarted (late), %d fps, lead %.0f ms;"
                    " held 1/2/3/4/5+ refreshes: %u %u %u %u %u\n",
                    s_shown, s_late, r, s_lead * 1000.0, h[0], h[1], h[2], h[3], h[4]);
            s_win = now; s_shown = s_late = 0;
        }
    }
}

static void eng_blit_to_display(id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                id<MTLTexture> dst)
{
    if (!src || !dst || !s_eng_helper_lib) return;
    if (!s_eng_blit_pso || s_eng_blit_pso_fmt != [dst pixelFormat]) {
        MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction   = [s_eng_helper_lib newFunctionWithName:@"eng_fullscreen_vs"];
        pd.fragmentFunction = [s_eng_helper_lib newFunctionWithName:@"eng_blit_fs"];
        pd.colorAttachments[0].pixelFormat = [dst pixelFormat];
        NSError* err = nil;
        s_eng_blit_pso = [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!s_eng_blit_pso) {
            fprintf(stderr, "[rsx engine/metal] present pipeline failed: %s\n",
                    [[err localizedDescription] UTF8String]);
            return;
        }
        s_eng_blit_pso_fmt = [dst pixelFormat];
    }
    /* Aspect-fit: a drawable whose shape differs from the game surface (an
     * iOS view: phone or iPad screen) gets the image centred with black bars
     * instead of stretched. Same shape (headless, a game-sized window) keeps
     * the full-target blit exactly as before. */
    const double sw = (double)[src width], sh = (double)[src height];
    const double dw = (double)[dst width], dh = (double)[dst height];
    MTLViewport vp = { 0.0, 0.0, dw, dh, 0.0, 1.0 };
    int letterbox = 0;
    if (sw > 0 && sh > 0 && dw > 0 && dh > 0 && fabs(sw / sh - dw / dh) > 0.01) {
        letterbox = 1;
        if (dw / dh > sw / sh) { vp.width = floor(dh * sw / sh); vp.originX = floor((dw - vp.width) / 2); }
        else                   { vp.height = floor(dw * sh / sw); vp.originY = floor((dh - vp.height) / 2); }
    }
    /* The letterboxed image is scaled to a size of its own: MetalFX when on,
     * linear filtering for the rest. The full-target blit keeps its sampler. */
    id<MTLTexture>      img  = src;
    id<MTLSamplerState> samp = s_eng_point_sampler;
    /* RENDER_SCALE: a game image below 720p is upscaled like a letterboxed
     * one even when the shapes match (a 16:9 window). */
    extern int rsx_engine_render_scaled_now(void);
    if (letterbox || rsx_engine_render_scaled_now()) {
#if PS3RECOMP_HAVE_METALFX
        if (vp.width > sw && vp.height > sh && eng_metalfx_on() && eng_metalfx_phase_ok()) {
            id<MTLTexture> up = eng_metalfx_upscale(cb, src, (NSUInteger)vp.width, (NSUInteger)vp.height);
            if (up) img = up;
        }
#endif
        if ((double)[img width] != vp.width || (double)[img height] != vp.height)
            samp = s_eng_linear_sampler;
    }
    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture     = dst;
    rp.colorAttachments[0].loadAction  = letterbox ? MTLLoadActionClear : MTLLoadActionDontCare;
    rp.colorAttachments[0].clearColor  = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return;
    if (letterbox) [e setViewport:vp];
    [e setRenderPipelineState:s_eng_blit_pso];
    [e setFragmentTexture:img atIndex:0];
    [e setFragmentSamplerState:samp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

/* PRESENT_SHOT=<s> (test only): every s seconds the finished screen image
 * (after MetalFX and the letterbox; without the touch controls or system
 * pop-ups) is drawn once more into a texture of its own and saved as a
 * 24-bit BMP, p001.bmp, p002.bmp, ... (at most PRESENT_SHOT_MAX, default 12)
 * in PRESENT_SHOT_DIR (default: Documents on iOS, the working folder on
 * macOS). PRESENT_SHOT_SIZE=WxH draws it at that size instead of the
 * screen's: on the Mac, an iPhone's 2622x1206 goes through the iPhone's
 * present (letterbox, MetalFX, linear). Unset: nothing changes. */
static void eng_write_bmp(const char* path, const u8* px, u32 w, u32 h, int rgba)
{
    FILE* f = fopen(path, "wb");
    if (!f) { fprintf(stderr, "[present shot] cannot write %s\n", path); return; }
    const u32 row = (w * 3u + 3u) & ~3u, img = row * h;
    u8 hd[54] = { 'B', 'M' };
    const u32 v[] = { 54u + img, 0, 54u, 40u, w, h };
    for (int i = 0; i < 6; i++) memcpy(hd + 2 + i * 4, &v[i], 4);
    hd[26] = 1; hd[28] = 24;
    memcpy(hd + 34, &img, 4);
    fwrite(hd, 1, sizeof hd, f);
    u8* line = (u8*)calloc(1, row);
    if (line) {
        for (u32 y = h; y-- > 0;) {   /* bottom-up rows, B G R */
            const u8* sp = px + (size_t)y * w * 4u;
            for (u32 x = 0; x < w; x++) {
                line[x * 3u + 0] = sp[x * 4u + (rgba ? 2 : 0)];
                line[x * 3u + 1] = sp[x * 4u + 1];
                line[x * 3u + 2] = sp[x * 4u + (rgba ? 0 : 2)];
            }
            fwrite(line, 1, row, f);
        }
        free(line);
    }
    fclose(f);
    fprintf(stderr, "[present shot] %s %ux%u\n", path, w, h);
}

static void eng_present_shot(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst)
{
    static int inited, n, max_n = 12;
    static double every;
    static u64 next_ns;
    static u32 fw, fh;
    static char dir[1024];
    if (__builtin_expect(inited, 1)) {
        if (every <= 0.0) return;
    } else {
        inited = 1;
        const char* e = getenv("PRESENT_SHOT");
        every = (e && *e) ? atof(e) : 0.0;
        if (every <= 0.0) return;
        const char* m = getenv("PRESENT_SHOT_MAX");
        if (m && atoi(m) > 0) max_n = atoi(m);
        const char* sz = getenv("PRESENT_SHOT_SIZE");
        unsigned a = 0, b = 0;
        if (sz && sscanf(sz, "%ux%u", &a, &b) == 2 && a && b && a <= 8192 && b <= 8192) { fw = a; fh = b; }
        const char* d = getenv("PRESENT_SHOT_DIR");
#if TARGET_OS_IPHONE
        if (!d || !*d)
            snprintf(dir, sizeof dir, "%s/Documents", [NSHomeDirectory() UTF8String]);
        else
#endif
            snprintf(dir, sizeof dir, "%s", (d && *d) ? d : ".");
        next_ns = eng_now_ns() + (u64)(every * 1e9);
        fprintf(stderr, "[present shot] every %.0f s, up to %d, into %s\n", every, max_n, dir);
    }
    if (!src || n >= max_n) return;
    const u64 now = eng_now_ns();
    if (now < next_ns) return;
    next_ns = now + (u64)(every * 1e9);
    const u32 w = fw ? fw : (dst ? (u32)[dst width] : 0u), h = fh ? fh : (dst ? (u32)[dst height] : 0u);
    if (!w || !h) return;
    const MTLPixelFormat pf = dst ? [dst pixelFormat] : MTLPixelFormatBGRA8Unorm;
    const int rgba = pf == MTLPixelFormatRGBA8Unorm || pf == MTLPixelFormatRGBA8Unorm_sRGB;
    if (!rgba && pf != MTLPixelFormatBGRA8Unorm && pf != MTLPixelFormatBGRA8Unorm_sRGB) return;
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                 width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [s_dev newTextureWithDescriptor:td];
    id<MTLBuffer> buf = [s_dev newBufferWithLength:(NSUInteger)w * h * 4u options:MTLResourceStorageModeShared];
    if (!t || !buf) return;
    eng_blit_to_display(cb, src, t);
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:0
    destinationBytesPerRow:(NSUInteger)w * 4u destinationBytesPerImage:(NSUInteger)w * h * 4u];
    [bl endEncoding];
    char path[1100];
    snprintf(path, sizeof path, "%s/p%03d.bmp", dir, ++n);
    NSString* ps = [NSString stringWithUTF8String:path];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
        (void)c;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            eng_write_bmp([ps UTF8String], (const u8*)[buf contents], w, h, rgba);
        });
    }];
}

/* Make the next ring slot current, waiting only if the GPU still reads it. */
static void eng_stage_next(void)
{
    s_eng_ring_cur = (s_eng_ring_cur + 1u) % ENG_STAGE_RING;
    EngStageSlot* sl = &s_eng_ring[s_eng_ring_cur];
    if (sl->last_cb) {
        if ([sl->last_cb status] < MTLCommandBufferStatusCompleted)
            [sl->last_cb waitUntilCompleted];
        sl->last_cb = nil;
    }
    s_eng_stage = sl->buf ? (u8*)[sl->buf contents] : NULL;
    s_eng_stage_cap = sl->cap;
}

/* Encode everything recorded so far and commit it.
 *
 * The command buffer binds the current staging slot directly. A waited commit
 * (mid-frame submits, a headless present under HEADLESS_SYNC) has
 * finished with it, so the slot is reused; any other present, and a nowait
 * commit of a full slot (eng_stage_flush_point), moves on to the next slot,
 * which eng_stage_next only hands out once its last reader completed. Only PS3RECOMP_METAL_HEADLESS_SYNC=1 waits on every present
 * (the old headless behaviour; a frame dump fences on its own). Every other
 * present is paced by the in-flight semaphore instead, the same bound the
 * vtable path uses, because waiting on every frame is the one pattern where
 * a driver cannot hide its encoding work. Headless runs pipeline like a
 * window does. */
/* ---- encoder thread (ENC_THREAD) ----------------------------------------- */

/* Encode and commit one handed-over batch: what eng_encode_and_commit_ex
 * does after its waits. A present with no drawable (the compositor is busy)
 * still commits its draws, without the present. */
static void eng_enc_run(const EngBatch* b)
{
    @autoreleasepool {
        id<CAMetalDrawable> drawable = nil;
        id<MTLTexture> dst = nil;
        u64 t0 = s_enc_stats ? eng_now_ns() : 0;
        if (b->pipelined) {
            dispatch_semaphore_wait(s_inflight, DISPATCH_TIME_FOREVER);
            eng_enc_stat(ENC_E_INFLIGHT, t0);
        }
        if (b->present) {
            if (s_headless) {
                dst = s_offscreen;
            } else {
                if (s_enc_stats) t0 = eng_now_ns();
                drawable = [s_layer nextDrawable];
                eng_enc_stat(ENC_E_DRAWABLE, t0);
                if (drawable) dst = [drawable texture];
            }
        }
        if (s_enc_stats) t0 = eng_now_ns();
        id<MTLCommandBuffer> cb = [s_queue commandBuffer];
        s_eng_enc_serial = b->serial;
        eng_encode_records(cb, b->stage, b->recs, b->count, b->zfallback);
        s_eng_enc_serial = 0;
        if (b->present && dst) eng_blit_to_display(cb, b->present, dst);
        if (b->present) eng_present_shot(cb, b->present, dst);
        if (drawable) eng_present_drawable(cb, drawable);
        const u32 serial = b->serial;
        const int pipelined = b->pipelined;
        dispatch_semaphore_t sem = s_inflight;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _unused) {
            (void)_unused;
            pthread_mutex_lock(&s_enc_mu);
            eng_note_done(serial);
            pthread_cond_broadcast(&s_enc_cv);
            pthread_mutex_unlock(&s_enc_mu);
            if (pipelined) dispatch_semaphore_signal(sem);
        }];
        eng_gpu_commit(cb);
        eng_enc_stat(ENC_E_ENCODE, t0);
    }
}

static void* eng_enc_main(void* arg)
{
    (void)arg;
    pthread_setname_np("rsx_encode");
    for (;;) {
        const u64 t0 = s_enc_stats ? eng_now_ns() : 0;
        pthread_mutex_lock(&s_enc_mu);
        while (s_enc_head == s_enc_tail) pthread_cond_wait(&s_enc_work, &s_enc_mu);
        eng_enc_stat(ENC_E_IDLE, t0);
        EngBatch* b = &s_enc_q[s_enc_head % ENG_ENC_BUFS];
        pthread_mutex_unlock(&s_enc_mu);
        eng_enc_run(b);
        pthread_mutex_lock(&s_enc_mu);
        b->stage = nil;
        b->present = nil;
        b->zfallback = nil;
        atomic_store_explicit(&s_eng_encoded_serial, b->serial, memory_order_release);
        s_enc_head++;
        pthread_cond_broadcast(&s_enc_cv);
        pthread_mutex_unlock(&s_enc_mu);
    }
    return NULL;
}

/* Started from the RSX thread, so the default QoS is that thread's. */
static void eng_enc_start(void)
{
    pthread_attr_t at;
    pthread_attr_init(&at);
    qos_class_t q = qos_class_self();
    const char* e = getenv("PS3RECOMP_METAL_ENC_QOS");
    if (e && *e) {
        q = !strcmp(e, "ui") ? QOS_CLASS_USER_INTERACTIVE :
            !strcmp(e, "in") ? QOS_CLASS_USER_INITIATED :
            !strcmp(e, "ut") ? QOS_CLASS_UTILITY : QOS_CLASS_UNSPECIFIED;
    }
    if (q != QOS_CLASS_UNSPECIFIED) pthread_attr_set_qos_class_np(&at, q, 0);
    {
        const char* st = getenv("PS3RECOMP_METAL_ENC_STATS");
        s_enc_stats = (st && *st && *st != '0');
    }
    pthread_t t;
    if (pthread_create(&t, &at, eng_enc_main, NULL) == 0) {
        pthread_detach(t);
        s_enc_started = 1;
        fprintf(stderr, "[rsx engine/metal] encoder thread on (QoS 0x%x)\n", (unsigned)q);
    } else {
        fprintf(stderr, "[rsx engine/metal] encoder thread failed to start; encoding inline\n");
        s_enc_on = 0;
    }
    pthread_attr_destroy(&at);
}

/* eng_encode_and_commit_ex with ENC_THREAD: hand the records over, then do
 * the waits the inline commit would have done, as waits on serials. */
static void eng_commit_async(id<MTLTexture> present_dst, int nowait)
{
    const int pipelined = (present_dst || nowait) && (!s_headless || !s_eng_hl_sync);
    const int staged = s_eng_stage_used != 0;
    const u32 serial = s_eng_serial++;
    /* The geometry memo's wrap check reads this table; the commit ENG_FLIGHT
     * back must be finished before its entry is reused. */
    const u32 fi = serial % ENG_FLIGHT;
    if (s_eng_flight_serial[fi]) eng_wait_done_k(s_eng_flight_serial[fi], ENC_W_FLIGHT);
    s_eng_flight_serial[fi] = serial;
    s_eng_flight_minpos[fi] = s_eng_rec_minpos;

    pthread_mutex_lock(&s_enc_mu);
    EngBatch* b = &s_enc_q[s_enc_tail % ENG_ENC_BUFS];
    b->recs      = s_eng_rec;
    b->count     = s_eng_rec_count;
    b->serial    = serial;
    b->pipelined = pipelined;
    b->stage     = staged ? s_eng_ring[s_eng_ring_cur].buf : nil;
    b->present   = present_dst;
    b->zfallback = s_depth;
    s_enc_tail++;
    pthread_cond_signal(&s_enc_work);
    /* The next record buffer is the one the oldest queued batch holds. */
    if (s_enc_tail - s_enc_head > ENG_ENC_BUFS - 1u) {
        const u64 t0 = s_enc_stats ? eng_now_ns() : 0;
        while (s_enc_tail - s_enc_head > ENG_ENC_BUFS - 1u)
            pthread_cond_wait(&s_enc_cv, &s_enc_mu);
        eng_enc_stat(ENC_W_ROOM, t0);
    }
    pthread_mutex_unlock(&s_enc_mu);
    s_eng_rec = s_enc_bufs[s_enc_tail % ENG_ENC_BUFS];

    if (!pipelined) {
        eng_wait_done(serial);          /* the slot is reused as it is */
    } else if (staged) {
        s_eng_ring[s_eng_ring_cur].last_serial = serial;
        s_eng_ring_cur = (s_eng_ring_cur + 1u) % ENG_STAGE_RING;
        EngStageSlot* sl = &s_eng_ring[s_eng_ring_cur];
        if (sl->last_serial) { eng_wait_done_k(sl->last_serial, ENC_W_STAGE); sl->last_serial = 0; }
        s_eng_stage = sl->buf ? (u8*)[sl->buf contents] : NULL;
        s_eng_stage_cap = sl->cap;
    }
    if (s_eng_dropped) {
        fprintf(stderr, "[rsx engine/metal] dropped %u record(s) (cap %d)\n",
                s_eng_dropped, ENG_MAX_RECORDS);
        s_eng_dropped = 0;
    }
    s_eng_rec_count  = 0; eng_rec_units_forget();
    s_eng_rec_minpos = UINT64_MAX;
    s_eng_stage_used = 0;
    s_eng_vcb_valid  = 0;
    s_eng_fcb_valid  = 0;
    eng_collect_retired_objects();
    if (s_enc_stats) {
        static u64 last; static u32 commits;
        const u64 now = eng_now_ns();
        commits++;
        if (!last) last = now;
        if (now - last >= 10000000000ull) {
            static const char* nm[ENC_N] = { "room", "commit", "stage", "flight", "memo",
                "upload", "drain", "E:encode", "E:inflight", "E:drawable", "E:idle" };
            char line[512]; int o = 0;
            for (int k = 0; k < ENC_N; k++) {
                const u64 t = __atomic_exchange_n(&s_enc_t[k], 0, __ATOMIC_RELAXED);
                const u32 n = __atomic_exchange_n(&s_enc_n[k], 0u, __ATOMIC_RELAXED);
                o += snprintf(line + o, sizeof line - (size_t)o, " %s %u/%llums", nm[k], n,
                              (unsigned long long)(t / 1000000u));
            }
            fprintf(stderr, "[enc-stats] %.1fs %u commits:%s\n", (now - last) / 1e9, commits, line);
            last = now; commits = 0;
        }
    }
}

static void eng_encode_and_commit_ex(id<MTLTexture> present_dst, int nowait)
{
    if (s_enc_on) {
        if (!s_enc_started) eng_enc_start();
        if (s_enc_on) { eng_commit_async(present_dst, nowait); return; }
    }
    @autoreleasepool {
        id<CAMetalDrawable> drawable = nil;
        id<MTLTexture> dst = nil;
        const int pipelined = (present_dst || nowait) && (!s_headless || !s_eng_hl_sync);
        if (pipelined) dispatch_semaphore_wait(s_inflight, DISPATCH_TIME_FOREVER);
        if (present_dst) {
            if (s_headless) {
                dst = s_offscreen;
            } else {
                drawable = [s_layer nextDrawable];
                if (!drawable) {           /* compositor is busy; skip */
                    dispatch_semaphore_signal(s_inflight);
                    return;
                }
                dst = [drawable texture];
            }
        }

        id<MTLBuffer> stage = s_eng_stage_used ? s_eng_ring[s_eng_ring_cur].buf : nil;
        id<MTLCommandBuffer> cb = [s_queue commandBuffer];
        s_eng_enc_serial = s_eng_serial;
        eng_encode_records(cb, stage, s_eng_rec, s_eng_rec_count, s_depth);
        s_eng_enc_serial = 0;
        const u32 serial = s_eng_serial++;
        if (present_dst && dst) eng_blit_to_display(cb, present_dst, dst);
        if (present_dst) eng_present_shot(cb, present_dst, dst);
        if (drawable) eng_present_drawable(cb, drawable);
        if (pipelined) {
            dispatch_semaphore_t sem = s_inflight;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> _unused) {
                (void)_unused;
                eng_note_done(serial);
                dispatch_semaphore_signal(sem);
            }];
            s_eng_flight_cb[serial % ENG_FLIGHT] = cb;
            s_eng_flight_serial[serial % ENG_FLIGHT] = serial;
            s_eng_flight_minpos[serial % ENG_FLIGHT] = s_eng_rec_minpos;
            eng_gpu_commit(cb);
        } else {
            eng_gpu_commit(cb);
            [cb waitUntilCompleted];
            eng_note_done(serial);
        }
        if (stage && pipelined) {
            s_eng_ring[s_eng_ring_cur].last_cb = cb;
            eng_stage_next();
        }

        if (s_eng_dropped) {
            fprintf(stderr, "[rsx engine/metal] dropped %u record(s) (cap %d)\n",
                    s_eng_dropped, ENG_MAX_RECORDS);
            s_eng_dropped = 0;
        }
        s_eng_rec_count  = 0; eng_rec_units_forget();
        s_eng_rec_minpos = UINT64_MAX;
        s_eng_stage_used = 0;
        s_eng_vcb_valid  = 0;
        s_eng_fcb_valid  = 0;
        eng_collect_retired_objects();
    }
}

/* Opt-in readback of the game surface, useful on a locked Mac or in CI.
 * A capture fences the queue first unless every present already waited
 * (PS3RECOMP_METAL_HEADLESS_SYNC=1).
 *   PS3RECOMP_METAL_FRAME_DUMP=<path>      binary PPM; a printf field in the path ("%u", "%06u") takes the
 *                                          frame number (one file per capture), otherwise the file is overwritten.
 *   PS3RECOMP_METAL_FRAME_DUMP_EVERY=<n>   capture every n-th presented frame (default 120). */
static void eng_dump_frame(id<MTLTexture> src)
{
    const char* path = getenv("PS3RECOMP_METAL_FRAME_DUMP");
    if (!path || !*path) return;
    static unsigned frame, every;
    if (!every) {
        const char* e = getenv("PS3RECOMP_METAL_FRAME_DUMP_EVERY");
        long v = e ? strtol(e, NULL, 10) : 0;
        every = v > 0 ? (unsigned)v : 120u;
    }
    if ((++frame % every) != 0) return;
    char numbered[1024];
    if (strchr(path, '%')) {
        snprintf(numbered, sizeof numbered, path, frame);
        path = numbered;
    }
    if ([src pixelFormat] != MTLPixelFormatRGBA8Unorm &&
        [src pixelFormat] != MTLPixelFormatBGRA8Unorm) return;
    size_t w = [src width], h = [src height];
    if (!w || !h || w > 16384 || h > 16384) return;
    unsigned char* rgba = malloc(w * h * 4);
    if (!rgba) return;
    eng_enc_drain();
    if (!s_headless || !s_eng_hl_sync) {
        id<MTLCommandBuffer> fence = [s_queue commandBuffer];
        [fence commit];
        [fence waitUntilCompleted];
    }
    eng_tex_read(src, 0, 0, (u32)w, (u32)h, rgba, (u32)w * 4);
    FILE* f = fopen(path, "wb");
    if (f) {
        fprintf(f, "P6\n%zu %zu\n255\n", w, h);
        int bgra = [src pixelFormat] == MTLPixelFormatBGRA8Unorm;
        for (size_t p = 0; p < w * h; ++p) {
            unsigned char rgb[3] = {rgba[p*4 + (bgra ? 2 : 0)], rgba[p*4+1],
                                    rgba[p*4 + (bgra ? 0 : 2)]};
            fwrite(rgb, 1, 3, f);
        }
        fclose(f);
        fprintf(stderr, "[rsx engine/metal] captured frame %u to %s\n", frame, path);
    }
    free(rgba);
}

/* RFBOUND=1 (default off): the Metal side of the D3D12 [RFBOUND] report. Every 300 presents: frame time,
 * the main guest thread's RSX fence-poll wait per frame split by what the FIFO thread was doing
 * (cellGcmSys.c g_fifo_where: 0 other, 1 idle kick wait, 2 walking the FIFO, 3 present, 4 window pump),
 * and the walker's own waits (NV406E ACQUIRE spins = waiting for SPU labels). */
static void eng_rfbound_report(void)
{
    extern int v243c_rfbound_on(void);
    extern volatile long long g_v243c_fence_qpc[8], g_v243c_st[16];
    if (!v243c_rfbound_on()) return;
    static u64 t0; static long long lf[8], ls[16]; static u32 n;
    const u64 now = eng_now_ns();
    if (!t0) {
        t0 = now;
        for (int k = 0; k < 8; k++) lf[k] = g_v243c_fence_qpc[k];
        for (int k = 0; k < 16; k++) ls[k] = g_v243c_st[k];
        return;
    }
    if (++n < 300) return;
    double f[8], fence = 0; long long s[16];
    for (int k = 0; k < 8; k++) { const long long v = g_v243c_fence_qpc[k]; f[k] = (double)(v - lf[k]) / 1e6 / n; lf[k] = v; fence += f[k]; }
    for (int k = 0; k < 16; k++) { const long long v = g_v243c_st[k]; s[k] = v - ls[k]; ls[k] = v; }
    fprintf(stderr, "[RFBOUND-mtl] %u frames: frame %.2f ms | main fence wait %.2f ms (walk %.2f idle %.2f present %.2f pump %.2f other %.2f)"
                    " | ACQUIRE %.2f spins %.3f ms (%.3f while main waits) | put->drained %.2f ms, in walk %.2f ms\n",
            n, (double)(now - t0) / 1e6 / n, fence, f[2], f[1], f[3], f[4], f[0] + f[5] + f[6] + f[7],
            (double)s[6] / n, (double)s[4] / 1e6 / n, (double)s[5] / 1e6 / n,
            s[10] ? (double)s[8] / 1e6 / (double)s[10] : 0.0, s[10] ? (double)s[9] / 1e6 / (double)s[10] : 0.0);
    t0 = now; n = 0;
}

static void eng_present(void* user, u32 surface)
{
    (void)user;
    eng_rfbound_report();
    eng_perf_frame();
    id<MTLTexture> src = eng_obj(surface);
    eng_pool_tick();
    if (!src) { eng_encode_and_commit(nil); return; }
    eng_encode_and_commit(src);
    if (s_eng_obj_fresh[surface - 1]) s_rtf_present[s_eng_obj_fresh[surface - 1]]++;
    eng_dump_frame(src);
}

static void eng_readback(void* user, u32 surface, u32 x, u32 y, u32 w, u32 h,
                         void* out, u32 out_pitch)
{
    (void)user;
    id<MTLTexture> t = eng_obj(surface);
    if (!t || !out || !out_pitch || !w || !h) return;
    if (x + w > [t width] || y + h > [t height]) return;
    if (s_eng_obj_fresh[surface - 1]) s_rtf_cpu[s_eng_obj_fresh[surface - 1]]++;
    {   /* Presents may still be in flight: let the queue drain first. */
        eng_enc_drain();
        id<MTLCommandBuffer> fence = [s_queue commandBuffer];
        [fence commit];
        [fence waitUntilCompleted];
    }
    eng_tex_read(t, x, y, w, h, out, out_pitch);
}

/* The engine calls the backend on the RSX thread (frame clock), a plain
 * pthread whose autorelease pool never drains. Every autoreleased object
 * made there (descriptors from texture2DDescriptorWithPixelFormat, command
 * buffers, blit encoders, compile errors, Metal's own temporaries) lived
 * until the thread ended: ~400 texture descriptors a second on the Mac,
 * the slow memory growth in long play. The callbacks that make such
 * objects run inside a pool. ENG_ARPOOL=0 = old path (start only). */
static int s_eng_arpool = -1;
static inline int eng_arpool_on(void)
{
    if (__builtin_expect(s_eng_arpool < 0, 0)) {
        const char* e = getenv("ENG_ARPOOL");
        s_eng_arpool = !(e && *e == '0');
    }
    return s_eng_arpool;
}
#define ENG_ARP(call) do { if (eng_arpool_on()) { @autoreleasepool { call; } } else { call; } } while (0)

static u32 eng_color_target_create_p(void* user, rsx_be_format fmt, u32 w, u32 h,
                                     const void* seed, u32 seed_row_bytes)
{ u32 r; ENG_ARP(r = eng_color_target_create(user, fmt, w, h, seed, seed_row_bytes)); return r; }
static u32 eng_depth_target_create_p(void* user, u32 w, u32 h)
{ u32 r; ENG_ARP(r = eng_depth_target_create(user, w, h)); return r; }
static u32 eng_depth_snapshot_p(void* user, u32 depth, u32 w, u32 h)
{ u32 r; ENG_ARP(r = eng_depth_snapshot(user, depth, w, h)); return r; }
static u32 eng_depth_color_copy_p(void* user, u32 depth, u32 w, u32 h)
{ u32 r; ENG_ARP(r = eng_depth_color_copy(user, depth, w, h)); return r; }
static u32 eng_surface_copy_p(void* user, u32 surface, u32 dst)
{ u32 r; ENG_ARP(r = eng_surface_copy(user, surface, dst)); return r; }
static u32 eng_pipeline_create_p(void* user, const char* vs_hlsl, const char* ps_hlsl,
                                 const rsx_be_render_state* rs,
                                 const rsx_vertex_layout_plan* layout,
                                 u32 vertex_stride, rsx_be_format rt_fmt, u32 rt_count)
{
    u32 r;
    ENG_ARP(r = eng_pipeline_create(user, vs_hlsl, ps_hlsl, rs, layout, vertex_stride, rt_fmt, rt_count));
    return r;
}
static void eng_readback_p(void* user, u32 surface, u32 x, u32 y, u32 w, u32 h,
                           void* out, u32 out_pitch)
{ ENG_ARP(eng_readback(user, surface, x, y, w, h, out, out_pitch)); }
static void eng_present_p(void* user, u32 surface)
{ ENG_ARP(eng_present(user, surface)); }

static const rsx_draw_backend s_engine_backend = {
    .user                 = NULL,
    .init                 = eng_init,
    .shutdown             = eng_shutdown,
    .submit_and_wait      = eng_submit_and_wait,
    .texture_create       = eng_texture_create,
    .texture_upload       = eng_texture_upload,
    .texture_release      = eng_obj_release,
    .color_target_create  = eng_color_target_create_p,
    .color_target_release = eng_obj_release,
    .surface_view         = eng_surface_view,
    .depth_target_create  = eng_depth_target_create_p,
    .depth_target_release = eng_obj_release,
    .depth_snapshot       = eng_depth_snapshot_p,
    .depth_color_copy     = eng_depth_color_copy_p,
    .surface_copy         = eng_surface_copy_p,
    .pipeline_create      = eng_pipeline_create_p,
    .pipeline_release     = eng_pipeline_release,
    .bind_targets         = eng_bind_targets,
    .bind_pipeline        = eng_bind_pipeline,
    .bind_vs_constants    = eng_bind_vs_constants,
    .bind_ps_constants    = eng_bind_ps_constants,
    .bind_vs_constants_split = eng_bind_vs_constants_split,
    .bind_textures        = eng_bind_textures,
    .bind_vertex_textures = eng_bind_vertex_textures,
    .set_viewport         = eng_set_viewport,
    .set_scissor          = eng_set_scissor,
    .set_stencil_ref      = eng_set_stencil_ref,
    .draw                 = eng_draw,
    .clear_color          = eng_clear_color,
    .clear_depth_stencil  = eng_clear_depth_stencil,
    .present              = eng_present_p,
    .readback             = eng_readback_p,
    .arena_create         = eng_arena_create,
    .arena_retire         = eng_arena_retire,
    .draw_arena           = eng_draw_arena,
    .shader_missing       = eng_shader_missing,
    .shader_prefetch      = eng_shader_prefetch,
};

/* ---- public API ---------------------------------------------------------- */

int rsx_metal_backend_init(u32 width, u32 height, const char* title)
{
    @autoreleasepool {
        if (width)  s_width  = width;
        if (height) s_height = height;

        const char* hl = getenv("PS3RECOMP_METAL_HEADLESS");
        s_headless = (hl && *hl && *hl != '0');

        s_dev = MTLCreateSystemDefaultDevice();
        if (!s_dev) {
            fprintf(stderr, "[RSX metal] no Metal device available\n");
            return -1;
        }
        s_queue = [s_dev newCommandQueue];
        if (!s_queue) {
            fprintf(stderr, "[RSX metal] could not create command queue\n");
            return -1;
        }

        int rc;
#if TARGET_OS_IPHONE
        /* The app hands over its view's layer (rsx_metal_backend_set_layer).
         * Without one, or with PS3RECOMP_METAL_HEADLESS=1, render offscreen. */
        if (!s_ext_layer) s_headless = 1;
        if (s_headless) {
            rc = create_offscreen();
        } else {
            s_layer = s_ext_layer;
            if (s_layer.device != s_dev) s_layer.device = s_dev;
            rc = 0;
        }
#else
        rc = s_headless ? create_offscreen() : create_window(title);
#endif
        if (rc != 0) {
            fprintf(stderr, "[RSX metal] surface creation failed\n");
            return -1;
        }
        if (create_depth() != 0) {
            fprintf(stderr, "[RSX metal] depth/stencil buffer creation failed\n");
            return -1;
        }
        if (create_placeholders() != 0) {
            fprintf(stderr, "[RSX metal] placeholder texture creation failed\n");
            return -1;
        }

        s_verts = (MtlVertex*)malloc(sizeof(MtlVertex) * MTL_MAX_VERTS);
        if (!s_verts) {
            fprintf(stderr, "[RSX metal] vertex staging alloc failed\n");
            return -1;
        }

        NSError* serr = nil;
        s_shader_lib = [s_dev newLibraryWithSource:kBuiltinMSL options:nil error:&serr];
        if (!s_shader_lib) {
            fprintf(stderr, "[RSX metal] built-in shader compile failed: %s\n",
                    [[serr localizedDescription] UTF8String]);
            return -1;
        }

        /* PS3RECOMP_METAL_FIXED_FUNCTION=1 pins every draw to the built-in
         * shader: the first switch to flip when a title's draws vanish, to
         * tell a translation problem from a fetch or state one. */
        const char* ff = getenv("PS3RECOMP_METAL_FIXED_FUNCTION");
        s_guest_shaders = rsx_hlsl_to_msl_available() && !(ff && *ff && *ff != '0');

        s_inflight = dispatch_semaphore_create(MTL_MAX_INFLIGHT);
        if (!s_inflight) {
            fprintf(stderr, "[RSX metal] semaphore creation failed\n");
            return -1;
        }

        /* PS3RECOMP_RSX_ENGINE=dispatch drives the register-file draw engine
         * instead of the rsx_state vtable. The vtable stays registered only on
         * the path that uses it: the FIFO walker feeds both models, so leaving
         * both live would record every draw twice. */
        s_ready  = 1;
        s_closed = 0;
        rsx_draw_engine_set_backend(&s_engine_backend);
        /* The engine is this backend's default now that every host mode
         * passes both ways. PS3RECOMP_RSX_ENGINE=vtable is the way back, and
         * it stays that way until the vtable path has nothing left to say. */
        rsx_draw_engine_set_default(1);
        if (rsx_draw_engine_enabled() &&
            rsx_draw_engine_init(s_width, s_height) == 0) {
            s_eng_active = 1;
        } else {
            rsx_set_backend(&s_backend_vtable);
        }
        fprintf(stderr, "[RSX metal] %s on %s (%ux%u), guest shaders %s, %s path\n",
                s_headless ? "headless" : "windowed",
                [[s_dev name] UTF8String], s_width, s_height,
                s_guest_shaders ? "on" : (rsx_hlsl_to_msl_available() ? "off (env)" : "off (translator not built)"),
                s_eng_active ? "register-file draw engine" : "vtable");
        s_msl_salt = getenv("MSL_SALT");
        if (s_guest_shaders) pw_start();
        return 0;
    }
}

void rsx_metal_backend_set_layer(void* ca_metal_layer)
{
#if TARGET_OS_IPHONE
    s_ext_layer = (__bridge CAMetalLayer*)ca_metal_layer;
#else
    (void)ca_metal_layer;
#endif
}

void rsx_metal_backend_wait_idle(void)
{
    if (!s_queue) return;
    eng_enc_drain();    /* ENC_THREAD: batches handed over but not yet committed */
    @autoreleasepool {
        /* One queue, so its last command buffer completes after all earlier ones. */
        id<MTLCommandBuffer> cb = [s_queue commandBuffer];
        eng_gpu_commit(cb);
        [cb waitUntilCompleted];
    }
}

/* Background memory trim (iOS, BG_TRIM, default on; BG_TRIM=0 off). A smaller app is less
 * likely to be closed by iOS while in the background. Runs on the RSX thread
 * as it parks, so nothing encodes meanwhile. With the GPU idle it lets go of
 * memory that is refilled on use:
 *   - the texture pool (dropped textures kept for reuse): released;
 *   - the stage ring (upload buffers written fresh for every draw): pages
 *     emptied (purgeable), the buffers stay mapped;
 *   - the geometry memo arena: pages emptied, and the engine forgets every
 *     entry so nothing reads the old bytes.
 * Render targets and cached guest textures stay: they hold the picture.
 * bg_restore makes the buffers non-volatile again before the clock resumes. */
extern void rsx_draw_engine_geo_forget(void);
static int s_bg_trimmed;
static void* s_bg_arena_ptr;
static void* s_bg_ring_ptr[ENG_STAGE_RING];

/* Bytes the Metal device holds now (any thread; 0 before the backend starts). For the
 * iOS memory detail log (IOS_MEM_DETAIL). */
unsigned long long rsx_metal_backend_allocated_bytes(void)
{
    id<MTLDevice> dev = s_dev;
    return dev ? (unsigned long long)[dev currentAllocatedSize] : 0ull;
}

void rsx_metal_backend_bg_trim(void)
{
    if (!s_queue || s_bg_trimmed) return;
    rsx_metal_backend_wait_idle();
    @autoreleasepool {
        u64 pool = 0, ring = 0, arena = 0, kept = 0;
        for (u32 i = 0; i < ENG_MAX_OBJECTS; i++)
            if (s_eng_obj[i]) kept += (u64)s_eng_obj[i].allocatedSize;
        for (u32 k = 0; k < s_pool_n; k++) {
            if (s_pool_tex[k]) pool += (u64)s_pool_tex[k].allocatedSize;
            s_pool_tex[k] = nil;
        }
        s_pool_n = 0;
        s_pool_bytes = 0;
        for (u32 k = 0; k < s_gtp_n; k++) {
            if (s_gtp_tex[k]) pool += (u64)s_gtp_tex[k].allocatedSize;
            s_gtp_tex[k] = nil;
        }
        s_gtp_n = 0;
        s_gtp_bytes = 0;
        for (u32 i = 0; i < ENG_STAGE_RING; i++) {
            s_bg_ring_ptr[i] = NULL;
            if (!s_eng_ring[i].buf) continue;
            ring += (u64)s_eng_ring[i].buf.allocatedSize;
            s_bg_ring_ptr[i] = [s_eng_ring[i].buf contents];
            [s_eng_ring[i].buf setPurgeableState:MTLPurgeableStateEmpty];
        }
        if (s_eng_arena) {
            rsx_draw_engine_geo_forget();
            arena = (u64)s_eng_arena.allocatedSize;
            s_bg_arena_ptr = [s_eng_arena contents];
            [s_eng_arena setPurgeableState:MTLPurgeableStateEmpty];
        }
        const unsigned la_dropped = la_drop_unused();
        s_bg_trimmed = 1;
        s_eng_fcb_valid = 0;        /* FCB_DEDUP compares against the emptied stage */
        if (la_dropped) fprintf(stderr, "[lookahead] trim: %u unused programs let go\n", la_dropped);
        fprintf(stderr, "[ios-mem] trim: texture pool %llu MB, stage ring %llu MB, geometry memo "
                "%llu MB let go; kept: textures and targets %llu MB; Metal total now %llu MB\n",
                (unsigned long long)(pool >> 20), (unsigned long long)(ring >> 20),
                (unsigned long long)(arena >> 20), (unsigned long long)(kept >> 20),
                (unsigned long long)([s_dev currentAllocatedSize] >> 20));
    }
}

void rsx_metal_backend_bg_restore(void)
{
    if (!s_bg_trimmed) return;
    s_bg_trimmed = 0;
    int moved = 0;
    for (u32 i = 0; i < ENG_STAGE_RING; i++) {
        if (!s_eng_ring[i].buf) continue;
        [s_eng_ring[i].buf setPurgeableState:MTLPurgeableStateNonVolatile];
        if ([s_eng_ring[i].buf contents] != s_bg_ring_ptr[i]) moved = 1;
    }
    if (s_eng_ring[s_eng_ring_cur].buf) s_eng_stage = (u8*)[s_eng_ring[s_eng_ring_cur].buf contents];
    if (s_eng_arena) {
        [s_eng_arena setPurgeableState:MTLPurgeableStateNonVolatile];
        if ([s_eng_arena contents] != s_bg_arena_ptr) moved = 1;
    }
    fprintf(stderr, "[ios-mem] trim undone%s\n",
            moved ? ": a buffer MOVED (geometry memo now unsafe)" : ", buffers in place");
}

void rsx_metal_backend_shutdown(void)
{
    @autoreleasepool {
        if (s_ready) rsx_set_backend(NULL);
        if (s_eng_active) rsx_draw_engine_shutdown();
        rsx_draw_engine_set_backend(NULL);
        /* Reclaim every in-flight slot so no command buffer is still
         * referencing the device, queue or textures when they are released,
         * then hand the slots back. libdispatch traps if a semaphore is
         * deallocated while its count is below the value it was created with,
         * so draining without restoring is a crash, not a leak. */
        if (s_inflight) {
            for (int i = 0; i < MTL_MAX_INFLIGHT; i++)
                dispatch_semaphore_wait(s_inflight, DISPATCH_TIME_FOREVER);
            for (int i = 0; i < MTL_MAX_INFLIGHT; i++)
                dispatch_semaphore_signal(s_inflight);
            s_inflight = nil;
        }
#if !TARGET_OS_IPHONE
        if (s_window) { [s_window close]; s_window = nil; }
#endif
        free(s_verts); s_verts = NULL;
        free(s_cb); s_cb = NULL; s_cb_used = s_cb_cap = 0;
        free(s_tex_staging); s_tex_staging = NULL; s_tex_staging_cap = 0;
        s_vert_count = s_rec_count = 0;
        s_guest_draws = s_last_guest_draws = 0;
        clear_caches();
        release_surfaces();
        s_shader_lib = nil;
        s_null_tex   = nil;
        s_default_sampler = nil;
        s_ds_default = nil;
        s_layer     = nil;
        s_offscreen = nil;
        s_depth     = nil;
        s_queue     = nil;
        s_dev       = nil;
        s_ready     = 0;
    }
}

static int pump_messages_impl(void)
{
#if !TARGET_OS_IPHONE
    if (s_headless || !s_ready) return 0;
    @autoreleasepool {
        for (;;) {
            NSEvent* ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:[NSDate distantPast]
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            if (!ev) break;
            [NSApp sendEvent:ev];
        }
        if (s_window && ![s_window isVisible]) s_closed = 1;
    }
#endif
    return s_closed ? -1 : 0;
}

int rsx_metal_backend_pump_messages(void)
{
    if (s_headless || !s_ready) return s_closed ? -1 : 0;
#if !TARGET_OS_IPHONE
    if ([NSThread isMainThread])
        return pump_messages_impl();
    __block int result = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = pump_messages_impl();
    });
    return result;
#else
    return pump_messages_impl();
#endif
}

void rsx_metal_backend_present(void)
{
    if (!s_ready) return;
    /* Under the draw engine the frame belongs to it: a host that drives the
     * flip itself (the harness, the boot smoke title) calls here, and a title
     * whose FIFO carries 0xE944 presents through the engine's own sink. */
    if (s_eng_active) { rsx_draw_engine_present(); return; }
    /* Block only when MTL_MAX_INFLIGHT frames are already queued. */
    if (!s_headless) dispatch_semaphore_wait(s_inflight, DISPATCH_TIME_FOREVER);
    @autoreleasepool {
        id<MTLTexture> target = nil;
        id<CAMetalDrawable> drawable = nil;

        if (s_headless) {
            target = s_offscreen;
        } else {
            drawable = [s_layer nextDrawable];
            if (!drawable) {            /* compositor is busy; skip this frame */
                dispatch_semaphore_signal(s_inflight);
                return;
            }
            target = [drawable texture];
        }
        if (!target) {
            if (!s_headless) dispatch_semaphore_signal(s_inflight);
            return;
        }

        /* The frame's first pass is on the display and clears colour to the
         * last value the guest asked for, which is what this backend has
         * always done and what keeps a frame with no clear in it from
         * presenting an undefined drawable. Depth and stencil start at the
         * nv40 reset values, unless a clear ahead of the first draw says
         * otherwise -- those clears are folded into this pass rather than each
         * opening one of their own. Only display clears fold: one aimed at a
         * surface belongs to a pass somewhere else. */
        MtlClear first;
        memset(&first, 0, sizeof first);
        first.flags   = MTL_CLEAR_COLOR | MTL_CLEAR_DEPTH | MTL_CLEAR_STENCIL;
        first.color   = s_clear_argb;
        first.depth   = 1.0f;
        first.stencil = 0;
        u32 r = 0;
        for (; r < s_rec_count && s_records[r].kind == MTL_REC_CLEAR
                                && s_records[r].u.clear.rt.off == 0; r++) {
            const MtlClear* c = &s_records[r].u.clear;
            if (c->flags & MTL_CLEAR_DEPTH)   first.depth   = c->depth;
            if (c->flags & MTL_CLEAR_STENCIL) first.stencil = c->stencil;
        }
        /* What a pass opened by a target change asks for: no clear flags at
         * all, so every attachment loads what the surface already holds. */
        static const MtlClear load_all = { .flags = 0 };

        /* Designated rather than memset: the buffers are ARC-managed. */
        MtlPassState ps = { .vb = nil, .cbuf = nil };
        if (s_vert_count > 0) {
            ps.vb = [s_dev newBufferWithBytes:s_verts
                                       length:sizeof(MtlVertex) * s_vert_count
                                      options:MTLResourceStorageModeShared];
            if (s_cb_used)
                ps.cbuf = [s_dev newBufferWithBytes:s_cb length:s_cb_used
                                            options:MTLResourceStorageModeShared];
        }

        id<MTLCommandBuffer> cb = [s_queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = begin_pass(cb, target, &first.rt, &first, &ps);
        for (; enc && r < s_rec_count; r++) {
            const MtlRecord* rec = &s_records[r];
            if (rec->kind == MTL_REC_CLEAR) {
                [enc endEncoding];
                enc = begin_pass(cb, target, &rec->u.clear.rt, &rec->u.clear, &ps);
                continue;
            }
            /* A draw aimed somewhere else ends the pass and opens the next,
             * for the same reason a clear does: an encoder is bound to one set
             * of attachments for its whole life. */
            if (!target_same(&rec->u.draw.rt, &ps.rt)) {
                [enc endEncoding];
                enc = begin_pass(cb, target, &rec->u.draw.rt, &load_all, &ps);
                if (!enc) break;
            }
            encode_draw(enc, &rec->u.draw, &ps);
        }
        if (enc) [enc endEncoding];

        if (drawable) eng_present_drawable(cb, drawable);

        if (s_headless) {
            /* The readback below must see a completed frame. */
            eng_gpu_commit(cb);
            [cb waitUntilCompleted];
        } else {
            dispatch_semaphore_t sem = s_inflight;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> _unused) {
                (void)_unused;
                dispatch_semaphore_signal(sem);
            }];
            eng_gpu_commit(cb);        /* no wait: the CPU goes on to the next frame */
        }

        if (s_dropped_records) {
            fprintf(stderr, "[RSX metal] dropped %u record(s) this frame (cap %d records / %u verts)\n",
                    s_dropped_records, MTL_MAX_RECORDS, MTL_MAX_VERTS);
            s_dropped_records = 0;
        }
        s_rec_count  = 0;
        s_vert_count = 0;
        s_cb_used    = 0;
        s_last_guest_draws = s_guest_draws;
        s_guest_draws = 0;
        /* The frame's records are gone, so slots may move now. The command
         * buffer keeps its own references to whatever it still runs. */
        if (s_caches_full) {
            fprintf(stderr, "[RSX metal] cache full (%u VP, %u FP, %u PSO, %u textures,"
                            " %u surface views); cleared\n",
                    s_vp_count, s_fp_count, s_pso_count, s_tex_count, s_rtview_count);
            clear_caches();
        }

        if (s_headless && s_offscreen) {
            u32 px = 0;
            MTLRegion r = MTLRegionMake2D(s_width / 2, s_height / 2, 1, 1);
            [s_offscreen getBytes:&px bytesPerRow:4 fromRegion:r mipmapLevel:0];
            s_last_present_bgra = px;
        }
    }
}

u32 rsx_metal_backend_debug_color(void)     { return s_clear_argb; }
/* Under the draw engine the presented image is a surface of the engine's own,
 * so the sample comes from there rather than from the drawable it was blitted
 * onto: it is the same pixel one step earlier, and it needs no window. */
u32 rsx_metal_backend_readback_center(void)
{
    return s_eng_active ? rsx_draw_engine_readback_center() : s_last_present_bgra;
}
/* The draw engine has no fixed-function fallback: every draw it executes runs
 * the guest's own programs, so its own count is the answer under that path. */
u32 rsx_metal_backend_guest_draws(void)
{
    return s_eng_active ? rsx_draw_engine_guest_draws() : s_last_guest_draws;
}
