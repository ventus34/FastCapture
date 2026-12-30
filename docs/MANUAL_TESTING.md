# Manual Hardware Validation Checklist

Items are strictly marked **Verified** only when actually executed and observed. Unchecked items require interactive testing on physical hardware (e.g., live Discord call, unplug/replug, or multi-hour soak).

## Verified Automatically / Live in Development Environment

- [x] `CUVCFrameTests` (10/10 passing): UVC sync/FID/EOF/ERR/header validation, Elgato HID report builders, real HD60 X PQ InfoFrame parsing, `FC_HDMI_INFOFRAME_ABSENT_SDR` classification, bad-checksum rejection, HD60 X USB descriptor parsing (P010 + HID + UAC1).
- [x] `FastCaptureCoreTests` (22/22 passing): format selection & no-silent-fallback, color metadata provenance & manual overrides, legacy `AppSettings` decoding, settings persistence & validation, recording HDR guardrails & state machine, bounded queue backpressure, audio ring buffer & drift compensator, PQ reference codes, monotonic tone-mapping math, Metal GPU P010→sRGB tone-mapping & SDR BT.709 1:1 pass-through, `FrameDistributor` signal-loss/restore watchdog, `RecordingTimestampPacer` (USB jitter absorption to pure CFR `1001/60000`, 59.94 auto-lock, drop detection, signal-loss pause), `RecordingAudioTimestampPacer`, and normalized USB FPS picker matching.
- [x] Native `AVAssetWriter` + VideoToolbox + Metal GPU end-to-end recording verified with `ffprobe` (`time_base=1/60000`, uniform `duration=1000` ticks) and `ffmpeg -v warning -xerror` (zero non-monotonic DTS warnings):
  - [x] HDR HEVC Main 10 `.mov` (`yuv420p10le`, `bt2020`/`smpte2084`/`bt2020nc`/`tv` + AAC LC audio)
  - [x] HDR HEVC Main 10 `.mp4` (`yuv420p10le`, `bt2020`/`smpte2084`/`bt2020nc`/`tv` + AAC LC audio)
  - [x] HDR HEVC Main 10 fragmented `.mov` (`movieFragmentInterval = 5s` + AAC LC audio)
  - [x] GPU tone-mapped SDR HEVC `.mp4` (`bt709` + AAC LC audio)
  - [x] GPU tone-mapped SDR H.264 `.mov` (`bt709` + AAC LC audio)
  - [x] Real captured HD60 X `off600.p010` sample (via `FASTCAPTURE_OFF600_SAMPLE`) → HDR HEVC Main 10 `.mov` and SDR H.264 `.mp4`
- [x] Live `FastCaptureUSBHelper --probe` against connected Elgato HD60 X (`0fd9:0082`).
- [x] Live `DeviceDiscovery` + `CoreAudioDeviceManager` integration test detecting unified HD60 X (14 AVFoundation formats + 2 Direct USB P010 formats + UAC1 48 kHz audio descriptor) and system audio devices.
- [x] Ad-hoc codesigned `build/FastCapture.app` verification (`codesign --verify --deep --strict`), clean launch, and clean quit.

## Verified Live on Physical Hardware (Apple M4, macOS 27.0.1, Elgato HD60 X, Xbox HDR10, MSI MPG321UX OLED)

- [x] **HDR capture (Direct USB P010)**: `HW Tonemap: OFF (Verified)`, `InfoFrame: EOTF: PQ (ST 2084)`, `Pixel Fmt: x420`, `10-bit`, `0` rejected frames / `0` USB errors across 18,763+ frames, `48000 Hz • 2ch • 16-bit` USB Isochronous audio, `-2.0 ms` host A/V delta.
- [x] **Automatic HDR ↔ SDR InfoFrame switching**: Seamless live transition between HDR10 gameplay and the SDR Xbox Home Dashboard (`InfoFrame: No HDR InfoFrame (SDR)`, BT.709 primaries/matrix/transfer, natural non-oversaturated colors, no capture restart).
- [x] **HDR preview (EDR)**: Live native EDR preview on MSI MPG321UX OLED (`4.16×` EDR headroom, `1.31 ms` internal SW/GPU latency).
- [x] **HDR recording (live `.mov`)**: Live 1080p60 HDR HEVC Main 10 `.mov` gameplay recording verified smooth after CFR `1/60000` pacing + `statfs` + `DataRateLimits` fixes (`0` dropped recording frames).

## Requires Interactive Manual Verification

1. [ ] **SDR capture (AVFoundation)**: Select HD60 X, `SDR`, 1920×1080 @ 60 fps, start capture; verify smooth preview and check `Neg. Res.` / `Neg. FPS` / `Obs. FPS` in Diagnostics.
2. [ ] **Resolution & frame-rate switching**: Stop capture (or let FastCapture restart cleanly), test 1080p60, 1080p30, 720p60 in both SDR and HDR; confirm no silent fallback when requesting an unsupported combo.
3. [ ] **SDR tone mapping**: Cycle `BT.2390 EETF`, `ACES Filmic`, `Reinhard Extended`, adjust Exposure EV and manual Peak Luminance; confirm smooth GPU updates with zero stutter.
4. [ ] **Audio monitoring**: Enable monitoring to Mac mini Speakers (96 kHz) and headphones (48 kHz); confirm clean game audio with no crackling or growing delay, independent mute/volume, and live stereo level meter.
5. [ ] **HDR recording (`.mp4` & ProRes 422 `.mov`)**: Record live 1080p60 HDR gameplay to `.mp4` and optional ProRes 422 `.mov`; verify playback in QuickTime Player and `ffprobe`.
6. [ ] **SDR recording (live HDR source)**: While capturing HDR, set Recording DR to `SDR (Tone-Mapped)` and record H.264/HEVC; confirm BT.709 color tags, natural brightness, and audio sync.
7. [ ] **Discord window sharing**: Open **FastCapture — Share Output** (`⇧⌘S`), share that window in a live Discord call while playing in HDR on the main preview; confirm viewers see clean SDR colors with zero toolbars/controls. Verify audio-sharing behavior per macOS/Discord limits.
8. [ ] **Simultaneous preview + HDR recording + SDR sharing**: Run all three simultaneously for 10+ minutes; verify preview stays responsive, recording queue depth remains low (typically 0–2/24), and zero recording frames are dropped.
9. [ ] **Device disconnection & reconnection**: Unplug HD60 X USB during active SDR and HDR capture; confirm graceful stop/error message and recovery after replugging (and verify macOS re-enumerates `UVCAssistant`/`usbaudiod` after HDR stop).
10. [ ] **HDMI signal loss & restoration**: Power-cycle or switch input on the console; confirm `No HDMI Signal` overlay appears after ~1.5 s and clears automatically when frames return.
11. [ ] **Sleep & wake**: Put the Mac to sleep during active preview, then wake; confirm clean teardown before sleep and automatic reconnect after wake.
12. [ ] **Extended session soak test (2+ hours)**: Run continuous preview + monitoring (and a long recording) while checking Activity Monitor memory footprint, CPU/GPU usage, and A/V sync drift.
