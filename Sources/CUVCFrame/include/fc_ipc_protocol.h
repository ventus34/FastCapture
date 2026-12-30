#ifndef FC_IPC_PROTOCOL_H
#define FC_IPC_PROTOCOL_H

#include <stdint.h>
#include <stdatomic.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <mach/mach_time.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline int fc_shm_open_create(const char *name, int oflag, uint16_t mode) {
    return shm_open(name, oflag, (mode_t)mode);
}

static inline uint64_t fc_monotonic_now_ns(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    uint64_t ticks = mach_absolute_time();
    return (uint64_t)(((__uint128_t)ticks * tb.numer) / tb.denom);
}

#define FC_IPC_MAGIC            0x46435031u /* "FCP1" */
#define FC_IPC_VERSION          1u
#define FC_SHM_VIDEO_SLOTS      4u
#define FC_SHM_AUDIO_FRAMES     32768u /* ~682 ms at 48 kHz stereo */
#define FC_SHM_AUDIO_CHANNELS   2u
#define FC_SHM_AUDIO_BYTES      (FC_SHM_AUDIO_FRAMES * FC_SHM_AUDIO_CHANNELS * sizeof(float))

/* Commands sent from FastCapture.app -> FastCaptureUSBHelper */
typedef enum FCIPCControlType {
    FC_IPC_CMD_STOP           = 1,
    FC_IPC_CMD_SET_TONEMAP    = 2,
    FC_IPC_CMD_POLL_INFOFRAME = 3
} FCIPCControlType;

typedef struct FCIPCControlMessage {
    uint32_t type;
    uint32_t value;
    uint64_t reserved;
} FCIPCControlMessage;

/* Events sent from FastCaptureUSBHelper -> FastCapture.app */
typedef enum FCIPCEventType {
    FC_IPC_EVT_READY            = 1,
    FC_IPC_EVT_VIDEO_FRAME      = 2,
    FC_IPC_EVT_AUDIO_CHUNK      = 3,
    FC_IPC_EVT_INFOFRAME_UPDATE = 4,
    FC_IPC_EVT_ERROR            = 5,
    FC_IPC_EVT_STOPPED          = 6
} FCIPCEventType;

typedef struct FCIPCEventMessage {
    uint32_t type;
    uint32_t slot_or_status;
    uint64_t sequence;
    uint64_t host_time_ns;
    uint32_t aux0; /* frame bytes / audio frame count / eotf */
    uint32_t aux1; /* pts / sample rate */
} FCIPCEventMessage;

typedef struct FCVideoSlotMeta {
    uint64_t sequence;
    uint64_t host_time_ns;
    uint32_t bytes;
    uint32_t pts;
    uint32_t scr;
    uint16_t sof;
    uint8_t  fid;
    uint8_t  flags; /* bit 0: has_pts, bit 1: has_scr */
} FCVideoSlotMeta;

/*
 * Shared memory layout:
 * [0 .. sizeof(FCSharedMemoryHeader))              Header (aligned to 4096 bytes via video_offset)
 * [video_offset .. video_offset + slot_count * slot_stride)   Raw P010 video slots
 * [audio_offset .. audio_offset + audio_capacity_bytes)       Interleaved Float32 stereo ring buffer
 */
typedef struct FCSharedMemoryHeader {
    uint32_t magic;
    uint32_t version;

    /* Negotiated video format */
    uint32_t width;
    uint32_t height;
    uint32_t pixel_format_fourcc; /* e.g. 'x420' */
    uint32_t frame_bytes;
    uint32_t slot_count;
    uint32_t slot_stride;
    uint64_t video_offset;

    uint32_t negotiated_format_index;
    uint32_t negotiated_frame_index;
    uint32_t negotiated_interval; /* 100 ns units */
    uint32_t uvc_clock_hz;
    uint32_t uvc_payload_size;
    uint16_t bcd_uvc;
    uint8_t  tonemap_command_sent;
    uint8_t  tonemap_enabled_state;

    /* HDMI DR InfoFrame:
     * infoframe_valid:
     *   0 = unavailable / not queried / invalid non-zero packet
     *   1 = valid CTA-861-G DR InfoFrame in infoframe_bytes
     *   2 = queried and absent (all-zero bytes 0..29 -> SDR signal)
     */
    uint8_t  infoframe_valid;
    uint8_t  infoframe_bytes[32];
    uint8_t  reserved0[3];

    /* Runtime status & counters */
    uint32_t stop_requested;
    uint64_t completed_frames;
    uint64_t rejected_frames;
    uint64_t error_packets;
    uint64_t invalid_headers;

    /* Audio ring buffer metadata */
    uint32_t audio_active;
    uint32_t audio_sample_rate;
    uint32_t audio_channels;
    uint32_t audio_capacity_frames;
    uint64_t audio_offset;
    uint64_t audio_write_frame_index; /* Monotonic frame count written by helper */
    uint64_t audio_read_frame_index;  /* Monotonic frame count read by app */
    uint64_t audio_underruns;
    uint64_t audio_overruns;
    int32_t  audio_status_code;
    uint32_t audio_bits_per_sample;

    /* Per-slot video metadata */
    FCVideoSlotMeta video_slots[FC_SHM_VIDEO_SLOTS];

    /* Helper error string (UTF-8, NUL-terminated) */
    char status_message[256];
} FCSharedMemoryHeader;

static inline uint64_t fc_align_up_4096(uint64_t value) {
    return (value + 4095ull) & ~4095ull;
}

static inline uint64_t fc_shm_video_offset(void) {
    return fc_align_up_4096(sizeof(FCSharedMemoryHeader));
}

static inline uint64_t fc_shm_total_size(uint32_t slot_count, uint32_t slot_stride) {
    uint64_t v_off = fc_shm_video_offset();
    uint64_t v_len = (uint64_t)slot_count * (uint64_t)slot_stride;
    uint64_t a_off = fc_align_up_4096(v_off + v_len);
    return fc_align_up_4096(a_off + FC_SHM_AUDIO_BYTES);
}

static inline uint64_t fc_shm_audio_offset(uint32_t slot_count, uint32_t slot_stride) {
    return fc_align_up_4096(fc_shm_video_offset() + (uint64_t)slot_count * (uint64_t)slot_stride);
}

#ifdef __cplusplus
}
#endif

#endif
