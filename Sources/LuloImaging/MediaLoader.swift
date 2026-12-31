import Foundation
import LuloCore
import UniformTypeIdentifiers

public enum MediaLoadError: LocalizedError {
    case raw, unsupported, unreadable, tooLarge

    public var errorDescription: String? {
        switch self {
        case .raw: return "RAW images are not supported."
        case .unsupported: return "This file format is not supported."
        case .unreadable: return "This file could not be read. It may be missing, damaged, or inaccessible."
        case .tooLarge: return "This image exceeds the 64 megapixel decoding limit."
        }
    }
}

/// Validates supported files and lists images and movies in an authorized folder.
public enum MediaLoader {
    public static func validateFormat(_ url: URL) throws -> MediaFormat {
        if let format = MediaFormat(url: url) { return format }
        if isRawImage(url) { throw MediaLoadError.raw }
        throw MediaLoadError.unsupported
    }

    static func isRawImage(_ url: URL) -> Bool {
        let rawExtensions = [
            "raw", "dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "rwl", "3fr",
            "fff", "iiq", "kdc", "dcr", "mos", "mrw", "x3f", "srw",
        ]
        return rawExtensions.contains(url.pathExtension.lowercased())
            || UTType(filenameExtension: url.pathExtension)?.conforms(to: .rawImage) == true
    }

    static func requireRegularFile(_ url: URL) throws {
        // Recheck the current file type before a transfer or Trash, even if the URL cached earlier metadata.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw MediaLoadError.unsupported
        }
    }

    static func validateStillImage(_ url: URL) throws -> MediaFormat {
        let format = try validateFormat(url)
        guard !format.isMovie else { throw MediaLoadError.unsupported }
        return format
    }

    public static func discover(
        in folder: URL, isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [MediaEntry] {
        try contents(of: folder, isCancelled: isCancelled).media
    }

    public typealias FolderContents = (media: [MediaEntry], folders: [URL])

    /// Lists supported files and immediate subfolders, then reads metadata for still images.
    /// `onListing` receives every file before its metadata is read, because reading metadata takes most of the time.
    public static func contents(
        of folder: URL, isCancelled: @Sendable () -> Bool = { false },
        onListing: (FolderContents) -> Void = { _ in }
    ) throws -> FolderContents {
        try contents(
            of: folder, isCancelled: isCancelled, onListing: onListing,
            readEntry: { try ImageLoader.details(at: $0).entry })
    }

    // The metadata-read boundary allows deterministic cancellation tests without timing Image I/O.
    static func contents(
        of folder: URL, isCancelled: @Sendable () -> Bool, onListing: (FolderContents) -> Void = { _ in },
        readEntry: @Sendable (URL) throws -> MediaEntry
    ) throws -> FolderContents {
        func checkCancellation() throws {
            if isCancelled() { throw CancellationError() }
        }
        try checkCancellation()
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .creationDateKey,
        ]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var media: [MediaEntry] = []
        var folders: [URL] = []
        for discoveredURL in urls {
            guard let values = try? discoveredURL.resourceValues(forKeys: keys), values.isSymbolicLink != true else {
                continue
            }
            // Keep entries rooted in the granted path even when FileManager returns its resolved spelling.
            let directory = values.isDirectory == true
            let url = folder.appendingPathComponent(discoveredURL.lastPathComponent, isDirectory: directory)
            if directory && values.isPackage != true {
                folders.append(url)
            } else if values.isRegularFile == true, let format = MediaFormat(url: url) {
                media.append(
                    MediaEntry(url: url, format: format, createdAt: values.creationDate, metadataPending: true))
            }
        }
        folders.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        onListing((media, folders))
        // Reading metadata takes most of the scan time, so read files in parallel.
        // Each iteration writes only its own element, so the writes need no lock.
        media.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let entries = buffer
            DispatchQueue.concurrentPerform(iterations: entries.count) { index in
                guard !isCancelled(), entries[index].metadataPending else { return }
                let listed = entries[index]
                // Unreadable images keep their basic entry so one bad file does not block the folder.
                entries[index] =
                    (try? readEntry(listed.url))
                    ?? MediaEntry(url: listed.url, format: listed.format, createdAt: listed.createdAt)
            }
        }
        try checkCancellation()
        return (media, folders)
    }
}

extension URL {
    /// The folder to show when navigating up, or nil at the filesystem root.
    public var parentFolderURL: URL? {
        guard standardizedFileURL.path != "/" else { return nil }
        // Standardizing /private/tmp first can turn it into /tmp and skip /private.
        return deletingLastPathComponent().standardizedFileURL
    }

    /// Compares file locations when checking folder grants.
    /// URL equality also compares the trailing slash, which only some directory URLs have,
    /// so it can reject a grant for the correct folder.
    public func hasSamePath(as other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
    }
}

// Each queued operation retains its grant until completion, even after another session opens.
// URL scope methods are thread-safe; the immutable lease is shared with the serial worker.
public final class FileAccess: @unchecked Sendable {
    public let url: URL
    public let parentAccess: FileAccess?
    private let scoped: Bool

    /// A directly opened file can have its own grant, including when discovery would skip it.
    public static func forMedia(at url: URL, file: FileAccess?, folder: FileAccess?) -> FileAccess? {
        file?.url == url ? file : folder
    }

    public init(url: URL) {
        self.url = url
        parentAccess = nil
        scoped = url.startAccessingSecurityScopedResource()
    }

    /// A discovered child uses its parent's live grant, including while a background read finishes.
    public init?(childFolder url: URL, of parent: FileAccess) {
        guard url.deletingLastPathComponent().hasSamePath(as: parent.url),
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]),
            values.isDirectory == true, values.isSymbolicLink == false, values.isPackage != true
        else { return nil }
        self.url = url
        parentAccess = parent
        scoped = false
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}
