import SwiftUI
import FastCaptureCore

struct DiagnosticsView: View {
    let snapshot: DiagnosticsSnapshot

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section("Capture") {
                    row("Device", snapshot.deviceName)
                    row("Backend", snapshot.backend?.displayName ?? "—")
                    row("Status", snapshot.lifecycleState.statusText)
                    row("Req. Res.", snapshot.requestedResolution, badge: .requested)
                    row("Neg. Res.", snapshot.negotiatedResolution.value, badge: snapshot.negotiatedResolution.provenance)
                    row("Req. FPS", snapshot.requestedFrameRate, badge: .requested)
                    row("Neg. FPS", snapshot.negotiatedFrameRate.value, badge: snapshot.negotiatedFrameRate.provenance)
                    row("Obs. FPS", String(format: "%.2f fps", snapshot.observedFrameRate.value), badge: snapshot.observedFrameRate.provenance)
                    row("Frames", "\(snapshot.capturedFrames) (rej: \(snapshot.captureDroppedOrRejectedFrames), err: \(snapshot.uvcErrorPackets))")
                }

                section("Color & HDR") {
                    row("Pixel Fmt", snapshot.pixelFormat.value, badge: snapshot.pixelFormat.provenance)
                    row("Bit Depth", snapshot.bitDepth.value > 0 ? "\(snapshot.bitDepth.value)-bit" : "—", badge: snapshot.bitDepth.provenance)
                    row("Primaries", snapshot.colorPrimaries.value, badge: snapshot.colorPrimaries.provenance)
                    row("Transfer", snapshot.transferFunction.value, badge: snapshot.transferFunction.provenance)
                    row("Matrix", snapshot.ycbcrMatrix.value, badge: snapshot.ycbcrMatrix.provenance)
                    row("Range", snapshot.colorRange.value, badge: snapshot.colorRange.provenance)
                    row("HDR Status", snapshot.hdrStatus.value, badge: snapshot.hdrStatus.provenance)
                    row("InfoFrame", snapshot.infoFrameSummary)
                    row("HW Tonemap", snapshot.toneMapHardwareState)
                    row("UVC Clock", snapshot.uvcClockFrequencyHz.value > 0 ? "\(snapshot.uvcClockFrequencyHz.value) Hz" : "0 (unspec.)", badge: snapshot.uvcClockFrequencyHz.provenance)
                }

                section("Rendering (Internal)") {
                    row("Preview FPS", String(format: "%.1f fps", snapshot.previewRenderedFPS), badge: .measured)
                    row("Prev. Dropped", "\(snapshot.previewDroppedFrames)")
                    row("SW/GPU Latency", String(format: "%.2f ms*", snapshot.previewInternalLatencyMs), badge: .measured)
                    row("EDR Headroom", String(format: "%.2fx", snapshot.previewEDRHeadroom), badge: .measured)
                    row("Share Window", snapshot.sharingActive ? String(format: "%.1f fps (drop %llu)", snapshot.sharingRenderedFPS, snapshot.sharingDroppedFrames) : "Closed")
                }

                section("Recording") {
                    row("State", snapshot.recordingStateText)
                    row("Queue Depth", "\(snapshot.recordingQueueDepth) / \(snapshot.recordingQueueCapacity)")
                    row("Dropped", "\(snapshot.recordingDroppedFrames)")
                    row("File Size", ByteCountFormatter.string(fromByteCount: snapshot.recordingFileSizeBytes, countStyle: .file))
                    row("Encoder", snapshot.recordingEncoderStatus)
                }

                section("Audio & Sync") {
                    row("Source", snapshot.audioSourceDescription)
                    row("Format", snapshot.audioFormatSummary.value, badge: snapshot.audioFormatSummary.provenance)
                    row("Ring Buffer", String(format: "%.1f ms", snapshot.audioRingBufferMs))
                    row("Drift Comp.", String(format: "%+.0f ppm", snapshot.audioDriftPPM))
                    row("A/V Δ (host)", String(format: "%+.1f ms", snapshot.avSyncDeltaMs.value), badge: snapshot.avSyncDeltaMs.provenance)
                }

                Text("* Internal software/GPU time from capture callback to Metal completion. Does not include HDMI capture card or display latency.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .padding(12)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                content()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func row(_ label: String, _ value: String, badge: ValueProvenance? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(2)
            Spacer(minLength: 2)
            if let badge {
                Text(badge.displayName)
                    .font(.system(size: 8, weight: .medium))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(badgeColor(badge).opacity(0.18), in: Capsule())
                    .foregroundStyle(badgeColor(badge))
            }
        }
    }

    private func badgeColor(_ p: ValueProvenance) -> Color {
        switch p {
        case .measured: return .green
        case .infoFrame: return .blue
        case .negotiated: return .teal
        case .inferred: return .orange
        case .requested: return .purple
        case .unavailable: return .gray
        }
    }
}
