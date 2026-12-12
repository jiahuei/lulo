import AVFoundation
import Foundation

public enum MovieLoader {
    public static func asset(at url: URL) throws -> AVURLAsset {
        guard url.isFileURL else { throw ImageLoadError.unsupported }
        // A QuickTime reference movie can point to files or servers outside the user's grant.
        return AVURLAsset(
            url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    static func thumbnail(at url: URL) async throws -> LoadedThumbnail {
        let generator = AVAssetImageGenerator(asset: try asset(at: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        let frame = try await generator.image(at: .zero)
        return LoadedThumbnail(image: frame.image)
    }
}
