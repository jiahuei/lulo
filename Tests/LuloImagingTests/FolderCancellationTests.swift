import Foundation
import LuloCore
import Testing

@testable import LuloImaging

/// Ensures cancellation skips enumeration entirely, including when the obsolete folder no longer exists.
@Test
func cancelledDiscoveryDoesNotEnumerate() {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    #expect(throws: CancellationError.self) {
        try ImageLoader.discover(in: missing, isCancelled: { true })
    }
}

/// Ensures that cancelling a scan lets reads in progress finish, starts no more reads, and returns no contents.
@Test(arguments: [1, 1000])
func discoveryStopsAfterInFlightMetadata(_ count: Int) throws {
    try withPhotos(count) { folder in
        let operation = BlockOperation()
        let log = ReadLog()
        #expect(throws: CancellationError.self) {
            try ImageLoader.contents(
                of: folder, isCancelled: { operation.isCancelled },
                readEntry: { url in
                    log.begin()
                    defer { log.end() }
                    operation.cancel()
                    return ImageEntry(url: url, format: .jpeg)
                })
        }
        // Each worker thread can have at most one read in progress when the scan is cancelled.
        #expect((1...max(1, ProcessInfo.processInfo.activeProcessorCount)).contains(log.total))
    }
}

/// Ensures metadata reads overlap, each result stays with its own file, and an unreadable file keeps its basic entry.
@Test
func discoveryReadsMetadataInParallel() throws {
    try withPhotos(40) { folder in
        let log = ReadLog()
        let contents = try ImageLoader.contents(
            of: folder, isCancelled: { false },
            readEntry: { url in
                log.begin()
                defer { log.end() }
                Thread.sleep(forTimeInterval: 0.01)
                let number = try #require(Int(url.deletingPathExtension().lastPathComponent.dropFirst(5)))
                if number == 7 { throw ImageLoadError.unreadable }
                return ImageEntry(url: url, format: .jpeg, rating: number)
            })
        #expect(contents.images.count == 40)
        for image in contents.images {
            let name = image.url.deletingPathExtension().lastPathComponent
            #expect(name == "photo\(image.rating ?? 7)")
        }
        #expect(log.total == 40)
        #expect(log.peak > 1 || ProcessInfo.processInfo.activeProcessorCount == 1)
    }
}

private func withPhotos(_ count: Int, _ work: (URL) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for index in 0..<count { try Data().write(to: folder.appendingPathComponent("photo\(index).jpg")) }
    try work(folder)
}

// The lock protects counts shared by the parallel metadata reads.
private final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var total = 0
    private(set) var peak = 0

    func begin() {
        lock.withLock {
            active += 1
            total += 1
            peak = max(peak, active)
        }
    }

    func end() { lock.withLock { active -= 1 } }
}
