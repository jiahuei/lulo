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
        try MediaLoader.requireRegularFile(url)
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }
}
