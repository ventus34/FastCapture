import Foundation
import Metal
import QuartzCore
import CoreVideo
import CoreGraphics
import AppKit
import os

public struct RenderUniforms {
    public var inputFormat: Int32
    public var ycbcrMatrix: Int32
    public var transferFunction: Int32
    public var colorPrimaries: Int32
    public var outputMode: Int32
    public var toneMapOperator: Int32
    public var sourcePeakNits: Float
    public var targetWhiteNits: Float
    public var exposureScale: Float
    public var srcWidth: Float
    public var srcHeight: Float
    public var dstScaleX: Float
    public var dstScaleY: Float

    public init(
        color: ColorDescriptor,
        outputMode: Int32,
        toneMapping: ToneMappingConfig,
        width: Int,
        height: Int,
        dstScaleX: Float = 1.0,
        dstScaleY: Float = 1.0
    ) {
        let fourCC = color.pixelFormatFourCC
        switch fourCC {
        case "x420": self.inputFormat = 0
        case "xf20": self.inputFormat = 1
        case "420v": self.inputFormat = 2
        case "420f": self.inputFormat = 3
        case "yuvs": self.inputFormat = 4
        case "2vuy": self.inputFormat = 5
        default:     self.inputFormat = 6
        }

        switch color.matrix.value {
        case .bt2020NCL: self.ycbcrMatrix = 1
        case .bt601:     self.ycbcrMatrix = 2
        default:         self.ycbcrMatrix = 0
        }

        switch color.transfer.value {
        case .pq:     self.transferFunction = 1
        case .hlg:    self.transferFunction = 2
        case .linear: self.transferFunction = 3
        default:      self.transferFunction = 0
        }

        switch color.primaries.value {
        case .bt2020:    self.colorPrimaries = 1
        case .displayP3: self.colorPrimaries = 2
        default:         self.colorPrimaries = 0
        }

        self.outputMode = outputMode
        self.toneMapOperator = toneMapping.operator.shaderIndex
        self.sourcePeakNits = Float(toneMapping.effectiveSourcePeakNits(infoFrame: color.infoFrame))
        self.targetWhiteNits = Float(toneMapping.targetSDRWhiteNits)
        self.exposureScale = Float(pow(2.0, toneMapping.exposureEV))
        self.srcWidth = Float(max(1, width))
        self.srcHeight = Float(max(1, height))
        self.dstScaleX = dstScaleX
        self.dstScaleY = dstScaleY
    }
}

/// Shared Metal context holding device, command queue, compiled pipeline states, and texture cache.
public final class SharedMetalContext: @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let edrPipeline: MTLRenderPipelineState
    public let sdrPipeline: MTLRenderPipelineState
    public let tonemapComputePipeline: MTLComputePipelineState
    public let fallbackTexture: MTLTexture

    public static let shared: SharedMetalContext? = try? SharedMetalContext()

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else {
            throw NSError(domain: "FastCapture.Metal", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Metal device available."])
        }
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "FastCapture.Metal", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unable to create Metal command queue."])
        }
        self.device = device
        self.commandQueue = queue

        let options = MTLCompileOptions()
        options.fastMathEnabled = true
        let library = try device.makeLibrary(source: FastCaptureShaders.source, options: options)

        guard let vert = library.makeFunction(name: "fc_vertex"),
              let frag = library.makeFunction(name: "fc_fragment"),
              let kernel = library.makeFunction(name: "fc_tonemap_to_bgra") else {
            throw NSError(domain: "FastCapture.Metal", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing compiled Metal shader functions."])
        }

        let edrDesc = MTLRenderPipelineDescriptor()
        edrDesc.vertexFunction = vert
        edrDesc.fragmentFunction = frag
        edrDesc.colorAttachments[0].pixelFormat = .rgba16Float
        self.edrPipeline = try device.makeRenderPipelineState(descriptor: edrDesc)

        let sdrDesc = MTLRenderPipelineDescriptor()
        sdrDesc.vertexFunction = vert
        sdrDesc.fragmentFunction = frag
        sdrDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.sdrPipeline = try device.makeRenderPipelineState(descriptor: sdrDesc)

        self.tonemapComputePipeline = try device.makeComputePipelineState(function: kernel)

        let fallbackDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        fallbackDesc.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: fallbackDesc) else {
            throw NSError(domain: "FastCapture.Metal", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unable to create fallback texture."])
        }
        var zero: UInt8 = 0
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
        self.fallbackTexture = tex
    }

    public func makeTextureCache() -> CVMetalTextureCache? {
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        return status == kCVReturnSuccess ? cache : nil
    }

    public func makePlaneTextures(
        from pixelBuffer: CVPixelBuffer,
        textureCache: CVMetalTextureCache
    ) -> (tex0: MTLTexture, tex1: MTLTexture, cvTex0: CVMetalTexture, cvTex1: CVMetalTexture?)? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        if fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
            var yTexRef: CVMetalTexture?
            var uvTexRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .r16Unorm, width, height, 0, &yTexRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .rg16Unorm, max(1, width / 2), max(1, height / 2), 1, &uvTexRef) == kCVReturnSuccess,
                  let yRef = yTexRef, let uvRef = uvTexRef,
                  let yTex = CVMetalTextureGetTexture(yRef), let uvTex = CVMetalTextureGetTexture(uvRef) else {
                return nil
            }
            return (yTex, uvTex, yRef, uvRef)
        } else if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            var yTexRef: CVMetalTexture?
            var uvTexRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .r8Unorm, width, height, 0, &yTexRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .rg8Unorm, max(1, width / 2), max(1, height / 2), 1, &uvTexRef) == kCVReturnSuccess,
                  let yRef = yTexRef, let uvRef = uvTexRef,
                  let yTex = CVMetalTextureGetTexture(yRef), let uvTex = CVMetalTextureGetTexture(uvRef) else {
                return nil
            }
            return (yTex, uvTex, yRef, uvRef)
        } else if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            var packedRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .rgba8Unorm, max(1, width / 2), height, 0, &packedRef) == kCVReturnSuccess,
                  let pRef = packedRef, let pTex = CVMetalTextureGetTexture(pRef) else {
                return nil
            }
            return (pTex, fallbackTexture, pRef, nil)
        } else {
            var bgraRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &bgraRef) == kCVReturnSuccess,
                  let bRef = bgraRef, let bTex = CVMetalTextureGetTexture(bRef) else {
                return nil
            }
            return (bTex, fallbackTexture, bRef, nil)
        }
    }
}

public struct RendererStats: Sendable {
    public var renderedFPS: Double = 0
    public var droppedFrames: UInt64 = 0
    public var internalLatencyMs: Double = 0
    public var edrHeadroom: Double = 1.0
}

/// Low-latency single-slot mailbox renderer for an independent `CAMetalLayer`.
/// Newest frame immediately overwrites any unrendered frame (zero queue buildup).
public final class MetalVideoRenderer: @unchecked Sendable {
    private let context: SharedMetalContext
    private let textureCache: CVMetalTextureCache
    private let renderQueue: DispatchQueue
    private let isSharingOutput: Bool

    private struct MailboxState {
        var latestFrame: CapturedVideoFrame?
        var renderScheduled = false
        var droppedFrames: UInt64 = 0
        var previewMode: PreviewDynamicRangeMode = .auto
        var toneMapping: ToneMappingConfig = .default
        var displaySyncEnabled = true
        var edrHeadroom: Double = 1.0
        var currentLayerIsEDR: Bool = false
        var renderTimestamps: [Double] = []
        var avgLatencyMs: Double = 0
        var frameCounter: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: MailboxState())
    private weak var metalLayer: CAMetalLayer?

    private static let edrColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
    private static let sdrColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    public init?(context: SharedMetalContext? = SharedMetalContext.shared, label: String, isSharingOutput: Bool = false) {
        guard let context, let cache = context.makeTextureCache() else { return nil }
        self.context = context
        self.textureCache = cache
        self.isSharingOutput = isSharingOutput
        self.renderQueue = DispatchQueue(label: "com.fastcapture.render.\(label)", qos: .userInteractive)
    }

    public func attach(to layer: CAMetalLayer) {
        self.metalLayer = layer
        layer.device = context.device
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0.0, alpha: 1.0)
        configureLayer(forEDR: false, color: nil)
    }

    public func configure(
        previewMode: PreviewDynamicRangeMode,
        toneMapping: ToneMappingConfig,
        displaySyncEnabled: Bool,
        edrHeadroom: Double
    ) {
        state.withLock { s in
            s.previewMode = isSharingOutput ? .toneMappedSDR : previewMode
            s.toneMapping = toneMapping
            s.displaySyncEnabled = displaySyncEnabled
            s.edrHeadroom = max(1.0, edrHeadroom)
        }
        renderQueue.async { [weak self] in
            self?.metalLayer?.displaySyncEnabled = displaySyncEnabled
        }
    }

    public func updateEDRHeadroom(_ headroom: Double) {
        state.withLock { $0.edrHeadroom = max(1.0, headroom) }
    }

    public func enqueue(frame: CapturedVideoFrame) {
        let shouldSchedule: Bool = state.withLock { s in
            if s.latestFrame != nil {
                s.droppedFrames &+= 1
            }
            s.latestFrame = frame
            if !s.renderScheduled {
                s.renderScheduled = true
                return true
            }
            return false
        }
        if shouldSchedule {
            renderQueue.async { [weak self] in
                self?.renderLoop()
            }
        }
    }

    public func clear() {
        state.withLock { s in
            s.latestFrame = nil
            s.renderTimestamps.removeAll()
        }
    }

    public func stats() -> RendererStats {
        state.withLock { s in
            var fps = 0.0
            if s.renderTimestamps.count >= 2,
               let first = s.renderTimestamps.first,
               let last = s.renderTimestamps.last,
               last > first {
                fps = Double(s.renderTimestamps.count - 1) / (last - first)
            }
            return RendererStats(
                renderedFPS: fps,
                droppedFrames: s.droppedFrames,
                internalLatencyMs: s.avgLatencyMs,
                edrHeadroom: s.edrHeadroom
            )
        }
    }

    private func renderLoop() {
        while true {
            let (maybeFrame, config) = state.withLock { s -> (CapturedVideoFrame?, (PreviewDynamicRangeMode, ToneMappingConfig, Double, Bool)) in
                guard let frame = s.latestFrame else {
                    s.renderScheduled = false
                    return (nil, (s.previewMode, s.toneMapping, s.edrHeadroom, s.displaySyncEnabled))
                }
                s.latestFrame = nil
                return (frame, (s.previewMode, s.toneMapping, s.edrHeadroom, s.displaySyncEnabled))
            }
            guard let frame = maybeFrame else { return }
            autoreleasepool {
                render(frame: frame, previewMode: config.0, toneMapping: config.1, edrHeadroom: config.2, displaySync: config.3)
            }
        }
    }

    private final class TextureKeepAlive: @unchecked Sendable {
        let t0: CVMetalTexture
        let t1: CVMetalTexture?
        init(_ t0: CVMetalTexture, _ t1: CVMetalTexture?) {
            self.t0 = t0
            self.t1 = t1
        }
    }

    private func configureLayer(forEDR useEDR: Bool, color: ColorDescriptor?) {
        guard let layer = metalLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if useEDR && !isSharingOutput {
            layer.pixelFormat = .rgba16Float
            layer.colorspace = Self.edrColorSpace
            layer.wantsExtendedDynamicRangeContent = true
            if let color, color.transfer.value == .hlg {
                layer.edrMetadata = CAEDRMetadata.hlg
            } else {
                let info = color?.infoFrame
                let mdcv = info?.masteringDisplayColorVolumeData
                let clli = info?.contentLightLevelInfoData
                if mdcv != nil || clli != nil {
                    layer.edrMetadata = CAEDRMetadata.hdr10(displayInfo: mdcv, contentInfo: clli, opticalOutputScale: 100.0)
                } else {
                    layer.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000.0, opticalOutputScale: 100.0)
                }
            }
        } else {
            layer.pixelFormat = .bgra8Unorm
            layer.colorspace = Self.sdrColorSpace
            layer.wantsExtendedDynamicRangeContent = false
            layer.edrMetadata = nil
        }
        state.withLock { $0.currentLayerIsEDR = useEDR && !isSharingOutput }
    }

    private func render(
        frame: CapturedVideoFrame,
        previewMode: PreviewDynamicRangeMode,
        toneMapping: ToneMappingConfig,
        edrHeadroom: Double,
        displaySync: Bool
    ) {
        guard let layer = metalLayer else { return }
        let drawableSize = layer.drawableSize
        guard drawableSize.width >= 2, drawableSize.height >= 2 else { return }

        let canUseEDR = !isSharingOutput && frame.color.isHDR && edrHeadroom > 1.05
        let useEDR: Bool
        switch previewMode {
        case .hdrEDR:
            useEDR = !isSharingOutput && frame.color.isHDR
        case .toneMappedSDR:
            useEDR = false
        case .auto:
            useEDR = canUseEDR
        }

        let currentEDR = state.withLock { $0.currentLayerIsEDR }
        if currentEDR != useEDR {
            configureLayer(forEDR: useEDR, color: frame.color)
        } else if useEDR, let color = frame.color.infoFrame, color.valid {
            // Keep metadata current when InfoFrame updates
            let mdcv = color.masteringDisplayColorVolumeData
            let clli = color.contentLightLevelInfoData
            if frame.color.transfer.value == .hlg {
                layer.edrMetadata = CAEDRMetadata.hlg
            } else if mdcv != nil || clli != nil {
                layer.edrMetadata = CAEDRMetadata.hdr10(displayInfo: mdcv, contentInfo: clli, opticalOutputScale: 100.0)
            }
        }
        layer.displaySyncEnabled = displaySync

        guard let drawable = layer.nextDrawable() else {
            state.withLock { $0.droppedFrames &+= 1 }
            return
        }

        let pixelBuffer = frame.pixelBuffer.buffer
        guard let textures = context.makePlaneTextures(from: pixelBuffer, textureCache: textureCache) else {
            state.withLock { $0.droppedFrames &+= 1 }
            return
        }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let srcAspect = Double(srcW) / max(1.0, Double(srcH))
        let dstAspect = Double(drawableSize.width) / max(1.0, Double(drawableSize.height))
        let scaleX: Float
        let scaleY: Float
        if srcAspect > dstAspect {
            scaleX = 1.0
            scaleY = Float(dstAspect / srcAspect)
        } else {
            scaleX = Float(srcAspect / dstAspect)
            scaleY = 1.0
        }

        var uniforms = RenderUniforms(
            color: frame.color,
            outputMode: useEDR ? 0 : 1,
            toneMapping: toneMapping,
            width: srcW,
            height: srcH,
            dstScaleX: scaleX,
            dstScaleY: scaleY
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cmd = context.commandQueue.makeCommandBuffer(),
              let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }

        encoder.setRenderPipelineState(useEDR ? context.edrPipeline : context.sdrPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(textures.tex0, index: 0)
        encoder.setFragmentTexture(textures.tex1, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        // Keep CVMetalTexture objects alive until GPU finishes reading
        let keepAlive = TextureKeepAlive(textures.cvTex0, textures.cvTex1)
        let submitStartNs = frame.hostTimeNanoseconds
        cmd.addCompletedHandler { [weak self] _ in
            _ = keepAlive
            guard let self else { return }
            let nowSec = ProcessInfo.processInfo.systemUptime
            let latencyMs = max(0.0, Double(Self.monotonicNowNs() &- submitStartNs) / 1_000_000.0)
            self.state.withLock { s in
                s.renderTimestamps.append(nowSec)
                let cutoff = nowSec - 1.0
                while let first = s.renderTimestamps.first, first < cutoff {
                    s.renderTimestamps.removeFirst()
                }
                if s.avgLatencyMs == 0 {
                    s.avgLatencyMs = latencyMs
                } else {
                    s.avgLatencyMs = s.avgLatencyMs * 0.9 + latencyMs * 0.1
                }
            }
        }

        cmd.present(drawable)
        cmd.commit()

        let shouldFlush = state.withLock { s -> Bool in
            s.frameCounter &+= 1
            return (s.frameCounter % 120) == 0
        }
        if shouldFlush {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    private static func monotonicNowNs() -> UInt64 {
        monotonicHostTimeNanoseconds()
    }
}

/// GPU compute tone mapper converting HDR (P010/HLG) or any supported input pixel buffer
/// into an IOSurface-backed BT.709 `kCVPixelFormatType_32BGRA` `CVPixelBuffer` for SDR recording or unit tests.
public final class GPUToneMapConverter: @unchecked Sendable {
    private let context: SharedMetalContext
    private let textureCache: CVMetalTextureCache
    private var outputPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var convertCount: UInt64 = 0

    public init?(context: SharedMetalContext? = SharedMetalContext.shared) {
        guard let context, let cache = context.makeTextureCache() else { return nil }
        self.context = context
        self.textureCache = cache
    }

    private func ensurePool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pool = outputPool, poolWidth == width, poolHeight == height {
            return pool
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let created = pool else { return nil }
        self.outputPool = created
        self.poolWidth = width
        self.poolHeight = height
        return created
    }

    public func convertToSDRBGRA(
        pixelBuffer: CVPixelBuffer,
        color: ColorDescriptor,
        toneMapping: ToneMappingConfig,
        outputSRGB: Bool = false
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let pool = ensurePool(width: width, height: height) else { return nil }

        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else {
            return nil
        }

        guard let inTextures = context.makePlaneTextures(from: pixelBuffer, textureCache: textureCache) else {
            return nil
        }

        var outTexRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            dst,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &outTexRef
        ) == kCVReturnSuccess,
              let outRef = outTexRef,
              let outTex = CVMetalTextureGetTexture(outRef) else {
            return nil
        }

        var uniforms = RenderUniforms(
            color: color,
            outputMode: outputSRGB ? 1 : 2, // BT.709 for video recording, sRGB for display verification
            toneMapping: toneMapping,
            width: width,
            height: height
        )

        guard let cmd = context.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        enc.setComputePipelineState(context.tonemapComputePipeline)
        enc.setTexture(inTextures.tex0, index: 0)
        enc.setTexture(inTextures.tex1, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)

        let tgW = 16
        let tgH = 16
        let grid = MTLSize(width: width, height: height, depth: 1)
        let tg = MTLSize(width: tgW, height: tgH, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()

        cmd.commit()
        cmd.waitUntilCompleted()

        // Tag output buffer as BT.709 SDR
        ColorDescriptor.sdrBT709.attach(to: dst)
        _ = inTextures.cvTex0
        _ = inTextures.cvTex1
        _ = outRef
        convertCount &+= 1
        if (convertCount % 120) == 0 {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        return cmd.status == .completed ? dst : nil
    }
}
