import AppKit
import SwiftUI
import QuartzCore
import FastCaptureCore

final class MetalVideoHostNSView: NSView {
    let renderer: MetalVideoRenderer?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    nonisolated(unsafe) private var paramObserver: NSObjectProtocol?
    var onEDRHeadroomChanged: ((Double) -> Void)?

    init(renderer: MetalVideoRenderer?) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        if let metalLayer = layer as? CAMetalLayer {
            renderer?.attach(to: metalLayer)
        }
        observeScreenChanges()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = screenObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = paramObserver { NotificationCenter.default.removeObserver(obs) }
    }

    override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        updateEDRHeadroom()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        updateEDRHeadroom()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let metalLayer = layer as? CAMetalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let width = max(1.0, bounds.width * scale)
        let height = max(1.0, bounds.height * scale)
        metalLayer.drawableSize = CGSize(width: width, height: height)
    }

    private func updateEDRHeadroom() {
        let screen = window?.screen ?? NSScreen.main
        let headroom = Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        renderer?.updateEDRHeadroom(headroom)
        onEDRHeadroomChanged?(headroom)
    }

    private func observeScreenChanges() {
        let nc = NotificationCenter.default
        screenObserver = nc.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] note in
            let obj = note.object as? NSWindow
            Task { @MainActor [weak self] in
                guard let self, let win = obj, win === self.window else { return }
                self.updateDrawableSize()
                self.updateEDRHeadroom()
            }
        }
        paramObserver = nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateEDRHeadroom()
            }
        }
    }
}

struct MetalVideoView: NSViewRepresentable {
    let renderer: MetalVideoRenderer?
    let onEDRHeadroomChanged: ((Double) -> Void)?

    init(renderer: MetalVideoRenderer?, onEDRHeadroomChanged: ((Double) -> Void)? = nil) {
        self.renderer = renderer
        self.onEDRHeadroomChanged = onEDRHeadroomChanged
    }

    func makeNSView(context: Context) -> MetalVideoHostNSView {
        let view = MetalVideoHostNSView(renderer: renderer)
        view.onEDRHeadroomChanged = onEDRHeadroomChanged
        return view
    }

    func updateNSView(_ nsView: MetalVideoHostNSView, context: Context) {
        nsView.onEDRHeadroomChanged = onEDRHeadroomChanged
    }
}
