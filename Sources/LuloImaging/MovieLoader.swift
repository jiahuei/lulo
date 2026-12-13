import AVFoundation
import CoreGraphics
import Foundation

public enum MovieLoader {
    public static func asset(at url: URL) throws -> AVURLAsset {
        guard url.isFileURL else { throw ImageLoadError.unsupported }
        // A QuickTime reference movie can point to files or servers outside the user's grant.
        return AVURLAsset(
            url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    static func thumbnail(at url: URL, still: LoadedThumbnail?, animated: Bool) async throws -> LoadedThumbnail {
        let asset = try asset(at: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        // Only the poster can use a nearby frame. Later samples must not snap to the same keyframe.
        func frame(at time: CMTime, tolerance: CMTime = .zero) async throws -> CGImage {
            try Task.checkCancellation()
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            return try await generator.image(at: time).image
        }
        let duration = try? await asset.load(.duration)
        let times = duration.map(sampleTimes) ?? []
        var thumbnail: LoadedThumbnail
        if let still {
            thumbnail = still
        } else if let first = times.first,
            let image = try? await frame(at: first, tolerance: posterTolerance(at: first))
        {
            thumbnail = LoadedThumbnail(image: image)
        } else {
            thumbnail = LoadedThumbnail(image: try await frame(at: .zero))
        }
        if animated {
            var frames: [CGImage] = []
            for time in times.dropFirst() {
                if let image = try? await frame(at: time) { frames.append(image) }
            }
            thumbnail.additionalFrames = frames
        }
        try Task.checkCancellation()
        return thumbnail
    }

    /// Allow up to half a second either way, keeping the poster within 5–15% of a short movie.
    static func posterTolerance(at first: CMTime) -> CMTime {
        min(CMTime(value: 1, timescale: 2), CMTimeMultiplyByRatio(first, multiplier: 1, divisor: 2))
    }

    static func sampleTimes(_ duration: CMTime) -> [CMTime] {
        guard duration.isNumeric, duration > .zero else { return [] }
        return [1, 3, 5, 7, 9].map { CMTimeMultiplyByRatio(duration, multiplier: $0, divisor: 10) }
    }
}
