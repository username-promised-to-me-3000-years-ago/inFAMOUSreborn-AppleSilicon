# ps3recomp - tests/lwsync_stress
#
# Stress test for the sysPrxForUser lightweight sync HLE (sys_lwmutex_*,
# sys_lwcond_*, sys_spinlock_* in runtime/ppu/ppu_sysprx.cpp). Sibling of
# tests/sync_stress, which covers the lv2 kernel objects.
#
# Build (POSIX):
#   cmake -S tests/lwsync_stress -B build/lwsync_stress -G Ninja && ninja -C build/lwsync_stress
# ThreadSanitizer build:
#   cmake -S tests/lwsync_stress -B <dir> -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
#     -DCMAKE_C_FLAGS="-fsanitize=thread -fno-omit-frame-pointer -ffp-contract=off" \
#     -DCMAKE_CXX_FLAGS="-fsanitize=thread -fno-omit-frame-pointer -ffp-contract=off" \
#     -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=thread"
# Run:
#   ./lwsync_stress [seed] [game|strict|old|sem]
#
# POSIX only for now: it drives the HLE through runtime/platform/win32_compat.c.
cmake_minimum_required(VERSION 3.20)
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    project(lwsync_stress LANGUAGES C CXX)
    enable_testing()
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
get_filename_component(PS3RECOMP_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)

add_executable(lwsync_stress
    main.cpp
    "${PS3RECOMP_ROOT}/runtime/platform/win32_compat.c"
)
# This directory first: its ppu_recomp.h stands in for the lifter's.
target_include_directories(lwsync_stress PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${PS3RECOMP_ROOT}/runtime"
    "${PS3RECOMP_ROOT}/include"
)
target_compile_options(lwsync_stress PRIVATE -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter)
find_package(Threads REQUIRED)
target_link_libraries(lwsync_stress PRIVATE Threads::Threads)

foreach(mode game strict old sem)
    add_test(NAME lwsync_${mode} COMMAND lwsync_stress 1 ${mode})
    set_tests_properties(lwsync_${mode} PROPERTIES LABELS "stress;runtime;sync" TIMEOUT 180)
endforeach()
