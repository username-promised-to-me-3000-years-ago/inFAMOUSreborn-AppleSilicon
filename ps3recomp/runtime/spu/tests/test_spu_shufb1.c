/* spu_shufb1(a, c) (spu_helpers_vec.h, arm64 SPU_U128_VECARGS: shufb with both sources the same register,
 * one TBL on a) must equal spu_shufb_ref(a, a, c) for every control byte value. spu_merge.py --shuf1 emits it.
 * Build: cc -O2 -DSPU_U128_VECARGS -I<ps3recomp>/runtime/spu -I<ps3recomp>/include test_spu_shufb1.c */
#include "../spu_helpers.h"
#include "../spu_helpers_vec.h"
#include <stdio.h>
#include <stdlib.h>

int main(void)
{
#if !defined(spu_shufb1)
    puts("test_spu_shufb1: no spu_shufb1 macro in this build, nothing to compare");
    return 0;
#else
    srand(4242);
    long n = 0;
    for (int it = 0; it < 20000; it++) {
        u128 a, c;
        for (int i = 0; i < 16; i++) a._u8[i] = (uint8_t)rand();
        for (int base = 0; base < 256; base += 16) {      /* every control byte value in every lane */
            for (int i = 0; i < 16; i++) c._u8[i] = (uint8_t)(base + ((i + it) & 15));
            u128 x = spu_shufb1(a, c), y = spu_shufb_ref(a, a, c), z = spu_shufb(a, a, c);
            if (memcmp(&x, &y, 16) || memcmp(&x, &z, 16)) {
                printf("test_spu_shufb1: MISMATCH at iteration %d base 0x%02X\n", it, base);
                return 1;
            }
            n++;
        }
    }
    printf("test_spu_shufb1: ok (%ld cases, all 256 control values per lane)\n", n);
    return 0;
#endif
}
