#include "fc_usb_descriptors.h"

#include <string.h>

static uint16_t read_le16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t read_le32(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

static uint32_t read_le24(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16);
}

static FCUVCPixelFormatKind classify_guid(const uint8_t guid[16], char fourcc_out[5]) {
    static const uint8_t tail[12] = {
        0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71
    };
    fourcc_out[0] = (guid[0] >= 32 && guid[0] < 127) ? (char)guid[0] : '?';
    fourcc_out[1] = (guid[1] >= 32 && guid[1] < 127) ? (char)guid[1] : '?';
    fourcc_out[2] = (guid[2] >= 32 && guid[2] < 127) ? (char)guid[2] : '?';
    fourcc_out[3] = (guid[3] >= 32 && guid[3] < 127) ? (char)guid[3] : '?';
    fourcc_out[4] = '\0';

    if (memcmp(guid + 4, tail, sizeof(tail)) == 0) {
        if (memcmp(guid, "P010", 4) == 0) return FC_UVC_PIXFMT_P010;
        if (memcmp(guid, "NV12", 4) == 0) return FC_UVC_PIXFMT_NV12;
        if (memcmp(guid, "YUY2", 4) == 0) return FC_UVC_PIXFMT_YUY2;
    }
    return FC_UVC_PIXFMT_UNKNOWN;
}

bool fc_parse_usb_config_descriptor(
    const uint8_t *bytes,
    size_t total_length,
    FCUSBConfigInfo *out_info
) {
    if (!bytes || !out_info || total_length < 9) {
        return false;
    }
    if (bytes[1] != 0x02) { // USB_DT_CONFIG
        return false;
    }

    uint16_t desc_total = read_le16(bytes + 2);
    size_t limit = (desc_total > 0 && desc_total <= total_length) ? desc_total : total_length;

    memset(out_info, 0, sizeof(*out_info));
    out_info->configuration_value = bytes[5];

    int current_class = -1;
    int current_subclass = -1;
    int current_protocol = -1;
    int current_interface = -1;
    int current_alt = 0;

    FCUVCFormatDescriptor *current_format = NULL;
    FCUACAudioStreamDescriptor candidate_audio;
    memset(&candidate_audio, 0, sizeof(candidate_audio));
    bool in_audio_alt = false;
    bool found_audio_control = false;
    uint8_t audio_control_iface = 0;

    size_t offset = 0;
    while (offset + 2 <= limit) {
        uint8_t length = bytes[offset];
        uint8_t type = bytes[offset + 1];
        if (length < 2 || offset + length > limit) {
            return false;
        }
        const uint8_t *d = bytes + offset;

        if (type == 0x04 && length >= 9) {
            // If we were collecting a candidate audio alt setting with an iso IN endpoint, commit it.
            if (in_audio_alt && candidate_audio.endpoint_address != 0 && !out_info->audio.present) {
                candidate_audio.present = true;
                candidate_audio.control_interface = audio_control_iface;
                out_info->audio = candidate_audio;
            }
            in_audio_alt = false;
            memset(&candidate_audio, 0, sizeof(candidate_audio));

            current_interface = d[2];
            current_alt = d[3];
            current_class = d[5];
            current_subclass = d[6];
            current_protocol = d[7];

            if (current_class == 0x0e && current_subclass == 0x01) {
                if (!out_info->has_video_control) {
                    out_info->has_video_control = true;
                    out_info->video_control_interface = (uint8_t)current_interface;
                }
            } else if (current_class == 0x0e && current_subclass == 0x02) {
                if (!out_info->has_video_streaming) {
                    out_info->has_video_streaming = true;
                    out_info->video_streaming_interface = (uint8_t)current_interface;
                }
            } else if (current_class == 0x03 && current_subclass == 0x00) {
                if (!out_info->has_hid) {
                    out_info->has_hid = true;
                    out_info->hid_interface = (uint8_t)current_interface;
                }
            } else if (current_class == 0x01 && current_subclass == 0x01) {
                found_audio_control = true;
                audio_control_iface = (uint8_t)current_interface;
                if (current_protocol == 0x20) {
                    out_info->audio.is_uac2 = true;
                }
            } else if (current_class == 0x01 && current_subclass == 0x02 && current_alt > 0) {
                in_audio_alt = true;
                candidate_audio.streaming_interface = (uint8_t)current_interface;
                candidate_audio.alt_setting = (uint8_t)current_alt;
                candidate_audio.is_uac2 = (current_protocol == 0x20) || out_info->audio.is_uac2;
                if (found_audio_control) {
                    candidate_audio.control_interface = audio_control_iface;
                }
            }
            if (!(current_class == 0x0e && current_subclass == 0x02)) {
                current_format = NULL;
            }
        } else if (type == 0x05 && length >= 7) {
            uint8_t ep_addr = d[2];
            uint8_t ep_attr = d[3];
            uint16_t max_packet = read_le16(d + 4);
            uint8_t interval = d[6];
            if (current_class == 0x0e && current_subclass == 0x02 && (ep_addr & 0x80u)) {
                out_info->video_endpoint_address = ep_addr;
                out_info->video_endpoint_attributes = ep_attr;
                out_info->video_endpoint_max_packet = max_packet;
                out_info->video_endpoint_is_bulk = ((ep_attr & 0x03u) == 0x02u);
            } else if (in_audio_alt && (ep_addr & 0x80u) && ((ep_attr & 0x03u) == 0x01u)) {
                candidate_audio.endpoint_address = ep_addr;
                candidate_audio.max_packet_size = max_packet;
                candidate_audio.interval = interval;
            }
        } else if (type == 0x24 && length >= 3) {
            uint8_t subtype = d[2];
            if (current_class == 0x0e && current_subclass == 0x01 && subtype == 0x01 && length >= 5) {
                // VC_HEADER: bcdUVC at bytes 3..4
                out_info->bcd_uvc = read_le16(d + 3);
            } else if (current_class == 0x0e && current_subclass == 0x02) {
                if (subtype == 0x04 && length >= 27) {
                    // VS_FORMAT_UNCOMPRESSED
                    if (out_info->format_count < FC_MAX_UVC_FORMATS) {
                        FCUVCFormatDescriptor *fmt = &out_info->formats[out_info->format_count++];
                        memset(fmt, 0, sizeof(*fmt));
                        fmt->format_index = d[3];
                        memcpy(fmt->guid, d + 5, 16);
                        fmt->kind = classify_guid(fmt->guid, fmt->fourcc);
                        fmt->bits_per_pixel = d[21];
                        current_format = fmt;
                    } else {
                        current_format = NULL;
                    }
                } else if (subtype == 0x05 && length >= 30 && current_format != NULL) {
                    // VS_FRAME_UNCOMPRESSED
                    if (current_format->frame_count < FC_MAX_UVC_FRAMES) {
                        FCUVCFrameDescriptor *fr = &current_format->frames[current_format->frame_count++];
                        memset(fr, 0, sizeof(*fr));
                        fr->frame_index = d[3];
                        fr->width = read_le16(d + 5);
                        fr->height = read_le16(d + 7);
                        fr->min_bitrate = read_le32(d + 9);
                        fr->max_bitrate = read_le32(d + 13);
                        fr->max_video_frame_buffer_size = read_le32(d + 17);
                        fr->default_frame_interval = read_le32(d + 21);
                        uint8_t interval_type = d[25];
                        if (interval_type == 0) {
                            if (length >= 38) {
                                fr->continuous_intervals = true;
                                fr->min_interval = read_le32(d + 26);
                                fr->max_interval = read_le32(d + 30);
                                fr->interval_step = read_le32(d + 34);
                            }
                        } else {
                            uint8_t max_entries = interval_type;
                            size_t avail = (length > 26) ? (size_t)(length - 26) / 4u : 0u;
                            if (max_entries > avail) max_entries = (uint8_t)avail;
                            if (max_entries > FC_MAX_FRAME_INTERVALS) max_entries = FC_MAX_FRAME_INTERVALS;
                            fr->interval_count = max_entries;
                            for (uint8_t i = 0; i < max_entries; ++i) {
                                fr->intervals[i] = read_le32(d + 26 + i * 4);
                            }
                        }
                    }
                } else if (subtype == 0x0d && length >= 6 && current_format != NULL) {
                    // VS_COLORFORMAT
                    current_format->has_color_format = true;
                    current_format->color_primaries = d[3];
                    current_format->transfer_characteristics = d[4];
                    current_format->matrix_coefficients = d[5];
                }
            } else if (in_audio_alt && subtype == 0x02 && length >= 6) {
                // UAC1 AS_FORMAT_TYPE / UAC2 AS_FORMAT_TYPE
                if (!candidate_audio.is_uac2 && d[3] == 0x01 && length >= 8) {
                    // UAC1 FORMAT_TYPE_I
                    candidate_audio.has_format_type = true;
                    candidate_audio.channels = d[4];
                    candidate_audio.subframe_size = d[5];
                    candidate_audio.bit_resolution = d[6];
                    uint8_t sam_freq_type = d[7];
                    if (sam_freq_type == 0) {
                        if (length >= 14) {
                            candidate_audio.continuous_sample_rate = true;
                            candidate_audio.min_sample_rate = read_le24(d + 8);
                            candidate_audio.max_sample_rate = read_le24(d + 11);
                        }
                    } else {
                        uint8_t count = sam_freq_type;
                        size_t avail = (length > 8) ? (size_t)(length - 8) / 3u : 0u;
                        if (count > avail) count = (uint8_t)avail;
                        if (count > FC_MAX_AUDIO_SAMPLE_RATES) count = FC_MAX_AUDIO_SAMPLE_RATES;
                        candidate_audio.sample_rate_count = count;
                        for (uint8_t i = 0; i < count; ++i) {
                            candidate_audio.sample_rates[i] = read_le24(d + 8 + i * 3);
                        }
                    }
                } else if (candidate_audio.is_uac2 && d[3] == 0x01 && length >= 6) {
                    candidate_audio.has_format_type = true;
                    candidate_audio.subframe_size = d[4];
                    candidate_audio.bit_resolution = d[5];
                }
            }
        }

        offset += length;
    }

    if (in_audio_alt && candidate_audio.endpoint_address != 0 && !out_info->audio.present) {
        candidate_audio.present = true;
        candidate_audio.control_interface = audio_control_iface;
        out_info->audio = candidate_audio;
    }

    return true;
}

size_t fc_uvc_expected_frame_bytes(
    FCUVCPixelFormatKind kind,
    uint32_t width,
    uint32_t height,
    uint8_t bits_per_pixel
) {
    if (width == 0 || height == 0) {
        return 0;
    }
    switch (kind) {
        case FC_UVC_PIXFMT_P010:
            // P010: 16-bit Y plane (W*H*2) + interleaved 16-bit CbCr plane ((W/2)*(H/2)*4 = W*H)
            return (size_t)width * (size_t)height * 3u;
        case FC_UVC_PIXFMT_NV12:
            return (size_t)width * (size_t)height * 3u / 2u;
        case FC_UVC_PIXFMT_YUY2:
            return (size_t)width * (size_t)height * 2u;
        case FC_UVC_PIXFMT_UNKNOWN:
        default:
            if (bits_per_pixel == 0) return 0;
            return ((size_t)width * (size_t)height * (size_t)bits_per_pixel) / 8u;
    }
}

const FCUVCFormatDescriptor *fc_find_uvc_format(
    const FCUSBConfigInfo *info,
    uint8_t format_index
) {
    if (!info) return NULL;
    for (uint8_t i = 0; i < info->format_count; ++i) {
        if (info->formats[i].format_index == format_index) {
            return &info->formats[i];
        }
    }
    return NULL;
}

const FCUVCFrameDescriptor *fc_find_uvc_frame(
    const FCUVCFormatDescriptor *format,
    uint8_t frame_index
) {
    if (!format) return NULL;
    for (uint8_t i = 0; i < format->frame_count; ++i) {
        if (format->frames[i].frame_index == frame_index) {
            return &format->frames[i];
        }
    }
    return NULL;
}
