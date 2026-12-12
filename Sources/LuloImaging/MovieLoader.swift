import AVFoundation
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
        // The default infinite tolerances can return the same keyframe for all five requests.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let duration = try? await asset.load(.duration)
        let times = duration.map(sampleTimes) ?? []
        var thumbnail: LoadedThumbnail
        if let still {
            thumbnail = still
        } else if let first = times.first, let frame = try? await generator.image(at: first) {
            thumbnail = LoadedThumbnail(image: frame.image)
        } else {
            let frame = try await generator.image(at: .zero)
            thumbnail = LoadedThumbnail(image: frame.image)
        }
        if animated {
            var frames: [CGImage] = []
            for time in times.dropFirst() {
                if let frame = try? await generator.image(at: time) { frames.append(frame.image) }
            }
            thumbnail.additionalFrames = frames
        }
        return thumbnail
    }

    static func sampleTimes(_ duration: CMTime) -> [CMTime] {
        guard duration.isNumeric, duration > .zero else { return [] }
        return [1, 3, 5, 7, 9].map { CMTimeMultiplyByRatio(duration, multiplier: $0, divisor: 10) }
    }
}
