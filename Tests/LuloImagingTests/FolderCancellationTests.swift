import Foundation
import LuloCore
import Testing

@testable import LuloImaging

/// Ensures cancellation skips enumeration entirely, including when the obsolete folder no longer exists.
@Test
func cancelledDiscoveryDoesNotEnumerate() {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    #expect(throws: CancellationError.self) {
        try MediaLoader.discover(in: missing, isCancelled: { true })
    }
}

/// Ensures that cancelling a scan lets reads in progress finish, starts no more reads, and returns no contents.
@Test(arguments: [1, 1000])
func discoveryStopsAfterInFlightMetadata(_ count: Int) async throws {
    try await withPhotos(count) { folder in
        let operation = BlockOperation()
        let log = ReadLog()
        #expect(throws: CancellationError.self) {
            try MediaLoader.contents(
                of: folder, isCancelled: { operation.isCancelled },
                readEntry: { url in
                    log.begin()
                    defer { log.end() }
                    operation.cancel()
                    return MediaEntry(url: url, format: .jpeg)
                })
        }
        // Each worker thread can have at most one read in progress when the scan is cancelled.
        #expect((1...max(1, ProcessInfo.processInfo.activeProcessorCount)).contains(log.total))
    }
}

/// Ensures metadata reads overlap, each result stays with its own file, and an unreadable file keeps its basic entry.
@Test
func discoveryReadsMetadataInParallel() async throws {
    try await withPhotos(40) { folder in
        let log = ReadLog()
        // Scan on a Dispatch worker, as the app does, instead of the cooperative thread that runs this test.
        let contents = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        try MediaLoader.contents(
                            of: folder, isCancelled: { false },
                            readEntry: { url in
                                log.begin()
                                defer { log.end() }
                                log.waitForOverlap()
                                let name = url.deletingPathExtension().lastPathComponent
                                guard let number = Int(name.dropFirst(5)), number != 7 else {
                                    throw MediaLoadError.unreadable
                                }
                                return MediaEntry(url: url, format: .jpeg, rating: number)
                            })
                    })
            }
        }
        #expect(contents.media.count == 40)
        for image in contents.media {
            let name = image.url.deletingPathExtension().lastPathComponent
            #expect(name == "photo\(image.rating ?? 7)")
        }
        #expect(log.total == 40)
        #expect(log.peak > 1 || ProcessInfo.processInfo.activeProcessorCount == 1)
    }
}

/// Ensures a mixed listing marks only photos pending and reads no movie metadata during the scan.
@Test
func discoveryListsFilesBeforeMetadata() async throws {
    try await withPhotos(3) { folder in
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Album", isDirectory: true), withIntermediateDirectories: false)
        let log = ReadLog()
        for name in ["clip.mov", "clip.mp4"] { try Data().write(to: folder.appendingPathComponent(name)) }
        var listings: [MediaLoader.FolderContents] = []
        let contents = try MediaLoader.contents(
            of: folder, isCancelled: { false },
            onListing: {
                #expect(log.total == 0)
                listings.append($0)
            },
            readEntry: { url in
                log.begin()
                defer { log.end() }
                guard url.lastPathComponent != "photo1.jpg" else { throw MediaLoadError.unreadable }
                return MediaEntry(url: url, format: .jpeg, rating: 5)
            })
        let listing = try #require(listings.first)
        #expect(listings.count == 1)
        #expect(listing.media.filter(\.metadataPending).map(\.format) == [.jpeg, .jpeg, .jpeg])
        #expect(Set(listing.media.filter { !$0.metadataPending }.map(\.format)) == [.mov, .mp4])
        #expect(listing.media.map(\.url) == contents.media.map(\.url))
        #expect(listing.folders.map(\.lastPathComponent) == ["Album"])
        #expect(contents.folders == listing.folders)
        #expect(log.total == 3)
        #expect(contents.media.filter { $0.format.isMovie } == listing.media.filter { $0.format.isMovie })
        #expect(!contents.media.contains { $0.metadataPending })
    }
}

private func withPhotos(_ count: Int, _ work: (URL) async throws -> Void) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    for index in 0..<count { try Data().write(to: folder.appendingPathComponent("photo\(index).jpg")) }
    try await work(folder)
}

// The condition protects counts shared by the parallel metadata reads.
private final class ReadLog: @unchecked Sendable {
    private let condition = NSCondition()
    private let deadline = Date().addingTimeInterval(10)
    private var active = 0
    private(set) var total = 0
    private(set) var peak = 0

    func begin() {
        condition.withLock {
            active += 1
            total += 1
            peak = max(peak, active)
            if peak > 1 { condition.broadcast() }
        }
    }

    /// Holds a read until a second one starts, so a busy test machine cannot hide the overlap.
    func waitForOverlap() {
        condition.withLock {
            while peak < 2, condition.wait(until: deadline) {}
        }
    }

    func end() { condition.withLock { active -= 1 } }
}
