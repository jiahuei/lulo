import AVFoundation
import CoreGraphics
import Foundation

public enum MovieLoader {
    public static func asset(at url: URL) throws -> AVURLAsset {
        guard url.isFileURL else { throw MediaLoadError.unsupported }
        // A QuickTime reference movie can point to files or servers outside the user's grant.
        return AVURLAsset(
            url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    enum Preview { case poster, animation }

    static func thumbnail(at url: URL, still: LoadedThumbnail?, preview: Preview) async throws -> LoadedThumbnail {
        let asset = try asset(at: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let limit = LoadedThumbnail.maximumPixelSize
        generator.maximumSize = CGSize(width: limit, height: limit)
        let duration = (try? await asset.load(.duration)) ?? .invalid
        let (times, tolerance) = samples(for: duration)
        func frame(at time: CMTime, tolerance: CMTime) async throws -> CGImage {
            try Task.checkCancellation()
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            return try await generator.image(at: time).image
        }
        var thumbnail: LoadedThumbnail
        if let still {
            thumbnail = still
        } else if let first = times.first, let image = try? await frame(at: first, tolerance: tolerance) {
            thumbnail = LoadedThumbnail(image: image)
        } else {
            thumbnail = LoadedThumbnail(image: try await frame(at: .zero, tolerance: .zero))
        }
        if preview == .animation {
            var frames: [CGImage] = []
            for time in times.dropFirst() {
                if let image = try? await frame(at: time, tolerance: tolerance) { frames.append(image) }
            }
            thumbnail.additionalFrames = frames
        }
        try Task.checkCancellation()
        return thumbnail
    }

    /// Space samples 20% apart. A 5% allowance on either side keeps the windows separate on short clips.
    static func samples(for duration: CMTime) -> (times: [CMTime], tolerance: CMTime) {
        guard duration.isNumeric, duration > .zero else { return ([], .zero) }
        let times = [1, 3, 5, 7, 9].map { CMTimeMultiplyByRatio(duration, multiplier: $0, divisor: 10) }
        let tolerance = min(CMTime(value: 1, timescale: 2), CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 20))
        return (times, tolerance)
    }
}
