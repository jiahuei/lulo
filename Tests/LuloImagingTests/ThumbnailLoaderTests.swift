import Foundation
import ImageIO
import LuloCore
import Testing

@testable import LuloImaging

private final class DecodeGate: @unchecked Sendable {
    let starts: AsyncStream<URL>
    private let startsContinuation: AsyncStream<URL>.Continuation
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var active = 0
    private var peak = 0
    private var urls: [URL] = []

    init() {
        (starts, startsContinuation) = AsyncStream.makeStream()
    }

    var activeCount: Int { lock.withLock { active } }
    var peakCount: Int { lock.withLock { peak } }
    var decodedURLs: [URL] { lock.withLock { urls } }

    func enter(_ url: URL, shouldWait: (Int) -> Bool = { _ in true }) {
        let index = lock.withLock {
            active += 1
            peak = max(peak, active)
            urls.append(url)
            return urls.count
        }
        startsContinuation.yield(url)
        if shouldWait(index) { _ = semaphore.wait(timeout: .now() + .seconds(5)) }
        lock.withLock { active -= 1 }
    }

    func release(_ count: Int = 1) {
        for _ in 0..<count { semaphore.signal() }
    }
}

private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    func set(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { self.action = action }
    }

    func cancel() {
        lock.withLock { action }?()
    }
}

/// Ensures thumbnails have independent 3 GiB / 50,000-image defaults and reuse decoded pixels.
@Test
func thumbnailCacheDefaultsAndReuse() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    #expect(await loader.byteLimit == 3 * 1024 * 1024 * 1024)
    #expect(await loader.countLimit == 50_000)
    var originals: [(URL, LoadedThumbnail)] = []
    for index in 0..<12 {
        let url = folder.appendingPathComponent("image\(index).png")
        try fixture(at: url)
        originals.append((url, try await loader.load(at: url, access: access)))
    }
    for (url, original) in originals {
        let reused = try await loader.load(at: url, access: access)
        #expect(reused.image === original.image)
    }
    let expectedBytes = originals.reduce(0) { $0 + $1.1.image.bytesPerRow * $1.1.image.height }
    #expect(await loader.cachedBytes == expectedBytes)
}

/// Ensures thumbnail byte eviction honors recency and oversized entries are returned without being cached.
@Test
func thumbnailCacheBudgetAndEviction() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let urls = ["a.png", "b.png", "c.png"].map { folder.appendingPathComponent($0) }
    for url in urls { try fixture(at: url) }
    let decoded = try ImageLoader.thumbnail(at: urls[0])
    let cost = decoded.bytesPerRow * decoded.height
    let loader = ThumbnailLoader(byteLimit: cost * 2)
    let access = FileAccess(url: folder)
    let first = try await loader.load(at: urls[0], access: access)
    let second = try await loader.load(at: urls[1], access: access)
    _ = try await loader.load(at: urls[0], access: access)
    _ = try await loader.load(at: urls[2], access: access)
    #expect(await loader.cachedBytes == cost * 2)
    let retained = try await loader.load(at: urls[0], access: access)
    #expect(retained.image === first.image)
    let evicted = try await loader.load(at: urls[1], access: access)
    #expect(evicted.image !== second.image)
    #expect(await loader.cachedBytes == cost * 2)
    for limit in [0, cost - 1] {
        let uncached = ThumbnailLoader(byteLimit: limit)
        let original = try await uncached.load(at: urls[0], access: access)
        let again = try await uncached.load(at: urls[0], access: access)
        #expect(original.image !== again.image)
        #expect(await uncached.cachedBytes == 0)
    }
}

/// Ensures changed, deleted, or corrupt files cannot return stale thumbnails and can recover after replacement.
@Test
func thumbnailCacheInvalidation() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    let original = try await loader.load(at: url, access: access)
    try fixture(at: url, orientation: 6)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
    let modified = try await loader.load(at: url, access: access)
    #expect(modified.image !== original.image)
    #expect(modified.image.width == 8 && modified.image.height == 12)
    #expect(await loader.cachedBytes == modified.image.bytesPerRow * modified.image.height)
    try FileManager.default.removeItem(at: url)
    await #expect(throws: MediaLoadError.self) { try await loader.load(at: url, access: access) }
    try Data().write(to: url)
    await #expect(throws: MediaLoadError.self) { try await loader.load(at: url, access: access) }
    #expect(await loader.cachedBytes == 0)
    try fixture(at: url)
    let recovered = try await loader.load(at: url, access: access)
    #expect(recovered.image.width == 12 && recovered.image.height == 8)
}

/// Ensures a completed thumbnail remains reusable after its requesting cell cancels, without retaining its grant.
@Test
@MainActor
func cancelledThumbnailDecodeIsReusable() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let loaded = try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    let gate = DecodeGate()
    let loader = ThumbnailLoader(byteLimit: 1024 * 1024) { url in
        gate.enter(url) { $0 == 1 }
        return loaded
    }
    weak var grant: FileAccess?
    let request = Task {
        let access = FileAccess(url: folder)
        grant = access
        return try await loader.load(at: url, access: access)
    }
    var starts = gate.starts.makeAsyncIterator()
    _ = await starts.next()
    request.cancel()
    gate.release()
    await #expect(throws: CancellationError.self) { try await request.value }
    #expect(grant == nil)
    let reused = try await loader.load(at: url, access: FileAccess(url: folder))
    #expect(reused.image === loaded.image)
    #expect(gate.decodedURLs == [url])
}

/// Ensures manual refresh discards cached pixels even when file size and modification time are unchanged.
@Test
func thumbnailRefreshGeneration() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    let original = try await loader.load(at: url, access: access, generation: 0)
    let refreshed = try await loader.load(at: url, access: access, generation: 1)
    #expect(refreshed.image !== original.image)
    let reused = try await loader.load(at: url, access: access, generation: 1)
    #expect(reused.image === refreshed.image)
    #expect(await loader.cachedBytes == refreshed.image.bytesPerRow * refreshed.image.height)
}

/// Ensures cancelled work from before refresh cannot discard the refreshed thumbnail cache.
@Test
func cancelledThumbnailPreservesRefresh() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    let refreshed = try await loader.load(at: url, access: access, generation: 1)
    let gate = AsyncStream<Void>.makeStream()
    let obsolete = Task {
        for await _ in gate.stream { break }
        return try await loader.load(at: url, access: access, generation: 0)
    }
    obsolete.cancel()
    gate.continuation.finish()
    await #expect(throws: CancellationError.self) { try await obsolete.value }
    let retained = try await loader.load(at: url, access: access, generation: 1)
    #expect(retained.image === refreshed.image)
}

/// Ensures thumbnail count eviction honors recency independently of bytes, and zero disables retention.
@Test
func thumbnailCountLimit() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let urls = ["a.png", "b.png", "c.png"].map { folder.appendingPathComponent($0) }
    for url in urls { try fixture(at: url) }
    let loader = ThumbnailLoader(countLimit: 2)
    let access = FileAccess(url: folder)
    let first = try await loader.load(at: urls[0], access: access)
    let second = try await loader.load(at: urls[1], access: access)
    _ = try await loader.load(at: urls[0], access: access)
    _ = try await loader.load(at: urls[2], access: access)
    let retained = try await loader.load(at: urls[0], access: access)
    #expect(retained.image === first.image)
    let evicted = try await loader.load(at: urls[1], access: access)
    #expect(evicted.image !== second.image)
    #expect(await loader.cachedBytes == 2 * first.image.bytesPerRow * first.image.height)
    let uncached = ThumbnailLoader(countLimit: 0)
    _ = try await uncached.load(at: urls[0], access: access)
    #expect(await uncached.cachedBytes == 0)
    let uncachedFull = ImageStore(countLimit: 0)
    _ = try await uncachedFull.load(at: urls[0], generation: 1)
    #expect(await uncachedFull.cachedBytes == 0)
}

/// Ensures thumbnail decoding runs concurrently off the actor while respecting maxConcurrentDecodes.
@Test
func thumbnailParallelDecodingAndConcurrencyLimit() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let urls = (0..<4).map { folder.appendingPathComponent("image\($0).png") }
    for url in urls { try fixture(at: url) }
    let gate = DecodeGate()
    let loader = ThumbnailLoader(byteLimit: 1024 * 1024, maxConcurrentDecodes: 2) { url in
        gate.enter(url)
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    let tasks = urls.map { url in
        Task { try await loader.load(at: url, access: access) }
    }
    _ = await starts.next()
    _ = await starts.next()
    #expect(gate.activeCount == 2)
    #expect(gate.peakCount == 2)
    gate.release(1)
    _ = await starts.next()
    #expect(gate.peakCount == 2)
    gate.release(3)
    for task in tasks {
        let loaded = try await task.value
        #expect(loaded.image.width == 12)
    }
    #expect(gate.peakCount == 2)
    #expect(gate.activeCount == 0)
}

/// Ensures a thumbnail request cancelled while waiting for a worker slot skips decoding and releases its grant.
@Test
@MainActor
func cancelledQueuedThumbnailSkipsDecode() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let urls = ["a.png", "b.png"].map { folder.appendingPathComponent($0) }
    for url in urls { try fixture(at: url) }
    let gate = DecodeGate()
    let queuedSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 1,
        onWait: { queuedSignal.continuation.yield() },
        decode: { url in
            gate.enter(url)
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    var starts = gate.starts.makeAsyncIterator()
    var queuedEvents = queuedSignal.stream.makeAsyncIterator()
    let first = Task { try await loader.load(at: urls[0], access: FileAccess(url: folder)) }
    _ = await starts.next()
    weak var queuedGrant: FileAccess?
    let queued = Task {
        let access = FileAccess(url: folder)
        queuedGrant = access
        return try await loader.load(at: urls[1], access: access)
    }
    _ = await queuedEvents.next()
    #expect(queuedGrant != nil)
    queued.cancel()
    await #expect(throws: CancellationError.self) { try await queued.value }
    #expect(queuedGrant == nil)
    #expect(gate.decodedURLs == [urls[0]])
    gate.release()
    _ = try await first.value
}

/// Ensures an in-flight thumbnail decode from a previous generation cannot overwrite a refreshed cache.
@Test
func inFlightDecodeBeforeRefreshDoesNotPolluteNewGeneration() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let gate = DecodeGate()
    let loader = ThumbnailLoader(byteLimit: 1024 * 1024, maxConcurrentDecodes: 2) { url in
        gate.enter(url) { $0 == 1 }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    let stale = Task { try await loader.load(at: url, access: access, generation: 0) }
    _ = await starts.next()
    let refreshed = try await loader.load(at: url, access: access, generation: 1)
    gate.release()
    let staleResult = try await stale.value
    #expect(staleResult.image !== refreshed.image)
    let reused = try await loader.load(at: url, access: access, generation: 1)
    #expect(reused.image === refreshed.image)
}

/// Ensures concurrent requests for the same thumbnail coalesce onto one decode even when callers cancel.
@Test
func inFlightThumbnailCoalescing() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let gate = DecodeGate()
    let waitSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 2,
        onWait: { waitSignal.continuation.yield() },
        decode: { url in
            gate.enter(url) { $0 == 1 }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    var waitEvents = waitSignal.stream.makeAsyncIterator()
    let first = Task { try await loader.load(at: url, access: access) }
    _ = await starts.next()
    let second = Task { try await loader.load(at: url, access: access) }
    let third = Task { try await loader.load(at: url, access: access) }
    _ = await waitEvents.next()
    _ = await waitEvents.next()
    first.cancel()
    third.cancel()
    await #expect(throws: CancellationError.self) { try await third.value }
    gate.release()
    await #expect(throws: CancellationError.self) { try await first.value }
    let joined = try await second.value
    #expect(gate.decodedURLs == [url])
    #expect(gate.peakCount == 1)
    let reused = try await loader.load(at: url, access: access)
    #expect(reused.image === joined.image)
    #expect(gate.decodedURLs == [url])
}

/// Ensures a queued request revalidates file identity after waiting so target changes never cache stale pixels.
@Test
func queuedThumbnailRevalidatesAfterFileChange() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let blocker = folder.appendingPathComponent("blocker.png")
    let targetA = folder.appendingPathComponent("a.png")
    let targetB = folder.appendingPathComponent("b.png")
    let link = folder.appendingPathComponent("link.png")
    try fixture(at: blocker)
    try fixture(at: targetA, orientation: 1)
    try fixture(at: targetB, orientation: 6)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetA)
    let gate = DecodeGate()
    let queuedSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 1,
        onWait: { queuedSignal.continuation.yield() },
        decode: { url in
            gate.enter(url) { $0 == 1 }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    var queuedEvents = queuedSignal.stream.makeAsyncIterator()
    let first = Task { try await loader.load(at: blocker, access: access) }
    _ = await starts.next()
    let queued = Task { try await loader.load(at: link, access: access) }
    _ = await queuedEvents.next()
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetB)
    gate.release()
    _ = try await first.value
    let loadedB = try await queued.value
    #expect(loadedB.image.width == 8 && loadedB.image.height == 12)
    let reusedB = try await loader.load(at: link, access: access)
    #expect(reusedB.image === loadedB.image)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetA)
    let loadedA = try await loader.load(at: link, access: access)
    #expect(loadedA.image.width == 12 && loadedA.image.height == 8)
    #expect(loadedA.image !== loadedB.image)
}

/// Ensures an uncancelled request from an older generation cannot clear or overwrite a refreshed cache.
@Test
func staleGenerationDoesNotDiscardRefreshedCache() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    let refreshed = try await loader.load(at: url, access: access, generation: 1)
    let stale = try await loader.load(at: url, access: access, generation: 0)
    #expect(stale.image !== refreshed.image)
    let retained = try await loader.load(at: url, access: access, generation: 1)
    #expect(retained.image === refreshed.image)
}

/// Ensures a matching request queued behind full capacity receives the completed image without another slot.
@Test
func queuedMatchingThumbnailSharesSuccess() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let blocker = folder.appendingPathComponent("blocker.png")
    let x = folder.appendingPathComponent("x.png")
    let y = folder.appendingPathComponent("y.png")
    for url in [blocker, x, y] { try fixture(at: url) }

    let gate = DecodeGate()
    defer { gate.release(10) }
    let waitSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 1,
        onWait: { waitSignal.continuation.yield() },
        decode: { url in
            gate.enter(url)
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    var waitEvents = waitSignal.stream.makeAsyncIterator()

    let blockTask = Task { try await loader.load(at: blocker, access: access) }
    _ = await starts.next()
    let tileX = Task { try await loader.load(at: x, access: access) }
    _ = await waitEvents.next()
    let tileY = Task { try await loader.load(at: y, access: access) }
    _ = await waitEvents.next()
    let posterX = Task { try await loader.load(at: x, access: access) }
    _ = await waitEvents.next()

    gate.release()
    _ = try await blockTask.value
    #expect(await starts.next() == x)
    gate.release()
    #expect(await starts.next() == y)
    let loadedTileX = try await tileX.value
    let loadedPosterX = try await posterX.value
    #expect(loadedPosterX.image === loadedTileX.image)
    #expect(gate.decodedURLs.filter { $0 == x }.count == 1)
    gate.release()
    _ = try await tileY.value
}

/// Ensures queued requests for the same corrupt file share one decode failure instead of decoding twice.
@Test
func queuedMatchingCorruptThumbnailSharesFailure() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let blocker = folder.appendingPathComponent("blocker.png")
    let corrupt = folder.appendingPathComponent("corrupt.png")
    try fixture(at: blocker)
    try Data().write(to: corrupt)

    let gate = DecodeGate()
    defer { gate.release(10) }
    let waitSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 1,
        onWait: { waitSignal.continuation.yield() },
        decode: { url in
            gate.enter(url)
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    var waitEvents = waitSignal.stream.makeAsyncIterator()

    let blockTask = Task { try await loader.load(at: blocker, access: access) }
    _ = await starts.next()
    let corrupt1 = Task { try await loader.load(at: corrupt, access: access) }
    _ = await waitEvents.next()
    let corrupt2 = Task { try await loader.load(at: corrupt, access: access) }
    _ = await waitEvents.next()

    gate.release()
    _ = try await blockTask.value
    #expect(await starts.next() == corrupt)
    gate.release()
    await #expect(throws: MediaLoadError.self) { try await corrupt1.value }
    await #expect(throws: MediaLoadError.self) { try await corrupt2.value }
    #expect(gate.decodedURLs.filter { $0 == corrupt }.count == 1)
}

/// Ensures a joined caller cancelled right before shared delivery throws CancellationError while others succeed.
@Test
func cancelledJoinedThumbnailThrowsOnConcurrentCompletion() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url)
    let gate = DecodeGate()
    defer { gate.release(10) }
    let cancelBox = CancelBox()
    let waitSignal = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 1024 * 1024, maxConcurrentDecodes: 2,
        onWait: { waitSignal.continuation.yield() },
        beforeDeliver: { cancelBox.cancel() },
        decode: { url in
            gate.enter(url) { $0 == 1 }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    var waitEvents = waitSignal.stream.makeAsyncIterator()
    let first = Task { try await loader.load(at: url, access: access) }
    _ = await starts.next()
    let second = Task { try await loader.load(at: url, access: access) }
    let cancelled = Task { try await loader.load(at: url, access: access) }
    _ = await waitEvents.next()
    _ = await waitEvents.next()
    cancelBox.set { cancelled.cancel() }
    gate.release()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let loadedFirst = try await first.value
    let loadedSecond = try await second.value
    #expect(loadedSecond.image === loadedFirst.image)
    #expect(gate.decodedURLs == [url])
}

/// Ensures a slower decode of an older file version cannot evict a newer cached version in the same generation.
@Test
func staleFileVersionDecodeDoesNotEvictNewerCachedVersion() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("image.png")
    try fixture(at: url, orientation: 1)
    let gate = DecodeGate()
    let loader = ThumbnailLoader(byteLimit: 1024 * 1024, maxConcurrentDecodes: 2) { url in
        gate.enter(url) { $0 == 1 }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let access = FileAccess(url: folder)
    var starts = gate.starts.makeAsyncIterator()
    let oldDecode = Task { try await loader.load(at: url, access: access) }
    _ = await starts.next()
    oldDecode.cancel()
    try fixture(at: url, orientation: 6)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
    let newer = try await loader.load(at: url, access: access)
    #expect(newer.image.width == 8 && newer.image.height == 12)
    gate.release()
    await #expect(throws: CancellationError.self) { try await oldDecode.value }
    let reused = try await loader.load(at: url, access: access)
    #expect(reused.image === newer.image)
    #expect(gate.decodedURLs.count == 2)
}

private enum DecodeEvent: Equatable {
    case queued
    case started(URL)
    case animation(URL)
}

/// Ensures movies use at most three of four slots, photos can pass a waiting movie, and total work stays bounded.
@Test
func mixedThumbnailConcurrencyLimit() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movies = (0..<4).map { folder.appendingPathComponent("\($0).mov") }
    for movie in movies { try Data().write(to: movie) }
    let photos = ["a.png", "b.png"].map { folder.appendingPathComponent($0) }
    for photo in photos { try fixture(at: photo) }
    let poster = try LoadedThumbnail(image: ImageLoader.thumbnail(at: photos[0]))
    let events = AsyncStream<DecodeEvent>.makeStream()
    var next = events.stream.makeAsyncIterator()
    let finishMovies = AsyncStream<Void>.makeStream()
    let photoGate = DecodeGate()
    defer {
        finishMovies.continuation.finish()
        photoGate.release(2)
    }
    let loader = ThumbnailLoader(
        maxConcurrentDecodes: 4, onWait: { events.continuation.yield(.queued) },
        decodeMovie: { url, _, _ in
            events.continuation.yield(.started(url))
            for await _ in finishMovies.stream { break }
            return poster
        },
        decode: { url in
            events.continuation.yield(.started(url))
            photoGate.enter(url)
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    var requests: [Task<LoadedThumbnail, Error>] = []
    for movie in movies.prefix(3) {
        requests.append(Task { try await loader.load(at: movie, access: access) })
        try #require(await next.next() == .started(movie))
    }
    let waitingMovie = Task { try await loader.load(at: movies[3], access: access) }
    try #require(await next.next() == .queued)
    let firstPhoto = Task { try await loader.load(at: photos[0], access: access) }
    try #require(await next.next() == .started(photos[0]))
    let secondPhoto = Task { try await loader.load(at: photos[1], access: access) }
    try #require(await next.next() == .queued)
    photoGate.release(2)
    _ = try await firstPhoto.value
    try #require(await next.next() == .started(photos[1]))
    _ = try await secondPhoto.value
    finishMovies.continuation.finish()
    for request in requests { _ = try await request.value }
    _ = try await waitingMovie.value
    #expect(await next.next() == .started(movies[3]))
}

/// Ensures a single slot serves visible stills in order, then animation, then the folder's offscreen posters.
@Test
func thumbnailsPrecedeAnimation() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = folder.appendingPathComponent("first.mov")
    let other = folder.appendingPathComponent("other.mp4")
    let offscreen = folder.appendingPathComponent("offscreen.mov")
    let photo = folder.appendingPathComponent("image.png")
    for url in [movie, other, offscreen] { try Data().write(to: url) }
    try fixture(at: photo)
    let poster = try LoadedThumbnail(image: ImageLoader.thumbnail(at: photo))
    let events = AsyncStream<DecodeEvent>.makeStream()
    var next = events.stream.makeAsyncIterator()
    let resume = AsyncStream<Void>.makeStream()
    defer { resume.continuation.finish() }
    let loader = ThumbnailLoader(
        maxConcurrentDecodes: 1, onWait: { events.continuation.yield(.queued) },
        decodeMovie: { url, still, kind in
            if kind == .animation {
                events.continuation.yield(.animation(url))
                let cached = try #require(still)
                return LoadedThumbnail(image: cached.image, additionalFrames: [poster.image])
            }
            events.continuation.yield(.started(url))
            if url == movie { for await _ in resume.stream { break } }
            return poster
        },
        decode: { url in
            events.continuation.yield(.started(url))
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let access = FileAccess(url: folder)
    let first = Task { try await loader.load(at: movie, access: access) }
    try #require(await next.next() == .started(movie))
    let background = Task {
        await loader.prefetch(
            [offscreen], folderAccess: access, fileAccess: nil, generation: 0)
    }
    try #require(await next.next() == .queued)
    let animation = Task { try await loader.load(at: movie, access: access, animateMovie: true) }
    try #require(await next.next() == .queued)
    let firstPhoto = Task { try await loader.load(at: photo, access: access) }
    try #require(await next.next() == .queued)
    let otherPoster = Task { try await loader.load(at: other, access: access) }
    try #require(await next.next() == .queued)
    let duplicate = Task { try await loader.load(at: movie, access: access, animateMovie: true) }
    try #require(await next.next() == .queued)
    resume.continuation.finish()
    let still = try await first.value
    _ = try await firstPhoto.value
    _ = try await otherPoster.value
    let animated = try await animation.value
    let shared = try await duplicate.value
    await background.value
    events.continuation.finish()
    #expect(await next.next() == .started(photo))
    #expect(await next.next() == .started(other))
    #expect(await next.next() == .animation(movie))
    #expect(await next.next() == .started(offscreen))
    #expect(await next.next() == nil)
    #expect(still.frames.count == 1 && animated.frames.count == 2)
    #expect(animated.image === still.image && shared.frames.last === animated.frames.last)
}

/// Ensures a tile that scrolls into view shares its pending prefetch and a corrupt file cannot stop the pass.
@Test
func folderThumbnailsShareVisibleWorkAndSkipErrors() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = FileAccess(url: folder)
    let urls = ["first.png", "broken.png", "last.png"].map { folder.appendingPathComponent($0) }
    for url in urls { try fixture(at: url) }
    try Data().write(to: urls[1])
    let gate = DecodeGate()
    defer { gate.release() }
    let waiting = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        maxConcurrentDecodes: 2, onWait: { waiting.continuation.finish() },
        decode: { url in
            gate.enter(url) { $0 == 1 }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let background = Task {
        await loader.prefetch(
            urls, folderAccess: access, fileAccess: nil, generation: 1)
    }
    var starts = gate.starts.makeAsyncIterator()
    try #require(await starts.next() == urls[0])
    async let visible = loader.load(at: urls[0], access: access, generation: 1)
    for await _ in waiting.stream {}
    gate.release()
    _ = try await visible
    await background.value
    _ = try await loader.load(at: urls[2], access: access, generation: 1)
    #expect(gate.decodedURLs == urls)
    #expect(gate.peakCount == 1)
}

/// Ensures a delayed sort cannot add files, restore a removed file, or retry a failed thumbnail.
@Test
func folderThumbnailsReorderRemainingFiles() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = ["broken", "a", "b", "c", "new"].map { folder.appendingPathComponent("\($0).png") }
    try Data().write(to: files[0])
    for file in files.dropFirst() { try fixture(at: file) }
    let gate = DecodeGate()
    defer { gate.release() }
    let loader = ThumbnailLoader { url in
        gate.enter(url) { $0 == 1 }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let task = Task {
        await loader.prefetch(
            Array(files.prefix(4)), folderAccess: FileAccess(url: folder), fileAccess: nil, generation: 0)
    }
    var starts = gate.starts.makeAsyncIterator()
    try #require(await starts.next() == files[0])
    await loader.reorderPrefetch([files[4], files[3], files[1], files[0]], version: 2)
    await loader.reorderPrefetch(files, version: 1)
    gate.release()
    await task.value
    #expect(gate.decodedURLs == [files[0], files[3], files[1]])
}

/// Ensures a filtered folder keeps the matching photos at both limits, even on repeat passes.
@Test(arguments: [true, false])
func folderPrefetchProtectsMatchingThumbnails(limitBytes: Bool) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = FileAccess(url: folder)
    let urls = (0..<8).map { folder.appendingPathComponent("\($0).png") }
    for url in urls { try fixture(at: url) }
    var session = ViewingSession()
    session.replaceEntries(
        urls.enumerated().map { index, url in
            MediaEntry(url: url, format: .png, rating: index.isMultiple(of: 3) ? 5 : 1)
        })
    session.filter = MediaFilter(ratings: [5])
    let order = session.entriesInDisplayOrder.map(\.url)
    let gate = DecodeGate()
    let cost = try LoadedThumbnail(image: ImageLoader.thumbnail(at: order[0])).byteCost
    let loader = ThumbnailLoader(byteLimit: limitBytes ? 4 * cost : .max, countLimit: limitBytes ? .max : 4) { url in
        gate.enter(url) { _ in false }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let first = try await loader.load(at: order[0], access: access)
    for _ in 0..<3 {
        await loader.prefetch(order, folderAccess: access, fileAccess: nil, generation: 0)
    }
    #expect(gate.decodedURLs == Array(order.prefix(4)))
    #expect(await loader.cachedBytes == 4 * cost)
    for url in order.prefix(4) { _ = try await loader.load(at: url, access: access) }
    #expect(gate.decodedURLs.count == 4)

    // A visible request can evict the least recently used image, and manual refresh starts fresh.
    _ = try await loader.load(at: order[7], access: access)
    let reloaded = try await loader.load(at: order[0], access: access)
    #expect(first.image !== reloaded.image)
    await loader.prefetch(order, folderAccess: access, fileAccess: nil, generation: 1)
    #expect(gate.decodedURLs.count == 10)
    #expect(Array(gate.decodedURLs.suffix(4)) == Array(order.prefix(4)))
}

/// Ensures prefetch can displace another folder's entries and that background hits do not promote them.
@Test
func folderPrefetchReclaimsPreviousFolder() async throws {
    let folder = try temporaryTestFolder()
    let other = try temporaryTestFolder()
    defer {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: other)
    }
    let access = FileAccess(url: folder)
    let previous = FileAccess(url: other)
    let old = other.appendingPathComponent("old.png")
    let urls = ["a", "b", "c"].map { folder.appendingPathComponent("\($0).png") }
    for url in urls + [old] { try fixture(at: url) }
    let gate = DecodeGate()
    let loader = ThumbnailLoader(countLimit: 2) { url in
        gate.enter(url) { _ in false }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    _ = try await loader.load(at: old, access: previous)
    await loader.prefetch(urls, folderAccess: access, fileAccess: nil, generation: 0)
    #expect(gate.decodedURLs == [old, urls[0], urls[1]])
    let visible = try await loader.load(at: urls[0], access: access)
    await loader.prefetch(urls, folderAccess: access, fileAccess: nil, generation: 0)
    #expect(gate.decodedURLs.count == 3)
    _ = try await loader.load(at: urls[2], access: access)
    let retained = try await loader.load(at: urls[0], access: access)
    #expect(retained.image === visible.image)
    #expect(gate.decodedURLs == [old] + urls)
}

/// Ensures the exact size check rejects an insertion before it removes even the first of multiple victims.
@Test
func folderPrefetchChecksAllVictims() async throws {
    let folder = try temporaryTestFolder()
    let other = try temporaryTestFolder()
    defer {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: other)
    }
    let old = other.appendingPathComponent("old.png")
    let current = folder.appendingPathComponent("current.png")
    let large = folder.appendingPathComponent("large.png")
    let later = folder.appendingPathComponent("later.png")
    for url in [old, current, large, later] { try fixture(at: url) }
    let access = FileAccess(url: folder)
    let previous = FileAccess(url: other)
    let gate = DecodeGate()
    let cost = try LoadedThumbnail(image: ImageLoader.thumbnail(at: old)).byteCost
    let loader = ThumbnailLoader(byteLimit: 2 * cost + 1) { url in
        gate.enter(url) { _ in false }
        let image = try ImageLoader.thumbnail(at: url)
        return LoadedThumbnail(image: image, additionalFrames: url == large ? [image] : nil)
    }
    let first = try await loader.load(at: old, access: previous)
    let second = try await loader.load(at: current, access: access)
    await loader.prefetch([current, large, later], folderAccess: access, fileAccess: nil, generation: 0)
    #expect(await loader.cachedBytes == 2 * cost)
    let oldAgain = try await loader.load(at: old, access: previous)
    let currentAgain = try await loader.load(at: current, access: access)
    #expect(first.image === oldAgain.image && second.image === currentAgain.image)
    #expect(gate.decodedURLs == [old, current, large])
}

/// Ensures a visible tile joining a decode can still replace a thumbnail if the cache filled meanwhile.
@Test(arguments: [true, false])
func folderPrefetchRechecksCapacityAfterDecode(visible: Bool) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let access = FileAccess(url: folder)
    let first = folder.appendingPathComponent("first.png")
    let second = folder.appendingPathComponent("second.png")
    for url in [first, second] { try fixture(at: url) }
    let gate = DecodeGate()
    defer { gate.release() }
    let joined = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        countLimit: 1, maxConcurrentDecodes: 2, onWait: { joined.continuation.finish() },
        decode: { url in
            gate.enter(url) { $0 == 1 }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        })
    let pass = Task { await loader.prefetch([first], folderAccess: access, fileAccess: nil, generation: 0) }
    var starts = gate.starts.makeAsyncIterator()
    try #require(await starts.next() == first)
    let displayed = try await loader.load(at: second, access: access)
    if visible {
        async let tile = loader.load(at: first, access: access)
        for await _ in joined.stream {}
        gate.release()
        let loaded = try await tile
        let retained = try await loader.load(at: first, access: access)
        #expect(loaded.image === retained.image)
    } else {
        gate.release()
        await pass.value
        let retained = try await loader.load(at: second, access: access)
        #expect(displayed.image === retained.image)
    }
    await pass.value
    #expect(gate.decodedURLs == [first, second])
}

/// Ensures leaving Gallery stops a folder pass without queuing the remaining files.
@Test
func cancellingFolderThumbnailsStopsAfterActiveDecode() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let entries = ["first.png", "last.png"].map { folder.appendingPathComponent($0) }
    for entry in entries { try fixture(at: entry) }
    let gate = DecodeGate()
    let loader = ThumbnailLoader { url in
        gate.enter(url) { $0 == 1 }
        return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
    }
    let task = Task {
        await loader.prefetch(entries, folderAccess: FileAccess(url: folder), fileAccess: nil, generation: 0)
    }
    var starts = gate.starts.makeAsyncIterator()
    #expect(await starts.next() == entries[0])
    task.cancel()
    gate.release()
    await task.value
    #expect(gate.decodedURLs == [entries[0]])
}

/// Ensures a poster queued behind an animation shares its result even with caching disabled.
@Test
func animationSatisfiesWaitingPoster() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = folder.appendingPathComponent("video.mp4")
    let photo = folder.appendingPathComponent("image.png")
    try Data().write(to: movie)
    try fixture(at: photo)
    let image = try ImageLoader.thumbnail(at: photo)
    let preview = LoadedThumbnail(image: image, additionalFrames: [image])
    let started = AsyncStream<Void>.makeStream()
    let waiting = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 0, onWait: { waiting.continuation.finish() },
        decodeMovie: { _, _, kind in
            #expect(kind == .animation)
            started.continuation.finish()
            for await _ in waiting.stream {}
            return preview
        },
        decode: { _ in throw MediaLoadError.unsupported })
    let access = FileAccess(url: folder)
    async let animation = loader.load(at: movie, access: access, animateMovie: true)
    for await _ in started.stream {}
    let poster = try await loader.load(at: movie, access: access)
    let frames = try await animation
    #expect(poster.image === frames.image)
    #expect(await loader.cachedBytes == 0)
}

/// Ensures a cancelled movie releases its slot, skips cancelled waiters and lets a second caller retry.
@Test
func cancelledMovieReleasesSharedSlot() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movies = ["a.mov", "b.mov", "c.mov"].map { folder.appendingPathComponent($0) }
    for movie in movies { try Data().write(to: movie) }
    let photo = folder.appendingPathComponent("image.png")
    try fixture(at: photo)
    let poster = try LoadedThumbnail(image: ImageLoader.thumbnail(at: photo))
    let events = AsyncStream<DecodeEvent>.makeStream()
    var next = events.stream.makeAsyncIterator()
    let resume = AsyncStream<Void>.makeStream()
    defer { resume.continuation.finish() }
    let loader = ThumbnailLoader(
        maxConcurrentDecodes: 2, onWait: { events.continuation.yield(.queued) },
        decodeMovie: { url, _, _ in
            events.continuation.yield(.started(url))
            if url == movies[0] {
                for await _ in resume.stream { break }
                try Task.checkCancellation()
            }
            return poster
        },
        decode: { _ in poster })
    let access = FileAccess(url: folder)
    let active = Task { try await loader.load(at: movies[0], access: access) }
    try #require(await next.next() == .started(movies[0]))
    let cancelled = Task { try await loader.load(at: movies[1], access: access) }
    try #require(await next.next() == .queued)
    let remaining = Task { try await loader.load(at: movies[2], access: access) }
    try #require(await next.next() == .queued)
    let sameMovie = Task { try await loader.load(at: movies[0], access: access) }
    try #require(await next.next() == .queued)
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    active.cancel()
    resume.continuation.finish()
    await #expect(throws: CancellationError.self) { try await active.value }
    _ = try await remaining.value
    _ = try await sameMovie.value
    events.continuation.finish()
    #expect(await next.next() == .started(movies[2]))
    #expect(await next.next() == .started(movies[0]))
    #expect(await next.next() == nil)
}
