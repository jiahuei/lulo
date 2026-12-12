import Foundation
import ImageIO
import LuloCore

// CGImage is immutable and may be passed from the decoder to the main actor.
public struct LoadedThumbnail: @unchecked Sendable {
    public let image: CGImage
    // nil means only the still was requested. An empty result needs no further retries until refresh.
    var additionalFrames: [CGImage]?
    public var frames: [CGImage] { [image] + (additionalFrames ?? []) }
    var byteCost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

/// Serializes still images and movies separately, independent of full-resolution viewer loads.
public actor ThumbnailLoader {
    public let byteLimit: Int
    public let countLimit: Int
    public var cachedBytes: Int { cache.cachedBytes }
    private var cache: DecodedImageCache<LoadedThumbnail>
    private var generation: Int?
    private var movieTask: Task<LoadedThumbnail, Error>?
    private let decodeMovie: @Sendable (URL, LoadedThumbnail?, Bool) async throws -> LoadedThumbnail
    private let decode: @Sendable (URL) throws -> LoadedThumbnail

    public init(byteLimit: Int = 3 * 1024 * 1024 * 1024, countLimit: Int = 50_000) {
        self.init(byteLimit: byteLimit, countLimit: countLimit) {
            try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0))
        }
    }

    // Tests can suspend extraction at a deterministic cancellation boundary.
    init(
        byteLimit: Int, countLimit: Int = 50_000,
        decodeMovie: @escaping @Sendable (URL, LoadedThumbnail?, Bool) async throws -> LoadedThumbnail = MovieLoader
            .thumbnail,
        decode: @escaping @Sendable (URL) throws -> LoadedThumbnail
    ) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
        cache = DecodedImageCache(byteLimit: self.byteLimit, countLimit: self.countLimit)
        self.decodeMovie = decodeMovie
        self.decode = decode
    }

    public func load(
        at url: URL, access: FileAccess, generation: Int = 0, animateMovie: Bool = false
    ) async throws -> LoadedThumbnail {
        let isMovie = MediaFormat(url: url)?.isMovie == true
        // Bound AVFoundation to one extraction, allowing image requests during its suspension points.
        while isMovie, let movieTask {
            try Task.checkCancellation()
            _ = await movieTask.result
        }
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if self.generation != generation {
            cache.removeAll()
            self.generation = generation
        }
        let loaded: LoadedThumbnail
        if isMovie {
            let (cached, stamp) = try cache.lookup(at: url)
            if let cached, !animateMovie || cached.additionalFrames != nil { return cached }
            let task = Task {
                defer { movieTask = nil }
                let thumbnail = try await decodeMovie(url, cached, animateMovie)
                // A refresh can advance the cache generation while a movie is being decoded.
                if self.generation == generation {
                    cache.insert(thumbnail, at: url, stamp: stamp, cost: thumbnail.byteCost)
                }
                return thumbnail
            }
            movieTask = task
            loaded = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } else {
            loaded = try cache.load(at: url, decode: { try decode(url) }, byteCost: { $0.byteCost })
        }
        // Keep a finished decode for a revisit even if its original cell scrolled out of view.
        try Task.checkCancellation()
        return loaded
    }
}
