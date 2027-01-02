import Foundation
import simd

public enum MDLParseError: Error, LocalizedError, Equatable {
    case truncatedData
    case invalidMagic(String)
    case invalidVertexLayout

    public var errorDescription: String? {
        switch self {
        case .truncatedData:
            return "MDL puppet mesh data is truncated."
        case .invalidMagic(let magic):
            return "Unsupported MDL header: \(magic)"
        case .invalidVertexLayout:
            return "Unsupported MDL vertex buffer layout."
        }
    }
}

/// Single vertex extracted from a Wallpaper Engine `.mdl` Puppet Warp mesh.
public struct MDLVertex: Equatable, Sendable {
    /// Bind-pose 2D position relative to layer origin (in ortho scene units).
    public var position: SIMD2<Float>
    /// Texture atlas UV in `[0, 1]`.
    public var uv: SIMD2<Float>
    /// Up to 4 influencing bone indices.
    public var boneIndices: SIMD4<UInt32>
    /// Corresponding bone skinning weights (summing to 1.0).
    public var boneWeights: SIMD4<Float>

    public init(
        position: SIMD2<Float>,
        uv: SIMD2<Float>,
        boneIndices: SIMD4<UInt32> = .zero,
        boneWeights: SIMD4<Float> = SIMD4<Float>(1, 0, 0, 0)
    ) {
        self.position = position
        self.uv = uv
        self.boneIndices = boneIndices
        self.boneWeights = boneWeights
    }
}

/// Skeleton bone from `MDLS` with parent index and bind-pose local 4×4 matrix.
public struct MDLBone: Equatable, Sendable {
    public let parent: Int
    public let bindLocalMatrix: simd_float4x4

    public init(parent: Int, bindLocalMatrix: simd_float4x4) {
        self.parent = parent
        self.bindLocalMatrix = bindLocalMatrix
    }
}

/// Single keyframe for one bone inside an `MDLA` animation track.
public struct MDLBoneKeyframe: Equatable, Sendable {
    public var position: SIMD3<Float>
    public var rotation: SIMD3<Float> // Euler XYZ radians (Z is 2D in-plane rotation)
    public var scale: SIMD3<Float>

    public init(position: SIMD3<Float>, rotation: SIMD3<Float>, scale: SIMD3<Float>) {
        self.position = position
        self.rotation = rotation
        self.scale = scale
    }

    public func toMatrix() -> simd_float4x4 {
        let c = cos(rotation.z)
        let s = sin(rotation.z)
        let sx = scale.x
        let sy = scale.y
        return simd_float4x4(columns: (
            SIMD4<Float>(c * sx, s * sx, 0, 0),
            SIMD4<Float>(-s * sy, c * sy, 0, 0),
            SIMD4<Float>(0, 0, scale.z, 0),
            SIMD4<Float>(position.x, position.y, position.z, 1)
        ))
    }
}

/// Parsed skeletal animation clip from `MDLA`.
public struct MDLAnimation: Equatable, Sendable {
    public let id: Int
    public let name: String
    public let fps: Float
    public let frameCount: Int
    /// Indexed as `boneFrames[boneIndex][frameIndex]`.
    public let boneFrames: [[MDLBoneKeyframe]]

    public init(id: Int, name: String, fps: Float, frameCount: Int, boneFrames: [[MDLBoneKeyframe]]) {
        self.id = id
        self.name = name
        self.fps = fps
        self.frameCount = frameCount
        self.boneFrames = boneFrames
    }
}

/// Complete parsed Puppet Warp `.mdl` asset (`MDLV` mesh + `MDLS` skeleton + `MDLA` animations).
public struct MDLMesh: Equatable, Sendable {
    public let version: String
    public let vertices: [MDLVertex]
    public let indices: [UInt16]
    public let bones: [MDLBone]
    public let inverseBindWorld: [simd_float4x4]
    public let animations: [MDLAnimation]

    public init(
        version: String,
        vertices: [MDLVertex],
        indices: [UInt16],
        bones: [MDLBone] = [],
        animations: [MDLAnimation] = []
    ) {
        self.version = version
        self.vertices = vertices
        self.indices = indices
        self.bones = bones
        self.animations = animations

        var bindWorld: [simd_float4x4] = []
        bindWorld.reserveCapacity(bones.count)
        for bone in bones {
            if bone.parent >= 0 && bone.parent < bindWorld.count {
                bindWorld.append(simd_mul(bindWorld[bone.parent], bone.bindLocalMatrix))
            } else {
                bindWorld.append(bone.bindLocalMatrix)
            }
        }
        self.inverseBindWorld = bindWorld.map { simd_inverse($0) }
    }

    /// Evaluates GPU skinning matrices (`poseWorld * inverseBindWorld`) at `elapsedTime`
    /// combining active `animationLayers` (or falling back to the first animation clip).
    public func evaluateSkinMatrices(
        elapsedTime: Float,
        layers: [ScenePuppetAnimationLayer]
    ) -> [simd_float4x4] {
        guard !bones.isEmpty else { return [] }
        let boneCount = bones.count

        // Determine active animation clips (in order); if scene didn't specify layers, use animation 0.
        var activeClips: [(anim: MDLAnimation, rate: Float, blend: Float, additive: Bool)] = []
        for layer in layers {
            if let match = animations.first(where: { $0.id == layer.animationID }) {
                activeClips.append((match, layer.rate, layer.blend, layer.additive))
            }
        }
        if activeClips.isEmpty, let first = animations.first {
            activeClips.append((first, 1.0, 1.0, false))
        }
        guard !activeClips.isEmpty else {
            return Array(repeating: matrix_identity_float4x4, count: boneCount)
        }

        // Start from the first active animation's frame pose (which assembles the character from atlas bind-pose),
        // then layer deltas from additional additive clips cleanly on top.
        let baseClip = activeClips[0]
        var localPos = [SIMD3<Float>](repeating: .zero, count: boneCount)
        var localRot = [SIMD3<Float>](repeating: .zero, count: boneCount)
        var localScale = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: boneCount)

        for b in 0..<boneCount {
            let kf = Self.sampleKeyframe(anim: baseClip.anim, boneIndex: b, time: elapsedTime * baseClip.rate)
            localPos[b] = kf.position
            localRot[b] = kf.rotation
            localScale[b] = kf.scale
        }

        // Layer subsequent animation clips as deltas relative to their frame 0 so multiple
        // additive layers (e.g. Right Hand + Left Hand + Tail + Body) compose without double-translating.
        for clip in activeClips.dropFirst() {
            let w = clip.blend
            guard w > 0.001 else { continue }
            for b in 0..<boneCount {
                let f0 = Self.sampleKeyframe(anim: clip.anim, boneIndex: b, time: 0)
                let ft = Self.sampleKeyframe(anim: clip.anim, boneIndex: b, time: elapsedTime * clip.rate)
                localPos[b] += (ft.position - f0.position) * w
                localRot[b] += (ft.rotation - f0.rotation) * w
                localScale[b] += (ft.scale - f0.scale) * w
            }
        }

        var poseWorld: [simd_float4x4] = []
        poseWorld.reserveCapacity(boneCount)
        for b in 0..<boneCount {
            let kf = MDLBoneKeyframe(position: localPos[b], rotation: localRot[b], scale: localScale[b])
            let localMat = kf.toMatrix()
            let parent = bones[b].parent
            if parent >= 0 && parent < poseWorld.count {
                poseWorld.append(simd_mul(poseWorld[parent], localMat))
            } else {
                poseWorld.append(localMat)
            }
        }

        var skin: [simd_float4x4] = []
        skin.reserveCapacity(boneCount)
        for b in 0..<boneCount {
            skin.append(simd_mul(poseWorld[b], inverseBindWorld[b]))
        }
        return skin
    }

    private static func sampleKeyframe(anim: MDLAnimation, boneIndex: Int, time: Float) -> MDLBoneKeyframe {
        guard boneIndex < anim.boneFrames.count else {
            return MDLBoneKeyframe(position: .zero, rotation: .zero, scale: SIMD3<Float>(1, 1, 1))
        }
        let frames = anim.boneFrames[boneIndex]
        guard !frames.isEmpty else {
            return MDLBoneKeyframe(position: .zero, rotation: .zero, scale: SIMD3<Float>(1, 1, 1))
        }
        if frames.count == 1 || anim.fps <= 0 {
            return frames[0]
        }
        let maxIdx = Float(max(1, frames.count - 1))
        let rawFrame = (time * anim.fps).truncatingRemainder(dividingBy: maxIdx)
        let f = rawFrame >= 0 ? rawFrame : rawFrame + maxIdx
        let i0 = min(Int(floor(f)), frames.count - 1)
        let i1 = min(i0 + 1, frames.count - 1)
        let frac = f - Float(i0)
        let a = frames[i0]
        let b = frames[i1]
        return MDLBoneKeyframe(
            position: simd_mix(a.position, b.position, SIMD3<Float>(repeating: frac)),
            rotation: simd_mix(a.rotation, b.rotation, SIMD3<Float>(repeating: frac)),
            scale: simd_mix(a.scale, b.scale, SIMD3<Float>(repeating: frac))
        )
    }
}

/// Clean-room parser for Wallpaper Engine `MDLV` + `MDLS` + `MDLA` Puppet Warp `.mdl` files.
public enum MDLParser {
    public static func parse(data: Data) throws -> MDLMesh {
        var cursor = 0

        func readCString(maxLen: Int = 4096) throws -> String {
            var bytes: [UInt8] = []
            while cursor < data.count && bytes.count < maxLen {
                let b = data[cursor]
                cursor += 1
                if b == 0 { break }
                bytes.append(b)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        func readUInt32() throws -> UInt32 {
            guard cursor + 4 <= data.count else { throw MDLParseError.truncatedData }
            var val: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &val) { dest in
                data.copyBytes(to: dest, from: cursor..<(cursor + 4))
            }
            cursor += 4
            return UInt32(littleEndian: val)
        }

        func readInt32() throws -> Int32 {
            Int32(bitPattern: try readUInt32())
        }

        func readUInt16() throws -> UInt16 {
            guard cursor + 2 <= data.count else { throw MDLParseError.truncatedData }
            var val: UInt16 = 0
            _ = withUnsafeMutableBytes(of: &val) { dest in
                data.copyBytes(to: dest, from: cursor..<(cursor + 2))
            }
            cursor += 2
            return UInt16(littleEndian: val)
        }

        func readFloat32(at offset: Int) -> Float {
            var val: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &val) { dest in
                data.copyBytes(to: dest, from: offset..<(offset + 4))
            }
            return Float(bitPattern: UInt32(littleEndian: val))
        }

        func readFloat32Next() throws -> Float {
            Float(bitPattern: try readUInt32())
        }

        func readUInt32(at offset: Int) -> UInt32 {
            var val: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &val) { dest in
                data.copyBytes(to: dest, from: offset..<(offset + 4))
            }
            return UInt32(littleEndian: val)
        }

        let magic = try readCString(maxLen: 32)
        guard magic.hasPrefix("MDLV") else {
            throw MDLParseError.invalidMagic(magic)
        }

        let mdlFlags = try readUInt32()
        _ = try readUInt32() // unk1
        let submeshCount = try readUInt32()
        guard submeshCount >= 1 else {
            throw MDLParseError.invalidVertexLayout
        }

        _ = try readCString() // material path
        let zeroOrFlags = try readUInt32()
        let vertexFlags = (zeroOrFlags == 0) ? (try readUInt32()) : zeroOrFlags

        let vertexBytes = Int(try readUInt32())
        guard vertexBytes > 0, cursor + vertexBytes <= data.count else {
            throw MDLParseError.truncatedData
        }

        let hasSkinning = (mdlFlags & 0x0180_0000) != 0 || (vertexFlags & 0x0180_0000) != 0
        let stride: Int
        let uvOffsetInVertex: Int
        let isSkinned: Bool
        if hasSkinning && vertexBytes % 52 == 0 {
            stride = 52
            uvOffsetInVertex = 44
            isSkinned = true
        } else if vertexBytes % 52 == 0 {
            stride = 52
            uvOffsetInVertex = 44
            isSkinned = true
        } else if vertexBytes % 20 == 0 {
            stride = 20
            uvOffsetInVertex = 12
            isSkinned = false
        } else {
            throw MDLParseError.invalidVertexLayout
        }

        let vertexCount = vertexBytes / stride
        var vertices: [MDLVertex] = []
        vertices.reserveCapacity(vertexCount)

        for i in 0..<vertexCount {
            let base = cursor + i * stride
            let px = readFloat32(at: base)
            let py = readFloat32(at: base + 4)
            let u = readFloat32(at: base + uvOffsetInVertex)
            let v = readFloat32(at: base + uvOffsetInVertex + 4)
            if isSkinned {
                let bi = SIMD4<UInt32>(
                    readUInt32(at: base + 12),
                    readUInt32(at: base + 16),
                    readUInt32(at: base + 20),
                    readUInt32(at: base + 24)
                )
                let bw = SIMD4<Float>(
                    readFloat32(at: base + 28),
                    readFloat32(at: base + 32),
                    readFloat32(at: base + 36),
                    readFloat32(at: base + 40)
                )
                vertices.append(MDLVertex(position: SIMD2<Float>(px, py), uv: SIMD2<Float>(u, v), boneIndices: bi, boneWeights: bw))
            } else {
                vertices.append(MDLVertex(position: SIMD2<Float>(px, py), uv: SIMD2<Float>(u, v)))
            }
        }
        cursor += vertexBytes

        let indexBytes = Int(try readUInt32())
        guard indexBytes >= 6, indexBytes % 2 == 0, cursor + indexBytes <= data.count else {
            throw MDLParseError.truncatedData
        }

        let indexCount = indexBytes / 2
        var indices: [UInt16] = []
        indices.reserveCapacity(indexCount)
        for i in 0..<indexCount {
            let off = cursor + i * 2
            var raw: UInt16 = 0
            _ = withUnsafeMutableBytes(of: &raw) { dest in
                data.copyBytes(to: dest, from: off..<(off + 2))
            }
            indices.append(UInt16(littleEndian: raw))
        }
        cursor += indexBytes

        // Parse optional MDLS skeleton block
        var bones: [MDLBone] = []
        var animations: [MDLAnimation] = []

        if cursor + 9 <= data.count, String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self) == "MDLS" {
            let mdlsTag = try readCString(maxLen: 16)
            let mdlsVersion = Int(mdlsTag.dropFirst(4)) ?? 1
            let mdlsEndOffset = Int(try readUInt32())
            let numBones = Int(try readUInt16())
            _ = try readUInt16() // unk

            if numBones > 0 && numBones <= 128 {
                bones.reserveCapacity(numBones)
                for _ in 0..<numBones {
                    _ = try readCString() // bone name
                    _ = try readUInt32()  // unk
                    let parent = Int(try readInt32())
                    let matBytes = Int(try readUInt32())
                    guard matBytes == 64, cursor + 64 <= data.count else { break }
                    let m = (0..<16).map { readFloat32(at: cursor + $0 * 4) }
                    cursor += 64
                    let mat = simd_float4x4(columns: (
                        SIMD4<Float>(m[0], m[1], m[2], m[3]),
                        SIMD4<Float>(m[4], m[5], m[6], m[7]),
                        SIMD4<Float>(m[8], m[9], m[10], m[11]),
                        SIMD4<Float>(m[12], m[13], m[14], m[15])
                    ))
                    if mdlsVersion >= 2 {
                        _ = try readCString() // simulation JSON
                    }
                    bones.append(MDLBone(parent: parent, bindLocalMatrix: mat))
                }
            }
            if mdlsEndOffset > cursor && mdlsEndOffset <= data.count {
                cursor = mdlsEndOffset
            }
        }

        // Parse optional MDLA skeletal animation clips
        if cursor + 9 <= data.count, String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self) == "MDLA" {
            _ = try readCString(maxLen: 16) // MDLA0001..0003
            _ = try readUInt32() // end offset
            let numAnims = Int(try readUInt32())
            if numAnims > 0 && numAnims <= 128 {
                animations.reserveCapacity(numAnims)
                for _ in 0..<numAnims {
                    guard cursor + 16 <= data.count else { break }
                    let animID = Int(try readUInt32())
                    _ = try readUInt32() // unk
                    let animName = try readCString()
                    _ = try readCString() // mode ("loop", "mirror", etc.)
                    let fps = try readFloat32Next()
                    let frameCount = Int(try readUInt32())
                    _ = try readUInt32() // unk
                    let animBones = Int(try readUInt32())

                    var boneFrames: [[MDLBoneKeyframe]] = []
                    boneFrames.reserveCapacity(animBones)
                    for _ in 0..<animBones {
                        guard cursor + 8 <= data.count else { break }
                        _ = try readUInt32() // unk
                        let bbytes = Int(try readUInt32())
                        guard bbytes >= 0, cursor + bbytes <= data.count else { break }
                        let kfCount = bbytes / 36
                        var kfs: [MDLBoneKeyframe] = []
                        kfs.reserveCapacity(kfCount)
                        for k in 0..<kfCount {
                            let off = cursor + k * 36
                            let pos = SIMD3<Float>(readFloat32(at: off), readFloat32(at: off + 4), readFloat32(at: off + 8))
                            let rot = SIMD3<Float>(readFloat32(at: off + 12), readFloat32(at: off + 16), readFloat32(at: off + 20))
                            let scl = SIMD3<Float>(readFloat32(at: off + 24), readFloat32(at: off + 28), readFloat32(at: off + 32))
                            kfs.append(MDLBoneKeyframe(position: pos, rotation: rot, scale: scl))
                        }
                        boneFrames.append(kfs)
                        cursor += bbytes
                    }
                    // Skip 9-byte MDLA0003 animation trailer (u32 + u32 + u8)
                    if cursor + 9 <= data.count {
                        cursor += 9
                    }
                    animations.append(
                        MDLAnimation(
                            id: animID,
                            name: animName,
                            fps: fps,
                            frameCount: frameCount,
                            boneFrames: boneFrames
                        )
                    )
                }
            }
        }

        return MDLMesh(
            version: magic,
            vertices: vertices,
            indices: indices,
            bones: bones,
            animations: animations
        )
    }
}
