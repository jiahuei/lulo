import Foundation
import ImageIO

// CGImage is immutable and may be passed from the decoder to the main actor.
public struct LoadedThumbnail: @unchecked Sendable {
    public let image: CGImage
}

/// Coordinates cached gallery thumbnails and runs Image I/O decodes on a bounded concurrent worker pool.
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
    private var nextID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var inFlight: [InFlightKey: [InFlightWaiter]] = [:]
    // Blocking Image I/O runs on a dedicated concurrent queue instead of Swift's cooperative pool.
    private let workerQueue = DispatchQueue(
        label: "lulo.thumbnail.decode", qos: .userInitiated, attributes: .concurrent)
    private let onWait: (@Sendable () -> Void)?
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
        decode: @escaping @Sendable (URL) throws -> LoadedThumbnail
    ) {
        let cache = DecodedImageCache<LoadedThumbnail>(byteLimit: byteLimit, countLimit: countLimit)
        self.cache = cache
        self.byteLimit = cache.byteLimit
        self.countLimit = cache.countLimit
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
        self.onWait = onWait
        self.decode = decode
    }

    public func load(at url: URL, access: FileAccess, generation: Int = 0) async throws -> LoadedThumbnail {
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if generation > self.generation {
            cache.removeAll()
            self.generation = generation
        }
        var stamp = try FileStamp.validated(at: url)
        var key = InFlightKey(url: url, stamp: stamp, generation: generation)
        if self.generation == generation, let cached = cache.cachedValue(for: url, stamp: stamp) {
            return cached
        }
        if inFlight[key] != nil {
            return try await waitForInFlight(key: key)
        }
        let waited = try await acquireDecodeSlot()
        var holdsSlot = true
        defer { if holdsSlot { releaseDecodeSlot() } }
        try Task.checkCancellation()
        if waited {
            // Revalidate after queuing so a file edit or symlink retarget cannot cache under a stale stamp.
            stamp = try FileStamp.validated(at: url)
            key = InFlightKey(url: url, stamp: stamp, generation: generation)
            if self.generation == generation, let cached = cache.cachedValue(for: url, stamp: stamp) {
                return cached
            }
            if inFlight[key] != nil {
                holdsSlot = false
                releaseDecodeSlot()
                return try await waitForInFlight(key: key)
            }
        }
        inFlight[key] = []
        let result = await runDecode(at: url)
        let joiners = inFlight.removeValue(forKey: key) ?? []
        if case .success(let loaded) = result, self.generation == generation {
            cache.store(loaded, for: url, stamp: stamp, byteCost: loaded.image.bytesPerRow * loaded.image.height)
        }
        for waiter in joiners {
            waiter.continuation.resume(with: result)
        }
        // Keep a finished decode for a revisit even if its original cell scrolled out of view.
        try Task.checkCancellation()
        return try result.get()
    }

    private func acquireDecodeSlot() async throws -> Bool {
        try Task.checkCancellation()
        if activeDecodes < maxConcurrentDecodes {
            activeDecodes += 1
            return false
        }
        let id = nextID
        nextID &+= 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append((id, continuation))
                onWait?()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
        return true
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

    private func waitForInFlight(key: InFlightKey) async throws -> LoadedThumbnail {
        try Task.checkCancellation()
        let id = nextID
        nextID &+= 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                inFlight[key]?.append(InFlightWaiter(id: id, continuation: continuation))
                onWait?()
            }
        } onCancel: {
            Task { await self.cancelInFlightWaiter(key: key, id: id) }
        }
    }

    private func cancelInFlightWaiter(key: InFlightKey, id: UInt64) {
        guard var list = inFlight[key], let index = list.firstIndex(where: { $0.id == id }) else { return }
        let waiter = list.remove(at: index)
        inFlight[key] = list
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func runDecode(at url: URL) async -> Result<LoadedThumbnail, Error> {
        let decode = self.decode
        return await withCheckedContinuation { continuation in
            workerQueue.async {
                continuation.resume(returning: Result { try autoreleasepool { try decode(url) } })
            }
        }
    }

    private struct InFlightKey: Hashable {
        let url: URL
        let stamp: FileStamp
        let generation: Int
    }

    private struct InFlightWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<LoadedThumbnail, Error>
    }
}
