import Foundation
import ImageIO

// CGImage is immutable and may be passed from the decoder to the main actor.
public struct LoadedThumbnail: @unchecked Sendable {
    public let image: CGImage
}

/// Coordinates cached gallery thumbnails and runs Image I/O decodes on a bounded concurrent worker pool.
public actor ThumbnailLoader {
    public static var defaultMaxConcurrentDecodes: Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
    }

    public let byteLimit: Int
    public let countLimit: Int
    public let maxConcurrentDecodes: Int
    public var cachedBytes: Int { cache.cachedBytes }
    private var cache: DecodedImageCache<LoadedThumbnail>
    private var generation: Int?
    private var activeDecodes = 0
    private var nextWaiterID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    // Blocking Image I/O runs on a dedicated concurrent queue instead of Swift's cooperative pool.
    private let workerQueue = DispatchQueue(
        label: "lulo.thumbnail.decode", qos: .userInitiated, attributes: .concurrent)
    private let decode: @Sendable (URL) throws -> LoadedThumbnail

    public init(
        byteLimit: Int = 3 * 1024 * 1024 * 1024,
        countLimit: Int = 50_000,
        maxConcurrentDecodes: Int = ThumbnailLoader.defaultMaxConcurrentDecodes
    ) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
        cache = DecodedImageCache(byteLimit: self.byteLimit, countLimit: self.countLimit)
        decode = { try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0)) }
    }

    // Matches ImageStore's deterministic decode-completion and concurrency tests.
    init(
        byteLimit: Int,
        countLimit: Int = 50_000,
        maxConcurrentDecodes: Int = ThumbnailLoader.defaultMaxConcurrentDecodes,
        decode: @escaping @Sendable (URL) throws -> LoadedThumbnail
    ) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
        cache = DecodedImageCache(byteLimit: self.byteLimit, countLimit: self.countLimit)
        self.decode = decode
    }

    public func load(at url: URL, access: FileAccess, generation: Int = 0) async throws -> LoadedThumbnail {
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if self.generation.map({ generation > $0 }) ?? true {
            cache.removeAll()
            self.generation = generation
        }
        let stamp = try FileStamp.validated(at: url)
        if self.generation == generation, let cached = cache.cachedValue(for: url, stamp: stamp) {
            return cached
        }
        try await acquireDecodeSlot()
        defer { releaseDecodeSlot() }
        try Task.checkCancellation()
        if self.generation == generation, let cached = cache.cachedValue(for: url, stamp: stamp) {
            return cached
        }
        let loaded = try await decodeOffActor(at: url)
        // Skip caching if a newer refresh generation arrived while this decode was in flight.
        if self.generation == generation {
            cache.store(loaded, for: url, stamp: stamp, byteCost: loaded.image.bytesPerRow * loaded.image.height)
        }
        // Keep a finished decode for a revisit even if its original cell scrolled out of view.
        try Task.checkCancellation()
        return loaded
    }

    private func acquireDecodeSlot() async throws {
        try Task.checkCancellation()
        if activeDecodes < maxConcurrentDecodes {
            activeDecodes += 1
            return
        }
        let waiterID = nextWaiterID
        nextWaiterID &+= 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeDecodes < maxConcurrentDecodes {
                    activeDecodes += 1
                    continuation.resume()
                    return
                }
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseDecodeSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            activeDecodes -= 1
        }
    }

    private nonisolated func decodeOffActor(at url: URL) async throws -> LoadedThumbnail {
        let decode = self.decode
        let workerQueue = self.workerQueue
        return try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                do {
                    let loaded = try autoreleasepool { try decode(url) }
                    continuation.resume(returning: loaded)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
