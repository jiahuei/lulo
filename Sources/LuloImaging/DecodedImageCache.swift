import Foundation

/// Shared storage for actor-owned decoded images; budgets count pixel buffers, not file sizes.
struct DecodedImageCache<Value: Sendable> {
    let byteLimit: Int
    let countLimit: Int
    private(set) var cachedBytes = 0
    private var entries: [Entry] = []

    init(byteLimit: Int, countLimit: Int = .max) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
    }

    mutating func removeAll() {
        entries.removeAll()
        cachedBytes = 0
    }

    mutating func cachedValue(for url: URL, stamp: FileStamp) -> Value? {
        guard let index = entries.firstIndex(where: { $0.url == url }) else { return nil }
        let previous = entries.remove(at: index)
        if previous.stamp == stamp {
            entries.append(previous)
            return previous.value
        }
        cachedBytes -= previous.cost
        return nil
    }

    mutating func store(_ value: Value, for url: URL, stamp: FileStamp, byteCost cost: Int) {
        // A caller with a smaller budget may be able to retain only the poster.
        guard countLimit > 0, cost <= byteLimit else { return }
        if let index = entries.firstIndex(where: { $0.url == url }) {
            // Avoid letting a slower decode of an older file version evict a newer cached version.
            if entries[index].stamp != stamp, (try? FileStamp(url: url)) != stamp {
                return
            }
            cachedBytes -= entries.remove(at: index).cost
        }
        // NSCache's cost limit is advisory; eviction here enforces both budgets exactly.
        while !entries.isEmpty && (cachedBytes + cost > byteLimit || entries.count >= countLimit) {
            cachedBytes -= entries.removeFirst().cost
        }
        entries.append(Entry(url: url, stamp: stamp, value: value, cost: cost))
        cachedBytes += cost
    }

    mutating func load(at url: URL, decode: () throws -> Value, byteCost: (Value) -> Int) throws -> Value {
        let stamp = try FileStamp.validated(at: url)
        if let cached = cachedValue(for: url, stamp: stamp) { return cached }
        let value = try autoreleasepool { try decode() }
        store(value, for: url, stamp: stamp, byteCost: byteCost(value))
        return value
    }

    private struct Entry {
        let url: URL
        let stamp: FileStamp
        let value: Value
        let cost: Int
    }
}

public struct FileStamp: Hashable, Sendable {
    /// Swift 6.1 runs this nonisolated async read off the main actor. Keep the grant until it finishes.
    public static func read(at url: URL, access: FileAccess) async -> Self? {
        defer { withExtendedLifetime(access) {} }
        return try? Self(url: url)
    }

    let modified: Date?
    let size: UInt64?
    let fileNumber: UInt64?

    static func validated(at url: URL) throws -> FileStamp {
        do { return try FileStamp(url: url) } catch { throw ImageLoadError.unreadable }
    }

    init(url: URL) throws {
        // URL resource values may be cached on the URL itself; stat afresh on each revisit.
        // Cache pixels and monitor changes for the target while retaining the caller's original URL/grant.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        // An unresolved (for example dangling) link is not a readable target.
        guard attributes[.type] as? FileAttributeType != .typeSymbolicLink else { throw ImageLoadError.unreadable }
        modified = attributes[.modificationDate] as? Date
        size = (attributes[.size] as? NSNumber)?.uint64Value
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}
