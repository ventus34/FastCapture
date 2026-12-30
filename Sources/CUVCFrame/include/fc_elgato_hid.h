#ifndef FC_ELGATO_HID_H
#define FC_ELGATO_HID_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FC_ELGATO_VID 0x0fd9
#define FC_ELGATO_HD60X_PID 0x0082
#define FC_ELGATO_HID_REPORT_ID_OUTPUT 0x06
#define FC_ELGATO_HID_REPORT_ID_INPUT  0x05
#define FC_ELGATO_HID_OUTPUT_BYTES     255
#define FC_ELGATO_HID_GET_REPORT_LEN   0x07ff
#define FC_ELGATO_INFOFRAME_BYTES      32

typedef enum FCHDMIEOTF {
    FC_HDMI_EOTF_SDR = 0,
    FC_HDMI_EOTF_TRADITIONAL_HDR = 1,
    FC_HDMI_EOTF_PQ = 2,
    FC_HDMI_EOTF_HLG = 3,
    FC_HDMI_EOTF_UNKNOWN = 255
} FCHDMIEOTF;

typedef enum FCHDMIInfoFrameStatus {
    FC_HDMI_INFOFRAME_INVALID    = 0,
    FC_HDMI_INFOFRAME_ABSENT_SDR = 1,
    FC_HDMI_INFOFRAME_VALID      = 2
} FCHDMIInfoFrameStatus;

typedef struct FCHDMIHDRInfoFrame {
    bool valid;
    bool checksum_ok;
    uint8_t report_prefix;
    uint8_t packet_type;
    uint8_t version;
    uint8_t length;
    uint8_t eotf;        // FCHDMIEOTF
    uint8_t metadata_id; // 0 = Static Metadata Type 1

    bool has_mastering_metadata;
    uint16_t display_primary_x[3]; // units of 0.00002
    uint16_t display_primary_y[3];
    uint16_t white_point_x;
    uint16_t white_point_y;
    uint16_t max_display_luminance_nits; // cd/m^2
    double min_display_luminance_nits;   // cd/m^2 (0.0001 steps)

    bool has_cll;
    uint16_t max_cll_nits;
    uint16_t max_fall_nits;

    uint8_t raw_packet[FC_ELGATO_INFOFRAME_BYTES];
} FCHDMIHDRInfoFrame;

/* Build the 255-byte Elgato HID Output Report 6 toggling hardware tone mapping. */
void fc_elgato_build_tonemap_report(uint8_t out[FC_ELGATO_HID_OUTPUT_BYTES], bool enabled);

/* Build the 255-byte Elgato HID Output Report 6 querying the 32-byte HDMI DR InfoFrame. */
void fc_elgato_build_hdr_query_report(uint8_t out[FC_ELGATO_HID_OUTPUT_BYTES]);

/*
 * Classify the 33-byte Input Report 5 returned after fc_elgato_build_hdr_query_report.
 * Accepts prefix 0x00 (observed on HD60 X rev 1) or 0x05 (requested report ID).
 * Distinguishes:
 *   - FC_HDMI_INFOFRAME_VALID: valid CTA-861-G header (87 01 1a) and 30-byte checksum.
 *   - FC_HDMI_INFOFRAME_ABSENT_SDR: packet bytes 0..29 are all zero (no DRM InfoFrame -> SDR).
 *   - FC_HDMI_INFOFRAME_INVALID: wrong length, bad prefix, malformed header, or bad checksum.
 */
FCHDMIInfoFrameStatus fc_elgato_classify_hdr_report(
    const uint8_t *report,
    size_t report_length,
    FCHDMIHDRInfoFrame *out_info
);

/* Backwards-compatible wrapper returning true only for FC_HDMI_INFOFRAME_VALID. */
bool fc_elgato_parse_hdr_infoframe(
    const uint8_t *report,
    size_t report_length,
    FCHDMIHDRInfoFrame *out_info
);

#ifdef __cplusplus
}
#endif

#endif
