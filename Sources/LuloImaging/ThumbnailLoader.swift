import Foundation
import ImageIO
import LuloCore

// CGImage is immutable and may be passed from the decoder to the main actor.
public struct LoadedThumbnail: @unchecked Sendable {
    public let image: CGImage
    // nil means only the still was requested. An empty result needs no further retries until refresh.
    var additionalFrames: [CGImage]?
    public var frames: [CGImage] { [image] + (additionalFrames ?? []) }
}

/// Keeps gallery decoding serial and independent of full-resolution viewer loads.
public actor ThumbnailLoader {
    public let byteLimit: Int
    public let countLimit: Int
    public var cachedBytes: Int { cache.cachedBytes }
    private var cache: DecodedImageCache<LoadedThumbnail>
    private var generation: Int?
    private var movieTask: Task<LoadedThumbnail, Error>?
    private let decode: @Sendable (URL) throws -> LoadedThumbnail

    public init(byteLimit: Int = 3 * 1024 * 1024 * 1024, countLimit: Int = 50_000) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
        cache = DecodedImageCache(byteLimit: self.byteLimit, countLimit: self.countLimit)
        decode = { try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0)) }
    }

    // Matches ImageStore's deterministic decode-completion cancellation tests.
    init(byteLimit: Int, decode: @escaping @Sendable (URL) throws -> LoadedThumbnail) {
        self.byteLimit = max(0, byteLimit)
        countLimit = 50_000
        cache = DecodedImageCache(byteLimit: self.byteLimit, countLimit: self.countLimit)
        self.decode = decode
    }

    public func load(
        at url: URL, access: FileAccess, generation: Int = 0, animateMovie: Bool = false
    ) async throws -> LoadedThumbnail {
        // AVFoundation suspends during frame extraction. Keep the serial decode and cache
        // generation guarantees even when other requests enter the actor during that await.
        while let movieTask {
            _ = await movieTask.result
        }
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if self.generation != generation {
            cache.removeAll()
            self.generation = generation
        }
        let loaded: LoadedThumbnail
        if ImageFormat(url: url) == .mov {
            // Replace a cached still with a single entry accounting for all its frames.
            func needsFrames(_ value: LoadedThumbnail) -> Bool { animateMovie && value.additionalFrames == nil }
            let (cached, stamp) = try cache.lookup(at: url, replacingIf: needsFrames)
            if let cached, !needsFrames(cached) { return cached }
            let task = Task {
                defer { movieTask = nil }
                let thumbnail = try await MovieLoader.thumbnail(at: url, still: cached, animated: animateMovie)
                let cost = thumbnail.frames.reduce(0) { $0 + $1.bytesPerRow * $1.height }
                cache.insert(thumbnail, at: url, stamp: stamp, cost: cost)
                return thumbnail
            }
            movieTask = task
            loaded = try await task.value
        } else {
            loaded = try cache.load(
                at: url, decode: { try decode(url) }, byteCost: { $0.image.bytesPerRow * $0.image.height })
        }
        // Keep a finished decode for a revisit even if its original cell scrolled out of view.
        try Task.checkCancellation()
        return loaded
    }
}
