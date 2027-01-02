import CoreGraphics
import Foundation

/// Blend mode supported by `MetalSceneEngine`.
public enum SceneBlendMode: String, Codable, CaseIterable, Sendable {
    case normal
    case additive
    case screen
    case multiply
}

/// Composable per-layer Metal effects executed in a single fragment pass (zero ping-pong targets).
public enum SceneLayerEffect: Codable, Equatable, Sendable {
    case waterWaves(speed: Float, amplitude: Float, frequency: Float, direction: Float = 0.0, mask: SceneTextureSource? = nil)
    /// Continuous 2-phase RG flow-map water/cloud flow (`effects/waterflow`).
    case waterFlow(speed: Float, strength: Float, flowMap: SceneTextureSource? = nil)
    /// Normal/refraction water ripple shimmer (`effects/waterripple`).
    case waterRipple(speed: Float, strength: Float, scale: Float, mask: SceneTextureSource? = nil)
    /// Directional RG flow-map shake/breathing/blinking effect (`flowMask = (rg - 0.498) * 2.0`).
    /// `directionMode`: 0 = center (-1..1), 1 = one-way (0..1, used for blinking with tight bounds like 0.99..0.997), 2 = negative (-1..0).
    case flowShake(speed: Float, strength: Float, boundsMin: Float = 0.0, boundsMax: Float = 1.0, directionMode: Int = 0, flowMap: SceneTextureSource? = nil)
    /// Painted opacity mask (`effects/opacity`).
    case opacityMask(alpha: Float, mask: SceneTextureSource? = nil)
    case foliageSway(speed: Float, amplitude: Float, frequency: Float, mask: SceneTextureSource? = nil)
    case scroll(velocityX: Float, velocityY: Float)
    case pulse(speed: Float, minAlpha: Float, maxAlpha: Float, tintOnly: Bool = false, tintHighR: Float = 1.0, tintHighG: Float = 1.0, tintHighB: Float = 1.0)
    case clouds(speedX: Float, speedY: Float, scaleX: Float, scaleY: Float, r: Float, g: Float, b: Float, alpha: Float)
    /// Lightweight 5-tap half-precision soft blur / bloom glow.
    case softBlur(radiusPx: Float, bloomStrength: Float)
    /// Subtle RGB chromatic aberration split.
    case chromaticAberration(strength: Float)
    /// Volumetric directional light shafts / god rays.
    case godRays(speed: Float, strength: Float, r: Float, g: Float, b: Float)
    /// Continuous spin rotation (radians per second).
    case spin(speedRadiansPerSec: Float)
    case tint(r: Float, g: Float, b: Float, strength: Float)
    case vignette(strength: Float)
}

/// Camera and parallax configuration for a 2.5D scene.
public struct SceneCamera: Codable, Equatable, Sendable {
    public var orthoWidth: Float
    public var orthoHeight: Float
    public var parallaxEnabled: Bool
    public var parallaxAmount: Float
    public var parallaxDelay: Float
    public var shakeEnabled: Bool
    public var shakeAmplitude: Float
    public var shakeSpeed: Float
    public var clearColor: [Float] // [r, g, b, a]

    public init(
        orthoWidth: Float = 1920,
        orthoHeight: Float = 1080,
        parallaxEnabled: Bool = true,
        parallaxAmount: Float = 0.35,
        parallaxDelay: Float = 0.12,
        shakeEnabled: Bool = false,
        shakeAmplitude: Float = 0.008,
        shakeSpeed: Float = 0.6,
        clearColor: [Float] = [0.03, 0.06, 0.11, 1.0]
    ) {
        self.orthoWidth = orthoWidth
        self.orthoHeight = orthoHeight
        self.parallaxEnabled = parallaxEnabled
        self.parallaxAmount = parallaxAmount
        self.parallaxDelay = parallaxDelay
        self.shakeEnabled = shakeEnabled
        self.shakeAmplitude = shakeAmplitude
        self.shakeSpeed = shakeSpeed
        self.clearColor = clearColor
    }
}

/// Where a layer's texture comes from.
public enum SceneTextureSource: Codable, Equatable, Sendable {
    case pkgPath(String)
    case filePath(String)
    case procedural(String)
}

/// Embedded ambient audio track inside a scene (`sound` objects in `scene.json`).
public struct SceneAudioTrack: Codable, Equatable, Sendable {
    public var name: String
    public var source: SceneTextureSource
    public var volume: Float
    public var loop: Bool

    public init(name: String, source: SceneTextureSource, volume: Float = 1.0, loop: Bool = true) {
        self.name = name
        self.source = source
        self.volume = min(max(volume, 0.0), 1.0)
        self.loop = loop
    }
}

/// Single active Puppet Warp animation layer reference from `scene.json` (`animationlayers`).
public struct ScenePuppetAnimationLayer: Codable, Equatable, Sendable {
    public var animationID: Int
    public var rate: Float
    public var blend: Float
    public var additive: Bool

    public init(animationID: Int, rate: Float = 1.0, blend: Float = 1.0, additive: Bool = true) {
        self.animationID = animationID
        self.rate = rate
        self.blend = blend
        self.additive = additive
    }
}

/// Single textured quad or Puppet Warp `.mdl` mesh layer in the scene graph.
public struct SceneLayer: Codable, Equatable, Sendable {
    public var name: String
    public var texture: SceneTextureSource
    /// Optional `.mdl` Puppet Warp mesh source (assembles detached atlas parts + skeleton).
    public var puppetMesh: SceneTextureSource?
    public var puppetAnimations: [ScenePuppetAnimationLayer]
    /// Center position in orthographic scene coordinates (`[0, orthoWidth] x [0, orthoHeight]`).
    public var originX: Float
    public var originY: Float
    public var width: Float
    public var height: Float
    public var scaleX: Float
    public var scaleY: Float
    public var rotationRadians: Float
    public var alpha: Float
    public var parallaxDepthX: Float
    public var parallaxDepthY: Float
    public var blendMode: SceneBlendMode
    public var visible: Bool
    public var effects: [SceneLayerEffect]
    public var zOrder: Int

    public init(
        name: String,
        texture: SceneTextureSource,
        puppetMesh: SceneTextureSource? = nil,
        puppetAnimations: [ScenePuppetAnimationLayer] = [],
        originX: Float,
        originY: Float,
        width: Float,
        height: Float,
        scaleX: Float = 1.0,
        scaleY: Float = 1.0,
        rotationRadians: Float = 0.0,
        alpha: Float = 1.0,
        parallaxDepthX: Float = 0.0,
        parallaxDepthY: Float = 0.0,
        blendMode: SceneBlendMode = .normal,
        visible: Bool = true,
        effects: [SceneLayerEffect] = [],
        zOrder: Int = 0
    ) {
        self.name = name
        self.texture = texture
        self.puppetMesh = puppetMesh
        self.puppetAnimations = puppetAnimations
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.rotationRadians = rotationRadians
        self.alpha = alpha
        self.parallaxDepthX = parallaxDepthX
        self.parallaxDepthY = parallaxDepthY
        self.blendMode = blendMode
        self.visible = visible
        self.effects = effects
        self.zOrder = zOrder
    }
}

/// Deterministic GPU-evaluated particle emitter (zero per-frame CPU buffer uploads).
public struct SceneParticleEmitter: Codable, Equatable, Sendable {
    public var name: String
    public var texture: SceneTextureSource?
    public var count: Int
    public var color: [Float] // [r, g, b, a]
    /// Emitter origin in scene ortho coordinates (nil = full-screen ambient distribution).
    public var originX: Float?
    public var originY: Float?
    public var spawnExtentX: Float
    public var spawnExtentY: Float
    public var scaleX: Float
    public var scaleY: Float
    public var rotationRadians: Float
    public var lifetime: Float
    public var minSize: Float
    public var maxSize: Float
    public var velocityMinX: Float
    public var velocityMinY: Float
    public var velocityMaxX: Float
    public var velocityMaxY: Float
    public var gravityX: Float
    public var gravityY: Float
    public var angularVelocityMax: Float
    public var driftAmplitude: Float
    public var fadeInFraction: Float
    public var fadeOutFraction: Float
    public var parallaxDepth: Float
    public var blendMode: SceneBlendMode
    public var zOrder: Int

    public init(
        name: String = "Particles",
        texture: SceneTextureSource? = nil,
        count: Int = 80,
        color: [Float] = [0.65, 0.92, 1.0, 0.72],
        originX: Float? = nil,
        originY: Float? = nil,
        spawnExtentX: Float = 0,
        spawnExtentY: Float = 0,
        scaleX: Float = 1.0,
        scaleY: Float = 1.0,
        rotationRadians: Float = 0.0,
        lifetime: Float = 6.0,
        minSize: Float = 4.0,
        maxSize: Float = 12.0,
        velocityMinX: Float = 0.012,
        velocityMinY: Float = 0.035,
        velocityMaxX: Float? = nil,
        velocityMaxY: Float? = nil,
        gravityX: Float = 0.0,
        gravityY: Float = 0.0,
        angularVelocityMax: Float = 0.0,
        driftAmplitude: Float = 0.025,
        fadeInFraction: Float = 0.12,
        fadeOutFraction: Float = 0.88,
        parallaxDepth: Float = 0.85,
        blendMode: SceneBlendMode = .additive,
        zOrder: Int = 1000
    ) {
        self.name = name
        self.texture = texture
        self.count = min(max(count, 1), 2048)
        self.color = color
        self.originX = originX
        self.originY = originY
        self.spawnExtentX = spawnExtentX
        self.spawnExtentY = spawnExtentY
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.rotationRadians = rotationRadians
        self.lifetime = max(0.2, lifetime)
        self.minSize = minSize
        self.maxSize = maxSize
        self.velocityMinX = velocityMinX
        self.velocityMinY = velocityMinY
        self.velocityMaxX = velocityMaxX ?? velocityMinX
        self.velocityMaxY = velocityMaxY ?? velocityMinY
        self.gravityX = gravityX
        self.gravityY = gravityY
        self.angularVelocityMax = angularVelocityMax
        self.driftAmplitude = driftAmplitude
        self.fadeInFraction = fadeInFraction
        self.fadeOutFraction = fadeOutFraction
        self.parallaxDepth = parallaxDepth
        self.blendMode = blendMode
        self.zOrder = zOrder
    }
}

/// Complete scene document rendered by `MetalSceneEngine`.
public struct SceneDocument: Codable, Equatable, Sendable {
    public var title: String
    public var camera: SceneCamera
    public var layers: [SceneLayer]
    public var particles: [SceneParticleEmitter]
    public var audioTracks: [SceneAudioTrack]
    /// Diagnostic list of any unsupported Workshop features detected in this scene (e.g. Puppet Warp, custom shaders).
    public var unsupportedFeatures: [String]

    public init(
        title: String,
        camera: SceneCamera = SceneCamera(),
        layers: [SceneLayer],
        particles: [SceneParticleEmitter] = [],
        audioTracks: [SceneAudioTrack] = [],
        unsupportedFeatures: [String] = []
    ) {
        self.title = title
        self.camera = camera
        self.layers = layers
        self.particles = particles
        self.audioTracks = audioTracks
        self.unsupportedFeatures = unsupportedFeatures
    }
}

/// Loaded scene bundle ready for GPU upload.
public struct LoadedSceneBundle: Sendable {
    public let document: SceneDocument
    public let archive: PKGArchive?
    public let baseDirectory: URL?

    public init(document: SceneDocument, archive: PKGArchive? = nil, baseDirectory: URL? = nil) {
        self.document = document
        self.archive = archive
        self.baseDirectory = baseDirectory
    }
}

public enum SceneLoadError: Error, LocalizedError {
    case unsupportedSceneSource(URL)
    case missingSceneJSON
    case invalidSceneJSON(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSceneSource(let url):
            return "Could not find a scene.pkg, scene.json, or .wlscene at \(url.lastPathComponent)."
        case .missingSceneJSON:
            return "No scene.json found inside the scene archive."
        case .invalidSceneJSON(let msg):
            return "Invalid scene.json: \(msg)"
        }
    }
}

/// Built-in procedural multi-layer parallax scene so users can immediately preview the Scene engine.
public enum SceneTemplates {
    public static let builtInDemoURL = URL(string: "wallpaperlike://scene/built-in-alpine-dusk")!

    public static var builtInAlpineDusk: SceneDocument {
        SceneDocument(
            title: "Alpine Dusk (Built-in Scene)",
            camera: SceneCamera(
                orthoWidth: 1920,
                orthoHeight: 1080,
                parallaxEnabled: true,
                parallaxAmount: 0.42,
                parallaxDelay: 0.12,
                shakeEnabled: true,
                shakeAmplitude: 0.004,
                shakeSpeed: 0.45,
                clearColor: [0.03, 0.06, 0.12, 1.0]
            ),
            layers: [
                SceneLayer(
                    name: "Sky Gradient",
                    texture: .procedural("sky"),
                    originX: 960,
                    originY: 540,
                    width: 2140,
                    height: 1220,
                    parallaxDepthX: 0.08,
                    parallaxDepthY: 0.05,
                    effects: [.vignette(strength: 0.25)],
                    zOrder: 0
                ),
                SceneLayer(
                    name: "Far Ridge",
                    texture: .procedural("mountainsFar"),
                    originX: 960,
                    originY: 490,
                    width: 2240,
                    height: 1220,
                    parallaxDepthX: 0.25,
                    parallaxDepthY: 0.12,
                    effects: [.foliageSway(speed: 0.35, amplitude: 0.0012, frequency: 2.0)],
                    zOrder: 1
                ),
                SceneLayer(
                    name: "Drifting Mist",
                    texture: .procedural("mist"),
                    originX: 960,
                    originY: 420,
                    width: 2240,
                    height: 760,
                    alpha: 0.55,
                    parallaxDepthX: 0.45,
                    parallaxDepthY: 0.18,
                    blendMode: .screen,
                    effects: [
                        .scroll(velocityX: 0.012, velocityY: 0.0),
                        .pulse(speed: 0.35, minAlpha: 0.75, maxAlpha: 1.0)
                    ],
                    zOrder: 2
                ),
                SceneLayer(
                    name: "Near Silhouette",
                    texture: .procedural("mountainsNear"),
                    originX: 960,
                    originY: 430,
                    width: 2320,
                    height: 1180,
                    parallaxDepthX: 0.62,
                    parallaxDepthY: 0.24,
                    zOrder: 3
                ),
                SceneLayer(
                    name: "Rippling Lake",
                    texture: .procedural("water"),
                    originX: 960,
                    originY: 165,
                    width: 2320,
                    height: 390,
                    alpha: 0.92,
                    parallaxDepthX: 0.75,
                    parallaxDepthY: 0.28,
                    effects: [.waterWaves(speed: 1.4, amplitude: 0.006, frequency: 18.0)],
                    zOrder: 4
                )
            ],
            particles: [
                SceneParticleEmitter(
                    name: "Ambient Motes",
                    count: 90,
                    color: [0.58, 0.90, 1.0, 0.65],
                    minSize: 5.0,
                    maxSize: 16.0,
                    velocityMinX: 0.010,
                    velocityMinY: 0.028,
                    driftAmplitude: 0.024,
                    parallaxDepth: 0.90,
                    blendMode: .additive,
                    zOrder: 5
                )
            ]
        )
    }
}

/// Loads native `.wlscene` files, Wallpaper Engine Workshop folders (`project.json` + `scene.pkg`),
/// or standalone `.pkg` / `scene.json` files into a unified `LoadedSceneBundle`.
public enum SceneLoader {
    public static func load(from url: URL) throws -> LoadedSceneBundle {
        if url == SceneTemplates.builtInDemoURL {
            return LoadedSceneBundle(document: SceneTemplates.builtInAlpineDusk)
        }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        if isDir.boolValue {
            let pkgURL = url.appendingPathComponent("scene.pkg")
            if FileManager.default.fileExists(atPath: pkgURL.path) {
                return try loadFromPKG(pkgURL: pkgURL, baseDirectory: url)
            }
            let sceneJSONURL = url.appendingPathComponent("scene.json")
            if FileManager.default.fileExists(atPath: sceneJSONURL.path) {
                let data = try Data(contentsOf: sceneJSONURL)
                let doc = try parseSceneJSON(data: data, fallbackTitle: url.lastPathComponent, archive: nil, baseDirectory: url)
                return LoadedSceneBundle(document: doc, archive: nil, baseDirectory: url)
            }
            throw SceneLoadError.unsupportedSceneSource(url)
        }

        let ext = url.pathExtension.lowercased()
        if ext == "pkg" {
            return try loadFromPKG(pkgURL: url, baseDirectory: url.deletingLastPathComponent())
        }

        if url.lastPathComponent.lowercased() == "project.json" {
            return try load(from: url.deletingLastPathComponent())
        }

        if ext == "wlscene" || ext == "json" {
            let data = try Data(contentsOf: url)
            if let nativeDoc = try? JSONDecoder().decode(SceneDocument.self, from: data) {
                return LoadedSceneBundle(document: nativeDoc, archive: nil, baseDirectory: url.deletingLastPathComponent())
            }
            let doc = try parseSceneJSON(
                data: data,
                fallbackTitle: url.deletingPathExtension().lastPathComponent,
                archive: nil,
                baseDirectory: url.deletingLastPathComponent()
            )
            return LoadedSceneBundle(document: doc, archive: nil, baseDirectory: url.deletingLastPathComponent())
        }

        throw SceneLoadError.unsupportedSceneSource(url)
    }

    private static func loadFromPKG(pkgURL: URL, baseDirectory: URL) throws -> LoadedSceneBundle {
        let archive = try PKGArchive(url: pkgURL)
        guard let sceneData = archive.data(forPath: "scene.json") else {
            throw SceneLoadError.missingSceneJSON
        }
        let doc = try parseSceneJSON(
            data: sceneData,
            fallbackTitle: baseDirectory.lastPathComponent,
            archive: archive,
            baseDirectory: baseDirectory
        )
        return LoadedSceneBundle(document: doc, archive: archive, baseDirectory: baseDirectory)
    }

    /// Parses Wallpaper Engine's `scene.json` into our unified `SceneDocument`.
    public static func parseSceneJSON(
        data: Data,
        fallbackTitle: String,
        archive: PKGArchive?,
        baseDirectory: URL?
    ) throws -> SceneDocument {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SceneLoadError.invalidSceneJSON("Root JSON is not an object.")
        }

        let general = root["general"] as? [String: Any] ?? [:]
        let ortho = general["orthogonalprojection"] as? [String: Any] ?? [:]
        let orthoW = floatValue(ortho["width"]) ?? 1920
        let orthoH = floatValue(ortho["height"]) ?? 1080

        let clearVec = parseVec(general["clearcolor"])
        let clearColor: [Float] = clearVec.count >= 3 ? [clearVec[0], clearVec[1], clearVec[2], 1.0] : [0.02, 0.04, 0.08, 1.0]

        let camera = SceneCamera(
            orthoWidth: orthoW,
            orthoHeight: orthoH,
            parallaxEnabled: boolValue(general["cameraparallax"]) ?? true,
            parallaxAmount: floatValue(general["cameraparallaxamount"]) ?? 0.35,
            parallaxDelay: floatValue(general["cameraparallaxdelay"]) ?? 0.12,
            shakeEnabled: boolValue(general["camerashake"]) ?? false,
            shakeAmplitude: floatValue(general["camerashakeamplitude"]) ?? 0.008,
            shakeSpeed: floatValue(general["camerashakespeed"]) ?? 0.6,
            clearColor: clearColor
        )

        var layers: [SceneLayer] = []
        var particles: [SceneParticleEmitter] = []
        var audioTracks: [SceneAudioTrack] = []
        var unsupportedSet = Set<String>()

        let rawObjects = root["objects"] as? [[String: Any]] ?? []

        // Build ID -> object lookup so child layers inherit parent origin/scale/parallax cleanly.
        var objectByID: [Int: [String: Any]] = [:]
        for obj in rawObjects {
            if let id = intValue(obj["id"]) {
                objectByID[id] = obj
            }
        }

        for (objIndex, obj) in rawObjects.enumerated() {
            let visible = boolValue(obj["visible"]) ?? true
            guard visible else { continue }
            let name = (obj["name"] as? String) ?? "Layer"

            // Detect embedded sound layers (skip tracks whose default volume is 0, e.g. alternate OST variants)
            if let soundList = obj["sound"] as? [String], let firstSound = soundList.first {
                let vol = floatValue(obj["volume"]) ?? 1.0
                if vol > 0.001,
                   let audioSource = resolveAssetPath(firstSound, archive: archive, baseDirectory: baseDirectory) {
                    audioTracks.append(SceneAudioTrack(name: name, source: audioSource, volume: vol, loop: true))
                }
                continue
            }

            // Parse Puppet Warp animation layers (`animationlayers`)
            var puppetAnims: [ScenePuppetAnimationLayer] = []
            if let rawAnimLayers = obj["animationlayers"] as? [[String: Any]] {
                for al in rawAnimLayers {
                    if let vis = boolValue(al["visible"]), !vis { continue }
                    if let animID = intValue(al["animation"]) {
                        puppetAnims.append(
                            ScenePuppetAnimationLayer(
                                animationID: animID,
                                rate: floatValue(al["rate"]) ?? 1.0,
                                blend: floatValue(al["blend"]) ?? 1.0,
                                additive: boolValue(al["additive"]) ?? true
                            )
                        )
                    }
                }
            }

            // Resolve parent hierarchy transform inheritance
            let resolved = resolveWorldTransform(obj: obj, objectByID: objectByID, orthoW: orthoW, orthoH: orthoH)

            // Particle object
            if let particlePath = obj["particle"] as? String {
                if let emitter = parseParticleObject(
                    name: name,
                    particlePath: particlePath,
                    obj: obj,
                    resolved: resolved,
                    zOrder: objIndex,
                    archive: archive
                ) {
                    particles.append(emitter)
                }
                continue
            }

            // Image layer (or Puppet Warp `.mdl` layer)
            guard let imageRef = obj["image"] as? String else { continue }
            let textureSource = resolveImageTexture(
                modelPath: imageRef,
                archive: archive,
                baseDirectory: baseDirectory
            )
            guard let textureSource else { continue }
            let puppetMeshSource = resolvePuppetMesh(
                modelPath: imageRef,
                archive: archive,
                baseDirectory: baseDirectory
            )

            let size = parseVec(obj["size"])
            let alpha = floatValue(obj["alpha"]) ?? 1.0

            let (effects, extraRotation, depthParallaxSens, skippedEffects) = parseEffects(
                obj["effects"] as? [[String: Any]] ?? [],
                archive: archive
            )
            unsupportedSet.formUnion(skippedEffects)
            let blendMode = resolveBlendMode(modelPath: imageRef, archive: archive)

            let finalParallaxX = depthParallaxSens.map { max(-0.25, min($0 * 0.14, 0.85)) } ?? resolved.parallaxX
            let finalParallaxY = depthParallaxSens.map { max(-0.20, min($0 * 0.10, 0.65)) } ?? resolved.parallaxY

            layers.append(
                SceneLayer(
                    name: name,
                    texture: textureSource,
                    puppetMesh: puppetMeshSource,
                    puppetAnimations: puppetAnims,
                    originX: resolved.originX,
                    originY: resolved.originY,
                    width: size.count >= 1 ? size[0] : orthoW,
                    height: size.count >= 2 ? size[1] : orthoH,
                    scaleX: resolved.scaleX,
                    scaleY: resolved.scaleY,
                    rotationRadians: resolved.rotation + extraRotation,
                    alpha: alpha,
                    parallaxDepthX: finalParallaxX,
                    parallaxDepthY: finalParallaxY,
                    blendMode: blendMode,
                    visible: true,
                    effects: effects,
                    zOrder: objIndex
                )
            )
        }

        return SceneDocument(
            title: fallbackTitle,
            camera: camera,
            layers: layers,
            particles: particles,
            audioTracks: audioTracks,
            unsupportedFeatures: unsupportedSet.sorted()
        )
    }

    // MARK: - Parent Transform Resolution

    private struct ResolvedTransform {
        var originX: Float
        var originY: Float
        var scaleX: Float
        var scaleY: Float
        var rotation: Float
        var parallaxX: Float
        var parallaxY: Float
    }

    private static func resolveWorldTransform(
        obj: [String: Any],
        objectByID: [Int: [String: Any]],
        orthoW: Float,
        orthoH: Float
    ) -> ResolvedTransform {
        let origin = parseVec(obj["origin"])
        let scale = parseVec(obj["scale"])
        let angles = parseVec(obj["angles"])
        let parallax = parseVec(obj["parallaxDepth"])

        var ox = origin.count >= 1 ? origin[0] : orthoW * 0.5
        var oy = origin.count >= 2 ? origin[1] : orthoH * 0.5
        var sx = scale.count >= 1 ? scale[0] : 1.0
        var sy = scale.count >= 2 ? scale[1] : 1.0
        var rot = angles.count >= 3 ? angles[2] : 0.0
        var px = parallax.count >= 1 ? parallax[0] : 0.0
        var py = parallax.count >= 2 ? parallax[1] : (parallax.first ?? 0.0)

        var currentParentID = intValue(obj["parent"])
        var depth = 0
        while let pid = currentParentID, let parentObj = objectByID[pid], depth < 8 {
            let pOrigin = parseVec(parentObj["origin"])
            let pScale = parseVec(parentObj["scale"])
            let pAngles = parseVec(parentObj["angles"])
            let pParallax = parseVec(parentObj["parallaxDepth"])

            let psx = pScale.count >= 1 ? pScale[0] : 1.0
            let psy = pScale.count >= 2 ? pScale[1] : 1.0
            ox = (pOrigin.count >= 1 ? pOrigin[0] : 0) + ox * psx
            oy = (pOrigin.count >= 2 ? pOrigin[1] : 0) + oy * psy
            sx *= psx
            sy *= psy
            rot += pAngles.count >= 3 ? pAngles[2] : 0.0
            if px == 0 && py == 0, let ppx = pParallax.first {
                px = ppx
                py = pParallax.count >= 2 ? pParallax[1] : ppx
            }
            currentParentID = intValue(parentObj["parent"])
            depth += 1
        }

        return ResolvedTransform(
            originX: ox,
            originY: oy,
            scaleX: sx,
            scaleY: sy,
            rotation: rot,
            parallaxX: px,
            parallaxY: py
        )
    }

    // MARK: - Asset & Effect Resolution

    private static func resolveAssetPath(
        _ relativePath: String,
        archive: PKGArchive?,
        baseDirectory: URL?
    ) -> SceneTextureSource? {
        if let archive, archive.contains(path: relativePath) {
            return .pkgPath(relativePath)
        }
        if let baseDirectory {
            let url = baseDirectory.appendingPathComponent(relativePath)
            if FileManager.default.fileExists(atPath: url.path) {
                return .filePath(url.path)
            }
        }
        return nil
    }

    private static func resolveImageTexture(
        modelPath: String,
        archive: PKGArchive?,
        baseDirectory: URL?
    ) -> SceneTextureSource? {
        if let archive {
            if let modelData = archive.data(forPath: modelPath),
               let modelObj = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any],
               let materialPath = modelObj["material"] as? String,
               let matData = archive.data(forPath: materialPath),
               let matObj = try? JSONSerialization.jsonObject(with: matData) as? [String: Any],
               let passes = matObj["passes"] as? [[String: Any]],
               let firstPass = passes.first,
               let textures = firstPass["textures"] as? [String],
               let firstTex = textures.first {
                let candidate = firstTex.lowercased().hasSuffix(".tex") ? firstTex : "materials/\(firstTex).tex"
                if archive.contains(path: candidate) {
                    return .pkgPath(candidate)
                }
                let alt = "\(firstTex).tex"
                if archive.contains(path: alt) {
                    return .pkgPath(alt)
                }
            }
            if archive.contains(path: modelPath) {
                return .pkgPath(modelPath)
            }
        }

        if let baseDirectory {
            let direct = baseDirectory.appendingPathComponent(modelPath)
            if FileManager.default.fileExists(atPath: direct.path) {
                return .filePath(direct.path)
            }
        }
        return nil
    }

    private static func resolvePuppetMesh(
        modelPath: String,
        archive: PKGArchive?,
        baseDirectory: URL?
    ) -> SceneTextureSource? {
        if let archive,
           let modelData = archive.data(forPath: modelPath),
           let modelObj = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any],
           let puppetPath = modelObj["puppet"] as? String {
            if archive.contains(path: puppetPath) {
                return .pkgPath(puppetPath)
            }
        }
        if let baseDirectory {
            let modelURL = baseDirectory.appendingPathComponent(modelPath)
            if let modelData = try? Data(contentsOf: modelURL),
               let modelObj = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any],
               let puppetPath = modelObj["puppet"] as? String {
                let puppetURL = baseDirectory.appendingPathComponent(puppetPath)
                if FileManager.default.fileExists(atPath: puppetURL.path) {
                    return .filePath(puppetURL.path)
                }
            }
        }
        return nil
    }

    private static func resolveBlendMode(modelPath: String, archive: PKGArchive?) -> SceneBlendMode {
        guard let archive,
              let modelData = archive.data(forPath: modelPath),
              let modelObj = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any],
              let materialPath = modelObj["material"] as? String,
              let matData = archive.data(forPath: materialPath),
              let matObj = try? JSONSerialization.jsonObject(with: matData) as? [String: Any],
              let passes = matObj["passes"] as? [[String: Any]],
              let blending = (passes.first?["blending"] as? String)?.lowercased() else {
            return .normal
        }
        switch blending {
        case "additive": return .additive
        case "screen": return .screen
        case "multiply": return .multiply
        default: return .normal
        }
    }

    private static func parseParticleObject(
        name: String,
        particlePath: String,
        obj: [String: Any],
        resolved: ResolvedTransform,
        zOrder: Int,
        archive: PKGArchive?
    ) -> SceneParticleEmitter? {
        let hasExplicitOrigin = !parseVec(obj["origin"]).isEmpty
        let objAlpha = floatValue(obj["alpha"]) ?? 1.0
        let objColor = parseVec(obj["color"])

        var textureSource: SceneTextureSource?
        var blendMode: SceneBlendMode = .normal
        var maxCount = 24
        var rate: Float = 3.0
        var spawnExtentX: Float = 200.0
        var spawnExtentY: Float = 200.0
        var lifetime: Float = 4.0
        var minSize: Float = 40.0
        var maxSize: Float = 80.0
        var velMinX: Float = 0.0
        var velMinY: Float = 0.0
        var velMaxX: Float = 0.0
        var velMaxY: Float = 0.0
        var gravX: Float = 0.0
        var gravY: Float = 0.0
        var angVelMax: Float = 0.0
        var initAlpha: Float = 0.85
        var fadeIn: Float = 0.15
        var fadeOut: Float = 0.85
        var col: [Float] = objColor.count >= 3 ? [objColor[0], objColor[1], objColor[2], 1.0] : [1.0, 1.0, 1.0, 1.0]

        if let archive,
           let pData = archive.data(forPath: particlePath),
           let pObj = try? JSONSerialization.jsonObject(with: pData) as? [String: Any] {
            if let rawMax = floatValue(pObj["maxcount"]) {
                maxCount = Int(rawMax)
            }
            if let matPath = pObj["material"] as? String,
               let matData = archive.data(forPath: matPath),
               let matObj = try? JSONSerialization.jsonObject(with: matData) as? [String: Any],
               let firstPass = (matObj["passes"] as? [[String: Any]])?.first {
                if let blending = (firstPass["blending"] as? String)?.lowercased() {
                    switch blending {
                    case "additive": blendMode = .additive
                    case "screen": blendMode = .screen
                    case "multiply": blendMode = .multiply
                    default: blendMode = .normal
                    }
                }
                if let textures = firstPass["textures"] as? [String], let firstTex = textures.first {
                    let candidates = [
                        firstTex.lowercased().hasSuffix(".tex") ? firstTex : "materials/\(firstTex).tex",
                        "\(firstTex).tex"
                    ]
                    for path in candidates where archive.contains(path: path) {
                        textureSource = .pkgPath(path)
                        break
                    }
                    if textureSource == nil {
                        textureSource = fallbackProceduralParticleTexture(for: firstTex + " " + name)
                    }
                }
            }

            if let emitters = pObj["emitter"] as? [[String: Any]], let firstEmitter = emitters.first {
                rate = floatValue(firstEmitter["rate"]) ?? rate
                let distVec = parseVec(firstEmitter["distancemax"])
                if distVec.count >= 2 {
                    spawnExtentX = distVec[0]
                    spawnExtentY = distVec[1]
                } else if let distScalar = floatValue(firstEmitter["distancemax"]) {
                    spawnExtentX = distScalar
                    spawnExtentY = distScalar
                }
            }

            if let initializers = pObj["initializer"] as? [[String: Any]] {
                for initItem in initializers {
                    let initName = (initItem["name"] as? String ?? "").lowercased()
                    switch initName {
                    case "lifetimerandom":
                        let mn = floatValue(initItem["min"]) ?? 3.0
                        let mx = floatValue(initItem["max"]) ?? mn
                        lifetime = max(0.5, (mn + mx) * 0.5)
                    case "sizerandom":
                        minSize = floatValue(initItem["min"]) ?? minSize
                        maxSize = floatValue(initItem["max"]) ?? maxSize
                    case "velocityrandom":
                        let mn = parseVec(initItem["min"])
                        let mx = parseVec(initItem["max"])
                        if mn.count >= 2 { velMinX = mn[0]; velMinY = mn[1] }
                        if mx.count >= 2 { velMaxX = mx[0]; velMaxY = mx[1] }
                    case "angularvelocityrandom":
                        let mx = parseVec(initItem["max"])
                        angVelMax = abs(mx.last ?? 1.5)
                    case "alpharandom":
                        let mn = floatValue(initItem["min"]) ?? 0.3
                        let mx = floatValue(initItem["max"]) ?? mn
                        initAlpha = (mn + mx) * 0.5
                    case "colorrandom":
                        let mn = parseVec(initItem["min"])
                        if mn.count >= 3 {
                            let scale: Float = (mn[0] > 1.0 || mn[1] > 1.0 || mn[2] > 1.0) ? (1.0 / 255.0) : 1.0
                            col = [mn[0] * scale, mn[1] * scale, mn[2] * scale, 1.0]
                        }
                    default:
                        break
                    }
                }
            }

            if let operators = pObj["operator"] as? [[String: Any]] {
                for op in operators {
                    let opName = (op["name"] as? String ?? "").lowercased()
                    if opName == "alphafade" {
                        fadeIn = floatValue(op["fadeintime"]) ?? fadeIn
                        fadeOut = floatValue(op["fadeouttime"]) ?? fadeOut
                    } else if opName == "movement" {
                        let g = parseVec(op["gravity"])
                        if g.count >= 2 {
                            gravX = g[0]
                            gravY = g[1]
                        }
                    }
                }
            }
        }

        let activeCount = min(max(Int((rate * lifetime).rounded()), 1), min(maxCount, 128))
        let finalAlpha = min(max(initAlpha * objAlpha, 0.05), 1.0)
        col[3] = finalAlpha

        if abs(velMinX) < 1e-3 && abs(velMaxX) < 1e-3 && abs(velMinY) < 1e-3 && abs(velMaxY) < 1e-3 && abs(gravY) < 1e-3 {
            velMinX = -25.0
            velMaxX = 35.0
            velMinY = 12.0
            velMaxY = 28.0
        }

        return SceneParticleEmitter(
            name: name,
            texture: textureSource,
            count: activeCount,
            color: col,
            originX: hasExplicitOrigin ? resolved.originX : nil,
            originY: hasExplicitOrigin ? resolved.originY : nil,
            spawnExtentX: spawnExtentX * abs(resolved.scaleX),
            spawnExtentY: spawnExtentY * abs(resolved.scaleY),
            scaleX: resolved.scaleX,
            scaleY: resolved.scaleY,
            rotationRadians: resolved.rotation,
            lifetime: lifetime,
            minSize: minSize,
            maxSize: maxSize,
            velocityMinX: velMinX,
            velocityMinY: velMinY,
            velocityMaxX: velMaxX,
            velocityMaxY: velMaxY,
            gravityX: gravX,
            gravityY: gravY,
            angularVelocityMax: angVelMax,
            driftAmplitude: 0.0,
            fadeInFraction: fadeIn,
            fadeOutFraction: fadeOut,
            parallaxDepth: resolved.parallaxX,
            blendMode: blendMode,
            zOrder: zOrder
        )
    }

    private static func fallbackProceduralParticleTexture(for hint: String) -> SceneTextureSource? {
        let lower = hint.lowercased()
        if lower.contains("light_shaft") || lower.contains("shaft") || lower.contains("beam") {
            return .procedural("light_shaft")
        }
        if lower.contains("fog") || lower.contains("smoke") || lower.contains("cloud") {
            return .procedural("fog")
        }
        if lower.contains("rain") || lower.contains("drop") {
            return .procedural("rain")
        }
        if lower.contains("petal") || lower.contains("sakura") || lower.contains("leaf") {
            return .procedural("petal")
        }
        if lower.contains("snow") || lower.contains("spark") || lower.contains("star") || lower.contains("flare") {
            return .procedural("spark")
        }
        return nil
    }

    /// Reads a shader constant supporting both newer short keys (`speed`) and legacy `ui_editor_properties_speed`.
    private static func constFloat(_ consts: [String: Any], _ key: String) -> Float? {
        floatValue(consts[key]) ?? floatValue(consts["ui_editor_properties_\(key)"])
    }

    private static func constVec(_ consts: [String: Any], _ key: String) -> [Float] {
        let v = parseVec(consts[key])
        return v.isEmpty ? parseVec(consts["ui_editor_properties_\(key)"]) : v
    }

    private static func parseEffects(
        _ rawEffects: [[String: Any]],
        archive: PKGArchive?
    ) -> (effects: [SceneLayerEffect], extraRotation: Float, depthParallaxSens: Float?, skipped: Set<String>) {
        var result: [SceneLayerEffect] = []
        var extraRotation: Float = 0.0
        var depthParallaxSens: Float?
        var skipped = Set<String>()

        for eff in rawEffects {
            if let visible = boolValue(eff["visible"]), !visible { continue }
            let file = ((eff["file"] as? String) ?? (eff["name"] as? String) ?? "").lowercased()
            let passes = eff["passes"] as? [[String: Any]] ?? []
            let firstPass = passes.first
            let consts = firstPass?["constantshadervalues"] as? [String: Any] ?? [:]
            let combos = firstPass?["combos"] as? [String: Any] ?? [:]
            let textures = firstPass?["textures"] as? [Any] ?? []
            let maskSource = resolveMaskTexture(from: textures, archive: archive)

            if file.contains("waterwave") {
                let speed = constFloat(consts, "speed") ?? 5.0
                let rawStrength = constFloat(consts, "strength") ?? 0.1
                let scale = constFloat(consts, "scale") ?? 20.0
                let direction = constFloat(consts, "direction") ?? 0.0
                let amp = min(max(rawStrength * rawStrength, 0.0002), 0.04)
                result.append(.waterWaves(speed: speed, amplitude: amp, frequency: max(1.0, scale), direction: direction, mask: maskSource))
            } else if file.contains("waterflow") {
                let speed = constFloat(consts, "speed") ?? 0.15
                let strength = constFloat(consts, "strength") ?? 0.35
                result.append(.waterFlow(speed: speed, strength: min(max(strength * 0.04, 0.001), 0.05), flowMap: maskSource))
            } else if file.contains("waterripple") {
                let speed = constFloat(consts, "animation_speed") ?? constFloat(consts, "speed") ?? 0.15
                let strength = constFloat(consts, "ripple_strength") ?? constFloat(consts, "strength") ?? 0.03
                let scale = constFloat(consts, "ripple_scale") ?? constFloat(consts, "scale") ?? 1.0
                result.append(.waterRipple(speed: speed, strength: min(max(strength * 0.08, 0.0003), 0.008), scale: max(0.25, scale), mask: maskSource))
            } else if file.contains("shake") {
                let speed = constFloat(consts, "speed") ?? 1.0
                let rawStrength = constFloat(consts, "strength") ?? 0.1
                let bounds = constVec(consts, "bounds")
                let bMin = bounds.count >= 1 ? bounds[0] : 0.0
                let bMax = bounds.count >= 2 ? bounds[1] : 1.0
                let dirMode = intValue(combos["DIRECTION"]) ?? 0
                result.append(.flowShake(
                    speed: speed,
                    strength: min(max(rawStrength, 0.01), 0.5),
                    boundsMin: bMin,
                    boundsMax: max(bMax, bMin + 0.001),
                    directionMode: dirMode,
                    flowMap: maskSource
                ))
            } else if file.contains("opacity") {
                let alpha = constFloat(consts, "alpha") ?? 1.0
                result.append(.opacityMask(alpha: min(max(alpha, 0.0), 1.0), mask: maskSource))
            } else if file.contains("foliage") {
                let speed = constFloat(consts, "speeduv") ?? constFloat(consts, "speed") ?? 4.0
                let rawStrength = constFloat(consts, "strength") ?? 0.5
                // Matches foliagesway.frag: v_Params.z = g_Strength * 0.01
                let amp = min(max(rawStrength * 0.008, 0.0005), 0.016)
                let freq = max(3.0, (constFloat(consts, "scale") ?? 0.04) * 180.0)
                result.append(.foliageSway(speed: speed, amplitude: amp, frequency: freq, mask: maskSource))
            } else if file.contains("depthparallax") {
                if let sens = constFloat(consts, "sens") {
                    depthParallaxSens = sens
                }
            } else if file.contains("shine") || file.contains("godray") || file.contains("lightshaft") || file.contains("sunbeam") {
                // `effects/shine` stores ray parameters on pass 1 (`shine_cast`).
                let rayConsts = (passes.count > 1 ? passes[1]["constantshadervalues"] as? [String: Any] : nil) ?? consts
                let speed = constFloat(rayConsts, "speed") ?? 0.5
                let intensity = constFloat(rayConsts, "rayintensity")
                    ?? constFloat(rayConsts, "intensity")
                    ?? constFloat(rayConsts, "strength")
                    ?? 0.35
                let col = constVec(rayConsts, "color")
                result.append(.godRays(
                    speed: abs(speed) > 0.01 ? speed : 0.4,
                    strength: min(max(intensity * 0.28, 0.05), 0.75),
                    r: col.count >= 1 ? col[0] : 1.0,
                    g: col.count >= 2 ? col[1] : 0.96,
                    b: col.count >= 3 ? col[2] : 0.85
                ))
            } else if file.contains("scroll") {
                let speedX = constFloat(consts, "speed_x") ?? 0.02
                let speedY = constFloat(consts, "speed_y") ?? 0.0
                result.append(.scroll(velocityX: speedX, velocityY: speedY))
            } else if file.contains("pulse") {
                let speed = constFloat(consts, "pulse_speed") ?? constFloat(consts, "speed") ?? 2.0
                let pulseAlpha = floatValue(combos["PULSEALPHA"]) ?? 1.0
                let tintHigh = constVec(consts, "tint_high")
                let tr = tintHigh.count >= 1 ? tintHigh[0] : 1.0
                let tg = tintHigh.count >= 2 ? tintHigh[1] : 1.0
                let tb = tintHigh.count >= 3 ? tintHigh[2] : 1.0
                result.append(.pulse(
                    speed: speed,
                    minAlpha: 0.72,
                    maxAlpha: 1.0,
                    tintOnly: pulseAlpha < 0.5,
                    tintHighR: tr,
                    tintHighG: tg,
                    tintHighB: tb
                ))
            } else if file.contains("clouds") {
                let speedVec = constVec(consts, "speed")
                let scaleVec = constVec(consts, "scale")
                let colorVec = constVec(consts, "color_start")
                let alpha = constFloat(consts, "alpha") ?? 0.65
                result.append(.clouds(
                    speedX: speedVec.count >= 1 ? speedVec[0] : -0.15,
                    speedY: speedVec.count >= 2 ? speedVec[1] : 0.05,
                    scaleX: scaleVec.count >= 1 ? scaleVec[0] : 1.2,
                    scaleY: scaleVec.count >= 2 ? scaleVec[1] : 1.2,
                    r: colorVec.count >= 1 ? colorVec[0] : 0.75,
                    g: colorVec.count >= 2 ? colorVec[1] : 0.88,
                    b: colorVec.count >= 3 ? colorVec[2] : 0.95,
                    alpha: min(max(alpha, 0.0), 1.0)
                ))
            } else if file.contains("blur") || file.contains("bloom") {
                let isBloom = file.contains("bloom")
                let scaleVec = constVec(consts, "scale")
                let radius = scaleVec.first ?? (isBloom ? 2.2 : 1.4)
                let bloomStr = isBloom ? (constFloat(consts, "strength") ?? 0.45) : 0.0
                result.append(.softBlur(radiusPx: min(max(radius, 0.5), 4.0), bloomStrength: min(max(bloomStr, 0.0), 1.0)))
            } else if file.contains("chromatic") || file.contains("glitch") {
                let strength = constFloat(consts, "strength") ?? 0.003
                result.append(.chromaticAberration(strength: min(max(strength, 0.0005), 0.015)))
            } else if file.contains("spin") {
                let speed = constFloat(consts, "speed") ?? 0.5
                result.append(.spin(speedRadiansPerSec: speed))
            } else if file.contains("transform") {
                if let angle = constFloat(consts, "angle") {
                    extraRotation += angle
                }
            } else if file.contains("tint") {
                let col = constVec(consts, "color")
                let alpha = constFloat(consts, "alpha") ?? 0.5
                if col.count >= 3 {
                    result.append(.tint(r: col[0], g: col[1], b: col[2], strength: min(max(alpha, 0.0), 1.0)))
                }
            } else if file.contains("vignette") {
                let strength = constFloat(consts, "strength") ?? 0.35
                result.append(.vignette(strength: strength))
            } else if !file.isEmpty && !file.contains("blend") {
                let shortName = URL(fileURLWithPath: file).deletingLastPathComponent().lastPathComponent
                if !shortName.isEmpty {
                    skipped.insert(shortName)
                }
            }
        }
        return (result, extraRotation, depthParallaxSens, skipped)
    }

    private static func resolveMaskTexture(from textures: [Any], archive: PKGArchive?) -> SceneTextureSource? {
        guard let archive else { return nil }
        for item in textures {
            guard let texName = item as? String, texName.lowercased().contains("mask") else { continue }
            let candidates = [
                texName.lowercased().hasSuffix(".tex") ? texName : "materials/\(texName).tex",
                "\(texName).tex",
                "materials/\(texName)"
            ]
            for path in candidates where archive.contains(path: path) {
                return .pkgPath(path)
            }
        }
        return nil
    }

    private static func parseVec(_ value: Any?) -> [Float] {
        if let str = value as? String {
            return str.split(separator: " ").compactMap { Float($0) }
        }
        if let dict = value as? [String: Any], let inner = dict["value"] {
            return parseVec(inner)
        }
        return []
    }

    private static func floatValue(_ value: Any?) -> Float? {
        if let n = value as? NSNumber { return n.floatValue }
        if let s = value as? String { return Float(s) }
        if let dict = value as? [String: Any], let inner = dict["value"] {
            return floatValue(inner)
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let dict = value as? [String: Any], let inner = dict["value"] {
            return boolValue(inner)
        }
        return nil
    }
}
