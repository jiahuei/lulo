import Foundation

/// Shared storage for actor-owned decoded images; budgets count pixel buffers, not file sizes.
struct DecodedImageCache<Value: Sendable> {
    let byteLimit: Int
    let countLimit: Int
    private(set) var cachedBytes = 0
    // Link by URL so lookup, promotion and removal need no array scans or shifts.
    private var entries: [URL: Entry] = [:]
    private var oldest: URL?
    private var newest: URL?

    init(byteLimit: Int, countLimit: Int = .max) {
        self.byteLimit = max(0, byteLimit)
        self.countLimit = max(0, countLimit)
    }

    mutating func removeAll() {
        entries.removeAll()
        oldest = nil
        newest = nil
        cachedBytes = 0
    }

    mutating func cachedValue(for url: URL, stamp: FileStamp, promote: Bool = true) -> Value? {
        guard let entry = entries[url] else { return nil }
        guard entry.stamp == stamp else {
            remove(url, entry)
            return nil
        }
        if promote, entry.newer != nil {
            unlink(entry)
            append(url, entry)
        }
        return entry.value
    }

    /// Check every victim before changing the cache. A single larger thumbnail can displace several
    /// smaller entries, including one from the current folder after entries from other folders.
    func canInsert(byteCost cost: Int, protecting folder: URL) -> Bool {
        guard countLimit > 0, cost <= byteLimit else { return false }
        var bytes = cachedBytes
        var count = entries.count
        var candidate = oldest
        while bytes > byteLimit - cost || count >= countLimit {
            guard let url = candidate, let entry = entries[url],
                !url.deletingLastPathComponent().hasSamePath(as: folder)
            else { return false }
            bytes -= entry.cost
            count -= 1
            candidate = entry.newer
        }
        return true
    }

    mutating func store(_ value: Value, for url: URL, stamp: FileStamp, byteCost cost: Int) {
        // A caller with a smaller budget may be able to retain only the poster.
        guard countLimit > 0, cost <= byteLimit else { return }
        if let previous = entries[url] {
            // Avoid letting a slower decode of an older file version evict a newer cached version.
            if previous.stamp != stamp, (try? FileStamp(url: url)) != stamp {
                return
            }
            remove(url, previous)
        }
        // NSCache's cost limit is advisory; eviction here enforces both budgets exactly.
        while cachedBytes > byteLimit - cost || entries.count >= countLimit {
            guard let oldest, let entry = entries[oldest] else { preconditionFailure("Missing LRU entry") }
            remove(oldest, entry)
        }
        append(url, Entry(stamp: stamp, value: value, cost: cost))
        cachedBytes += cost
    }

    private mutating func remove(_ url: URL, _ entry: Entry) {
        unlink(entry)
        entries[url] = nil
        cachedBytes -= entry.cost
    }

    private mutating func unlink(_ entry: Entry) {
        if let older = entry.older { entries[older]?.newer = entry.newer } else { oldest = entry.newer }
        if let newer = entry.newer { entries[newer]?.older = entry.older } else { newest = entry.older }
    }

    private mutating func append(_ url: URL, _ entry: Entry) {
        var entry = entry
        entry.older = newest
        entry.newer = nil
        if let newest { entries[newest]?.newer = url } else { oldest = url }
        entries[url] = entry
        newest = url
    }

    mutating func load(at url: URL, decode: () throws -> Value, byteCost: (Value) -> Int) throws -> Value {
        let stamp = try FileStamp.validated(at: url)
        if let cached = cachedValue(for: url, stamp: stamp) { return cached }
        let value = try autoreleasepool { try decode() }
        store(value, for: url, stamp: stamp, byteCost: byteCost(value))
        return value
    }

    private struct Entry {
        let stamp: FileStamp
        let value: Value
        let cost: Int
        var older: URL?
        var newer: URL?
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
        do { return try FileStamp(url: url) } catch { throw MediaLoadError.unreadable }
    }

    init(url: URL) throws {
        // URL resource values may be cached on the URL itself; stat afresh on each revisit.
        // Cache pixels and monitor changes for the target while retaining the caller's original URL/grant.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        // An unresolved (for example dangling) link is not a readable target.
        guard attributes[.type] as? FileAttributeType != .typeSymbolicLink else { throw MediaLoadError.unreadable }
        modified = attributes[.modificationDate] as? Date
        size = (attributes[.size] as? NSNumber)?.uint64Value
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}
