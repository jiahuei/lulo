import Foundation

/// Moves a confirmed still image to Trash while retaining its access grant. Movies are ineligible.
public actor MediaTrash {
    public init() {}

    public func move(at url: URL, access: FileAccess) throws -> URL? {
        defer { withExtendedLifetime(access) {} }
        guard
            access.url.hasSamePath(as: url)
                || access.url.hasSamePath(as: url.deletingLastPathComponent())
        else { throw CocoaError(.fileWriteNoPermission) }
        _ = try MediaLoader.validateStillImage(url)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        // A directory or symlink named like an image must never remove unrelated files.
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw MediaLoadError.unsupported
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }
}
