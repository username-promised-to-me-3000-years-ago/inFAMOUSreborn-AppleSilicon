/* ps3recomp - tests/lwsync_stress/ppu_recomp.h
 *
 * Stand-in for the lifter's per-game ppu_recomp.h. runtime/ppu/ppu_sysprx.cpp
 * only needs ppu_context from it, and the field layout of the generated header
 * matches runtime/ppu/ppu_context.h exactly, so this test uses that one. */
#pragma once
#include "ppu/ppu_context.h"
