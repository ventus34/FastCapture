import AppKit
import FastCaptureCore

/// Dedicated secondary window showing ONLY the tone-mapped SDR video image for clean
/// Discord / screen-sharing capture — zero toolbars, overlays, or debug chrome inside.
@MainActor
final class SharingWindowController: NSWindowController, NSWindowDelegate {
    let renderer: MetalVideoRenderer?
    private let videoView: MetalVideoHostNSView
    var onVisibilityChanged: ((Bool) -> Void)?

    init(renderer: MetalVideoRenderer?) {
        self.renderer = renderer
        self.videoView = MetalVideoHostNSView(renderer: renderer)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 1280, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "FastCapture — Share Output"
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.contentView = self.videoView
        window.collectionBehavior = [.managed, .fullScreenAuxiliary]

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isShowing: Bool {
        window?.isVisible == true
    }

    func updateAspectRatio(_ resolution: CaptureResolution) {
        guard resolution.width > 0, resolution.height > 0 else { return }
        window?.contentAspectRatio = NSSize(width: resolution.width, height: resolution.height)
    }

    func setVisible(_ visible: Bool) {
        if visible {
            showWindow(nil)
            window?.makeKeyAndOrderFront(nil)
            onVisibilityChanged?(true)
        } else {
            window?.orderOut(nil)
            onVisibilityChanged?(false)
        }
    }

    func toggle() {
        setVisible(!isShowing)
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }
}
