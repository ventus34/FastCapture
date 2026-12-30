#ifndef FC_USB_DESCRIPTORS_H
#define FC_USB_DESCRIPTORS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FC_MAX_UVC_FORMATS 8
#define FC_MAX_UVC_FRAMES 16
#define FC_MAX_FRAME_INTERVALS 16
#define FC_MAX_AUDIO_SAMPLE_RATES 8

typedef enum FCUVCPixelFormatKind {
    FC_UVC_PIXFMT_UNKNOWN = 0,
    FC_UVC_PIXFMT_YUY2 = 1,
    FC_UVC_PIXFMT_NV12 = 2,
    FC_UVC_PIXFMT_P010 = 3
} FCUVCPixelFormatKind;

typedef struct FCUVCFrameDescriptor {
    uint8_t frame_index;
    uint16_t width;
    uint16_t height;
    uint32_t default_frame_interval; // 100 ns units
    uint32_t min_bitrate;
    uint32_t max_bitrate;
    uint32_t max_video_frame_buffer_size;
    uint8_t interval_count;
    uint32_t intervals[FC_MAX_FRAME_INTERVALS]; // 100 ns units
    bool continuous_intervals;
    uint32_t min_interval;
    uint32_t max_interval;
    uint32_t interval_step;
} FCUVCFrameDescriptor;

typedef struct FCUVCFormatDescriptor {
    uint8_t format_index;
    FCUVCPixelFormatKind kind;
    char fourcc[5];
    uint8_t guid[16];
    uint8_t bits_per_pixel;
    uint8_t color_primaries;
    uint8_t transfer_characteristics;
    uint8_t matrix_coefficients;
    bool has_color_format;
    uint8_t frame_count;
    FCUVCFrameDescriptor frames[FC_MAX_UVC_FRAMES];
} FCUVCFormatDescriptor;

typedef struct FCUACAudioStreamDescriptor {
    bool present;
    bool is_uac2;
    uint8_t control_interface;
    uint8_t streaming_interface;
    uint8_t alt_setting;
    uint8_t endpoint_address;
    uint16_t max_packet_size;
    uint8_t interval;
    uint8_t channels;
    uint8_t subframe_size;
    uint8_t bit_resolution;
    uint8_t sample_rate_count;
    uint32_t sample_rates[FC_MAX_AUDIO_SAMPLE_RATES];
    bool continuous_sample_rate;
    uint32_t min_sample_rate;
    uint32_t max_sample_rate;
    bool has_format_type;
} FCUACAudioStreamDescriptor;

typedef struct FCUSBConfigInfo {
    uint8_t configuration_value;
    uint16_t bcd_uvc;
    bool has_video_control;
    uint8_t video_control_interface;
    bool has_video_streaming;
    uint8_t video_streaming_interface;
    uint8_t video_endpoint_address;
    uint8_t video_endpoint_attributes;
    uint16_t video_endpoint_max_packet;
    bool video_endpoint_is_bulk;
    bool has_hid;
    uint8_t hid_interface;
    uint8_t format_count;
    FCUVCFormatDescriptor formats[FC_MAX_UVC_FORMATS];
    FCUACAudioStreamDescriptor audio;
} FCUSBConfigInfo;

/*
 * Parse a USB configuration descriptor blob into structured UVC, HID, and UAC
 * metadata. Returns true if the descriptor header was valid and parsed.
 */
bool fc_parse_usb_config_descriptor(
    const uint8_t *bytes,
    size_t total_length,
    FCUSBConfigInfo *out_info
);

/* Compute exact uncompressed frame byte count for a given pixel format & dimensions. */
size_t fc_uvc_expected_frame_bytes(
    FCUVCPixelFormatKind kind,
    uint32_t width,
    uint32_t height,
    uint8_t bits_per_pixel
);

/* Find a specific format/frame descriptor inside parsed config info. */
const FCUVCFormatDescriptor *fc_find_uvc_format(
    const FCUSBConfigInfo *info,
    uint8_t format_index
);

const FCUVCFrameDescriptor *fc_find_uvc_frame(
    const FCUVCFormatDescriptor *format,
    uint8_t frame_index
);

#ifdef __cplusplus
}
#endif

#endif
