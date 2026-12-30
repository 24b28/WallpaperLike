import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

public enum MetalWallpaperError: Error, LocalizedError {
    case metalUnavailable
    case commandQueueFailed
    case shaderCompilationFailed(String)
    case missingShaderEntryPoints

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return "Metal device is unavailable on this Mac."
        case .commandQueueFailed:
            return "Failed to create Metal command queue."
        case .shaderCompilationFailed(let message):
            return "Metal shader compilation failed: \(message)"
        case .missingShaderEntryPoints:
            return "Metal shader must define `wallpaperVertex` and `wallpaperFragment`."
        }
    }
}

/// Pure helper utilities for Metal shader time-wrapping and cursor normalization (unit-testable).
public enum MetalShaderMath {
    public static let timeWrapPeriod: Double = 3600.0

    /// Wraps elapsed time with `fmod` to prevent floating-point precision loss over long uptime.
    public static func wrappedTime(_ elapsed: Double) -> Float {
        let wrapped = fmod(elapsed, timeWrapPeriod)
        return Float(wrapped >= 0 ? wrapped : wrapped + timeWrapPeriod)
    }

    /// Maps AppKit global cursor coordinates (bottom-left origin) into normalized `[0, 1]` UV space
    /// (top-left origin matching Metal texture coordinates) for `screenFrame`.
    public static func normalizedCursor(mouseLocation: CGPoint, in screenFrame: CGRect) -> SIMD2<Float> {
        guard screenFrame.width > 0, screenFrame.height > 0 else {
            return SIMD2<Float>(0.5, 0.5)
        }
        let nx = (mouseLocation.x - screenFrame.minX) / screenFrame.width
        // Flip Y so top of screen is 0.0 and bottom is 1.0 (matches Metal UV).
        let ny = 1.0 - ((mouseLocation.y - screenFrame.minY) / screenFrame.height)
        return SIMD2<Float>(
            Float(min(max(nx, 0.0), 1.0)),
            Float(min(max(ny, 0.0), 1.0))
        )
    }
}

/// Low-overhead Metal shader wallpaper engine (`CAMetalLayer` + macOS 14 `CADisplayLink`).
///
/// Key optimizations:
/// - `.bgra8Unorm` pixel format, `maximumDrawableCount = 2`, configurable `contentsScale` (`0.5x–1.0x` default).
/// - Driven by `CADisplayLink` with `preferredFrameRateRange` (24–30 fps default).
/// - Truly sets `displayLink.isPaused = true` when paused (no busy early-returns).
/// - Every draw pass is wrapped in `autoreleasepool` and uses `.dontCare` loadAction for full-screen overwrite.
/// - Optional passive global mouse monitor (`NSEvent.addGlobalMonitorForEvents`) removed when paused/torn down.
/// - Optional zero-copy video post-processing via `MetalVideoTextureBridge`.
@MainActor
public final class MetalShaderEngine: WallpaperEngine {
    private struct Uniforms {
        var time: Float
        var hasVideo: Float
        var resolution: SIMD2<Float>
        var cursor: SIMD2<Float>
        var padding: SIMD2<Float>
    }

    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var placeholderTexture: MTLTexture?
    private var metalLayer: CAMetalLayer?
    private var displayLink: CADisplayLink?
    private var mouseMonitor: Any?
    private var videoBridge: MetalVideoTextureBridge?

    private var elapsedTime: Double = 0.0
    private var lastFrameTimestamp: CFTimeInterval?
    private var targetRate: Float = 1.0
    private var targetFPS: Float = 30.0
    private var metalRenderScale: CGFloat = 0.75
    private var useNativeRetinaScale: Bool = false
    private var backingScaleFactor: CGFloat = 2.0
    private var enableMouseTracking: Bool = false
    private var screenFrame: CGRect = .zero
    private var normalizedCursor: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    private var isPaused: Bool = false

    public init() {}

    public func start(in hostLayer: CALayer, configuration: WallpaperRenderConfiguration) async throws {
        teardown()

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MetalWallpaperError.metalUnavailable
        }
        guard let queue = device.makeCommandQueue() else {
            throw MetalWallpaperError.commandQueueFailed
        }

        let shaderSource: String
        if configuration.mediaURL == ShaderTemplates.builtInStarterURL {
            shaderSource = ShaderTemplates.starterAuroraMSL
        } else {
            shaderSource = try await Task.detached(priority: .utility) {
                try String(contentsOf: configuration.mediaURL, encoding: .utf8)
            }.value
        }

        try Task.checkCancellation()

        // Compile MSL and pipeline off-thread, transferring the thread-safe MTLRenderPipelineState safely.
        let pipeline = try await Self.compilePipeline(device: SendableDeviceBox(device: device), source: shaderSource).pipeline
        try Task.checkCancellation()

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.placeholderTexture = Self.makePlaceholderTexture(device: device)

        self.targetRate = max(0.1, configuration.playbackRate)
        self.targetFPS = min(max(configuration.targetFPS, 15.0), 60.0)
        self.metalRenderScale = min(max(configuration.metalRenderScale, 0.5), 1.0)
        self.useNativeRetinaScale = configuration.useNativeRetinaScale
        self.backingScaleFactor = configuration.backingScaleFactor
        self.enableMouseTracking = configuration.enableMouseTracking
        self.screenFrame = configuration.screenFrame
        self.elapsedTime = 0.0
        self.lastFrameTimestamp = nil
        self.isPaused = false

        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.maximumDrawableCount = 2
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        layer.frame = hostLayer.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        applyScale(to: layer, bounds: hostLayer.bounds)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.addSublayer(layer)
        CATransaction.commit()
        self.metalLayer = layer

        // Optional zero-copy video post-processing bridge.
        if let videoURL = configuration.videoPostProcessURL {
            let bridge = MetalVideoTextureBridge(device: device)
            try await bridge.start(
                url: videoURL,
                rate: targetRate,
                muted: configuration.isMuted,
                volume: configuration.volume
            )
            self.videoBridge = bridge
        }

        installMouseMonitorIfNeeded()
        installDisplayLink()
    }

    public func pause() {
        isPaused = true
        displayLink?.isPaused = true
        lastFrameTimestamp = nil
        removeMouseMonitor()
        videoBridge?.pause()
    }

    public func resume(atRate rate: Float) {
        isPaused = false
        targetRate = max(0.1, rate)
        lastFrameTimestamp = nil
        installMouseMonitorIfNeeded()
        videoBridge?.resume(atRate: targetRate)
        displayLink?.isPaused = false
    }

    public func setPlaybackRate(_ rate: Float) {
        targetRate = max(0.1, rate)
        videoBridge?.setPlaybackRate(targetRate)
    }

    public func setAudio(muted: Bool, volume: Float) {
        videoBridge?.setAudio(muted: muted, volume: volume)
    }

    public func setFillMode(_ fillMode: WallpaperFillMode) {
        // Shaders fill the full drawable; fillMode applies to video layers.
    }

    public func setRetinaScale(useNativeRetinaScale: Bool, backingScaleFactor: CGFloat) {
        self.useNativeRetinaScale = useNativeRetinaScale
        self.backingScaleFactor = backingScaleFactor
        if let layer = metalLayer {
            applyScale(to: layer, bounds: layer.bounds)
        }
    }

    public func updateBounds(_ bounds: CGRect) {
        guard let layer = metalLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        applyScale(to: layer, bounds: bounds)
        CATransaction.commit()
    }

    /// Renders a single offscreen frame into a readable texture and converts it to `CGImage`
    /// so normal display rendering stays `framebufferOnly = true`.
    public func captureSnapshot() async -> CGImage? {
        guard let device, let queue = commandQueue, let pipeline = pipelineState, let layer = metalLayer else {
            return nil
        }
        let width = max(1, Int(layer.drawableSize.width))
        let height = max(1, Int(layer.drawableSize.height))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget]
        desc.storageMode = .shared
        guard let offscreen = device.makeTexture(descriptor: desc) else { return nil }

        let videoTex = videoBridge?.nextTexture(for: CACurrentMediaTime())
        guard let commandBuffer = queue.makeCommandBuffer() else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = offscreen
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        encodeFullScreenPass(
            commandBuffer: commandBuffer,
            passDescriptor: pass,
            pipeline: pipeline,
            size: CGSize(width: width, height: height),
            videoTexture: videoTex
        )

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        data.withUnsafeMutableBytes { rawBuffer in
            if let base = rawBuffer.baseAddress {
                offscreen.getBytes(
                    base,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public func teardown() {
        displayLink?.invalidate()
        displayLink = nil
        removeMouseMonitor()
        videoBridge?.teardown()
        videoBridge = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        CATransaction.commit()

        pipelineState = nil
        placeholderTexture = nil
        commandQueue = nil
        device = nil
        lastFrameTimestamp = nil
    }

    // MARK: - CADisplayLink & Rendering

    private func installDisplayLink() {
        let matchingScreen = NSScreen.screens.first(where: { $0.frame == screenFrame }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = matchingScreen else { return }

        let link = screen.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        let minFPS = min(15.0, targetFPS)
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: minFPS,
            maximum: targetFPS,
            preferred: targetFPS
        )
        link.isPaused = isPaused
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        autoreleasepool {
            guard !isPaused,
                  let layer = metalLayer,
                  let queue = commandQueue,
                  let pipeline = pipelineState else {
                return
            }

            let now = link.timestamp
            if let last = lastFrameTimestamp {
                let dt = min(max(now - last, 0.0), 0.25)
                elapsedTime += dt * Double(targetRate)
            }
            lastFrameTimestamp = now

            guard let drawable = layer.nextDrawable(),
                  let commandBuffer = queue.makeCommandBuffer() else {
                return
            }

            let videoTex = videoBridge?.nextTexture(for: link.targetTimestamp)

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            // Full-screen triangle overwrites every pixel; `.dontCare` avoids unnecessary tile load bandwidth.
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store

            encodeFullScreenPass(
                commandBuffer: commandBuffer,
                passDescriptor: pass,
                pipeline: pipeline,
                size: CGSize(width: drawable.texture.width, height: drawable.texture.height),
                videoTexture: videoTex
            )

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    private func encodeFullScreenPass(
        commandBuffer: MTLCommandBuffer,
        passDescriptor: MTLRenderPassDescriptor,
        pipeline: MTLRenderPipelineState,
        size: CGSize,
        videoTexture: MTLTexture?
    ) {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return
        }
        encoder.setRenderPipelineState(pipeline)

        var uniforms = Uniforms(
            time: MetalShaderMath.wrappedTime(elapsedTime),
            hasVideo: videoTexture != nil ? 1.0 : 0.0,
            resolution: SIMD2<Float>(Float(size.width), Float(size.height)),
            cursor: normalizedCursor,
            padding: SIMD2<Float>(0, 0)
        )
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(videoTexture ?? placeholderTexture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private func applyScale(to layer: CAMetalLayer, bounds: CGRect) {
        let scale = useNativeRetinaScale ? backingScaleFactor : metalRenderScale
        layer.contentsScale = scale
        let pixelWidth = max(1.0, (bounds.width * scale).rounded())
        let pixelHeight = max(1.0, (bounds.height * scale).rounded())
        layer.drawableSize = CGSize(width: pixelWidth, height: pixelHeight)
    }

    private func installMouseMonitorIfNeeded() {
        guard enableMouseTracking, mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.normalizedCursor = MetalShaderMath.normalizedCursor(
                    mouseLocation: location,
                    in: self.screenFrame
                )
            }
        }
    }

    private func removeMouseMonitor() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    private struct SendablePipelineBox: @unchecked Sendable {
        let pipeline: MTLRenderPipelineState
    }

    private struct SendableDeviceBox: @unchecked Sendable {
        let device: MTLDevice
    }

    private nonisolated static func compilePipeline(device deviceBox: SendableDeviceBox, source: String) async throws -> SendablePipelineBox {
        try await Task.detached(priority: .utility) { () -> SendablePipelineBox in
            let dev = deviceBox.device
            let library: MTLLibrary
            do {
                library = try dev.makeLibrary(source: source, options: nil)
            } catch {
                throw MetalWallpaperError.shaderCompilationFailed(error.localizedDescription)
            }
            guard let vertexFn = library.makeFunction(name: "wallpaperVertex"),
                  let fragmentFn = library.makeFunction(name: "wallpaperFragment") else {
                throw MetalWallpaperError.missingShaderEntryPoints
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            let state = try dev.makeRenderPipelineState(descriptor: desc)
            return SendablePipelineBox(pipeline: state)
        }.value
    }

    private static func makePlaceholderTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var pixel: UInt32 = 0xFF000000
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        return tex
    }
}
