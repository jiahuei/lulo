import Foundation
import ImageIO
import LuloCore

// CGImage is immutable and may be passed from the decoder to the main actor.
public struct LoadedThumbnail: @unchecked Sendable {
    static let maximumPixelSize = 320
    public let image: CGImage
    // nil means only the still was requested. An empty result needs no further retries until refresh.
    var additionalFrames: [CGImage]?
    public var frames: [CGImage] { [image] + (additionalFrames ?? []) }
    var byteCost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

/// Shares a bounded set of decode slots between Image I/O and AVFoundation.
public actor ThumbnailLoader {
    typealias MovieDecoder = @Sendable (URL, LoadedThumbnail?, MovieLoader.Preview) async throws -> LoadedThumbnail

    static var defaultMaxConcurrentDecodes: Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
    }

    public let byteLimit: Int
    public let countLimit: Int
    public var cachedBytes: Int { cache.cachedBytes }
    let maxConcurrentDecodes: Int
    private var cache: DecodedImageCache<LoadedThumbnail>
    private var prefetchFolder: URL?
    private var evicted: [URL: FileStamp] = [:]
    private var generation = 0
    private var active: [FileVersion: Kind] = [:]
    private var nextID: UInt64 = 0
    private var waiters: [Waiter] = []
    // Blocking Image I/O runs on a dedicated concurrent queue instead of Swift's cooperative pool.
    private let workerQueue = DispatchQueue(
        label: "lulo.thumbnail.decode", qos: .userInitiated, attributes: .concurrent)
    private let onWait: (@Sendable () -> Void)?
    private let beforeDeliver: (@Sendable () -> Void)?
    private let decodeMovie: MovieDecoder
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
        decodeMovie: @escaping MovieDecoder = MovieLoader.thumbnail,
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
        try await load(
            at: url, access: access, generation: generation, priority: animateMovie ? .animation : .visible)
    }

    /// Keep only one background request outstanding so scrolling can use the rest of the pool.
    /// When the order changes, supply the whole listing in its new order, including filtered files.
    public func prefetch(
        _ entries: [MediaEntry], folderAccess: FileAccess, fileAccess: FileAccess?, generation: Int,
        updatedOrder: @Sendable () async -> [MediaEntry]? = { nil }
    ) async {
        guard !Task.isCancelled, generation >= self.generation else { return }
        if prefetchFolder != folderAccess.url {
            prefetchFolder = folderAccess.url
            evicted.removeAll()
        } else if !evicted.isEmpty {
            // Drop records for files that have since moved or disappeared.
            let listed = Set(entries.lazy.map(\.url))
            evicted = evicted.filter { listed.contains($0.key) }
        }
        var pending = entries[...]
        while !pending.isEmpty {
            // Let visible requests run between consecutive cache hits.
            await Task.yield()
            // Reorder only the unvisited suffix. Restarting the pass would retry failed thumbnails
            // and revalidate every cached or evicted file that we already checked.
            let replacement = await updatedOrder()
            guard !Task.isCancelled, generation >= self.generation, prefetchFolder == folderAccess.url else { return }
            if let replacement {
                let remaining = Set(pending.lazy.map(\.url))
                pending = replacement.filter { remaining.contains($0.url) }[...]
            }
            guard let entry = pending.popFirst() else { return }
            // A repeat scan of an oversized folder would otherwise evict every remaining hit in turn.
            if generation == self.generation, let stamp = evicted[entry.url],
                (try? FileStamp.validated(at: entry.url)) == stamp
            {
                continue
            }
            let access = fileAccess.flatMap { $0.url == entry.url ? $0 : nil } ?? folderAccess
            // An unreadable file should only report an error when its tile or poster is shown.
            _ = try? await load(at: entry.url, access: access, generation: generation, priority: .prefetch)
        }
    }

    private func load(
        at url: URL, access: FileAccess, generation: Int, priority: Priority
    ) async throws -> LoadedThumbnail {
        try Task.checkCancellation()
        defer { withExtendedLifetime(access) {} }
        if generation > self.generation {
            cache.removeAll()
            evicted.removeAll()
            self.generation = generation
        }
        let kind: Kind = MediaFormat.isMovie(url) ? .movie(priority == .animation ? .animation : .poster) : .photo
        var slot: FileVersion?
        defer { if let slot { release(slot) } }
        while true {
            try Task.checkCancellation()
            let stamp = try FileStamp.validated(at: url)
            let file = FileVersion(url: url, stamp: stamp, generation: generation)
            let cached =
                self.generation == generation
                ? cache.cachedValue(for: url, stamp: stamp, promote: priority != .prefetch) : nil
            if let cached, kind != .movie(.animation) || cached.additionalFrames != nil { return cached }

            // A file may have changed while queued. Only use a reservation for the version it covered.
            if let reserved = slot, reserved != file {
                slot = nil
                release(reserved)
            }
            if slot == nil {
                if !canStart(file, kind: kind) {
                    switch try await wait(for: file, kind: kind, priority: priority) {
                    case .slot:
                        slot = file
                        continue
                    case .completed(let result):
                        try Task.checkCancellation()
                        return try result.get()
                    }
                }
                active[file] = kind
                slot = file
            }
            let result: Result<LoadedThumbnail, Error>
            switch kind {
            case .photo:
                result = await runDecode(at: url)
            case .movie(let preview):
                do {
                    result = .success(try await decodeMovie(url, cached, preview))
                } catch {
                    // A departing tile can cancel extraction. Other callers still need a chance to load this file.
                    try Task.checkCancellation()
                    result = .failure(error)
                }
            }
            if case .success(let loaded) = result, self.generation == generation {
                evicted[url] = nil
                cache.store(loaded, for: url, stamp: stamp, byteCost: loaded.byteCost) { url, stamp in
                    if url.deletingLastPathComponent().path == prefetchFolder?.path { evicted[url] = stamp }
                }
            }
            beforeDeliver?()
            deliver(result, for: file, kind: kind)
            // Keep a finished decode for a revisit even if its original cell scrolled out of view.
            try Task.checkCancellation()
            return try result.get()
        }
    }

    private func canStart(_ file: FileVersion, kind: Kind) -> Bool {
        // A poster and animation for the same file must never race to replace each other in the cache.
        guard active[file] == nil, active.count < maxConcurrentDecodes else { return false }
        if kind == .photo { return true }
        // Reserve photo capacity whenever the pool has more than one slot.
        return active.values.count { $0 != .photo } < max(1, maxConcurrentDecodes - 1)
    }

    private func wait(for file: FileVersion, kind: Kind, priority: Priority) async throws -> WaitOutcome {
        try Task.checkCancellation()
        let id = nextID
        nextID &+= 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: id, file: file, kind: kind, priority: priority, continuation: continuation)
                // Preserve arrival order within each priority, including when a prefetched file comes into view.
                let index = waiters.firstIndex { $0.priority.rawValue > priority.rawValue } ?? waiters.endIndex
                waiters.insert(waiter, at: index)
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

    private func deliver(_ result: Result<LoadedThumbnail, Error>, for file: FileVersion, kind: Kind) {
        guard !waiters.isEmpty else { return }
        var remaining: [Waiter] = []
        remaining.reserveCapacity(waiters.count)
        // A completed animation also provides the poster, even when it exceeds the cache budget.
        let includesPoster = kind == .movie(.animation) && (try? result.get()) != nil
        for waiter in waiters {
            if waiter.file == file && (waiter.kind == kind || (includesPoster && waiter.kind == .movie(.poster))) {
                waiter.continuation.resume(returning: .completed(result))
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    private func release(_ file: FileVersion) {
        active[file] = nil
        // Reserve the slot before resuming the waiter so a later arrival cannot take it.
        if let index = waiters.firstIndex(where: { canStart($0.file, kind: $0.kind) }) {
            let next = waiters.remove(at: index)
            active[next.file] = next.kind
            next.continuation.resume(returning: .slot)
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

    private enum Kind: Equatable {
        case photo
        case movie(MovieLoader.Preview)
    }

    private enum Priority: Int {
        case visible, animation, prefetch
    }

    private struct FileVersion: Hashable {
        let url: URL
        let stamp: FileStamp
        let generation: Int
    }

    private struct Waiter {
        let id: UInt64
        let file: FileVersion
        let kind: Kind
        let priority: Priority
        let continuation: CheckedContinuation<WaitOutcome, Error>
    }
}
