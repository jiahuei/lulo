import Foundation
import ImageIO
import LuloCore
import LuloImaging

#if LEGACY_IMAGE_API
    // Use the same workload when benchmarking revisions from before movie support.
    private typealias MediaEntry = ImageEntry
    private typealias MediaLoader = ImageLoader
#endif

/// Measures production session navigation and the supplied full-resolution photo without timing fixture setup.
@main
enum BenchmarkNavigation {
    static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let entries = (0..<2000).reversed().map {
            MediaEntry(url: URL(fileURLWithPath: "/benchmark/photo\($0).jpg"), format: .jpeg)
        }
        var session = ViewingSession()
        session.open(entries[entries.count / 2])
        session.replaceEntries(entries)
        try measure("navigation_and_status_2000_entries", count: 20) {
            session.navigate(1)
            // The viewer reads the ordered list again to update its position indicator.
            guard session.visibleEntries.contains(where: { $0.url == session.selectedURL }) else {
                throw BenchmarkError.invalidSelection
            }
        }
        try measure("photo_decode_full_resolution", count: 8) {
            let image = try ImageLoader.decode(at: url)
            guard image.width == 4085, image.height == 6128 else { throw BenchmarkError.invalidImage }
        }
        try measure("photo_metadata", count: 8) {
            guard try ImageLoader.details(at: url).width == 4085 else { throw BenchmarkError.invalidImage }
        }
        #if !BASELINE
            let store = ImageStore()
            let prefetched = try await store.load(at: url, generation: 1)
            var samples: [Double] = []
            for _ in 0..<20 {
                let start = ContinuousClock.now
                let loaded = try await store.load(at: url, generation: 1)
                guard loaded.image === prefetched.image else { throw BenchmarkError.invalidImage }
                let elapsed = start.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
            }
            print(
                "photo_store_warm: milliseconds=\(samples); median=\(samples.sorted()[samples.count / 2]); max=\(samples.max()!)"
            )
            print("photo_store_cached_bytes: \(await store.cachedBytes)")
        #endif
        // The app scans folders on a Dispatch worker. The cooperative thread running main() may limit parallel reads.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try measureFolderDiscovery(photo: url) })
            }
        }
    }

    private static func measureFolderDiscovery(photo: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("photo0.jpg")
        try FileManager.default.copyItem(at: photo, to: first)
        // Link only the temporary copy: setup is excluded and the committed fixture is untouched.
        for index in 1..<1000 {
            try FileManager.default.linkItem(at: first, to: folder.appendingPathComponent("photo\(index).jpg"))
        }
        #if !BASELINE
            var listings: [Double] = []
        #endif
        try measure("folder_metadata_1000_entries", count: 3) {
            #if BASELINE
                guard try MediaLoader.discover(in: folder).count == 1000 else { throw BenchmarkError.invalidSelection }
            #else
                // Gallery can show tiles once the files are listed, before the metadata reads finish.
                let start = ContinuousClock.now
                let contents = try MediaLoader.contents(
                    of: folder, onListing: { _ in listings.append(milliseconds(start.duration(to: .now))) })
                guard contents.media.count == 1000, !contents.media.contains(where: \.metadataPending) else {
                    throw BenchmarkError.invalidSelection
                }
            #endif
        }
        #if !BASELINE
            print("folder_listing_1000_entries: milliseconds=\(listings); median=\(listings.sorted()[1])")
            try measure("folder_cancel_after_20_ms", count: 3) {
                let deadline = ContinuousClock.now + .milliseconds(20)
                do {
                    _ = try MediaLoader.discover(in: folder, isCancelled: { ContinuousClock.now >= deadline })
                    throw BenchmarkError.invalidSelection
                } catch is CancellationError {}
            }
        #endif
    }

    private static func measure(_ name: String, count: Int, work: () throws -> Void) rethrows {
        var samples: [Double] = []
        for _ in 0..<count {
            let start = ContinuousClock.now
            try autoreleasepool { try work() }
            samples.append(milliseconds(start.duration(to: .now)))
        }
        let sorted = samples.sorted()
        print("\(name): milliseconds=\(samples); median=\(sorted[sorted.count / 2]); max=\(sorted.last!)")
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }

    private enum BenchmarkError: Error { case invalidSelection, invalidImage }
}
