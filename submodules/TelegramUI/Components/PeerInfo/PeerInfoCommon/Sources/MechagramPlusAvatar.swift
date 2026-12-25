import Foundation
import UIKit
import AVFoundation
import ImageIO
import AccountContext
import SwiftSignalKit
import TelegramCore
import MapResourceToAvatarSizes

private let avatarVideoSide: CGFloat = 640.0
private let avatarVideoDuration: Double = 9.5

/// Turns a GIF or a video into an animated avatar: a square silent mp4 and its first frame.
enum MechagramPlusAvatar {
    /// `completion` runs on the main thread.
    static func make(from url: URL, isGif: Bool, completion: @escaping ((video: Data, photo: Data)?) -> Void) {
        let output = URL(fileURLWithPath: NSTemporaryDirectory() + "mechagram-avatar-\(UInt32.random(in: 0 ... UInt32.max)).mp4")
        let finish: (Bool) -> Void = { isDone in
            let video = isDone ? try? Data(contentsOf: output) : nil
            let photo = isDone ? firstFrame(of: output) : nil
            try? FileManager.default.removeItem(at: output)
            DispatchQueue.main.async {
                if let video, let photo {
                    completion((video, photo))
                } else {
                    completion(nil)
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if isGif {
                writeGif(url, to: output, completion: finish)
            } else {
                exportVideo(url, to: output, completion: finish)
            }
        }
    }

    private static func firstFrame(of url: URL) -> Data? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else {
            return nil
        }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
    }

    private static func exportVideo(_ url: URL, to output: URL, completion: @escaping (Bool) -> Void) {
        let asset = AVURLAsset(url: url)
        let composition = AVMutableComposition()
        guard let source = asset.tracks(withMediaType: .video).first, let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            completion(false)
            return
        }
        let duration = CMTimeMinimum(source.timeRange.duration, CMTime(seconds: avatarVideoDuration, preferredTimescale: 600))
        let bounds = CGRect(origin: CGPoint(), size: source.naturalSize).applying(source.preferredTransform)
        guard duration > .zero, bounds.width > 0.0, bounds.height > 0.0, (try? track.insertTimeRange(CMTimeRange(start: source.timeRange.start, duration: duration), of: source, at: .zero)) != nil else {
            completion(false)
            return
        }
        // Upright, the short side fitted to the square, centred.
        let scale = avatarVideoSide / min(bounds.width, bounds.height)
        let transform = source.preferredTransform
            .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (avatarVideoSide - bounds.width * scale) / 2.0, y: (avatarVideoSide - bounds.height * scale) / 2.0))
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: avatarVideoSide, height: avatarVideoSide)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = [instruction]

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1280x720) else {
            completion(false)
            return
        }
        session.videoComposition = videoComposition
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.exportAsynchronously(completionHandler: {
            completion(session.status == .completed)
        })
    }

    private static func gifDelay(_ source: CGImageSource, _ index: Int) -> Double {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any], let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] else {
            return 0.1
        }
        let delay = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        // As browsers play it.
        return delay < 0.011 ? 0.1 : delay
    }

    private static func writeGif(_ url: URL, to output: URL, completion: @escaping (Bool) -> Void) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 1, let writer = try? AVAssetWriter(outputURL: output, fileType: .mp4) else {
            completion(false)
            return
        }
        let count = CGImageSourceGetCount(source)
        let delays = (0 ..< count).map { gifDelay(source, $0) }
        // A very short loop is repeated: the avatar plays without a jerk at every restart.
        let loops = max(1, Int(ceil(2.0 / max(0.01, delays.reduce(0.0, +)))))

        let side = Int(avatarVideoSide)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: side,
            AVVideoHeightKey: side,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: side,
            kCVPixelBufferHeightKey as String: side
        ])
        guard writer.canAdd(input) else {
            completion(false)
            return
        }
        writer.add(input)
        guard writer.startWriting() else {
            completion(false)
            return
        }
        writer.startSession(atSourceTime: .zero)

        var time = 0.0
        outer: for _ in 0 ..< loops {
            for index in 0 ..< count {
                if time >= avatarVideoDuration {
                    break outer
                }
                let isAppended = autoreleasepool { () -> Bool in
                    guard let image = CGImageSourceCreateImageAtIndex(source, index, nil), let pool = adaptor.pixelBufferPool else {
                        return false
                    }
                    var created: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
                    guard let buffer = created else {
                        return false
                    }
                    draw(image, in: buffer, side: side)
                    while !input.isReadyForMoreMediaData {
                        if writer.status != .writing {
                            return false
                        }
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    return adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
                }
                if !isAppended {
                    writer.cancelWriting()
                    completion(false)
                    return
                }
                time += delays[index]
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: min(time, avatarVideoDuration), preferredTimescale: 600))
        writer.finishWriting(completionHandler: {
            completion(writer.status == .completed)
        })
    }

    private static func draw(_ image: CGImage, in buffer: CVPixelBuffer, side: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: side, height: side, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return
        }
        let square = CGFloat(side)
        context.setFillColor(UIColor.white.cgColor)
        context.fill(CGRect(x: 0.0, y: 0.0, width: square, height: square))
        context.interpolationQuality = .high
        let scale = square / CGFloat(max(1, min(image.width, image.height)))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (square - size.width) / 2.0, y: (square - size.height) / 2.0, width: size.width, height: size.height))
    }

    /// Goes on after the screen has closed. `completion` runs on the main thread.
    static func upload(context: AccountContext, video: Data, photo: Data, completion: @escaping (Bool) -> Void) {
        let engine = context.engine
        let photoResource = LocalFileMediaResource(fileId: Int64.random(in: Int64.min ... Int64.max))
        engine.resources.storeResourceData(id: EngineMediaResource.Id(photoResource.id), data: photo, synchronous: true)
        let videoResource = LocalFileMediaResource(fileId: Int64.random(in: Int64.min ... Int64.max))
        engine.resources.storeResourceData(id: EngineMediaResource.Id(videoResource.id), data: video, synchronous: true)
        let _ = (engine.accountData.updateAccountPhoto(resource: EngineMediaResource(photoResource), videoResource: EngineMediaResource(videoResource), videoStartTimestamp: nil, markup: nil, mapResourceToAvatarSizes: { resource, representations in
            return mapResourceToAvatarSizes(engine: engine, resource: resource, representations: representations)
        })
        |> deliverOnMainQueue).startStandalone(next: { status in
            if case .complete = status {
                completion(true)
            }
        }, error: { _ in
            completion(false)
        })
    }
}
