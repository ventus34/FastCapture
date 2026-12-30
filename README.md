# FastCapture

FastCapture is a lightweight, native macOS application for capturing, previewing, monitoring, and recording video and audio from external capture cards, with initial support focused on the **Elgato HD60 X**.

FastCapture is not affiliated with, endorsed by, or sponsored by Elgato, Apple, or Discord.

![FastCapture live 1080p60 HDR10 preview](docs/images/preview-hdr-gameplay.jpg)

## What Problem It Solves

On macOS, `UVCAssistant` / `AVFoundation` / `CoreMediaIO` hides the Elgato HD60 X's 10-bit `P010` UVC format, exposing only 8-bit SDR formats (`yuvs` / `420v`, tagged BT.709 / SMPTE 240M). FastCapture solves this by combining:

1. **Standard AVFoundation capture** for zero-prompt SDR capture across compatible UVC cards.
2. **Direct USB `IOUSBHost` capture (`FastCaptureUSBHelper`)** for 10-bit `P010` HDR capture on the HD60 X, including hardware tone-mapping disable and live HDMI Dynamic Range & Mastering InfoFrame queries over Elgato's HID interface.

FastCapture stays deliberately small and focused — it is **not** an OBS clone. There are no scenes, overlays, transitions, streaming-service integrations, plugin systems, accounts, or telemetry.

## Screenshots

### Live HDR10 Capture & Diagnostics Inspector

![Live HDR10 capture with Diagnostics Inspector](docs/images/preview-hdr-diagnostics.jpg)

*Live 1080p60 HDR10 session from an Elgato HD60 X (`0fd9:0082`): `x420` 10-bit `P010`, `EOTF: PQ (ST 2084)` from InfoFrame, `HW Tonemap: OFF (Verified)`, `0` rejected frames / `0` USB errors across 18,763 frames, `1.31 ms` internal SW/GPU latency, `4.16×` EDR headroom, `0` dropped recording frames (`0 / 24` queue), `48 kHz` stereo USB Isochronous audio, and `-2.0 ms` host A/V delta.*

### Settings

<table>
  <tr>
    <th align="center">HDR &amp; Tone Mapping</th>
    <th align="center">Recording</th>
  </tr>
  <tr>
    <td align="center"><img src="docs/images/settings-hdr-tonemapping.png" alt="HDR and Tone Mapping settings" width="420"></td>
    <td align="center"><img src="docs/images/settings-recording.png" alt="Recording settings" width="420"></td>
  </tr>
</table>

## Features

- **Device & format management**: Enumerates real AVFoundation, CoreAudio, and USB UVC descriptors (including `P010` and UAC audio), tracks **Requested vs. Negotiated vs. Observed** values independently, and refuses to silently fall back from HDR to SDR or to a different resolution.
- **Low-latency Metal preview**: Single-slot newest-frame mailbox (`CAMetalLayer`, `maximumDrawableCount = 2`, zero CPU pixel processing). Displays HDR via macOS **EDR (`RGBA16Float`, `extendedLinearITUR_2020`, `CAEDRMetadata`)** or GPU tone-mapped SDR.
- **Automatic HDR ↔ SDR switching**: Polls the HD60 X HDMI DR InfoFrame at 2 Hz over a persistent HID interface to switch seamlessly between HDR games and SDR console menus (e.g., Xbox Home Dashboard) with no capture restart, plus a clickable toolbar signal override pill.
- **Independent dynamic range controls**: Capture DR, Preview DR, Recording DR, and Sharing Output DR are configured separately.
- **Dedicated SDR Sharing Window**: Video-only secondary window (`FastCapture — Share Output`) always rendered in color-managed SDR (`BGRA8Unorm`, `sRGB`, EDR disabled) for clean Discord and screen-sharing capture while you play in HDR.
- **Audio capture & monitoring**: Native CoreAudio HAL input/output with sample-rate conversion and PI clock-drift compensation (e.g., 48 kHz capture card → 96 kHz Mac mini Speakers). Monitoring volume and mute are completely independent of recording audio.
- **Native hardware recording**: `AVAssetWriter` + VideoToolbox (`HEVC Main 10` HDR, `HEVC` SDR, `H.264` SDR, optional `Apple ProRes 422` in MOV), constant-frame-rate pacing (`1/60000` / `1/120000` timescale with automatic 59.94 ↔ 60.00 lock, jitter absorption, and UVC PTS drop tracking), sample-counted audio PTS, VBV `DataRateLimits`, bounded **24-frame video / 128-buffer audio** queues with interleaved draining, fast `statfs` disk-space checks, optional 5-second container fragmentation, and automatic GPU tone mapping when recording SDR from an HDR source. Zero FFmpeg runtime dependency.
- **Diagnostics inspector**: Compact side panel distinguishing `Measured`, `Negotiated`, `InfoFrame`, `Inferred`, `Requested`, and `Unavailable` values.
- **Synthetic HDR10 Test Signal**: Optional built-in 600-nit PQ test source (toggleable in Settings → Capture) for verifying preview, tone mapping, and recording pipelines without a capture card attached.

## System Requirements

- **Apple Silicon Mac** (primary target; arm64).
- **macOS 14.0 (Sonoma) or later** (built and tested on macOS 27.0.1 with Apple M4).
- **Xcode Command Line Tools** (Swift 6.0+, Clang) to build from source. Full Xcode is **not** required.
- Optional: `ffmpeg` / `ffprobe` for running the automated recording metadata tests.

## Build & Install

```sh
# Build and bundle ad-hoc signed build/FastCapture.app
make app

# Run automated unit and end-to-end recording tests
make test

# Launch the app
make run
```

To install, drag `build/FastCapture.app` into `/Applications`.

## Basic Usage

1. Launch `build/FastCapture.app`.
2. Select your capture card from the toolbar device picker (for example, **Game Capture HD60 X**).
3. Choose **SDR** (AVFoundation) or **HDR** (Direct USB `P010`), resolution, and frame rate.
4. Click **Start** (`⌘K`).
   - In **HDR** mode on the HD60 X, FastCapture launches `FastCaptureUSBHelper` with administrator privileges (native macOS auth dialog, or passwordless if you install the scoped sudoers rule below).
5. Use the toolbar **Audio** popover to enable local audio monitoring and adjust volume/mute independently of recordings.
6. Click **Record** (`⌘R`) to save gameplay to `~/Movies/FastCapture/` (configurable in **Settings → Recording**).
7. Click **Share** (`⇧⌘S`) to open the clean SDR window for Discord or other window-sharing apps.

### Optional: Passwordless `sudo` Rule for Direct USB HDR

Without Apple's restricted `com.apple.vm.device-access` entitlement, exclusive `IOUSBHost` capture requires root privileges. To avoid entering your password on every HDR session, you can install a narrow rule allowing passwordless `sudo` **only** for the `FastCaptureUSBHelper` binary:

```sh
./scripts/install_usb_helper_sudoers.sh
```

(Or click **Settings → Capture → Copy Passwordless sudo Setup** inside the app.)

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘K` | Start / Stop Capture |
| `⌘R` | Start / Stop Recording |
| `⇧⌘R` | Refresh Devices |
| `⌘M` | Mute / Unmute Local Audio Monitoring |
| `⇧⌘S` | Show / Hide SDR Sharing Window |
| `⇧⌘F` | Enter / Exit Presentation Mode |
| `⇧⌘T` | Toggle Always on Top |
| `⇧⌘D` | Toggle Diagnostics Inspector |

## HDR & SDR Behavior

- **Capture Dynamic Range**: `SDR` opens the device through AVFoundation. `HDR` opens the device's `P010` UVC format through Direct USB, disables hardware tone mapping on the HD60 X (`SET_REPORT` Report ID 6), and reads the HDMI DR InfoFrame (`GET_REPORT` Report ID 5).
- **Color Provenance**: Because the HD60 X's UVC `VS_COLORFORMAT` descriptor falsely reports BT.709 even on `P010` and the Elgato InfoFrame path does not expose AVI InfoFrame data, FastCapture marks the EOTF as `InfoFrame`, and tags BT.2020 primaries/matrix and limited range as `Inferred`. It never claims verified HDR solely from resolution or bit depth.
- **Automatic HDR ↔ SDR switching**: In Direct USB mode on the HD60 X, FastCapture polls the HDMI DR InfoFrame at 2 Hz over a persistent HID interface and automatically switches between HDR (PQ/HLG, BT.2020) and SDR (BT.709) when you move between games and console menus — with no capture restart. A clickable signal pill in the toolbar (`HDR10` / `HLG` / `SDR`) also provides an instant manual override (`Auto (InfoFrame)`, `Force SDR (BT.709)`, `Force HDR10 (PQ)`, `Force HLG`) for consoles like PS5 in "HDR Always On" mode.
- **Preview Tone Mapping**: Choose `Auto (BT.2390)`, `BT.2390 EETF`, `ACES Filmic`, or `Reinhard Extended`, with independent EV exposure and peak-luminance controls for the Local Preview and the SDR Sharing Window.

## Recording Formats

| Mode | Codec | Container | Timescale | Verification |
|---|---|---|---|---|
| HDR | HEVC Main 10 (`yuv420p10le`, BT.2020, PQ, limited) | MOV / MP4 | `1/60000` (CFR) | Automated `ffprobe`/`ffmpeg` + live HD60 X `.mov` verified |
| HDR | Apple ProRes 422 | MOV only | `1/60000` (CFR) | Validation tested; live encode unchecked |
| SDR | HEVC (8-bit Main, BT.709) | MOV / MP4 | `1/60000` (CFR) | Automated `ffprobe`/`ffmpeg` (MP4, GPU tone-mapped from HDR10) |
| SDR | H.264 (8-bit High, BT.709) | MOV / MP4 | `1/60000` (CFR) | Automated `ffprobe`/`ffmpeg` (MOV & MP4, GPU tone-mapped from HDR10) |

All non-ProRes recordings use `RecordingTimestampPacer` (exact `1000`/`1001` tick stepping on `1/60000` for ≤ 65 fps, `1/120000` for higher rates or 23.976 fps), sample-counted `RecordingAudioTimestampPacer` timestamps anchored to the first video frame, and `kVTCompressionPropertyKey_DataRateLimits` (1.5× target bitrate) to prevent bursty VBV spikes.

## Discord & Window Sharing

Open **FastCapture — Share Output** (`⇧⌘S`) and select that window in Discord's screen-share picker.

- The sharing window contains **only** the aspect-locked video image (no toolbars, overlays, or diagnostics).
- It always renders via a dedicated SDR Metal pipeline (`BGRA8Unorm`, `sRGB`, EDR disabled), even while your main preview runs in native EDR HDR.
- **Audio sharing note**: On macOS, Discord captures application audio per process. Muting **local playback** inside FastCapture silences the audio output unit directly (so local speakers stay quiet while recordings remain unmuted); however, Discord's ScreenCaptureKit process-audio capture may also capture silence when the output unit is muted. Use Discord's own volume/share toggle or enable local monitoring at low volume if needed.

## Supported & Tested Hardware

See [docs/HARDWARE_COMPATIBILITY.md](docs/HARDWARE_COMPATIBILITY.md) and [docs/MANUAL_TESTING.md](docs/MANUAL_TESTING.md) for the exact breakdown of verified vs. unchecked scenarios.

- **Verified live on connected hardware (Apple M4, macOS 27.0.1, Elgato HD60 X `0fd9:0082`, Xbox HDR10, MSI MPG321UX OLED)**:
  - Unprivileged USB descriptor discovery (`P010` 1080p & 720p @ 60/50/30/25 fps, bulk endpoint `0x83`, HID interface `7`, UAC1 audio interface `3` alt `1` endpoint `0x81` 48 kHz 16-bit stereo).
  - Unified `DeviceDiscovery` merging (14 AVFoundation formats + 2 Direct USB HDR formats + UAC1 audio info) and CoreAudio device enumeration.
  - Direct USB 1080p60 `P010` HDR streaming (`HW Tonemap: OFF (Verified)`, `EOTF: PQ (ST 2084)`, `0` rejected frames / `0` USB errors).
  - Automatic live HDR ↔ SDR switching when transitioning between HDR gameplay and the SDR Xbox Home Dashboard.
  - Native EDR HDR preview (`4.16×` headroom) and live UAC1 48 kHz stereo audio capture.
  - Live 1080p60 HDR HEVC Main 10 `.mov` recording (smooth playback, `0` dropped recording frames).
- **Remaining interactive checks**:
  - Live AVFoundation SDR capture verification and live Apple ProRes 422 encode.
  - Live Discord screen-share call and simultaneous preview + record + share soak.
  - Physical USB unplug/replug, sleep/wake recovery, and multi-hour soak test.

## Known Limitations

See [docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md) for details on privilege requirements, HD60 X firmware metadata limits, UVC `dwClockFrequency = 0`, and Discord audio interactions.

## Credits & Research Relationship

FastCapture is an independent, self-contained Swift/Metal/AppKit application with **no runtime dependency** on any external proof-of-concept repository. The Elgato HD60 X Direct USB `P010`, HID tone-mapping disable (`SET_REPORT` ID 6), and HDMI DR InfoFrame query (`GET_REPORT` ID 5) protocol mechanisms build directly on the validated findings documented in the companion `elgato-hdr-macos` research project.

## License

Released under the [MIT License](LICENSE).
