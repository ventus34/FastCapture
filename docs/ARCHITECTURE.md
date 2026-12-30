# Architecture

FastCapture is organized into four SwiftPM targets plus bundled macOS app packaging:

- **`CUVCFrame`** (C11): Pure C frame assembler (`fc_uvc_frame`), dynamic USB configuration descriptor parser (`fc_usb_descriptors`), Elgato HID report builder & CTA-861-G InfoFrame parser (`fc_elgato_hid`), and shared-memory/socket IPC protocol definitions (`fc_ipc_protocol`).
- **`FastCaptureUSBHelper`** (Objective-C): Standalone helper binary providing unprivileged `--probe` USB descriptor JSON enumeration and privileged `--stream` exclusive `IOUSBHost` capture (UVC bulk video, Elgato HID control, UAC1 isochronous audio).
- **`FastCaptureCore`** (Swift 6): Device discovery, AVFoundation & Direct USB HDR capture backends, synthetic HDR10 test source, color metadata & provenance tracking, Metal shaders/renderers/GPU tone mapper, CoreAudio capture & drift-compensated monitoring, bounded queues, CFR video/audio timestamp pacers, `AVAssetWriter` hardware recorder, settings persistence, and telemetry.
- **`FastCaptureApp`** (SwiftUI + AppKit): Native macOS main window, dedicated SDR sharing window, diagnostics inspector, tabbed settings, and system lifecycle handling.

## High-Level Data Flow

```text
Capture Card (e.g., Elgato HD60 X)
   ├── SDR Path: AVFoundation (CVPixelBuffer, native 8-bit, preserves CMSampleBuffer PTS)
   └── HDR Path: FastCaptureUSBHelper (IOUSBHost P010 + HID InfoFrame + UAC1 Audio)
                   │  POSIX Shared Memory (4 video slots + Float32 audio ring)
                   │  Unix Domain Socket (non-blocking control/event messages;
                   │                      1 batched audio event per iso transfer)
                   ▼
             FrameDistributor (single source, non-blocking fan-out)
               ├──► Preview MetalVideoRenderer (single-slot mailbox)
               │      └── EDR RGBA16Float OR GPU tone-mapped BGRA8Unorm sRGB
               ├──► Sharing MetalVideoRenderer (single-slot mailbox, skipped when closed)
               │      └── Always GPU tone-mapped BGRA8Unorm sRGB (EDR disabled)
               ├──► AVAssetRecorder (bounded FIFO: 24 video / 128 audio, skipped when idle)
               │      ├── RecordingTimestampPacer (1/60000 or 1/120000 CFR)
               │      ├── RecordingAudioTimestampPacer (sample-counted PTS)
               │      ├── HDR: native 'x420' → VideoToolbox HEVC Main 10 / ProRes 422
               │      ├── SDR (native '420v'): zero-copy → VideoToolbox HEVC / H.264
               │      └── SDR (from HDR): GPUToneMapConverter (BT.709) → HEVC / H.264
               └──► AudioMonitorEngine (CoreAudio HAL + PI drift compensator)
                      └── Independent local volume/mute; never modifies recording audio
```

## Threading & Latency Model

- **Main thread (`@MainActor`)**: UI controls, settings persistence, window lifecycle, and 4 Hz throttled telemetry snapshots. Individual video frames never touch SwiftUI `@Published` state.
- **USB Video Queue (`QOS_CLASS_USER_INTERACTIVE`)**: Handles 128 in-flight async `IOUSBHost` bulk reads, consumes completions strictly in submission ring order, assembles frames directly into shared memory, and emits non-blocking socket notifications (`MSG_DONTWAIT`).
- **USB Audio Queue (`QOS_CLASS_USER_INTERACTIVE`)**: Streams UAC1 isochronous packets into the shared Float32 ring buffer and emits **one batched `FC_IPC_EVT_AUDIO_CHUNK` event per transfer completion** (instead of one event per 1 ms sub-packet).
- **USB Control Queue**: Listens on the Unix domain socket for `STOP`, `SET_TONEMAP`, `POLL_INFOFRAME`, and **EOF/disconnect**, ensuring the helper immediately aborts pipes, destroys interfaces, and lets macOS re-attach `UVCAssistant` / `usbaudiod` even if the UI crashes.
- **USB HID Queue (`QOS_CLASS_UTILITY`)**: Maintains a persistent `IOUSBHostInterface` handle on the HD60 X HID interface and polls the HDMI DR InfoFrame at 2 Hz (500 ms timer, 0.5 s timeout, auto-disables after 5 consecutive errors) so video/audio are never blocked while live HDR ↔ SDR menu transitions are detected automatically.
- **Render Queues (one per `CAMetalLayer`, `QOS_CLASS_USER_INTERACTIVE`)**: Single-slot `LatestFrameMailbox` guarantees newer frames overwrite unrendered frames instead of accumulating latency. `maximumDrawableCount = 2`, `presentsWithTransaction = false`.
- **Recorder Queue (`QOS_CLASS_USER_INITIATED`)**: Interleaves draining of bounded queues (`24` video / `128` audio) onto `AVAssetWriter` with a coalesced 4 ms retry wake when the encoder applies temporary backpressure. A slow disk or encoder drops recording frames rather than stalling the gameplay preview.
  - **CFR Video Pacing (`RecordingTimestampPacer`)**: Uses `mediaTimeScale = 60_000` (or `120_000` for > 65 fps / 23.976 fps), snaps standard rates to exact integer ticks (`1000`/`1001` for 60/59.94 fps), absorbs USB arrival jitter inside a deadband, auto-locks 60 ↔ 59.94 and 30 ↔ 29.97 from steady-state capture timing, detects genuine drops via wrap-safe UVC PTS deltas, and jumps forward cleanly across signal-loss pauses (> 0.5 s).
  - **Sample-Counted Audio Pacing (`RecordingAudioTimestampPacer`)**: Drops pre-video audio, anchors to the first video frame, and advances contiguously by exact sample count (jumping only on > 80 ms dropouts).
  - **Rate Limiting & Disk Check**: Applies `kVTCompressionPropertyKey_DataRateLimits` (1.5× target bitrate) on non-ProRes codecs to prevent VBV bursts after dark/static scenes, flushes `GPUToneMapConverter`'s `CVMetalTextureCache` every 120 frames, and checks free disk space via fast POSIX `statfs` (avoiding synchronous `CacheDelete` XPC sweeps).
- **CoreAudio Real-Time Threads**: Zero Objective-C allocations inside render callbacks. `AudioRingBuffer` uses `os_unfair_lock_s` around tiny `memcpy` operations. `DriftCompensator` runs a damped PI loop clamping playback resampling ratio to `±2000 ppm` around the target `18 ms` buffer fill, handling mismatched clocks such as 48 kHz input → 96 kHz output.

## Color Management & Tone Mapping

All Metal shaders are compiled at runtime via `MTLDevice.makeLibrary(source:options:)`, removing any dependency on full Xcode or the `metal` CLI.

- **`P010` (`'x420'`) Zero-Shift Sampling**: CoreVideo `'x420'` stores 10-bit values in the MSBs of 16-bit LE words (low 6 bits zero), matching P010LE bit-for-bit. Bound as `.r16Unorm` (Y) and `.rg16Unorm` (CbCr), shaders recover exact 10-bit codes via `sample * (65535.0 / 64.0)`.
- **EDR HDR Path**: Converts YCbCr → linear Rec.2020 nits and writes `nits / 100.0 * exposure` to an `RGBA16Float` `CAMetalLayer` configured with `CGColorSpace.extendedLinearITUR_2020` and `CAEDRMetadata.hdr10(..., opticalOutputScale: 100.0)` (or `.hlg` for HLG).
- **SDR Tone Mapping Path**: Applies ITU-R BT.2390 EETF (default), ACES Filmic, or Reinhard Extended, converts Rec.2020 → Rec.709, and encodes sRGB (for display/sharing windows) or BT.709 (for SDR video recording). SDR BT.709 inputs pass through 1:1 to sRGB unaffected by HDR exposure EV.
- **Layer Transitions**: All `CAMetalLayer` format/EDR/colorspace updates are wrapped in `CATransaction` with `setDisableActions(true)` to prevent flicker or implicit animation.

## IPC Layout (`fc_ipc_protocol.h`)

- Shared memory segment (`/fc_<pid>_<4hex>`) is created and unlinked exclusively by `FastCapture.app`; `FastCaptureUSBHelper` opens it with `shm_open(..., O_RDWR, 0)` (no `O_CREAT`, no `ftruncate`) and validates magic (`FCP1`), version, and bounds before mapping.
- Layout: 4096-aligned `FCSharedMemoryHeader`, followed by 4 page-aligned raw video slots, followed by a 32,768-frame (`~682 ms` @ 48 kHz) interleaved Float32 stereo audio ring buffer.
- Host timestamps use `mach_absolute_time()` nanoseconds (`fc_monotonic_now_ns()`) across both app and helper so they share the exact epoch and rate with `CMClockGetHostTimeClock()` (needed because HD60 X reports `dwClockFrequency = 0` in UVC descriptors).
