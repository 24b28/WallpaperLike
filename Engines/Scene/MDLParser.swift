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
    /// Local-space assembled 2D position relative to layer origin (in ortho scene units).
    public var position: SIMD2<Float>
    /// Texture atlas UV in `[0, 1]`.
    public var uv: SIMD2<Float>

    public init(position: SIMD2<Float>, uv: SIMD2<Float>) {
        self.position = position
        self.uv = uv
    }
}

/// Parsed 2D triangle mesh from a Wallpaper Engine `.mdl` Puppet Warp file.
///
/// Assembles detached character parts (hair, ears, limbs, ribbons) from the texture atlas
/// into their exact finished positions.
public struct MDLMesh: Equatable, Sendable {
    public let version: String
    public let vertices: [MDLVertex]
    public let indices: [UInt16]

    public init(version: String, vertices: [MDLVertex], indices: [UInt16]) {
        self.version = version
        self.vertices = vertices
        self.indices = indices
    }
}

/// Clean-room parser for Wallpaper Engine `MDLV` Puppet Warp `.mdl` meshes.
public enum MDLParser {
    public static func parse(data: Data) throws -> MDLMesh {
        var cursor = 0

        func readCString(maxLen: Int = 512) throws -> String {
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

        func readFloat32(at offset: Int) -> Float {
            var val: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &val) { dest in
                data.copyBytes(to: dest, from: offset..<(offset + 4))
            }
            return Float(bitPattern: UInt32(littleEndian: val))
        }

        let magic = try readCString(maxLen: 32)
        guard magic.hasPrefix("MDLV") else {
            throw MDLParseError.invalidMagic(magic)
        }

        let mdlFlags = try readUInt32()
        _ = try readUInt32() // unk1 (typically 1)
        let submeshCount = try readUInt32()
        guard submeshCount >= 1 else {
            throw MDLParseError.invalidVertexLayout
        }

        _ = try readCString() // material path
        let zeroOrFlags = try readUInt32()
        let vertexFlags: UInt32
        if zeroOrFlags == 0 {
            vertexFlags = try readUInt32()
        } else {
            vertexFlags = zeroOrFlags
        }

        let vertexBytes = Int(try readUInt32())
        guard vertexBytes > 0, cursor + vertexBytes <= data.count else {
            throw MDLParseError.truncatedData
        }

        // Determine vertex stride:
        // Skinned Puppet Warp vertices (flag bit 0x01800000 or divisible by 52):
        //   float3 pos (12) + uint32[4] boneIndices (16) + float4 boneWeights (16) + float2 uv (8) = 52 bytes
        // Unskinned static mesh vertices:
        //   float3 pos (12) + float2 uv (8) = 20 bytes
        let hasSkinning = (mdlFlags & 0x0180_0000) != 0 || (vertexFlags & 0x0180_0000) != 0
        let stride: Int
        let uvOffsetInVertex: Int
        if hasSkinning && vertexBytes % 52 == 0 {
            stride = 52
            uvOffsetInVertex = 44
        } else if vertexBytes % 52 == 0 {
            stride = 52
            uvOffsetInVertex = 44
        } else if vertexBytes % 20 == 0 {
            stride = 20
            uvOffsetInVertex = 12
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
            vertices.append(MDLVertex(position: SIMD2<Float>(px, py), uv: SIMD2<Float>(u, v)))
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

        return MDLMesh(version: magic, vertices: vertices, indices: indices)
    }
}
