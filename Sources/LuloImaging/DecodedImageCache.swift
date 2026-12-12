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

    mutating func load(at url: URL, decode: () throws -> Value, byteCost: (Value) -> Int) throws -> Value {
        let (cached, stamp) = try lookup(at: url)
        if let cached { return cached }
        let value = try autoreleasepool { try decode() }
        insert(value, at: url, stamp: stamp, cost: byteCost(value))
        return value
    }

    mutating func lookup(at url: URL) throws -> (value: Value?, stamp: FileStamp) {
        let stamp: FileStamp
        do { stamp = try FileStamp(url: url) } catch { throw ImageLoadError.unreadable }
        if let index = entries.firstIndex(where: { $0.url == url }) {
            let previous = entries.remove(at: index)
            if previous.stamp == stamp {
                entries.append(previous)
                return (previous.value, stamp)
            }
            cachedBytes -= previous.cost
        }
        return (nil, stamp)
    }

    mutating func insert(_ value: Value, at url: URL, stamp: FileStamp, cost: Int) {
        // NSCache's cost limit is advisory; eviction here enforces both budgets exactly.
        if countLimit > 0 && cost <= byteLimit {
            if let index = entries.firstIndex(where: { $0.url == url }) {
                cachedBytes -= entries.remove(at: index).cost
            }
            while !entries.isEmpty && (cachedBytes + cost > byteLimit || entries.count >= countLimit) {
                cachedBytes -= entries.removeFirst().cost
            }
            entries.append(Entry(url: url, stamp: stamp, value: value, cost: cost))
            cachedBytes += cost
        }
    }

    private struct Entry {
        let url: URL
        let stamp: FileStamp
        let value: Value
        let cost: Int
    }
}

public struct FileStamp: Equatable, Sendable {
    /// Read a fresh version away from the main actor, keeping the grant for the duration of the read.
    public static func read(at url: URL, access: FileAccess) async -> Self? {
        defer { withExtendedLifetime(access) {} }
        return try? Self(url: url)
    }

    let modified: Date?
    let size: UInt64?
    let fileNumber: UInt64?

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
