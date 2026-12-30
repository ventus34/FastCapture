#include "fc_uvc_frame.h"

#include <string.h>

static uint32_t fc_read_le32(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

void fc_uvc_assembler_reset(FCUVCFrameAssembler *assembler) {
    if (!assembler) {
        return;
    }
    memset(assembler, 0, sizeof(*assembler));
}

bool fc_uvc_assembler_append(
    FCUVCFrameAssembler *assembler,
    const uint8_t *payload,
    size_t payload_length,
    uint8_t *dest,
    size_t expected,
    FCUVCFrameMetadata *out_meta
) {
    enum {
        FC_UVC_FID = 1u << 0,
        FC_UVC_EOF = 1u << 1,
        FC_UVC_PTS = 1u << 2,
        FC_UVC_SCR = 1u << 3,
        FC_UVC_ERR = 1u << 6
    };

    if (!assembler || !payload || !dest || expected == 0 || payload_length < 2) {
        if (assembler) {
            assembler->length = 0;
            assembler->collecting = false;
            assembler->discarding = true;
            assembler->invalid_headers += 1;
        }
        return false;
    }

    size_t header_length = payload[0];
    uint8_t flags = payload[1];
    size_t min_header = 2;
    bool has_pts = (flags & FC_UVC_PTS) != 0;
    bool has_scr = (flags & FC_UVC_SCR) != 0;
    if (has_pts) min_header += 4;
    if (has_scr) min_header += 6;

    if (header_length < min_header || header_length > payload_length) {
        assembler->length = 0;
        assembler->collecting = false;
        assembler->discarding = true;
        assembler->synchronized = false;
        assembler->invalid_headers += 1;
        return false;
    }

    uint8_t fid = flags & FC_UVC_FID;
    bool eof = (flags & FC_UVC_EOF) != 0;
    bool error = (flags & FC_UVC_ERR) != 0;

    if (error) {
        assembler->error_packets += 1;
    }

    if (!assembler->synchronized) {
        if (eof) {
            assembler->fid = fid;
            assembler->synchronized = true;
            assembler->collecting = false;
            assembler->discarding = false;
            assembler->length = 0;
            assembler->has_pts = false;
            assembler->has_scr = false;
            assembler->pts = 0;
            assembler->scr = 0;
            assembler->sof = 0;
        }
        return false;
    }

    if (fid != assembler->fid) {
        if (assembler->collecting) {
            // Previous frame ended without EOF — count as rejected and restart with new FID.
            assembler->rejected_frames += 1;
        }
        assembler->fid = fid;
        assembler->length = 0;
        assembler->collecting = true;
        assembler->discarding = false;
        assembler->has_pts = false;
        assembler->has_scr = false;
        assembler->pts = 0;
        assembler->scr = 0;
        assembler->sof = 0;
    }

    if (!assembler->collecting) {
        if (eof) {
            assembler->fid = fid;
        }
        return false;
    }

    // Extract timing metadata from header
    size_t offset = 2;
    if (has_pts) {
        assembler->has_pts = true;
        assembler->pts = fc_read_le32(payload + offset);
        offset += 4;
    }
    if (has_scr) {
        assembler->has_scr = true;
        assembler->scr = fc_read_le32(payload + offset);
        assembler->sof = (uint16_t)(((uint16_t)payload[offset + 4] | ((uint16_t)payload[offset + 5] << 8)) & 0x07FFu);
    }

    if (error) {
        assembler->length = 0;
        assembler->discarding = true;
    }

    size_t data_length = payload_length - header_length;
    if (!assembler->discarding) {
        if (assembler->length > expected || data_length > expected - assembler->length) {
            assembler->length = 0;
            assembler->discarding = true;
        } else if (data_length > 0) {
            memcpy(dest + assembler->length, payload + header_length, data_length);
            assembler->length += data_length;
        }
    }

    if (!eof) {
        return false;
    }

    bool complete = !assembler->discarding && assembler->length == expected;
    if (complete) {
        assembler->completed_frames += 1;
        if (out_meta) {
            out_meta->has_pts = assembler->has_pts;
            out_meta->pts = assembler->pts;
            out_meta->has_scr = assembler->has_scr;
            out_meta->scr = assembler->scr;
            out_meta->sof = assembler->sof;
            out_meta->fid = fid;
            out_meta->length = assembler->length;
        }
    } else {
        assembler->rejected_frames += 1;
    }

    assembler->length = 0;
    assembler->collecting = false;
    assembler->discarding = false;
    assembler->fid = fid;
    return complete;
}
