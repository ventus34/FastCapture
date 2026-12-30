#ifndef FC_UVC_FRAME_H
#define FC_UVC_FRAME_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FCUVCFrameMetadata {
    bool has_pts;
    uint32_t pts;
    bool has_scr;
    uint32_t scr;
    uint16_t sof;
    uint8_t fid;
    size_t length;
} FCUVCFrameMetadata;

typedef struct FCUVCFrameAssembler {
    size_t length;
    uint8_t fid;
    bool synchronized;
    bool collecting;
    bool discarding;

    bool has_pts;
    uint32_t pts;
    bool has_scr;
    uint32_t scr;
    uint16_t sof;

    uint64_t error_packets;
    uint64_t rejected_frames;
    uint64_t completed_frames;
    uint64_t invalid_headers;
} FCUVCFrameAssembler;

void fc_uvc_assembler_reset(FCUVCFrameAssembler *assembler);

/*
 * Append one complete UVC bulk payload into dest (of size expected).
 * Skips through the first EOF after reset so mid-frame starts are discarded.
 * Returns true when a complete, error-free frame of exact length `expected`
 * has been assembled in `dest`, populating `out_meta` if non-NULL.
 */
bool fc_uvc_assembler_append(
    FCUVCFrameAssembler *assembler,
    const uint8_t *payload,
    size_t payload_length,
    uint8_t *dest,
    size_t expected,
    FCUVCFrameMetadata *out_meta
);

#ifdef __cplusplus
}
#endif

#endif
