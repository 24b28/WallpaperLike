import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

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
    private struct WaterWaveSlot {
        var params: SIMD4<Float> = .zero
        var maskUVScale: SIMD2<Float> = SIMD2<Float>(1, 1)
        var padding: SIMD2<Float> = .zero
    }

    private struct FlowShakeSlot {
        var params: SIMD4<Float> = .zero
        var flowUVScale: SIMD2<Float> = SIMD2<Float>(1, 1)
        var directionMode: Float = 0
        var active: Float = 0
    }

    private struct LayerUniforms {
        var centerNDC: SIMD2<Float>
        var halfSizeNDC: SIMD2<Float>
        var parallaxOffset: SIMD2<Float>
        var uvOffset: SIMD2<Float>
        var uvScale: SIMD2<Float>
        var opacityMaskUVScale: SIMD2<Float>
        var swayMaskUVScale: SIMD2<Float>
        var waterFlowUVScale: SIMD2<Float>
        var rippleMaskUVScale: SIMD2<Float>
        var rotation: Float
        var alpha: Float
        var time: Float
        var opacityAlpha: Float
        var hasOpacityMask: Float
        var waterFlowSpeed: Float
        var waterFlowStrength: Float
        var hasWaterFlow: Float
        var rippleSpeed: Float
        var rippleStrength: Float
        var rippleScale: Float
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
        var water: (WaterWaveSlot, WaterWaveSlot, WaterWaveSlot, WaterWaveSlot, WaterWaveSlot)
        var shake: (FlowShakeSlot, FlowShakeSlot, FlowShakeSlot)
    }

    private struct ParticleUniforms {
        var time: Float
        var lifetime: Float
        var minSize: Float
        var maxSize: Float
        var angularVelMax: Float
        var driftAmplitude: Float
        var fadeInFrac: Float
        var fadeOutFrac: Float
        var hasTexture: Float
        var isEmitterMode: Float
        var emitterRotation: Float
        var padding0: Float
        var originOrtho: SIMD2<Float>
        var spawnExtent: SIMD2<Float>
        var emitterScale: SIMD2<Float>
        var orthoSize: SIMD2<Float>
        var velocityMin: SIMD2<Float>
        var velocityMax: SIMD2<Float>
        var gravity: SIMD2<Float>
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

    private struct PreparedTextureSlot {
        let texture: MTLTexture
        let uvScale: SIMD2<Float>
    }

    private struct PuppetMeshVertexGPU {
        var position: SIMD2<Float>
        var uv: SIMD2<Float>
        var boneIndices: SIMD4<UInt32>
        var boneWeights: SIMD4<Float>
    }

    private struct PuppetSkinUniforms {
        var invHalfLayerSize: SIMD2<Float>
        var boneCount: UInt32
        var padding: UInt32
    }

    private struct PreparedPuppetMesh {
        let mesh: MDLMesh
        let vertexBuffer: MTLBuffer
        let indexBuffer: MTLBuffer
        let indexCount: Int
    }

    private struct PreparedLayer {
        let layer: SceneLayer
        let texture: MTLTexture
        let puppetMesh: PreparedPuppetMesh?
        let albedoContentUVScale: SIMD2<Float>
        let waterMasks: [PreparedTextureSlot?]
        let shakeFlows: [PreparedTextureSlot?]
        let opacityMask: PreparedTextureSlot?
        let swayMask: PreparedTextureSlot?
        let waterFlowMap: PreparedTextureSlot?
        let rippleMask: PreparedTextureSlot?
        let spriteFrames: [TEXSpriteFrame]
        let totalSpriteDuration: Float
    }

    private struct DecodedLayerAssets: Sendable {
        let albedo: DecodedTexture
        let puppetMesh: MDLMesh?
        let waterMasks: [DecodedTexture?]
        let shakeFlows: [DecodedTexture?]
        let opacityMask: DecodedTexture?
        let swayMask: DecodedTexture?
        let waterFlowMap: DecodedTexture?
        let rippleMask: DecodedTexture?
    }

    private struct SendablePipelines: @unchecked Sendable {
        let layerPipelines: [SceneBlendMode: MTLRenderPipelineState]
        let puppetPipelines: [SceneBlendMode: MTLRenderPipelineState]
        let particlePipelines: [SceneBlendMode: MTLRenderPipelineState]
    }

    private struct SendableDevice: @unchecked Sendable {
        let device: MTLDevice
    }

    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var whitePlaceholderTexture: MTLTexture?
    private var layerPipelines: [SceneBlendMode: MTLRenderPipelineState] = [:]
    private var puppetPipelines: [SceneBlendMode: MTLRenderPipelineState] = [:]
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
                var waterMasks: [DecodedTexture?] = Array(repeating: nil, count: 5)
                var shakeFlows: [DecodedTexture?] = Array(repeating: nil, count: 3)
                var opacityMask: DecodedTexture?
                var swayMask: DecodedTexture?
                var waterFlowMap: DecodedTexture?
                var rippleMask: DecodedTexture?
                var waterIdx = 0
                var shakeIdx = 0

                for effect in layer.effects {
                    switch effect {
                    case let .waterWaves(_, _, _, _, mask):
                        if waterIdx < 5 {
                            if let mask { waterMasks[waterIdx] = Self.decodeTexture(for: mask, bundle: bundle) }
                            waterIdx += 1
                        }
                    case let .flowShake(_, _, _, _, _, flowMap):
                        if shakeIdx < 3 {
                            if let flowMap { shakeFlows[shakeIdx] = Self.decodeTexture(for: flowMap, bundle: bundle) }
                            shakeIdx += 1
                        }
                    case let .opacityMask(_, mask):
                        if let mask { opacityMask = Self.decodeTexture(for: mask, bundle: bundle) }
                    case let .foliageSway(_, _, _, mask):
                        if let mask { swayMask = Self.decodeTexture(for: mask, bundle: bundle) }
                    case let .waterFlow(_, _, flowMap):
                        if let flowMap { waterFlowMap = Self.decodeTexture(for: flowMap, bundle: bundle) }
                    case let .waterRipple(_, _, _, mask):
                        if let mask { rippleMask = Self.decodeTexture(for: mask, bundle: bundle) }
                    default:
                        break
                    }
                }
                let parsedPuppet: MDLMesh? = layer.puppetMesh.flatMap { Self.decodePuppetMesh(for: $0, bundle: bundle) }
                map[idx] = DecodedLayerAssets(
                    albedo: albedo,
                    puppetMesh: parsedPuppet,
                    waterMasks: waterMasks,
                    shakeFlows: shakeFlows,
                    opacityMask: opacityMask,
                    swayMask: swayMask,
                    waterFlowMap: waterFlowMap,
                    rippleMask: rippleMask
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
        self.puppetPipelines = pipelines.puppetPipelines
        self.particlePipelines = pipelines.particlePipelines
        self.document = bundle.document
        self.unsupportedFeatures = bundle.document.unsupportedFeatures

        func uploadSlot(_ decoded: DecodedTexture?) -> PreparedTextureSlot? {
            guard let decoded, let tex = decoded.makeMetalTexture(device: device) else { return nil }
            return PreparedTextureSlot(texture: tex, uvScale: decoded.contentUVScale)
        }

        func uploadPuppetMesh(_ mesh: MDLMesh?, layer: SceneLayer) -> PreparedPuppetMesh? {
            guard let mesh, !mesh.vertices.isEmpty, !mesh.indices.isEmpty else { return nil }
            let gpuVerts = mesh.vertices.map { v in
                PuppetMeshVertexGPU(
                    position: v.position,
                    uv: v.uv,
                    boneIndices: v.boneIndices,
                    boneWeights: v.boneWeights
                )
            }
            guard let vb = device.makeBuffer(
                bytes: gpuVerts,
                length: gpuVerts.count * MemoryLayout<PuppetMeshVertexGPU>.stride,
                options: .storageModeShared
            ),
            let ib = device.makeBuffer(
                bytes: mesh.indices,
                length: mesh.indices.count * MemoryLayout<UInt16>.stride,
                options: .storageModeShared
            ) else { return nil }
            return PreparedPuppetMesh(mesh: mesh, vertexBuffer: vb, indexBuffer: ib, indexCount: mesh.indices.count)
        }

        var nodes: [RenderNode] = []
        nodes.reserveCapacity(decodedMap.count + bundle.document.particles.count)
        for (idx, layer) in bundle.document.layers.enumerated() {
            if let assets = decodedMap[idx], let tex = assets.albedo.makeMetalTexture(device: device) {
                let frames = assets.albedo.spriteFrames
                let totalDur = frames.reduce(Float(0)) { $0 + $1.duration }
                nodes.append(.layer(
                    PreparedLayer(
                        layer: layer,
                        texture: tex,
                        puppetMesh: uploadPuppetMesh(assets.puppetMesh, layer: layer),
                        albedoContentUVScale: assets.albedo.contentUVScale,
                        waterMasks: assets.waterMasks.map(uploadSlot),
                        shakeFlows: assets.shakeFlows.map(uploadSlot),
                        opacityMask: uploadSlot(assets.opacityMask),
                        swayMask: uploadSlot(assets.swayMask),
                        waterFlowMap: uploadSlot(assets.waterFlowMap),
                        rippleMask: uploadSlot(assets.rippleMask),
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
        puppetPipelines.removeAll()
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
            ? smoothedCursorNDC * (min(cam.parallaxAmount, 0.45) * 0.08)
            : .zero

        // Draw all layers and textured particle emitters interleaved in exact zOrder back-to-front.
        for node in renderNodes {
            switch node {
            case .layer(let prepared):
                let layer = prepared.layer
                let pipeline: MTLRenderPipelineState?
                if prepared.puppetMesh != nil {
                    pipeline = puppetPipelines[layer.blendMode]
                } else {
                    pipeline = layerPipelines[layer.blendMode]
                }
                guard let pipeline else { continue }
                encoder.setRenderPipelineState(pipeline)

                let centerNDC = SIMD2<Float>(
                    (layer.originX / orthoW) * 2.0 - 1.0,
                    (layer.originY / orthoH) * 2.0 - 1.0
                ) * aspectScale
                let halfSizeNDC = SIMD2<Float>(
                    (layer.width * layer.scaleX) / orthoW,
                    (layer.height * layer.scaleY) / orthoH
                ) * aspectScale
                var rawParallax = SIMD2<Float>(
                    parallaxBase.x * layer.parallaxDepthX + shake.x * max(0.25, abs(layer.parallaxDepthX)),
                    parallaxBase.y * layer.parallaxDepthY + shake.y * max(0.25, abs(layer.parallaxDepthY))
                ) * aspectScale

                // Prevent full-screen overscan layers from pulling their edges inside the viewport during parallax.
                if layer.width >= orthoW * 0.95 && layer.height >= orthoH * 0.95 {
                    let maxShiftX = max(0.0, (halfSizeNDC.x - 1.0) * 0.9)
                    let maxShiftY = max(0.0, (halfSizeNDC.y - 1.0) * 0.9)
                    rawParallax.x = min(max(rawParallax.x, -maxShiftX), maxShiftX)
                    rawParallax.y = min(max(rawParallax.y, -maxShiftY), maxShiftY)
                }
                let pOffset = rawParallax

                let uvRect = spriteUVRect(for: prepared, elapsed: Float(elapsedTime))
                let texelSize = SIMD2<Float>(
                    1.0 / max(Float(prepared.texture.width), 1.0),
                    1.0 / max(Float(prepared.texture.height), 1.0)
                )
                var uniforms = makeLayerUniforms(
                    prepared: prepared,
                    centerNDC: centerNDC,
                    halfSizeNDC: halfSizeNDC,
                    parallaxOffset: pOffset,
                    uvOffset: uvRect.offset,
                    uvScale: uvRect.scale,
                    texelSize: texelSize,
                    time: t
                )
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                encoder.setFragmentTexture(prepared.texture, index: 0)
                for i in 0..<5 {
                    encoder.setFragmentTexture(prepared.waterMasks[i]?.texture ?? whitePlaceholderTexture, index: 1 + i)
                }
                for i in 0..<3 {
                    encoder.setFragmentTexture(prepared.shakeFlows[i]?.texture ?? whitePlaceholderTexture, index: 6 + i)
                }
                encoder.setFragmentTexture(prepared.opacityMask?.texture ?? whitePlaceholderTexture, index: 9)
                encoder.setFragmentTexture(prepared.swayMask?.texture ?? whitePlaceholderTexture, index: 10)
                encoder.setFragmentTexture(prepared.waterFlowMap?.texture ?? whitePlaceholderTexture, index: 11)
                encoder.setFragmentTexture(prepared.rippleMask?.texture ?? whitePlaceholderTexture, index: 12)
                if let puppet = prepared.puppetMesh {
                    let skinMats = puppet.mesh.evaluateSkinMatrices(
                        elapsedTime: Float(elapsedTime),
                        layers: layer.puppetAnimations
                    )
                    var skinInfo = PuppetSkinUniforms(
                        invHalfLayerSize: SIMD2<Float>(2.0 / max(layer.width, 1.0), 2.0 / max(layer.height, 1.0)),
                        boneCount: UInt32(skinMats.count),
                        padding: 0
                    )
                    var fallbackMat = matrix_identity_float4x4
                    encoder.setVertexBuffer(puppet.vertexBuffer, offset: 0, index: 1)
                    encoder.setVertexBytes(&skinInfo, length: MemoryLayout<PuppetSkinUniforms>.stride, index: 2)
                    if !skinMats.isEmpty {
                        skinMats.withUnsafeBytes { raw in
                            if let base = raw.baseAddress {
                                encoder.setVertexBytes(base, length: raw.count, index: 3)
                            }
                        }
                    } else {
                        encoder.setVertexBytes(&fallbackMat, length: MemoryLayout<simd_float4x4>.stride, index: 3)
                    }
                    encoder.drawIndexedPrimitives(
                        type: .triangle,
                        indexCount: puppet.indexCount,
                        indexType: .uint16,
                        indexBuffer: puppet.indexBuffer,
                        indexBufferOffset: 0
                    )
                } else {
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }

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
                    angularVelMax: emitter.angularVelocityMax,
                    driftAmplitude: emitter.driftAmplitude,
                    fadeInFrac: emitter.fadeInFraction,
                    fadeOutFrac: emitter.fadeOutFraction,
                    hasTexture: preparedEmitter.texture != nil ? 1.0 : 0.0,
                    isEmitterMode: isEmitterMode ? 1.0 : 0.0,
                    emitterRotation: emitter.rotationRadians,
                    padding0: 0,
                    originOrtho: SIMD2<Float>(emitter.originX ?? 0, emitter.originY ?? 0),
                    spawnExtent: SIMD2<Float>(emitter.spawnExtentX, emitter.spawnExtentY),
                    emitterScale: SIMD2<Float>(emitter.scaleX, emitter.scaleY),
                    orthoSize: SIMD2<Float>(orthoW, orthoH),
                    velocityMin: SIMD2<Float>(emitter.velocityMinX, emitter.velocityMinY),
                    velocityMax: SIMD2<Float>(emitter.velocityMaxX, emitter.velocityMaxY),
                    gravity: SIMD2<Float>(emitter.gravityX, emitter.gravityY),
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
        prepared: PreparedLayer,
        centerNDC: SIMD2<Float>,
        halfSizeNDC: SIMD2<Float>,
        parallaxOffset: SIMD2<Float>,
        uvOffset: SIMD2<Float>,
        uvScale: SIMD2<Float>,
        texelSize: SIMD2<Float>,
        time: Float
    ) -> LayerUniforms {
        let layer = prepared.layer
        var waterSlots = Array(repeating: WaterWaveSlot(), count: 5)
        var shakeSlots = Array(repeating: FlowShakeSlot(), count: 3)

        var u = LayerUniforms(
            centerNDC: centerNDC,
            halfSizeNDC: halfSizeNDC,
            parallaxOffset: parallaxOffset,
            uvOffset: uvOffset,
            uvScale: uvScale,
            opacityMaskUVScale: prepared.opacityMask?.uvScale ?? SIMD2<Float>(1, 1),
            swayMaskUVScale: prepared.swayMask?.uvScale ?? SIMD2<Float>(1, 1),
            waterFlowUVScale: prepared.waterFlowMap?.uvScale ?? SIMD2<Float>(1, 1),
            rippleMaskUVScale: prepared.rippleMask?.uvScale ?? SIMD2<Float>(1, 1),
            rotation: layer.rotationRadians,
            alpha: layer.alpha,
            time: time,
            opacityAlpha: 1.0,
            hasOpacityMask: prepared.opacityMask != nil ? 1.0 : 0.0,
            waterFlowSpeed: 0,
            waterFlowStrength: 0,
            hasWaterFlow: prepared.waterFlowMap != nil ? 1.0 : 0.0,
            rippleSpeed: 0,
            rippleStrength: 0,
            rippleScale: 1,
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
            padding2: .zero,
            water: (WaterWaveSlot(), WaterWaveSlot(), WaterWaveSlot(), WaterWaveSlot(), WaterWaveSlot()),
            shake: (FlowShakeSlot(), FlowShakeSlot(), FlowShakeSlot())
        )

        var waterIdx = 0
        var shakeIdx = 0
        for effect in layer.effects {
            switch effect {
            case let .waterWaves(speed, amplitude, frequency, direction, _):
                if waterIdx < 5 {
                    waterSlots[waterIdx] = WaterWaveSlot(
                        params: SIMD4<Float>(speed, amplitude, frequency, direction),
                        maskUVScale: prepared.waterMasks[waterIdx]?.uvScale ?? SIMD2<Float>(1, 1),
                        padding: .zero
                    )
                    waterIdx += 1
                }
            case let .waterFlow(speed, strength, _):
                u.waterFlowSpeed = speed
                u.waterFlowStrength = strength
            case let .waterRipple(speed, strength, scale, _):
                u.rippleSpeed = speed
                u.rippleStrength = strength
                u.rippleScale = scale
            case let .flowShake(speed, strength, boundsMin, boundsMax, directionMode, _):
                if shakeIdx < 3 {
                    shakeSlots[shakeIdx] = FlowShakeSlot(
                        params: SIMD4<Float>(speed, strength, boundsMin, boundsMax),
                        flowUVScale: prepared.shakeFlows[shakeIdx]?.uvScale ?? SIMD2<Float>(1, 1),
                        directionMode: Float(directionMode),
                        active: prepared.shakeFlows[shakeIdx] != nil ? 1.0 : 0.0
                    )
                    shakeIdx += 1
                }
            case let .opacityMask(alpha, _):
                u.opacityAlpha = alpha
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

        u.water = (waterSlots[0], waterSlots[1], waterSlots[2], waterSlots[3], waterSlots[4])
        u.shake = (shakeSlots[0], shakeSlots[1], shakeSlots[2])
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

    private nonisolated static func decodePuppetMesh(
        for source: SceneTextureSource,
        bundle: LoadedSceneBundle
    ) -> MDLMesh? {
        switch source {
        case .pkgPath(let path):
            guard let data = bundle.archive?.data(forPath: path) else { return nil }
            return try? MDLParser.parse(data: data)
        case .filePath(let path):
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            return try? MDLParser.parse(data: data)
        case .procedural:
            return nil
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
                  let puppetV = library.makeFunction(name: "scenePuppetVertex"),
                  let layerF = library.makeFunction(name: "sceneLayerFragment"),
                  let partV = library.makeFunction(name: "sceneParticleVertex"),
                  let partF = library.makeFunction(name: "sceneParticleFragment") else {
                throw MetalWallpaperError.missingShaderEntryPoints
            }

            var layerMap: [SceneBlendMode: MTLRenderPipelineState] = [:]
            var puppetMap: [SceneBlendMode: MTLRenderPipelineState] = [:]
            var particleMap: [SceneBlendMode: MTLRenderPipelineState] = [:]

            for mode in SceneBlendMode.allCases {
                let layerDesc = MTLRenderPipelineDescriptor()
                layerDesc.vertexFunction = layerV
                layerDesc.fragmentFunction = layerF
                Self.configureBlending(layerDesc.colorAttachments[0], mode: mode)
                layerMap[mode] = try dev.makeRenderPipelineState(descriptor: layerDesc)

                let puppetDesc = MTLRenderPipelineDescriptor()
                puppetDesc.vertexFunction = puppetV
                puppetDesc.fragmentFunction = layerF
                Self.configureBlending(puppetDesc.colorAttachments[0], mode: mode)
                puppetMap[mode] = try dev.makeRenderPipelineState(descriptor: puppetDesc)

                let partDesc = MTLRenderPipelineDescriptor()
                partDesc.vertexFunction = partV
                partDesc.fragmentFunction = partF
                Self.configureBlending(partDesc.colorAttachments[0], mode: mode)
                particleMap[mode] = try dev.makeRenderPipelineState(descriptor: partDesc)
            }

            return SendablePipelines(layerPipelines: layerMap, puppetPipelines: puppetMap, particlePipelines: particleMap)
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
