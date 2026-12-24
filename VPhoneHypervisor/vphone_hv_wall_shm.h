#pragma once

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

#define VPHONE_WALL_SHM_MAGIC          0x42465056U /* 'VPFB' */
#define VPHONE_WALL_SHM_VERSION        1U
#define VPHONE_WALL_SHM_SLOTS          3U
#define VPHONE_WALL_SHM_HEADER_BYTES   4096U
#define VPHONE_WALL_SHM_PAGE_ALIGN     16384U
#define VPHONE_WALL_SHM_ROW_ALIGN      256U
#define VPHONE_WALL_SHM_FMT_BGRA8      80U

#define VPHONE_WALL_SHM_FLAG_ACTIVE    (1U << 0)
#define VPHONE_WALL_SHM_FLAG_RESIZE    (1U << 1)
#define VPHONE_WALL_SHM_FLAG_CLOSED    (1U << 2)

/* Fixed-layout cross-process header mirrored in VPhoneSharedFrameHeader.swift. */
typedef struct vphone_wall_shm_header {
    uint32_t magic;
    uint32_t version;
    _Atomic uint32_t generation;
    _Atomic uint32_t state_flags;
    _Atomic uint64_t frame_seq;
    _Atomic uint32_t front_idx;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    _Atomic uint32_t orientation_deg;
    uint32_t reserved;
    uint64_t slot_offsets[VPHONE_WALL_SHM_SLOTS];
    uint64_t slot_bytes;
} vphone_wall_shm_header_t;

_Static_assert(offsetof(vphone_wall_shm_header_t, magic) == 0, "magic offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, version) == 4, "version offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, generation) == 8, "generation offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, state_flags) == 12, "state_flags offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, frame_seq) == 16, "frame_seq offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, front_idx) == 24, "front_idx offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, width) == 28, "width offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, height) == 32, "height offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, bytes_per_row) == 36, "bytes_per_row offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, pixel_format) == 40, "pixel_format offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, orientation_deg) == 44, "orientation_deg offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, reserved) == 48, "reserved offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, slot_offsets) == 56, "slot_offsets offset");
_Static_assert(offsetof(vphone_wall_shm_header_t, slot_bytes) == 80, "slot_bytes offset");
