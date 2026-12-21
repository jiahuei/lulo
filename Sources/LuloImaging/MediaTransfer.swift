import Foundation

/// Copies or moves selected files between two user-authorized folders.
public actor MediaTransfer {
    public enum Action: Sendable { case copy, move }

    public struct Result: Sendable {
        public fileprivate(set) var completed: Set<URL> = []
        public fileprivate(set) var failures: [String] = []
    }

    public init() {}

    public func perform(_ action: Action, files: [URL], from source: FileAccess, to destination: FileAccess) -> Result {
        defer { withExtendedLifetime((source, destination)) {} }
        var result = Result()
        for file in files {
            do {
                guard file.deletingLastPathComponent().hasSamePath(as: source.url) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                _ = try MediaLoader.validateFormat(file)
                try MediaLoader.requireRegularFile(file)
                let target = destination.url.appendingPathComponent(file.lastPathComponent, isDirectory: false)
                // FileManager rejects existing targets. Continue with the other files after a conflict.
                switch action {
                case .copy: try FileManager.default.copyItem(at: file, to: target)
                case .move: try FileManager.default.moveItem(at: file, to: target)
                }
                result.completed.insert(file)
            } catch {
                result.failures.append("\(file.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        return result
    }
}
