/*
 * ps3recomp - PPU_TRAMP_SLOT (Apple arm64): g_trampoline_fn without _tlv_get_addr.
 *
 * The lifted PPU code declares one thread-local, g_trampoline_fn, and its
 * DRAIN_TRAMPOLINE reads it after every call (~2k sites per TU, more after
 * inlining). On Darwin every such access is a call to _tlv_get_addr.
 *
 * This header is force-included (-include, CMake PORT_PPU_TRAMP_SLOT) into the
 * lifted PPU TUs only, before their ppu_recomp.h. It makes the name a macro for
 * a slot lookup: this thread's ADDRESS of the same thread-local, kept in a
 * pthread TSD slot of our own and read inline (TPIDRRO_EL0, as PPU_FAST_TLS
 * and spu_hot() do). The storage is unchanged -- the runtime (ppu_loader.cpp,
 * ppu_ss_probe.cpp) keeps using the thread-local by name -- so every read and
 * write lands in the same object as before. Exact by construction.
 *
 * The generated declaration
 *     extern "C" PPU_THREAD_LOCAL void (*g_trampoline_fn)(void*);
 * expands to
 *     extern "C" void (*(*ppu_tramp_slot()))(void*);
 * a plain redeclaration of the inline function below (PPU_THREAD_LOCAL is
 * empty here; the lifted TUs use it for nothing else).
 *
 * g_ppu_tramp_key < 0 (start value, PPU_TRAMP_SLOT=0, the off phase of
 * PPU_TRAMP_SLOT_PHASE) and a thread whose slot is still empty both go out of
 * line to ppu_tramp_fill (fills the slot, or returns the thread-local's address
 * when off). The thread-local is not touched inline: clang hoists a Darwin TLV
 * address to the top of the function, which would put one _tlv_get_addr call
 * back into every lifted function. So the off path is the old access plus one
 * call: a phase A/B is a little biased; PORT_PPU_TRAMP_SLOT=OFF = old code.
 * Not an Apple arm64 C++ TU: this header does nothing, the old code builds.
 */
#ifndef PS3RECOMP_PPU_TRAMP_SLOT_H
#define PS3RECOMP_PPU_TRAMP_SLOT_H

#if defined(__APPLE__) && defined(__aarch64__) && defined(__clang__) && defined(__cplusplus)
#include <stdint.h>

#define PPU_THREAD_LOCAL   /* empty: the only lifted thread-local becomes the slot below */

typedef void (*ppu_tramp_fn_t)(void*);
extern "C" {
extern long g_ppu_tramp_key;   /* TSD slot index; < 0 = old access (ppu_loader.cpp) */
ppu_tramp_fn_t* ppu_tramp_fill(void);   /* first use on a thread (fills its slot), or off */
/* The lookup is one asm block with no memory operand: clang treats it as a pure value and computes it once per
 * lifted function (it is the same for the whole thread), so a drain is one load and a test. A stale value is still
 * this thread's address of the same object (slot and fill give the same address), so a key change is safe at any
 * time. p == 0 (off, or the slot not filled yet) = through ppu_tramp_fill. */
inline __attribute__((always_inline)) ppu_tramp_fn_t* ppu_tramp_slot(void)
{
    ppu_tramp_fn_t* p;
    uintptr_t t, k;
    __asm__("ldr %2, [%3]\n\t"
            "tbnz %2, #63, 1f\n\t"
            "mrs %1, tpidrro_el0\n\t"
            "and %1, %1, #0xfffffffffffffff8\n\t"
            "ldr %0, [%1, %2, lsl #3]\n\t"
            "b 2f\n"
            "1:\tmov %0, #0\n"
            "2:"
            : "=&r"(p), "=&r"(t), "=&r"(k) : "r"(&g_ppu_tramp_key));
    if (__builtin_expect(p != 0, 1)) return p;
    return ppu_tramp_fill();
}
}
#define g_trampoline_fn (*ppu_tramp_slot())
#endif

#endif /* PS3RECOMP_PPU_TRAMP_SLOT_H */
