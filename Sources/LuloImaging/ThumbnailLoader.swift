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

/// Decodes photos on a bounded worker pool and extracts movie frames one at a time.
public actor ThumbnailLoader {
    static var defaultMaxConcurrentDecodes: Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
    }

    public let byteLimit: Int
    public let countLimit: Int
    public var cachedBytes: Int { cache.cachedBytes }
    let maxConcurrentDecodes: Int
    private var cache: DecodedImageCache<LoadedThumbnail>
    private var generation = 0
    private var activeDecodes = 0
    private var activeKeys: Set<InFlightKey> = []
    private var nextID: UInt64 = 0
    private var waiters: [Waiter] = []
    // Blocking Image I/O runs on a dedicated concurrent queue instead of Swift's cooperative pool.
    private let workerQueue = DispatchQueue(
        label: "lulo.thumbnail.decode", qos: .userInitiated, attributes: .concurrent)
    private let onWait: (@Sendable () -> Void)?
    private let beforeDeliver: (@Sendable () -> Void)?
    private var movieTask: Task<LoadedThumbnail, Error>?
    private let decodeMovie: @Sendable (URL, LoadedThumbnail?, Bool) async throws -> LoadedThumbnail
    private let decode: @Sendable (URL) throws -> LoadedThumbnail

    public init(byteLimit: Int = 3 * 1024 * 1024 * 1024, countLimit: Int = 50_000) {
        self.init(byteLimit: byteLimit, countLimit: countLimit) {
            try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0))
        }
    }

    // Matches ImageStore's deterministic decode-completion and concurrency tests.
    init(
        byteLimit: Int = 3 * 1024 * 1024 * 1024,
        countLimit: Int = 50_000,
        maxConcurrentDecodes: Int = ThumbnailLoader.defaultMaxConcurrentDecodes,
        onWait: (@Sendable () -> Void)? = nil,
        beforeDeliver: (@Sendable () -> Void)? = nil,
        decodeMovie: @escaping @Sendable (URL, LoadedThumbnail?, Bool) async throws -> LoadedThumbnail = MovieLoader
            .thumbnail,
        decode: @escaping @Sendable (URL) throws -> LoadedThumbnail
    ) {
        let cache = DecodedImageCache<LoadedThumbnail>(byteLimit: byteLimit, countLimit: countLimit)
        self.cache = cache
        self.byteLimit = cache.byteLimit
        self.countLimit = cache.countLimit
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
        self.onWait = onWait
        self.beforeDeliver = beforeDeliver
        self.decodeMovie = decodeMovie
        self.decode = decode
    }

    public func load(
        at url: URL, access: FileAccess, generation: Int = 0, animateMovie: Bool = false
    ) async throws -> LoadedThumbnail {
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if generation > self.generation {
            cache.removeAll()
            self.generation = generation
        }
        if MediaFormat.isMovie(url) {
            return try await loadMovie(at: url, generation: generation, animated: animateMovie)
        }
        var holdsSlot = false
        defer { if holdsSlot { releaseDecodeSlot() } }
        while true {
            try Task.checkCancellation()
            let stamp = try FileStamp.validated(at: url)
            let key = InFlightKey(url: url, stamp: stamp, generation: generation)
            if self.generation == generation, let cached = cache.cachedValue(for: url, stamp: stamp) {
                return cached
            }
            if activeKeys.contains(key) || (!holdsSlot && activeDecodes >= maxConcurrentDecodes) {
                if holdsSlot {
                    holdsSlot = false
                    releaseDecodeSlot()
                }
                switch try await wait(for: key) {
                case .slot:
                    holdsSlot = true
                    continue
                case .completed(let result):
                    try Task.checkCancellation()
                    return try result.get()
                }
            }
            if !holdsSlot {
                activeDecodes += 1
                holdsSlot = true
            }
            activeKeys.insert(key)
            let result = await runDecode(at: url)
            activeKeys.remove(key)
            if case .success(let loaded) = result, self.generation == generation {
                cache.store(loaded, for: url, stamp: stamp, byteCost: loaded.byteCost)
            }
            beforeDeliver?()
            deliver(result, for: key)
            // Keep a finished decode for a revisit even if its original cell scrolled out of view.
            try Task.checkCancellation()
            return try result.get()
        }
    }

    private func loadMovie(at url: URL, generation: Int, animated: Bool) async throws -> LoadedThumbnail {
        // Serialize frame extraction without occupying any of the Image I/O workers.
        while let movieTask {
            try Task.checkCancellation()
            _ = await movieTask.result
        }
        try Task.checkCancellation()
        let stamp = try FileStamp.validated(at: url)
        let cached = self.generation == generation ? cache.cachedValue(for: url, stamp: stamp) : nil
        if let cached, !animated || cached.additionalFrames != nil { return cached }
        let task = Task {
            defer { movieTask = nil }
            let thumbnail = try await decodeMovie(url, cached, animated)
            // A refresh can advance the cache generation while a movie is being decoded.
            if self.generation == generation {
                cache.store(thumbnail, for: url, stamp: stamp, byteCost: thumbnail.byteCost)
            }
            return thumbnail
        }
        movieTask = task
        let loaded = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return loaded
    }

    private func wait(for key: InFlightKey) async throws -> WaitOutcome {
        try Task.checkCancellation()
        let id = nextID
        nextID &+= 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, key: key, continuation: continuation))
                onWait?()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func deliver(_ result: Result<LoadedThumbnail, Error>, for key: InFlightKey) {
        guard !waiters.isEmpty else { return }
        var remaining: [Waiter] = []
        remaining.reserveCapacity(waiters.count)
        for waiter in waiters {
            if waiter.key == key {
                waiter.continuation.resume(returning: .completed(result))
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    private func releaseDecodeSlot() {
        if let index = waiters.firstIndex(where: { !activeKeys.contains($0.key) }) {
            let next = waiters.remove(at: index)
            next.continuation.resume(returning: .slot)
        } else {
            activeDecodes -= 1
        }
    }

    private func runDecode(at url: URL) async -> Result<LoadedThumbnail, Error> {
        let decode = self.decode
        return await withCheckedContinuation { continuation in
            workerQueue.async {
                continuation.resume(returning: Result { try autoreleasepool { try decode(url) } })
            }
        }
    }

    private enum WaitOutcome: Sendable {
        case slot
        case completed(Result<LoadedThumbnail, Error>)
    }

    private struct InFlightKey: Hashable {
        let url: URL
        let stamp: FileStamp
        let generation: Int
    }

    private struct Waiter {
        let id: UInt64
        let key: InFlightKey
        let continuation: CheckedContinuation<WaitOutcome, Error>
    }
}
