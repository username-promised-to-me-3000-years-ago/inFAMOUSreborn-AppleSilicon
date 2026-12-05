# PORT_SPU_FT_SLOT (Apple): build-time copy of a lifted SPU source whose spu_fasttail patch declares
#     extern SPU_FT_TLS int g_spu_fast_tail;
# With the SPU hot block (spu_context.h, SPU_HOT_TLS) the copy reads the same flag from the block
# (SPU_HOT.fast_tail, one inline TSD read, shared with g_spu_trampoline_fn) instead of a Darwin
# thread-local (_tlv_get_addr per SPU_FAST_XFER). The runtime writes both (spu_lifted_thread.c).
# Only that one line changes; the patched source itself is not touched.
# Usage: cmake -DIN=<spu_recomp*.c> -DOUT=<copy.c> -P spu_ft_slot.cmake
file(READ "${IN}" _s)
set(_old "extern SPU_FT_TLS int g_spu_fast_tail;")
string(FIND "${_s}" "${_old}" _at)
if(_at LESS 0)
    message(FATAL_ERROR "spu_ft_slot: no '${_old}' in ${IN}")
endif()
set(_new "#if defined(SPU_HOT_TLS)   /* PORT_SPU_FT_SLOT (infamous-recomp/tools/spu_ft_slot.cmake) */
#  define g_spu_fast_tail (SPU_HOT.fast_tail)
#else
${_old}
#endif")
string(REPLACE "${_old}" "${_new}" _s "${_s}")
file(WRITE "${OUT}.tmp" "${_s}")
file(RENAME "${OUT}.tmp" "${OUT}")
