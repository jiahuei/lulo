import Foundation

/// Groups selected media with their companions in the authorized source folder.
public actor MediaTransfer {
    public enum Action: Sendable { case copy, move, trash }

    /// Only the files shown for confirmation can be processed, even if the folder changes later.
    public struct Batch: Sendable {
        fileprivate let source: FileAccess
        fileprivate var groups: [[URL]] = []
        public fileprivate(set) var failures: [String] = []

        public var files: [URL] { groups.flatMap { $0 } }

        /// Narrow the original plan without discovering new files after confirmation.
        public func limited(to confirmed: Set<URL>) -> Batch {
            var batch = self
            batch.groups = groups.map { $0.filter(confirmed.contains) }.filter { !$0.isEmpty }
            return batch
        }
    }

    public struct Result: Sendable {
        public fileprivate(set) var completed: Set<URL> = []
        public fileprivate(set) var failures: [String] = []
    }

    private static let sidecars: Set<String> = [
        "xmp", "aae", "pp3", "dop", "cos", "on1", "thm", "srt",
    ]

    private let trashItem: @Sendable (URL) throws -> Void

    public init() {
        trashItem = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    // Native preview checks move synthetic files into an isolated directory.
    init(trashItem: @escaping @Sendable (URL) throws -> Void) {
        self.trashItem = trashItem
    }

    public func prepare(_ files: [URL], from source: FileAccess) -> Batch {
        var batch = Batch(source: source)
        var selected: [String: [URL]] = [:]
        var order: [String] = []
        var names = Set<String>()
        for file in files {
            do {
                guard file.deletingLastPathComponent().hasSamePath(as: source.url) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                _ = try MediaLoader.validateFormat(file)
                try MediaLoader.requireRegularFile(file)
                guard names.insert(file.lastPathComponent).inserted else { continue }
                let stem = file.deletingPathExtension().lastPathComponent
                if selected[stem] == nil { order.append(stem) }
                selected[stem, default: []].append(file)
            } catch {
                batch.failures.append("\(file.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        guard !selected.isEmpty else { return batch }

        var companions: [String: [URL]] = [:]
        do {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let siblings = try FileManager.default.contentsOfDirectory(
                at: source.url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            for url in siblings {
                guard !names.contains(url.lastPathComponent) else { continue }
                let base = url.deletingPathExtension()
                var stem = base.lastPathComponent
                // Sidecars can use either IMG.xmp or the complete filename, such as IMG.JPG.xmp.
                if Self.sidecars.contains(url.pathExtension.lowercased()) {
                    if selected[stem] == nil {
                        stem = base.deletingPathExtension().lastPathComponent
                        guard selected[stem] != nil,
                            names.contains(base.lastPathComponent) || MediaLoader.isRawImage(base)
                        else { continue }
                    }
                } else {
                    guard selected[stem] != nil, MediaLoader.isRawImage(url) else { continue }
                }
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink == false else { continue }
                let file = source.url.appendingPathComponent(url.lastPathComponent, isDirectory: false)
                companions[stem, default: []].append(file)
            }
        } catch {
            batch.failures.append("Could not check for companions. \(error.localizedDescription)")
            return batch
        }
        for stem in order {
            // Process companions first so a failed companion leaves the selection available for retry.
            let related = companions[stem, default: []].sorted { $0.lastPathComponent < $1.lastPathComponent }
            batch.groups.append(related + selected[stem, default: []])
        }
        return batch
    }

    public func perform(_ action: Action, files: [URL], from source: FileAccess, to destination: FileAccess) -> Result {
        perform(action, batch: prepare(files, from: source), to: destination)
    }

    public func perform(_ action: Action, batch: Batch, to destination: FileAccess? = nil) -> Result {
        defer { withExtendedLifetime((batch.source, destination)) {} }
        guard (action == .trash) == (destination == nil) else {
            return Result(failures: ["Only Copy and Move accept a destination folder."])
        }
        var result = Result(failures: batch.failures)
        let manager = FileManager.default
        for group in batch.groups {
            var name = ""
            do {
                // A known conflict must not split an image from its RAW or metadata.
                for file in group {
                    name = file.lastPathComponent
                    try MediaLoader.requireRegularFile(file)
                    if let destination {
                        let target = destination.url.appendingPathComponent(name, isDirectory: false)
                        if manager.fileExists(atPath: target.path) { throw CocoaError(.fileWriteFileExists) }
                    }
                }
                for file in group {
                    name = file.lastPathComponent
                    try MediaLoader.requireRegularFile(file)
                    if action == .trash {
                        try trashItem(file)
                    } else if let destination {
                        let target = destination.url.appendingPathComponent(name, isDirectory: false)
                        if action == .copy {
                            try manager.copyItem(at: file, to: target)
                        } else {
                            try manager.moveItem(at: file, to: target)
                        }
                    }
                    result.completed.insert(file)
                }
            } catch {
                result.failures.append("\(name) — \(error.localizedDescription)")
            }
        }
        return result
    }
}
