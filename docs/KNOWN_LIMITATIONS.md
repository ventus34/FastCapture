# Known Limitations

1. **Administrator privileges required for Direct USB HDR capture**:
   macOS's `IOUSBHostObjectInitOptionsDeviceCapture` requires either Apple's restricted `com.apple.vm.device-access` entitlement or root privileges. FastCapture isolates this inside `FastCaptureUSBHelper` and uses native macOS admin authentication (or an optional narrow `sudoers.d` rule for that single binary). Standard SDR capture via AVFoundation requires no elevated privileges.

2. **Momentary HDMI/driver reset when ending Direct USB HDR capture**:
   When `FastCaptureUSBHelper` releases exclusive ownership of the HD60 X (`destroy`), macOS resets the USB device so `UVCAssistant` and `usbaudiod` can re-attach. This is normal OS behavior and briefly interrupts video/audio for ~1–2 seconds.

3. **Elgato HD60 X metadata omissions**:
   - The card's UVC `VS_COLORFORMAT` descriptor reports BT.709 even for `P010`.
   - The Elgato HID InfoFrame query returns the HDMI Dynamic Range & Mastering InfoFrame (EOTF), but not the AVI InfoFrame. Accordingly, FastCapture marks the transfer function as `InfoFrame` and labels BT.2020 primaries/matrix and limited range as `Inferred`.
   - On consoles configured for "HDR Always On" (e.g., PS5 outputting SDR menus wrapped in an HDR10 container), the HDMI InfoFrame still signals PQ; use the toolbar signal pill to switch to **Force SDR (BT.709)** manually if needed.
   - On tested firmware, Static Metadata Type 1 fields (mastering peak/min luminance, MaxCLL, MaxFALL) were zero, so FastCapture defaults tone mapping peak luminance to `1000 nits` unless overridden manually.

4. **UVC clock frequency unreported (`dwClockFrequency = 0`)**:
   HD60 X returns `0` for `dwClockFrequency` in `GET_CUR(PROBE)`. FastCapture uses host monotonic time (`mach_absolute_time()`, matching `CMClockGetHostTimeClock()`) for live presentation and A/V sync, applies `RecordingTimestampPacer` for jitter-free CFR recording timestamps, and reports raw UVC PTS/FID values honestly as diagnostics.

5. **Elgato hardware tone-mapping persistence**:
   FastCapture sends the hardware tone-mapping `OFF` command on every HDR session. An optional setting in **Settings → Capture** can send `ON` when exiting an HDR session if you also use the card in SDR-only apps without replugging.

6. **Discord macOS application audio sharing**:
   Discord captures macOS process audio directly via ScreenCaptureKit. FastCapture mutes local monitoring inside its CoreAudio output unit (keeping recordings unmuted); however, muting local playback may also silence what Discord captures from the FastCapture process.

7. **UAC2 devices not yet supported in Direct USB mode**:
   `FastCaptureUSBHelper` supports UAC1 isochronous audio streaming (confirmed for Elgato HD60 X). If a future capture card uses UAC2 in Direct USB mode, video continues normally and you can select a separate CoreAudio input in Settings.

8. **Crash-safe recording is not guaranteed**:
   Optional 5-second container fragmentation (`movieFragmentInterval = 5s`) improves recoverability compared to standard finalized MOV/MP4 files, but true power-loss crash recovery has not been fault-injection tested and is not claimed.

9. **Unverified interactive metrics**:
   True end-to-end HDMI-to-display glass-to-glass latency (requiring an external LED/photodiode or high-speed camera) has not been measured. Diagnostics intentionally reports **internal software/GPU latency** separately and labels it clearly.
