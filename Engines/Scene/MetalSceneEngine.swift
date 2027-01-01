import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

/// Native Apple-Silicon Metal 2.5D Scene Wallpaper Engine.
///
/// Renders multi-layer scenes (from Wallpaper Engine `.pkg`/`.tex`/`scene.json`, native `.wlscene`,
/// or the built-in Alpine Dusk parallax scene) using:
/// - `CAMetalLayer` (`.bgra8Unorm`, `maximumDrawableCount = 2`, `framebufferOnly = true`)
/// - macOS 14 `CADisplayLink` with `preferredFrameRateRange` and true `isPaused = true` pausing
/// - Single-pass `half`-precision per-layer effects (water waves, foliage sway, scroll, pulse, tint, vignette)
/// - 100% GPU-evaluated ambient particles (zero per-frame CPU buffer uploads)
/// - Spring-damped passive global cursor parallax without blocking Finder clicks
@MainActor
public final class MetalSceneEngine: WallpaperEngine {
    private struct LayerUniforms {
        var centerNDC: SIMD2<Float>
        var halfSizeNDC: SIMD2<Float>
        var parallaxOffset: SIMD2<Float>
        var uvOffset: SIMD2<Float>
        var uvScale: SIMD2<Float>
        var waterMaskUVScale: SIMD2<Float>
        var water2MaskUVScale: SIMD2<Float>
        var shakeFlowUVScale: SIMD2<Float>
        var rippleMaskUVScale: SIMD2<Float>
        var rotation: Float
        var alpha: Float
        var time: Float
        var waterSpeed: Float
        var waterAmp: Float
        var waterFreq: Float
        var waterDir: Float
        var water2Speed: Float
        var water2Amp: Float
        var water2Freq: Float
        var water2Dir: Float
        var rippleSpeed: Float
        var rippleStrength: Float
        var rippleScale: Float
        var shakeSpeed: Float
        var shakeStrength: Float
        var hasShakeFlowMap: Float
        var swaySpeed: Float
        var swayAmp: Float
        var swayFreq: Float
        var scrollX: Float
        var scrollY: Float
        var pulseSpeed: Float
        var pulseMin: Float
        var pulseMax: Float
        var pulseTintOnly: Float
        var pulseTintHigh: SIMD4<Float>
        var cloudParams: SIMD4<Float>
        var cloudColor: SIMD4<Float>
        var godRayColor: SIMD4<Float>
        var godRaySpeed: Float
        var blurRadiusPx: Float
        var bloomStrength: Float
        var chromaStrength: Float
        var texelSize: SIMD2<Float>
        var padding0: SIMD2<Float>
        var tintColor: SIMD4<Float>
        var vignetteStrength: Float
        var padding1: Float
        var padding2: SIMD2<Float>
    }

    private struct ParticleUniforms {
        var time: Float
        var lifetime: Float
        var minSize: Float
        var maxSize: Float
        var spawnRadius: Float
        var angularVelMax: Float
        var driftAmplitude: Float
        var fadeInFrac: Float
        var fadeOutFrac: Float
        var hasTexture: Float
        var isEmitterMode: Float
        var padding0: Float
        var originOrtho: SIMD2<Float>
        var orthoSize: SIMD2<Float>
        var velocityMin: SIMD2<Float>
        var velocityMax: SIMD2<Float>
        var parallaxOffset: SIMD2<Float>
        var aspectScale: SIMD2<Float>
        var texContentUVScale: SIMD2<Float>
        var resolution: SIMD2<Float>
        var color: SIMD4<Float>
    }

    private struct PreparedParticleEmitter {
        let emitter: SceneParticleEmitter
        let texture: MTLTexture?
        let contentUVScale: SIMD2<Float>
    }

    private enum RenderNode {
        case layer(PreparedLayer)
        case particles(PreparedParticleEmitter)

        var zOrder: Int {
            switch self {
            case .layer(let l): return l.layer.zOrder
            case .particles(let p): return p.emitter.zOrder
            }
        }
    }

    private struct PreparedLayer {
        let layer: SceneLayer
        let texture: MTLTexture
        let albedoContentUVScale: SIMD2<Float>
        let waterMask: MTLTexture?
        let waterMaskUVScale: SIMD2<Float>
        let water2Mask: MTLTexture?
        let water2MaskUVScale: SIMD2<Float>
        let shakeFlowMap: MTLTexture?
        let shakeFlowUVScale: SIMD2<Float>
        let rippleMask: MTLTexture?
        let rippleMaskUVScale: SIMD2<Float>
        let swayMask: MTLTexture?
        let spriteFrames: [TEXSpriteFrame]
        let totalSpriteDuration: Float
    }

    private struct DecodedLayerAssets: Sendable {
        let albedo: DecodedTexture
        let waterMask: DecodedTexture?
        let water2Mask: DecodedTexture?
        let shakeFlowMap: DecodedTexture?
        let rippleMask: DecodedTexture?
        let swayMask: DecodedTexture?
    }

    private struct SendablePipelines: @unchecked Sendable {
        let layerPipelines: [SceneBlendMode: MTLRenderPipelineState]
        let particlePipelines: [SceneBlendMode: MTLRenderPipelineState]
    }

    private struct SendableDevice: @unchecked Sendable {
        let device: MTLDevice
    }

    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var whitePlaceholderTexture: MTLTexture?
    private var layerPipelines: [SceneBlendMode: MTLRenderPipelineState] = [:]
    private var particlePipelines: [SceneBlendMode: MTLRenderPipelineState] = [:]
    private var metalLayer: CAMetalLayer?
    private var displayLink: CADisplayLink?
    private var mouseMonitor: Any?

    private var document: SceneDocument?
    private var renderNodes: [RenderNode] = []
    private let audioPlayer = SceneAudioPlayer()
    /// Unsupported Workshop features detected in the currently loaded scene (for UI diagnostics).
    public private(set) var unsupportedFeatures: [String] = []

    private var elapsedTime: Double = 0.0
    private var lastFrameTimestamp: CFTimeInterval?
    private var targetRate: Float = 1.0
    private var targetFPS: Float = 30.0
    private var fillMode: WallpaperFillMode = .fill
    private var renderScale: CGFloat = 0.75
    private var useNativeRetinaScale: Bool = false
    private var backingScaleFactor: CGFloat = 2.0
    private var enableMouseTracking: Bool = true
    private var screenFrame: CGRect = .zero
    private var targetCursorNDC: SIMD2<Float> = .zero
    private var smoothedCursorNDC: SIMD2<Float> = .zero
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

        let sceneURL = configuration.mediaURL
        // Load archive/JSON and decode textures off the main thread.
        let bundle = try await Task.detached(priority: .utility) {
            try SceneLoader.load(from: sceneURL)
        }.value

        try Task.checkCancellation()

        let decodedMap = await Task.detached(priority: .utility) { () -> [Int: DecodedLayerAssets] in
            var map: [Int: DecodedLayerAssets] = [:]
            for (idx, layer) in bundle.document.layers.enumerated() where layer.visible {
                guard let albedo = Self.decodeTexture(for: layer.texture, bundle: bundle) else { continue }
                var waterMask: DecodedTexture?
                var water2Mask: DecodedTexture?
                var shakeFlowMap: DecodedTexture?
                var rippleMask: DecodedTexture?
                var swayMask: DecodedTexture?
                var waterIdx = 0
                for effect in layer.effects {
                    switch effect {
                    case let .waterWaves(_, _, _, _, mask):
                        if waterIdx == 0 {
                            if let mask { waterMask = Self.decodeTexture(for: mask, bundle: bundle) }
                        } else if waterIdx == 1 {
                            if let mask { water2Mask = Self.decodeTexture(for: mask, bundle: bundle) }
                        }
                        waterIdx += 1
                    case let .waterRipple(_, _, _, mask):
                        if let mask { rippleMask = Self.decodeTexture(for: mask, bundle: bundle) }
                    case let .flowShake(_, _, flowMap):
                        if let flowMap { shakeFlowMap = Self.decodeTexture(for: flowMap, bundle: bundle) }
                    case let .foliageSway(_, _, _, mask):
                        if let mask { swayMask = Self.decodeTexture(for: mask, bundle: bundle) }
                    default:
                        break
                    }
                }
                map[idx] = DecodedLayerAssets(
                    albedo: albedo,
                    waterMask: waterMask,
                    water2Mask: water2Mask,
                    shakeFlowMap: shakeFlowMap,
                    rippleMask: rippleMask,
                    swayMask: swayMask
                )
            }
            return map
        }.value

        try Task.checkCancellation()

        let decodedParticles = await Task.detached(priority: .utility) { () -> [Int: DecodedTexture] in
            var map: [Int: DecodedTexture] = [:]
            for (idx, emitter) in bundle.document.particles.enumerated() {
                if let texSource = emitter.texture,
                   let decoded = Self.decodeTexture(for: texSource, bundle: bundle) {
                    map[idx] = decoded
                }
            }
            return map
        }.value

        try Task.checkCancellation()

        let pipelines = try await Self.compilePipelines(device: SendableDevice(device: device))
        try Task.checkCancellation()

        self.device = device
        self.commandQueue = queue
        self.whitePlaceholderTexture = Self.makeWhitePlaceholderTexture(device: device)
        self.layerPipelines = pipelines.layerPipelines
        self.particlePipelines = pipelines.particlePipelines
        self.document = bundle.document
        self.unsupportedFeatures = bundle.document.unsupportedFeatures

        var nodes: [RenderNode] = []
        nodes.reserveCapacity(decodedMap.count + bundle.document.particles.count)
        for (idx, layer) in bundle.document.layers.enumerated() {
            if let assets = decodedMap[idx], let tex = assets.albedo.makeMetalTexture(device: device) {
                let wMask = assets.waterMask?.makeMetalTexture(device: device)
                let w2Mask = assets.water2Mask?.makeMetalTexture(device: device)
                let sFlow = assets.shakeFlowMap?.makeMetalTexture(device: device)
                let rMask = assets.rippleMask?.makeMetalTexture(device: device)
                let sMask = assets.swayMask?.makeMetalTexture(device: device)
                let frames = assets.albedo.spriteFrames
                let totalDur = frames.reduce(Float(0)) { $0 + $1.duration }
                nodes.append(.layer(
                    PreparedLayer(
                        layer: layer,
                        texture: tex,
                        albedoContentUVScale: assets.albedo.contentUVScale,
                        waterMask: wMask,
                        waterMaskUVScale: assets.waterMask?.contentUVScale ?? SIMD2<Float>(1, 1),
                        water2Mask: w2Mask,
                        water2MaskUVScale: assets.water2Mask?.contentUVScale ?? SIMD2<Float>(1, 1),
                        shakeFlowMap: sFlow,
                        shakeFlowUVScale: assets.shakeFlowMap?.contentUVScale ?? SIMD2<Float>(1, 1),
                        rippleMask: rMask,
                        rippleMaskUVScale: assets.rippleMask?.contentUVScale ?? SIMD2<Float>(1, 1),
                        swayMask: sMask,
                        spriteFrames: frames,
                        totalSpriteDuration: totalDur
                    )
                ))
            }
        }
        for (idx, emitter) in bundle.document.particles.enumerated() {
            let decoded = decodedParticles[idx]
            let tex = decoded?.makeMetalTexture(device: device)
            nodes.append(.particles(
                PreparedParticleEmitter(
                    emitter: emitter,
                    texture: tex,
                    contentUVScale: decoded?.contentUVScale ?? SIMD2<Float>(1, 1)
                )
            ))
        }
        self.renderNodes = nodes.sorted { $0.zOrder < $1.zOrder }

        self.targetRate = max(0.1, configuration.playbackRate)
        self.targetFPS = min(max(configuration.targetFPS, 15.0), 60.0)
        self.fillMode = configuration.fillMode
        self.renderScale = min(max(configuration.metalRenderScale, 0.5), 1.0)
        self.useNativeRetinaScale = configuration.useNativeRetinaScale
        self.backingScaleFactor = configuration.backingScaleFactor
        self.enableMouseTracking = configuration.enableMouseTracking
        self.screenFrame = configuration.screenFrame
        self.elapsedTime = 0.0
        self.lastFrameTimestamp = nil
        self.targetCursorNDC = .zero
        self.smoothedCursorNDC = .zero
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

        if !bundle.document.audioTracks.isEmpty {
            audioPlayer.load(
                tracks: bundle.document.audioTracks,
                bundle: bundle,
                muted: configuration.isMuted,
                volume: configuration.volume
            )
        }

        installMouseMonitorIfNeeded()
        installDisplayLink()
    }

    public func pause() {
        isPaused = true
        displayLink?.isPaused = true
        lastFrameTimestamp = nil
        removeMouseMonitor()
        audioPlayer.pause()
    }

    public func resume(atRate rate: Float) {
        isPaused = false
        targetRate = max(0.1, rate)
        lastFrameTimestamp = nil
        installMouseMonitorIfNeeded()
        audioPlayer.resume()
        displayLink?.isPaused = false
    }

    public func setPlaybackRate(_ rate: Float) {
        targetRate = max(0.1, rate)
    }

    public func setAudio(muted: Bool, volume: Float) {
        audioPlayer.setAudio(muted: muted, volume: volume)
    }

    public func setFillMode(_ fillMode: WallpaperFillMode) {
        self.fillMode = fillMode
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

    public func captureSnapshot() async -> CGImage? {
        guard let device, let queue = commandQueue, let layer = metalLayer else { return nil }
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
        guard let offscreen = device.makeTexture(descriptor: desc),
              let commandBuffer = queue.makeCommandBuffer() else { return nil }

        encodeScene(commandBuffer: commandBuffer, targetTexture: offscreen, size: CGSize(width: width, height: height))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                offscreen.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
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
        audioPlayer.teardown()
        unsupportedFeatures.removeAll()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        CATransaction.commit()

        renderNodes.removeAll()
        layerPipelines.removeAll()
        particlePipelines.removeAll()
        whitePlaceholderTexture = nil
        document = nil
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
        link.preferredFrameRateRange = CAFrameRateRange(minimum: minFPS, maximum: targetFPS, preferred: targetFPS)
        link.isPaused = isPaused
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        autoreleasepool {
            guard !isPaused,
                  let layer = metalLayer,
                  let queue = commandQueue else { return }

            let now = link.timestamp
            let dt: Double
            if let last = lastFrameTimestamp {
                dt = min(max(now - last, 0.0), 0.25)
                elapsedTime += dt * Double(targetRate)
            } else {
                dt = 1.0 / Double(max(targetFPS, 15.0))
            }
            lastFrameTimestamp = now

            // Spring-smooth cursor parallax so desktop movement feels fluid and cinematic.
            let smoothing = Float(min(1.0, dt * 6.5))
            smoothedCursorNDC += (targetCursorNDC - smoothedCursorNDC) * smoothing

            guard let drawable = layer.nextDrawable(),
                  let commandBuffer = queue.makeCommandBuffer() else { return }

            encodeScene(
                commandBuffer: commandBuffer,
                targetTexture: drawable.texture,
                size: CGSize(width: drawable.texture.width, height: drawable.texture.height)
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    private func encodeScene(commandBuffer: MTLCommandBuffer, targetTexture: MTLTexture, size: CGSize) {
        guard let document else { return }
        let cam = document.camera
        let clear = cam.clearColor

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(clear.count > 0 ? clear[0] : 0.02),
            green: Double(clear.count > 1 ? clear[1] : 0.04),
            blue: Double(clear.count > 2 ? clear[2] : 0.08),
            alpha: 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let t = MetalShaderMath.wrappedTime(elapsedTime)
        let orthoW = max(cam.orthoWidth, 1.0)
        let orthoH = max(cam.orthoHeight, 1.0)

        // Aspect-preserving Fill / Fit / Stretch scaling between scene ortho and drawable bounds.
        let sceneAspect = orthoW / orthoH
        let viewAspect = max(Float(size.width), 1.0) / max(Float(size.height), 1.0)
        let aspectScale: SIMD2<Float>
        switch fillMode {
        case .stretch:
            aspectScale = SIMD2<Float>(1.0, 1.0)
        case .fill:
            if viewAspect > sceneAspect {
                aspectScale = SIMD2<Float>(1.0, viewAspect / sceneAspect)
            } else {
                aspectScale = SIMD2<Float>(sceneAspect / viewAspect, 1.0)
            }
        case .fit:
            if viewAspect > sceneAspect {
                aspectScale = SIMD2<Float>(sceneAspect / viewAspect, 1.0)
            } else {
                aspectScale = SIMD2<Float>(1.0, viewAspect / sceneAspect)
            }
        }

        var shake = SIMD2<Float>(0, 0)
        if cam.shakeEnabled {
            shake.x = sin(t * cam.shakeSpeed) * cam.shakeAmplitude
            shake.y = cos(t * cam.shakeSpeed * 0.77) * cam.shakeAmplitude * 0.65
        }

        let parallaxBase: SIMD2<Float> = (cam.parallaxEnabled && enableMouseTracking)
            ? smoothedCursorNDC * (cam.parallaxAmount * 0.14)
            : .zero

        // Draw all layers and textured particle emitters interleaved in exact zOrder back-to-front.
        for node in renderNodes {
            switch node {
            case .layer(let prepared):
                let layer = prepared.layer
                guard let pipeline = layerPipelines[layer.blendMode] else { continue }
                encoder.setRenderPipelineState(pipeline)

                let centerNDC = SIMD2<Float>(
                    (layer.originX / orthoW) * 2.0 - 1.0,
                    (layer.originY / orthoH) * 2.0 - 1.0
                ) * aspectScale
                let halfSizeNDC = SIMD2<Float>(
                    (layer.width * layer.scaleX) / orthoW,
                    (layer.height * layer.scaleY) / orthoH
                ) * aspectScale
                let pOffset = SIMD2<Float>(
                    parallaxBase.x * layer.parallaxDepthX + shake.x * max(0.25, layer.parallaxDepthX),
                    parallaxBase.y * layer.parallaxDepthY + shake.y * max(0.25, layer.parallaxDepthY)
                ) * aspectScale

                let uvRect = spriteUVRect(for: prepared, elapsed: Float(elapsedTime))
                let texelSize = SIMD2<Float>(
                    1.0 / max(Float(prepared.texture.width), 1.0),
                    1.0 / max(Float(prepared.texture.height), 1.0)
                )
                var uniforms = makeLayerUniforms(
                    layer: layer,
                    centerNDC: centerNDC,
                    halfSizeNDC: halfSizeNDC,
                    parallaxOffset: pOffset,
                    uvOffset: uvRect.offset,
                    uvScale: uvRect.scale,
                    waterMaskUVScale: prepared.waterMaskUVScale,
                    water2MaskUVScale: prepared.water2MaskUVScale,
                    shakeFlowUVScale: prepared.shakeFlowUVScale,
                    rippleMaskUVScale: prepared.rippleMaskUVScale,
                    hasShakeFlowMap: prepared.shakeFlowMap != nil,
                    texelSize: texelSize,
                    time: t
                )
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                encoder.setFragmentTexture(prepared.texture, index: 0)
                encoder.setFragmentTexture(prepared.waterMask ?? whitePlaceholderTexture, index: 1)
                encoder.setFragmentTexture(prepared.water2Mask ?? whitePlaceholderTexture, index: 2)
                encoder.setFragmentTexture(prepared.shakeFlowMap ?? whitePlaceholderTexture, index: 3)
                encoder.setFragmentTexture(prepared.swayMask ?? whitePlaceholderTexture, index: 4)
                encoder.setFragmentTexture(prepared.rippleMask ?? whitePlaceholderTexture, index: 5)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

            case .particles(let preparedEmitter):
                let emitter = preparedEmitter.emitter
                guard emitter.count > 0, let pipeline = particlePipelines[emitter.blendMode] else { continue }
                encoder.setRenderPipelineState(pipeline)

                let pOffset = (parallaxBase * emitter.parallaxDepth + shake * emitter.parallaxDepth) * aspectScale
                let col = emitter.color
                let isEmitterMode = emitter.originX != nil && emitter.originY != nil
                var pUniforms = ParticleUniforms(
                    time: t,
                    lifetime: emitter.lifetime,
                    minSize: emitter.minSize,
                    maxSize: emitter.maxSize,
                    spawnRadius: emitter.spawnRadius,
                    angularVelMax: emitter.angularVelocityMax,
                    driftAmplitude: emitter.driftAmplitude,
                    fadeInFrac: emitter.fadeInFraction,
                    fadeOutFrac: emitter.fadeOutFraction,
                    hasTexture: preparedEmitter.texture != nil ? 1.0 : 0.0,
                    isEmitterMode: isEmitterMode ? 1.0 : 0.0,
                    padding0: 0,
                    originOrtho: SIMD2<Float>(emitter.originX ?? 0, emitter.originY ?? 0),
                    orthoSize: SIMD2<Float>(orthoW, orthoH),
                    velocityMin: SIMD2<Float>(emitter.velocityMinX, emitter.velocityMinY),
                    velocityMax: SIMD2<Float>(emitter.velocityMaxX, emitter.velocityMaxY),
                    parallaxOffset: pOffset,
                    aspectScale: aspectScale,
                    texContentUVScale: preparedEmitter.contentUVScale,
                    resolution: SIMD2<Float>(Float(size.width), Float(size.height)),
                    color: SIMD4<Float>(
                        col.count > 0 ? col[0] : 1,
                        col.count > 1 ? col[1] : 1,
                        col.count > 2 ? col[2] : 1,
                        col.count > 3 ? col[3] : 0.7
                    )
                )
                encoder.setVertexBytes(&pUniforms, length: MemoryLayout<ParticleUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&pUniforms, length: MemoryLayout<ParticleUniforms>.stride, index: 0)
                encoder.setFragmentTexture(preparedEmitter.texture ?? whitePlaceholderTexture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: emitter.count)
            }
        }

        encoder.endEncoding()
    }

    private func spriteUVRect(for prepared: PreparedLayer, elapsed: Float) -> (offset: SIMD2<Float>, scale: SIMD2<Float>) {
        guard !prepared.spriteFrames.isEmpty, prepared.totalSpriteDuration > 0 else {
            return (.zero, prepared.albedoContentUVScale)
        }
        let wrapped = elapsed.truncatingRemainder(dividingBy: prepared.totalSpriteDuration)
        let localTime = wrapped >= 0 ? wrapped : wrapped + prepared.totalSpriteDuration

        var acc: Float = 0
        var active = prepared.spriteFrames[0]
        for frame in prepared.spriteFrames {
            acc += frame.duration
            if localTime <= acc {
                active = frame
                break
            }
        }
        let texW = max(Float(prepared.texture.width), 1.0)
        let texH = max(Float(prepared.texture.height), 1.0)
        return (
            SIMD2<Float>(active.x / texW, active.y / texH),
            SIMD2<Float>(active.width / texW, active.height / texH)
        )
    }

    private func makeLayerUniforms(
        layer: SceneLayer,
        centerNDC: SIMD2<Float>,
        halfSizeNDC: SIMD2<Float>,
        parallaxOffset: SIMD2<Float>,
        uvOffset: SIMD2<Float>,
        uvScale: SIMD2<Float>,
        waterMaskUVScale: SIMD2<Float>,
        water2MaskUVScale: SIMD2<Float>,
        shakeFlowUVScale: SIMD2<Float>,
        rippleMaskUVScale: SIMD2<Float>,
        hasShakeFlowMap: Bool,
        texelSize: SIMD2<Float>,
        time: Float
    ) -> LayerUniforms {
        var u = LayerUniforms(
            centerNDC: centerNDC,
            halfSizeNDC: halfSizeNDC,
            parallaxOffset: parallaxOffset,
            uvOffset: uvOffset,
            uvScale: uvScale,
            waterMaskUVScale: waterMaskUVScale,
            water2MaskUVScale: water2MaskUVScale,
            shakeFlowUVScale: shakeFlowUVScale,
            rippleMaskUVScale: rippleMaskUVScale,
            rotation: layer.rotationRadians,
            alpha: layer.alpha,
            time: time,
            waterSpeed: 0,
            waterAmp: 0,
            waterFreq: 0,
            waterDir: 0,
            water2Speed: 0,
            water2Amp: 0,
            water2Freq: 0,
            water2Dir: 0,
            rippleSpeed: 0,
            rippleStrength: 0,
            rippleScale: 1,
            shakeSpeed: 0,
            shakeStrength: 0,
            hasShakeFlowMap: hasShakeFlowMap ? 1.0 : 0.0,
            swaySpeed: 0,
            swayAmp: 0,
            swayFreq: 0,
            scrollX: 0,
            scrollY: 0,
            pulseSpeed: 0,
            pulseMin: 1,
            pulseMax: 1,
            pulseTintOnly: 0,
            pulseTintHigh: SIMD4<Float>(1, 1, 1, 1),
            cloudParams: .zero,
            cloudColor: .zero,
            godRayColor: .zero,
            godRaySpeed: 0,
            blurRadiusPx: 0,
            bloomStrength: 0,
            chromaStrength: 0,
            texelSize: texelSize,
            padding0: .zero,
            tintColor: SIMD4<Float>(1, 1, 1, 0),
            vignetteStrength: 0,
            padding1: 0,
            padding2: .zero
        )

        var waterIdx = 0
        for effect in layer.effects {
            switch effect {
            case let .waterWaves(speed, amplitude, frequency, direction, _):
                if waterIdx == 0 {
                    u.waterSpeed = speed
                    u.waterAmp = amplitude
                    u.waterFreq = frequency
                    u.waterDir = direction
                } else if waterIdx == 1 {
                    u.water2Speed = speed
                    u.water2Amp = amplitude
                    u.water2Freq = frequency
                    u.water2Dir = direction
                }
                waterIdx += 1
            case let .waterRipple(speed, strength, scale, _):
                u.rippleSpeed = speed
                u.rippleStrength = strength
                u.rippleScale = scale
            case let .flowShake(speed, strength, _):
                u.shakeSpeed = speed
                u.shakeStrength = strength
            case let .foliageSway(speed, amplitude, frequency, _):
                u.swaySpeed = speed
                u.swayAmp = amplitude
                u.swayFreq = frequency
            case let .scroll(velocityX, velocityY):
                u.scrollX = velocityX
                u.scrollY = velocityY
            case let .pulse(speed, minAlpha, maxAlpha, tintOnly, tr, tg, tb):
                u.pulseSpeed = speed
                u.pulseMin = minAlpha
                u.pulseMax = maxAlpha
                u.pulseTintOnly = tintOnly ? 1.0 : 0.0
                u.pulseTintHigh = SIMD4<Float>(tr, tg, tb, 1.0)
            case let .clouds(speedX, speedY, scaleX, scaleY, r, g, b, alpha):
                u.cloudParams = SIMD4<Float>(speedX, speedY, scaleX, scaleY)
                u.cloudColor = SIMD4<Float>(r, g, b, alpha)
            case let .softBlur(radiusPx, bloomStrength):
                u.blurRadiusPx = max(u.blurRadiusPx, radiusPx)
                u.bloomStrength = max(u.bloomStrength, bloomStrength)
            case let .chromaticAberration(strength):
                u.chromaStrength = max(u.chromaStrength, strength)
            case let .godRays(speed, strength, r, g, b):
                u.godRaySpeed = speed
                u.godRayColor = SIMD4<Float>(r, g, b, strength)
            case let .spin(speedRadiansPerSec):
                u.rotation += speedRadiansPerSec * time
            case let .tint(r, g, b, strength):
                u.tintColor = SIMD4<Float>(r, g, b, strength)
            case let .vignette(strength):
                u.vignetteStrength = strength
            }
        }
        return u
    }

    private static func makeWhitePlaceholderTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var white: UInt32 = 0xFFFFFFFF
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
        return tex
    }

    // MARK: - Helpers

    private func applyScale(to layer: CAMetalLayer, bounds: CGRect) {
        let scale = useNativeRetinaScale ? backingScaleFactor : renderScale
        layer.contentsScale = scale
        layer.drawableSize = CGSize(
            width: max(1.0, (bounds.width * scale).rounded()),
            height: max(1.0, (bounds.height * scale).rounded())
        )
    }

    private func installMouseMonitorIfNeeded() {
        guard enableMouseTracking, mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self else { return }
                let uv = MetalShaderMath.normalizedCursor(mouseLocation: loc, in: self.screenFrame)
                // Convert [0, 1] UV to centered [-1, 1] parallax vector (invert so moving mouse right shifts camera subtly).
                self.targetCursorNDC = SIMD2<Float>(
                    -(uv.x * 2.0 - 1.0),
                    (uv.y * 2.0 - 1.0)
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

    private nonisolated static func decodeTexture(
        for source: SceneTextureSource,
        bundle: LoadedSceneBundle
    ) -> DecodedTexture? {
        switch source {
        case .procedural(let name):
            return ProceduralSceneTextures.generate(name: name)
        case .pkgPath(let path):
            guard let data = bundle.archive?.data(forPath: path) else { return nil }
            return try? TEXDecoder.decode(data: data)
        case .filePath(let path):
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            return try? TEXDecoder.decode(data: data)
        }
    }

    private nonisolated static func compilePipelines(device deviceBox: SendableDevice) async throws -> SendablePipelines {
        try await Task.detached(priority: .utility) { () -> SendablePipelines in
            let dev = deviceBox.device
            let library: MTLLibrary
            do {
                library = try dev.makeLibrary(source: SceneShaders.mslSource, options: nil)
            } catch {
                throw MetalWallpaperError.shaderCompilationFailed(error.localizedDescription)
            }

            guard let layerV = library.makeFunction(name: "sceneLayerVertex"),
                  let layerF = library.makeFunction(name: "sceneLayerFragment"),
                  let partV = library.makeFunction(name: "sceneParticleVertex"),
                  let partF = library.makeFunction(name: "sceneParticleFragment") else {
                throw MetalWallpaperError.missingShaderEntryPoints
            }

            var layerMap: [SceneBlendMode: MTLRenderPipelineState] = [:]
            var particleMap: [SceneBlendMode: MTLRenderPipelineState] = [:]

            for mode in SceneBlendMode.allCases {
                let layerDesc = MTLRenderPipelineDescriptor()
                layerDesc.vertexFunction = layerV
                layerDesc.fragmentFunction = layerF
                Self.configureBlending(layerDesc.colorAttachments[0], mode: mode)
                layerMap[mode] = try dev.makeRenderPipelineState(descriptor: layerDesc)

                let partDesc = MTLRenderPipelineDescriptor()
                partDesc.vertexFunction = partV
                partDesc.fragmentFunction = partF
                Self.configureBlending(partDesc.colorAttachments[0], mode: mode)
                particleMap[mode] = try dev.makeRenderPipelineState(descriptor: partDesc)
            }

            return SendablePipelines(layerPipelines: layerMap, particlePipelines: particleMap)
        }.value
    }

    private nonisolated static func configureBlending(_ att: MTLRenderPipelineColorAttachmentDescriptor, mode: SceneBlendMode) {
        att.pixelFormat = .bgra8Unorm
        att.isBlendingEnabled = true
        att.rgbBlendOperation = .add
        att.alphaBlendOperation = .add
        att.sourceAlphaBlendFactor = .one
        att.destinationAlphaBlendFactor = .oneMinusSourceAlpha

        switch mode {
        case .normal:
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
        case .additive:
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .one
        case .screen:
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceColor
        case .multiply:
            att.sourceRGBBlendFactor = .destinationColor
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
        }
    }
}
