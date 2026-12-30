# Hardware Compatibility

## Primary Target: Elgato HD60 X (`0fd9:0082`, rev 1)

### Live Descriptor Findings (Empirically Verified via `FastCaptureUSBHelper --probe`)

- **USB Video Class**: `bcdUVC = 0x0110` (UVC 1.1), Configuration 1
  - VideoControl: Interface 0 (class `0x0e`, subclass `0x01`)
  - VideoStreaming: Interface 1 (class `0x0e`, subclass `0x02`), Bulk IN endpoint `0x83`, `wMaxPacketSize = 1024`
  - Advertised UVC formats:
    - Format 1 `YUY2` (16 bpp): 1920×1080, 1600×1200, 1280×720, 720×576, 720×480, 640×480 @ 60/50/30/25 fps
    - Format 2 `NV12` (12 bpp): 3840×2160 @ 30/25; 2560×1440, 1920×1080, 1600×1200, 1280×720, 720×576, 720×480, 640×480 @ 60/50/30/25 fps
    - Format 3 **`P010`** (24 bpp): **1920×1080** (`frameIndex=1`, 6,220,800 B) and **1280×720** (`frameIndex=2`, 2,764,800 B) @ 60/50/30/25 fps (`[166666, 200000, 333333, 400000]` × 100 ns)
  - Note: HD60 X's `VS_COLORFORMAT` descriptor reports `1/1/1` (BT.709) even on `P010`, so FastCapture ignores it for HDR detection and relies on the HDMI DR InfoFrame.
- **USB Audio Class (UAC1)**:
  - AudioControl: Interface 2 (class `0x01`, subclass `0x01`)
  - AudioStreaming: Interface 3 alt 1 (class `0x01`, subclass `0x02`, `isUAC2 = false`), Isochronous IN endpoint `0x81`, `wMaxPacketSize = 192`, `bInterval = 4` (1 ms SuperSpeed frame interval)
  - PCM format: 2 channels, 16-bit (`subframeSize = 2`), **48,000 Hz**
- **HID Control Interface**:
  - Interface 7 (class `0x03`, subclass `0x00`)
  - Must be accessed via `IOUSBHostInterface` control requests (`SET_REPORT` Report ID 6, 255 bytes; `GET_REPORT` Report ID 5, length `0x07ff`) — **not** `IOHIDManager` with 4100-byte report limits, which caused timeouts in research testing.

### Device-Specific Quirks Handled Automatically

1. **`GET_LEN` on `VS_PROBE_CONTROL` stalls (`0xe0005000`)**: FastCapture uses a 34-byte UVC 1.1 probe directly (26-byte fallback).
2. **`dwMaxVideoFrameSize == 0` in `GET_CUR(PROBE)`**: FastCapture computes exact uncompressed P010 size (`width * height * 3`) from USB descriptors and commits the probe as-is.
3. **`dwClockFrequency == 0`**: FastCapture timestamps incoming frames using host monotonic time (`mach_absolute_time()`, matching `CMClockGetHostTimeClock()`), while `RecordingTimestampPacer` outputs jitter-free CFR timestamps on a `1/60000` (or `1/120000`) timescale.
4. **Hardware Tone Mapping**: Sent `OFF` on every HDR session before UVC `PROBE`/`COMMIT`, followed by a 350 ms settle delay.
5. **InfoFrame Report Prefix**: Accepts either `0x00` (observed on HD60 X rev 1) or `0x05` (requested report ID).
6. **Non-privileged `AVFoundation` Format Substitution**: macOS may negotiate a different pixel format or frame duration than requested; FastCapture reads back `activeFormat` and `activeVideoMinFrameDuration` and displays warnings in the UI and diagnostics panel.
7. **Cleared InfoFrame on SDR Menu Transitions**: When an HDMI source exits HDR (for example, returning to the Xbox Home Dashboard), the HD60 X clears MCU register `0x09` so `GET_REPORT` returns all-zero bytes `0..29`. FastCapture polls the InfoFrame at 2 Hz over a persistent HID interface and classifies this as `FC_HDMI_INFOFRAME_ABSENT_SDR`, switching seamlessly back to BT.709 SDR without restarting capture.

## Other UVC Capture Cards

- **SDR capture**: Any macOS-compatible UVC device visible to `AVCaptureDeviceDiscoverySession` works without elevated privileges.
- **Direct USB HDR**: Any USB capture card advertising UVC `P010` (`VS_FORMAT_UNCOMPRESSED`) is enumerated dynamically by `FastCaptureUSBHelper --probe`. Vendor-specific HID tone-mapping and InfoFrame commands are scoped strictly to Elgato HD60 X (`0fd9:0082`).
