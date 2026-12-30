import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import VideoToolbox

public enum HEVCTranscodeError: Error, LocalizedError {
    case noVideoTrack
    case readerSetupFailed(String)
    case writerSetupFailed(String)
    case transcodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "Source media does not contain a video track."
        case .readerSetupFailed(let msg):
            return "Failed to initialize video reader: \(msg)"
        case .writerSetupFailed(let msg):
            return "Failed to initialize HEVC writer: \(msg)"
        case .transcodeFailed(let msg):
            return "HEVC transcode failed: \(msg)"
        }
    }
}

/// Options for one-time ingest transcoding to Apple Silicon hardware-friendly HEVC.
public struct HEVCTranscodeOptions: Equatable, Sendable {
    public var maxWidth: Int
    public var maxHeight: Int
    public var targetFPS: Int
    public var stripAudio: Bool
    public var averageBitRate: Int

    public init(
        maxWidth: Int = 2560,
        maxHeight: Int = 1440,
        targetFPS: Int = 30,
        stripAudio: Bool = true,
        averageBitRate: Int = 8_000_000
    ) {
        self.maxWidth = max(320, maxWidth)
        self.maxHeight = max(240, maxHeight)
        self.targetFPS = min(max(targetFPS, 15), 60)
        self.stripAudio = stripAudio
        self.averageBitRate = max(1_000_000, averageBitRate)
    }
}

/// One-time hardware-accelerated VideoToolbox HEVC ingest transcoder.
///
/// Converts heavy 4K60 / high-bitrate sources into display-matched HEVC at 24–30 fps
/// (optionally stripping audio) so day-to-day wallpaper playback uses minimal Media Engine power.
public enum HEVCIngestTranscoder {
    /// Computes aspect-preserving, even-aligned output dimensions capped at `(maxWidth, maxHeight)`.
    /// Never upscales smaller sources.
    public static func targetDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        maxWidth: Int,
        maxHeight: Int
    ) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else {
            return (alignEven(maxWidth), alignEven(maxHeight))
        }
        let scaleW = Double(maxWidth) / Double(sourceWidth)
        let scaleH = Double(maxHeight) / Double(sourceHeight)
        let scale = min(1.0, min(scaleW, scaleH))
        let outW = alignEven(Int((Double(sourceWidth) * scale).rounded()))
        let outH = alignEven(Int((Double(sourceHeight) * scale).rounded()))
        return (max(2, outW), max(2, outH))
    }

    private static func alignEven(_ value: Int) -> Int {
        max(2, value & ~1)
    }

    /// Default output directory inside Application Support.
    public static func defaultOutputURL(for sourceURL: URL, targetFPS: Int) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("WallpaperLike", isDirectory: true)
            .appendingPathComponent("Transcoded", isDirectory: true)
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        return dir.appendingPathComponent("\(baseName)-hevc-\(targetFPS)fps.mp4", isDirectory: false)
    }

    /// Transcodes `sourceURL` to HEVC at `destinationURL` off the main thread using VideoToolbox.
    public static func transcode(
        sourceURL: URL,
        destinationURL: URL? = nil,
        options: HEVCTranscodeOptions = HEVCTranscodeOptions()
    ) async throws -> URL {
        let outputURL = destinationURL ?? defaultOutputURL(for: sourceURL, targetFPS: options.targetFPS)

        return try await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: sourceURL)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = videoTracks.first else {
                throw HEVCTranscodeError.noVideoTrack
            }

            let naturalSize = try await videoTrack.load(.naturalSize)
            let preferredTransform = try await videoTrack.load(.preferredTransform)
            let transformed = naturalSize.applying(preferredTransform)
            let srcWidth = Int(abs(transformed.width))
            let srcHeight = Int(abs(transformed.height))
            let dims = targetDimensions(
                sourceWidth: srcWidth,
                sourceHeight: srcHeight,
                maxWidth: options.maxWidth,
                maxHeight: options.maxHeight
            )

            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try FileManager.default.removeItem(at: outputURL)
            }

            let reader: AVAssetReader
            do {
                reader = try AVAssetReader(asset: asset)
            } catch {
                throw HEVCTranscodeError.readerSetupFailed(error.localizedDescription)
            }

            let composition = AVMutableVideoComposition(propertiesOf: asset)
            composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.targetFPS))
            composition.renderSize = CGSize(width: dims.width, height: dims.height)

            let videoOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
            )
            videoOutput.videoComposition = composition
            videoOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoOutput) else {
                throw HEVCTranscodeError.readerSetupFailed("Cannot attach video composition output.")
            }
            reader.add(videoOutput)

            let writer: AVAssetWriter
            do {
                writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            } catch {
                throw HEVCTranscodeError.writerSetupFailed(error.localizedDescription)
            }

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: dims.width,
                AVVideoHeightKey: dims.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: options.averageBitRate,
                    AVVideoExpectedSourceFrameRateKey: options.targetFPS,
                    AVVideoMaxKeyFrameIntervalKey: options.targetFPS * 2,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel
                ]
            ]

            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(videoInput) else {
                throw HEVCTranscodeError.writerSetupFailed("Cannot attach HEVC video writer input.")
            }
            writer.add(videoInput)

            // Optional audio passthrough/AAC when stripAudio == false.
            var audioOutput: AVAssetReaderTrackOutput?
            var audioInput: AVAssetWriterInput?
            if !options.stripAudio,
               let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
                let aOut = AVAssetReaderTrackOutput(
                    track: audioTrack,
                    outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]
                )
                aOut.alwaysCopiesSampleData = false
                let aIn = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVNumberOfChannelsKey: 2,
                        AVSampleRateKey: 44_100,
                        AVEncoderBitRateKey: 128_000
                    ]
                )
                aIn.expectsMediaDataInRealTime = false
                if reader.canAdd(aOut) && writer.canAdd(aIn) {
                    reader.add(aOut)
                    writer.add(aIn)
                    audioOutput = aOut
                    audioInput = aIn
                }
            }

            guard reader.startReading() else {
                throw HEVCTranscodeError.readerSetupFailed(reader.error?.localizedDescription ?? "Unknown reader error")
            }
            guard writer.startWriting() else {
                throw HEVCTranscodeError.writerSetupFailed(writer.error?.localizedDescription ?? "Unknown writer error")
            }
            writer.startSession(atSourceTime: .zero)

            // Pump frames serially on a dedicated utility queue.
            let pumpQueue = DispatchQueue(label: "com.local.WallpaperLike.HEVCTranscode", qos: .utility)

            final class PumpBox: @unchecked Sendable {
                let output: AVAssetReaderOutput
                let input: AVAssetWriterInput
                init(output: AVAssetReaderOutput, input: AVAssetWriterInput) {
                    self.output = output
                    self.input = input
                }
            }

            let videoBox = PumpBox(output: videoOutput, input: videoInput)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                videoBox.input.requestMediaDataWhenReady(on: pumpQueue) {
                    while videoBox.input.isReadyForMoreMediaData {
                        if let sample = videoBox.output.copyNextSampleBuffer() {
                            videoBox.input.append(sample)
                        } else {
                            videoBox.input.markAsFinished()
                            continuation.resume()
                            return
                        }
                    }
                }
            }

            if let audioOutput, let audioInput {
                let audioBox = PumpBox(output: audioOutput, input: audioInput)
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    audioBox.input.requestMediaDataWhenReady(on: pumpQueue) {
                        while audioBox.input.isReadyForMoreMediaData {
                            if let sample = audioBox.output.copyNextSampleBuffer() {
                                audioBox.input.append(sample)
                            } else {
                                audioBox.input.markAsFinished()
                                continuation.resume()
                                return
                            }
                        }
                    }
                }
            }

            await writer.finishWriting()

            if writer.status == .completed {
                return outputURL
            } else {
                throw HEVCTranscodeError.transcodeFailed(writer.error?.localizedDescription ?? "Writer failed")
            }
        }.value
    }
}
