import Compression
import CoreGraphics
import Foundation
import ImageIO
import Metal

public enum TEXDecodeError: Error, LocalizedError, Equatable {
    case truncatedData
    case invalidHeader(String)
    case unsupportedFormat(UInt32)
    case lz4DecompressionFailed
    case imageDecodeFailed

    public var errorDescription: String? {
        switch self {
        case .truncatedData:
            return "TEX texture data is truncated."
        case .invalidHeader(let header):
            return "Invalid TEX header: \(header)"
        case .unsupportedFormat(let fmt):
            return "Unsupported TEX format code: \(fmt)"
        case .lz4DecompressionFailed:
            return "Failed to decompress LZ4 TEX mipmap."
        case .imageDecodeFailed:
            return "Failed to decode embedded image inside TEX container."
        }
    }
}

/// Single frame rectangle and display duration inside a Wallpaper Engine `TEXS` spritesheet.
public struct TEXSpriteFrame: Equatable, Sendable {
    public let duration: Float
    public let x: Float
    public let y: Float
    public let width: Float
    public let height: Float

    public init(duration: Float, x: Float, y: Float, width: Float, height: Float) {
        self.duration = duration
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Decoded texture payload ready to upload to a Metal `MTLTexture`.
public struct DecodedTexture: Sendable {
    public enum PixelLayout: Equatable, Sendable {
        case rgba8Unorm
        case bgra8Unorm
        case r8Unorm
        case rg8Unorm
        case bc1RGBA
        case bc2RGBA
        case bc3RGBA

        public var metalPixelFormat: MTLPixelFormat {
            switch self {
            case .rgba8Unorm: return .rgba8Unorm
            case .bgra8Unorm: return .bgra8Unorm
            case .r8Unorm: return .r8Unorm
            case .rg8Unorm: return .rg8Unorm
            case .bc1RGBA: return .bc1_rgba
            case .bc2RGBA: return .bc2_rgba
            case .bc3RGBA: return .bc3_rgba
            }
        }

        public func bytesPerRow(width: Int) -> Int {
            switch self {
            case .rgba8Unorm, .bgra8Unorm: return width * 4
            case .rg8Unorm: return width * 2
            case .r8Unorm: return width
            case .bc1RGBA: return max(1, (width + 3) / 4) * 8
            case .bc2RGBA, .bc3RGBA: return max(1, (width + 3) / 4) * 16
            }
        }
    }

    public let width: Int
    public let height: Int
    /// Valid content dimensions inside power-of-two padded `.tex` textures (`TEXI` imageWidth/imageHeight).
    public let imageWidth: Int
    public let imageHeight: Int
    public let layout: PixelLayout
    public let data: Data
    public let spriteFrames: [TEXSpriteFrame]

    public init(
        width: Int,
        height: Int,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        layout: PixelLayout,
        data: Data,
        spriteFrames: [TEXSpriteFrame] = []
    ) {
        self.width = width
        self.height = height
        self.imageWidth = imageWidth ?? width
        self.imageHeight = imageHeight ?? height
        self.layout = layout
        self.data = data
        self.spriteFrames = spriteFrames
    }

    /// Valid UV scale `(imageWidth / width, imageHeight / height)` for power-of-two padded textures.
    public var contentUVScale: SIMD2<Float> {
        let sx = width > 0 && imageWidth > 0 && imageWidth <= width ? Float(imageWidth) / Float(width) : 1.0
        let sy = height > 0 && imageHeight > 0 && imageHeight <= height ? Float(imageHeight) / Float(height) : 1.0
        return SIMD2<Float>(sx, sy)
    }

    /// Uploads this decoded texture to a `MTLTexture` on `device`.
    public func makeMetalTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: layout.metalPixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let bpr = layout.bytesPerRow(width: max(1, width))
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, max(1, width), max(1, height)),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bpr
            )
        }
        return texture
    }
}

/// Clean-room decoder for Wallpaper Engine `.tex` containers (`TEXV` / `TEXI` / `TEXB` / `TEXS`)
/// as well as standard PNG/JPEG/HEIF/WebP image files.
///
/// Uses Apple's built-in `Compression` framework (`COMPRESSION_LZ4_RAW`) for LZ4 mipmap decompression
/// with zero third-party dependencies.
public enum TEXDecoder {
    /// Decodes either a Wallpaper Engine `.tex` binary payload or a standard image (PNG/JPEG/HEIF).
    public static func decode(data: Data) throws -> DecodedTexture {
        if data.count >= 4, String(decoding: data[0..<4], as: UTF8.self) == "TEXV" {
            return try decodeTEXContainer(data: data)
        }
        return try decodeStandardImage(data: data)
    }

    /// Decompresses raw LZ4 block data using Apple's built-in `Compression` framework.
    public static func decompressLZ4Block(_ compressed: Data, uncompressedSize: Int) throws -> Data {
        guard uncompressedSize > 0 else { return Data() }
        var output = Data(count: uncompressedSize)
        let decodedCount = output.withUnsafeMutableBytes { dstBuf in
            compressed.withUnsafeBytes { srcBuf in
                guard let dst = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                      let src = srcBuf.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dst,
                    uncompressedSize,
                    src,
                    compressed.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        guard decodedCount == uncompressedSize else {
            throw TEXDecodeError.lz4DecompressionFailed
        }
        return output
    }

    /// Decodes PNG/JPEG/HEIF/WebP into tight `RGBA8888` pixels via ImageIO + CoreGraphics.
    public static func decodeStandardImage(data: Data, spriteFrames: [TEXSpriteFrame] = []) throws -> DecodedTexture {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw TEXDecodeError.imageDecodeFailed
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw TEXDecodeError.imageDecodeFailed
        }

        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else {
            throw TEXDecodeError.imageDecodeFailed
        }
        return DecodedTexture(
            width: width,
            height: height,
            layout: .rgba8Unorm,
            data: rgba,
            spriteFrames: spriteFrames
        )
    }

    // MARK: - TEX Container Parser

    private static func decodeTEXContainer(data: Data) throws -> DecodedTexture {
        var cursor = 0

        func readNullTerminatedASCII(maxLen: Int = 16) throws -> String {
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
            guard cursor + 4 <= data.count else { throw TEXDecodeError.truncatedData }
            var value: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &value) { dest in
                data.copyBytes(to: dest, from: cursor..<(cursor + 4))
            }
            cursor += 4
            return UInt32(littleEndian: value)
        }

        func readInt32() throws -> Int32 {
            Int32(bitPattern: try readUInt32())
        }

        func readFloat32() throws -> Float {
            Float(bitPattern: try readUInt32())
        }

        let texv = try readNullTerminatedASCII()
        guard texv.hasPrefix("TEXV") else { throw TEXDecodeError.invalidHeader(texv) }

        let texi = try readNullTerminatedASCII()
        guard texi.hasPrefix("TEXI") else { throw TEXDecodeError.invalidHeader(texi) }

        let formatCode = try readUInt32()
        _ = try readUInt32() // flags
        let textureWidth = Int(try readUInt32())
        let textureHeight = Int(try readUInt32())
        let imageWidth = Int(try readUInt32())
        let imageHeight = Int(try readUInt32())
        _ = try readUInt32() // unkInt0

        let texb = try readNullTerminatedASCII()
        guard texb.hasPrefix("TEXB") else { throw TEXDecodeError.invalidHeader(texb) }
        let texbVersion = Int(texb.dropFirst(4)) ?? 1

        let imageCount = Int(try readUInt32())
        guard imageCount >= 1 else { throw TEXDecodeError.truncatedData }

        var freeImageFormat: Int32 = -1
        if texbVersion >= 3 {
            freeImageFormat = try readInt32()
        }
        if texbVersion >= 4 {
            _ = try readUInt32() // isVideoMp4 flag
        }

        // Capture image 0 mip 0 while advancing past all remaining mips/images so we can read any trailing TEXS spritesheet block.
        var topMipWidth = textureWidth
        var topMipHeight = textureHeight
        var topMipPayload: Data?
        var topMipCompressed = false
        var topMipDecompressedSize = 0

        for imgIdx in 0..<imageCount {
            let mipmapCount = Int(try readUInt32())
            guard mipmapCount >= 1 else { throw TEXDecodeError.truncatedData }

            for mipIdx in 0..<mipmapCount {
                let mw = Int(try readUInt32())
                let mh = Int(try readUInt32())
                var isLZ4 = false
                var decSize = 0
                if texbVersion >= 2 {
                    isLZ4 = (try readUInt32()) != 0
                    decSize = Int(try readUInt32())
                }
                let byteCount = Int(try readUInt32())
                guard byteCount >= 0, cursor + byteCount <= data.count else {
                    throw TEXDecodeError.truncatedData
                }
                if imgIdx == 0 && mipIdx == 0 {
                    topMipWidth = mw > 0 ? mw : textureWidth
                    topMipHeight = mh > 0 ? mh : textureHeight
                    topMipCompressed = isLZ4
                    topMipDecompressedSize = decSize
                    topMipPayload = data.subdata(in: cursor..<(cursor + byteCount))
                }
                cursor += byteCount
            }
        }

        guard var payload = topMipPayload else {
            throw TEXDecodeError.truncatedData
        }

        // Parse optional trailing TEXS spritesheet animation table (e.g. blinking eyes).
        var spriteFrames: [TEXSpriteFrame] = []
        if cursor + 9 <= data.count, String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self) == "TEXS" {
            let texs = try readNullTerminatedASCII()
            let texsVersion = Int(texs.dropFirst(4)) ?? 1
            let frameCount = Int(try readUInt32())
            if texsVersion >= 3 {
                _ = try readUInt32() // gifWidth
                _ = try readUInt32() // gifHeight
            }
            if frameCount > 0 && frameCount <= 4096 {
                spriteFrames.reserveCapacity(frameCount)
                for _ in 0..<frameCount {
                    guard cursor + 32 <= data.count else { break }
                    _ = try readUInt32() // imageId
                    let duration = max(0.01, try readFloat32())
                    let x: Float
                    let y: Float
                    let wx: Float
                    let wy: Float
                    let hx: Float
                    let hy: Float
                    if texsVersion == 1 {
                        x = Float(try readInt32())
                        y = Float(try readInt32())
                        wx = Float(try readInt32())
                        wy = Float(try readInt32())
                        hx = Float(try readInt32())
                        hy = Float(try readInt32())
                    } else {
                        x = try readFloat32()
                        y = try readFloat32()
                        wx = try readFloat32()
                        wy = try readFloat32()
                        hx = try readFloat32()
                        hy = try readFloat32()
                    }
                    let frameW = max(abs(wx), abs(wy))
                    let frameH = max(abs(hx), abs(hy))
                    if frameW > 0 && frameH > 0 {
                        spriteFrames.append(
                            TEXSpriteFrame(duration: duration, x: x, y: y, width: frameW, height: frameH)
                        )
                    }
                }
            }
        }

        if topMipCompressed {
            payload = try decompressLZ4Block(payload, uncompressedSize: topMipDecompressedSize)
        }

        if freeImageFormat >= 0 {
            return try decodeStandardImage(data: payload, spriteFrames: spriteFrames)
        }

        let layout: DecodedTexture.PixelLayout
        switch formatCode {
        case 0: layout = .rgba8Unorm
        case 4: layout = .bc3RGBA   // DXT5
        case 6: layout = .bc2RGBA   // DXT3
        case 7: layout = .bc1RGBA   // DXT1
        case 8: layout = .rg8Unorm
        case 9: layout = .r8Unorm
        default:
            throw TEXDecodeError.unsupportedFormat(formatCode)
        }

        return DecodedTexture(
            width: topMipWidth,
            height: topMipHeight,
            imageWidth: imageWidth > 0 ? imageWidth : topMipWidth,
            imageHeight: imageHeight > 0 ? imageHeight : topMipHeight,
            layout: layout,
            data: payload,
            spriteFrames: spriteFrames
        )
    }
}
