#include "fc_elgato_hid.h"

#include <string.h>

static uint16_t read_le16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

void fc_elgato_build_tonemap_report(uint8_t out[FC_ELGATO_HID_OUTPUT_BYTES], bool enabled) {
    memset(out, 0, FC_ELGATO_HID_OUTPUT_BYTES);
    out[0] = FC_ELGATO_HID_REPORT_ID_OUTPUT;
    out[1] = 0x06;
    out[2] = 0x06; // writeI2C
    out[3] = 0x55; // MCU address
    out[4] = 0x02; // payload length
    out[5] = 0x0a; // toneMapping register
    out[6] = enabled ? 0x01 : 0x00;
}

void fc_elgato_build_hdr_query_report(uint8_t out[FC_ELGATO_HID_OUTPUT_BYTES]) {
    memset(out, 0, FC_ELGATO_HID_OUTPUT_BYTES);
    out[0] = FC_ELGATO_HID_REPORT_ID_OUTPUT;
    out[1] = 0x06;
    out[2] = 0x07; // readI2C
    out[3] = 0x55; // MCU address
    out[4] = 0x01; // address length
    out[5] = 0x09; // HDMI HDR status packet register
    out[6] = FC_ELGATO_INFOFRAME_BYTES; // 32 bytes
}

FCHDMIInfoFrameStatus fc_elgato_classify_hdr_report(
    const uint8_t *report,
    size_t report_length,
    FCHDMIHDRInfoFrame *out_info
) {
    if (!out_info) {
        return FC_HDMI_INFOFRAME_INVALID;
    }
    memset(out_info, 0, sizeof(*out_info));
    out_info->eotf = FC_HDMI_EOTF_UNKNOWN;

    if (!report || report_length != 1u + FC_ELGATO_INFOFRAME_BYTES) {
        return FC_HDMI_INFOFRAME_INVALID;
    }
    if (report[0] != 0x00 && report[0] != FC_ELGATO_HID_REPORT_ID_INPUT) {
        return FC_HDMI_INFOFRAME_INVALID;
    }

    out_info->report_prefix = report[0];
    const uint8_t *packet = report + 1;
    memcpy(out_info->raw_packet, packet, FC_ELGATO_INFOFRAME_BYTES);

    // Check if the DRM InfoFrame region (bytes 0..29) is completely zeroed (no HDR InfoFrame -> SDR).
    bool all_zero = true;
    for (size_t i = 0; i < 30; ++i) {
        if (packet[i] != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) {
        out_info->valid = false;
        out_info->eotf = FC_HDMI_EOTF_SDR;
        return FC_HDMI_INFOFRAME_ABSENT_SDR;
    }

    out_info->packet_type = packet[0];
    out_info->version = packet[1];
    out_info->length = packet[2];

    // Check CTA-861-G Dynamic Range & Mastering InfoFrame header
    if (packet[0] != 0x87 || packet[1] != 0x01 || packet[2] != 0x1a) {
        return FC_HDMI_INFOFRAME_INVALID;
    }

    uint8_t sum = 0;
    for (size_t i = 0; i < 30; ++i) {
        sum = (uint8_t)(sum + packet[i]);
    }
    out_info->checksum_ok = (sum == 0);
    if (!out_info->checksum_ok) {
        return FC_HDMI_INFOFRAME_INVALID;
    }

    uint8_t raw_eotf = packet[4] & 0x07u;
    switch (raw_eotf) {
        case 0: out_info->eotf = FC_HDMI_EOTF_SDR; break;
        case 1: out_info->eotf = FC_HDMI_EOTF_TRADITIONAL_HDR; break;
        case 2: out_info->eotf = FC_HDMI_EOTF_PQ; break;
        case 3: out_info->eotf = FC_HDMI_EOTF_HLG; break;
        default: out_info->eotf = FC_HDMI_EOTF_UNKNOWN; break;
    }
    out_info->metadata_id = packet[5] & 0x07u;

    if (out_info->metadata_id == 0) {
        for (int i = 0; i < 3; ++i) {
            out_info->display_primary_x[i] = read_le16(packet + 6 + i * 4);
            out_info->display_primary_y[i] = read_le16(packet + 8 + i * 4);
        }
        out_info->white_point_x = read_le16(packet + 18);
        out_info->white_point_y = read_le16(packet + 20);
        out_info->max_display_luminance_nits = read_le16(packet + 22);
        out_info->min_display_luminance_nits = (double)read_le16(packet + 24) * 0.0001;
        out_info->max_cll_nits = read_le16(packet + 26);
        out_info->max_fall_nits = read_le16(packet + 28);

        out_info->has_mastering_metadata =
            (out_info->max_display_luminance_nits > 0) ||
            (out_info->white_point_x > 0 && out_info->white_point_y > 0) ||
            (out_info->display_primary_x[0] > 0);
        out_info->has_cll = (out_info->max_cll_nits > 0 || out_info->max_fall_nits > 0);
    }

    out_info->valid = true;
    return FC_HDMI_INFOFRAME_VALID;
}

bool fc_elgato_parse_hdr_infoframe(
    const uint8_t *report,
    size_t report_length,
    FCHDMIHDRInfoFrame *out_info
) {
    return fc_elgato_classify_hdr_report(report, report_length, out_info) == FC_HDMI_INFOFRAME_VALID;
}
