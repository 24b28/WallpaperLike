import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Off-main-thread thumbnail generator for media previews.
///
/// Uses `CGImageSourceCreateThumbnailAtIndex` (ImageIO) for still images and downsampling,
/// and `AVAssetImageGenerator` for `.mp4`/`.mov` videos, all dispatched on `.utility` QoS.
public final class ThumbnailGenerator: @unchecked Sendable {
    public static let shared = ThumbnailGenerator()

    private let cache = NSCache<NSString, CGImage>()
    private let workQueue = DispatchQueue(label: "com.local.WallpaperLike.ThumbnailGenerator", qos: .utility, attributes: .concurrent)

    public init() {
        cache.countLimit = 64
    }

    /// Generates (or returns cached) thumbnail for `url` bounded to `maxPixelSize`.
    public func thumbnail(for url: URL, maxPixelSize: Int = 320) async -> CGImage? {
        let cacheKey = "\(url.path)#\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }

        let ext = url.pathExtension.lowercased()
        let isVideo = ["mp4", "mov", "m4v"].contains(ext)

        let image: CGImage?
        if isVideo {
            image = await generateVideoThumbnail(url: url, maxPixelSize: maxPixelSize)
        } else {
            image = await generateImageIOThumbnail(url: url, maxPixelSize: maxPixelSize)
        }

        if let image {
            cache.setObject(image, forKey: cacheKey)
        }
        return image
    }

    private func generateImageIOThumbnail(url: URL, maxPixelSize: Int) async -> CGImage? {
        await withCheckedContinuation { continuation in
            workQueue.async {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    continuation.resume(returning: nil)
                    return
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                continuation.resume(returning: thumb)
            }
        }
    }

    private func generateVideoThumbnail(url: URL, maxPixelSize: Int) async -> CGImage? {
        await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)

            let duration = (try? await asset.load(.duration)) ?? .zero
            let sampleSeconds = duration.isNumeric && duration.seconds > 1.0 ? min(1.0, duration.seconds * 0.1) : 0.0
            let sampleTime = CMTime(seconds: sampleSeconds, preferredTimescale: 600)

            if let (cgImage, _) = try? await generator.image(at: sampleTime) {
                return cgImage
            }
            return try? await generator.image(at: .zero).image
        }.value
    }
}
