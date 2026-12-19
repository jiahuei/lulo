import Foundation
import ImageIO
import LuloCore
import Testing
import UniformTypeIdentifiers

@testable import LuloImaging

func fixture(
    at url: URL, type: UTType = .png, orientation: Int = 1, dpi: Int = 72, rating: Int? = nil,
    captured: String? = "2026:01:02 03:04:05", offset: String? = nil
) throws {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(
        CGContext(
            data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 48,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
    context.fill(CGRect(x: 0, y: 0, width: 6, height: 8))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 6, y: 0, width: 6, height: 8))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    var exif: [String: Any] = [
        "DateTimeDigitized": "2026:01:02 03:04:06", "FNumber": 2.8, "BodySerialNumber": "SYNTHETIC",
    ]
    exif["DateTimeOriginal"] = captured
    exif["OffsetTimeOriginal"] = offset
    let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
        kCGImagePropertyExifDictionary: exif,
        kCGImagePropertyTIFFDictionary: [
            "Make": "Synthetic Camera", "Artist": "Lulo Tests", "DateTime": "2026:02:03 04:05:06",
        ],
    ]
    if let rating {
        let metadata = CGImageMetadataCreateMutable()
        #expect(CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, String(rating) as CFString))
        CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
    } else {
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    }
    #expect(CGImageDestinationFinalize(destination))
}

/// Ensures JPEG, PNG, and HEIF decode from synthetic fixtures without changing source bytes.
@Test(arguments: ["jpg", "jpeg", "png", "heic", "heif"])
func supportedFormatsRemainReadOnly(_ suffix: String) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("sample.\(suffix)")
        let type: UTType = suffix == "png" ? .png : ["jpg", "jpeg"].contains(suffix) ? .jpeg : .heic
        try fixture(at: url, type: type)
        let before = try Data(contentsOf: url)
        let image = try ImageLoader.decode(at: url)
        #expect(image.width == 12)
        #expect(image.height == 8)
        let details = try ImageLoader.details(at: url)
        #expect(details.width == 12)
        #expect(details.height == 8)
        #expect(
            details.groups.map(\.name) == [
                "File", "Timestamps", "Exposure", "Camera and lens", "Location", "Attribution and comments",
            ])
        #expect(try Data(contentsOf: url) == before)
    }
}

/// Ensures EXIF orientation changes decoded geometry while print resolution does not change pixel size.
@Test
func orientationAndPrintResolution() throws {
    try withFolder { folder in
        for dpi in [72, 300] {
            let url = folder.appendingPathComponent("image-\(dpi).jpg")
            try fixture(at: url, type: .jpeg, orientation: 6, dpi: dpi)
            let image = try ImageLoader.decode(at: url)
            #expect(image.width == 8)
            #expect(image.height == 12)
            let details = try ImageLoader.details(at: url)
            #expect(details.width == image.width)
            #expect(details.height == image.height)
        }
    }
}

/// Ensures PNG decoding retains alpha and a color space for color-managed rendering.
@Test
func transparencyAndColorSpace() throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("alpha.png")
        try fixture(at: url)
        let image = try ImageLoader.decode(at: url)
        #expect(image.colorSpace != nil)
        #expect([CGImageAlphaInfo.premultipliedLast, .premultipliedFirst, .last, .first].contains(image.alphaInfo))
    }
}

/// Ensures thumbnails respect orientation and preserve alpha, color information, and source bytes.
@Test(arguments: [1, 6])
func thumbnailRendering(_ orientation: Int) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("thumbnail.png")
        try fixture(at: url, orientation: orientation)
        let before = try Data(contentsOf: url)
        let image = try ImageLoader.thumbnail(at: url)
        #expect(image.width == (orientation == 6 ? 8 : 12))
        #expect(image.height == (orientation == 6 ? 12 : 8))
        #expect(image.colorSpace != nil)
        #expect([CGImageAlphaInfo.premultipliedLast, .premultipliedFirst, .last, .first].contains(image.alphaInfo))
        #expect(try Data(contentsOf: url) == before)
    }
}

/// Ensures large-photo thumbnails stay within the gallery pixel budget without reducing viewer detail.
@Test
func thumbnailPixelBudget() throws {
    let url = try fixtureURL("DSCF2143-LR-light.jpg")
    let image = try ImageLoader.thumbnail(at: url)
    #expect(max(image.width, image.height) == 320)
    #expect(image.width > 0 && image.height > 0)
    #expect(image.bytesPerRow * image.height < 1024 * 1024)
    let full = try ImageLoader.decode(at: url)
    #expect(full.width == 4085 && full.height == 6128)
}

/// Ensures damaged files remain discoverable and failed reads do not prevent loading the next image.
@Test(arguments: ["jpg", "jpeg", "png", "heic", "heif", "bmp", "jxl", "webp"])
func unreadableImagesAreRecoverable(_ suffix: String) throws {
    try withFolder { folder in
        let empty = folder.appendingPathComponent("empty.\(suffix)")
        let corrupt = folder.appendingPathComponent("corrupt.\(suffix)")
        try Data().write(to: empty)
        try Data("invalid image".utf8).write(to: corrupt)
        for url in [empty, corrupt, folder.appendingPathComponent("missing.\(suffix)")] {
            #expect(throws: MediaLoadError.unreadable) { try ImageLoader.details(at: url) }
            #expect(throws: MediaLoadError.unreadable) { try ImageLoader.decode(at: url) }
            #expect(throws: MediaLoadError.unreadable) { try ImageLoader.thumbnail(at: url) }
        }
        let valid = folder.appendingPathComponent("valid.png")
        try fixture(at: valid)
        let entries = try MediaLoader.discover(in: folder)
        #expect(Set(entries.map(\.url)) == [empty, corrupt, valid])
        #expect(try ImageLoader.details(at: valid).width == 12)
        #expect(try ImageLoader.decode(at: valid).width == 12)
        #expect(try ImageLoader.thumbnail(at: valid).width == 12)
    }
}

/// Ensures a cancelled gallery request is skipped and the decoder remains usable for the next request.
@Test
func cancelledThumbnailRequest() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await loader.load(at: folder.appendingPathComponent("missing.png"), access: access)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let valid = folder.appendingPathComponent("valid.png")
    try fixture(at: valid)
    let loaded = try await loader.load(at: valid, access: access)
    #expect(loaded.image.width == 12)
}

/// Ensures embedded XMP ratings are read and sidecars never change ratings or enter navigation.
@Test
func embeddedRatingAndSidecarExclusion() throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("rated.jpg")
        try fixture(at: url, type: .jpeg, rating: 4)
        try Data("<xmp:Rating>1</xmp:Rating>".utf8).write(to: folder.appendingPathComponent("rated.xmp"))
        #expect(try ImageLoader.details(at: url).entry.rating == 4)
        let entries = try MediaLoader.discover(in: folder)
        #expect(entries.count == 1)
        #expect(entries.first?.rating == 4)
    }
}

/// Ensures discovery skips unsupported files, subdirectories, and symbolic links and preserves the RAW error.
@Test
func folderDiscoveryExclusions() throws {
    try withFolder { folder in
        try fixture(at: folder.appendingPathComponent("valid.png"))
        for name in ["raw.dng", "notes.txt"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("nested.png"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.png"),
            withDestinationURL: folder.appendingPathComponent("valid.png"))
        let entries = try MediaLoader.discover(in: folder)
        #expect(entries.map(\.url) == [folder.appendingPathComponent("valid.png")])
        #expect(throws: MediaLoadError.raw) {
            try ImageLoader.thumbnail(at: folder.appendingPathComponent("unsupported.raw"))
        }
        do {
            _ = try ImageLoader.decode(at: folder.appendingPathComponent("raw.dng"))
            Issue.record("RAW must be rejected before decoding")
        } catch { #expect(error.localizedDescription == "RAW images are not supported.") }
    }
}

/// Ensures Gallery lists only immediate visible folders and keeps them separate from image decoding.
@Test
func galleryFolderDiscovery() throws {
    try withFolder { root in
        let manager = FileManager.default
        for name in ["Album10", "Album2", ".hidden", "Tool.app"] {
            try manager.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        let album = root.appendingPathComponent("Album2", isDirectory: true)
        let link = root.appendingPathComponent("shortcut")
        try manager.createSymbolicLink(at: link, withDestinationURL: album)
        try fixture(at: album.appendingPathComponent("nested.png"))
        let contents = try MediaLoader.contents(of: root)
        #expect(contents.folders.map(\.lastPathComponent) == ["Album2", "Album10"])
        #expect(contents.media.isEmpty)
        let grant = FileAccess(url: root)
        let child = try #require(FileAccess(childFolder: album, of: grant))
        #expect(child.parentAccess === grant)
        #expect(FileAccess(childFolder: link, of: grant) == nil)
        #expect(FileAccess(childFolder: root, of: child) == nil)
        #expect(try MediaLoader.contents(of: child.url).media.map { $0.url.lastPathComponent } == ["nested.png"])
    }
}

/// Ensures parent navigation keeps /private even when macOS standardizes /private/tmp to /tmp.
@Test
func parentFolderPreservesPathToRoot() {
    #expect(URL(fileURLWithPath: "/private/tmp", isDirectory: true).parentFolderURL?.path == "/private")
    #expect(URL(fileURLWithPath: "/Users", isDirectory: true).parentFolderURL?.path == "/")
    #expect(URL(fileURLWithPath: "/", isDirectory: true).parentFolderURL == nil)
}

/// Ensures a folder grant works whether or not its URL ends with a slash, and still rejects other folders.
@Test(arguments: [true, false])
func folderGrantIgnoresTrailingSlash(_ slash: Bool) throws {
    try withFolder { root in
        let current = root.appendingPathComponent("current", isDirectory: true)
        let child = current.appendingPathComponent("child", isDirectory: true)
        let sibling = root.appendingPathComponent("sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        let granted = URL(fileURLWithPath: current.path, isDirectory: slash)
        #expect(granted.absoluteString.hasSuffix("/") == slash)
        for other in [true, false] {
            #expect(granted.hasSamePath(as: URL(fileURLWithPath: current.path, isDirectory: other)))
            #expect(!granted.hasSamePath(as: URL(fileURLWithPath: sibling.path, isDirectory: other)))
        }
        let grant = FileAccess(url: granted)
        #expect(FileAccess(childFolder: child, of: grant) != nil)
        #expect(FileAccess(childFolder: sibling, of: grant) == nil)
    }
}

/// Ensures a child folder keeps its parent's grant alive after the gallery drops the parent,
/// and that the parent grant cannot be used to open a sibling folder.
@Test
func childFolderAccessRetainsParent() throws {
    try withFolder { root in
        let current = root.appendingPathComponent("current", isDirectory: true)
        let child = current.appendingPathComponent("child", isDirectory: true)
        let sibling = root.appendingPathComponent("sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        var parent: FileAccess? = FileAccess(url: current)
        weak var retained = parent
        let grant = try #require(parent.flatMap { FileAccess(childFolder: child, of: $0) })
        parent = nil
        let ancestor = try #require(grant.parentAccess)
        #expect(ancestor === retained)
        #expect(FileAccess(childFolder: sibling, of: ancestor) == nil)
    }
}

/// Ensures capture timestamps respect embedded offsets and missing/invalid fields remain optional.
@Test
func captureTimestamp() {
    #expect(
        ImageLoader.captureDate("2026:01:02 03:04:05", offset: "+02:00")
            == ImageLoader.captureDate("2026:01:02 01:04:05", offset: nil))
    #expect(ImageLoader.captureDate(nil, offset: nil) == nil)
    #expect(ImageLoader.captureDate("not a date", offset: nil) == nil)
}

/// Ensures the pixel limit blocks both decode paths while metadata remains readable.
@Test
func oversizedImageIsRecoverable() throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("oversized.jpg")
        try fixture(at: url, type: .jpeg)
        var bytes = Array(try Data(contentsOf: url))
        let marker = try #require(
            (0..<(bytes.count - 8)).first {
                bytes[$0] == 0xff && [UInt8(0xc0), UInt8(0xc2)].contains(bytes[$0 + 1])
            })
        // Change only the synthetic JPEG's SOF dimensions; no large pixel allocation is needed.
        bytes.replaceSubrange((marker + 5)...(marker + 8), with: [0x23, 0x28, 0x23, 0x28])
        try Data(bytes).write(to: url)
        let details = try ImageLoader.details(at: url)
        #expect(details.width == 9000 && details.height == 9000)
        #expect(throws: MediaLoadError.tooLarge) { try ImageLoader.thumbnail(at: url) }
        do {
            _ = try ImageLoader.decode(at: url)
            Issue.record("Oversized image must be rejected before decoding")
        } catch { #expect(error.localizedDescription == "This image exceeds the 64 megapixel decoding limit.") }
        let next = folder.appendingPathComponent("next.png")
        try fixture(at: next)
        #expect(try ImageLoader.decode(at: next).width == 12)
    }
}

/// Ensures discovery carries oriented dimensions and metadata displays all timestamps without changing capture time.
@Test(arguments: [1, 6])
func entryDimensionsAndMetadataLabels(_ orientation: Int) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("geometry.jpg")
        try fixture(at: url, type: .jpeg, orientation: orientation)
        let details = try ImageLoader.details(at: url)
        #expect(details.entry.pixelSize == CGSize(width: orientation == 6 ? 8 : 12, height: orientation == 6 ? 12 : 8))
        #expect(try MediaLoader.discover(in: folder).first?.pixelSize == details.entry.pixelSize)
        let fields = Dictionary(uniqueKeysWithValues: details.groups.flatMap(\.fields).map { ($0.name, $0.value) })
        #expect(fields["Dimensions"] == "\(details.width) × \(details.height)")
        #expect(fields["File Dimensions"] == nil && fields["Current Dimensions"] == nil)
        #expect(fields["Date Time Captured"] == "2026/01/02 03:04:05")
        #expect(fields["Date Time Digitized"] == "2026/01/02 03:04:06")
        #expect(fields["Date Time Modified"] == "2026/02/03 04:05:06")
        #expect(details.entry.capturedAt == ImageLoader.captureDate("2026:01:02 03:04:05", offset: nil))
        #expect(details.groups.last?.name == "Attribution and comments")
    }
}

/// Ensures display preserves embedded wall time while sorting honors offsets, including a previous-day conversion.
@Test(arguments: [nil, "+02:00"] as [String?])
func captureDisplayAndSorting(_ offset: String?) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("capture.jpg")
        try fixture(at: url, type: .jpeg, offset: offset)
        let details = try ImageLoader.details(at: url)
        #expect(details.captureTimeDisplay == "2026/01/02 03:04:05")
        let caption = details.abbreviatedCaptureTime(locale: Locale(identifier: "en_US"))
        #expect(caption == "Jan 2, 2026 at 3:04\u{202F}AM")
        let sorted = try #require(details.entry.capturedAt)
        #expect(sorted == ImageLoader.captureDate("2026:01:02 03:04:05", offset: offset))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(calendar.component(.day, from: sorted) == 1)
        #expect(try MediaLoader.discover(in: folder).first?.capturedAt == sorted)
    }
}

/// Ensures missing/invalid capture timestamps never become sorting dates or invent a display from file creation time.
@Test(arguments: [nil, "not a date"] as [String?])
func absentCaptureDisplay(_ captured: String?) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("capture.jpg")
        try fixture(at: url, type: .jpeg, captured: captured)
        let details = try ImageLoader.details(at: url)
        #expect(details.entry.capturedAt == nil)
        #expect(details.abbreviatedCaptureTime() == nil)
        // Image I/O may omit invalid tags; otherwise preserve the raw field as the metadata panel already does.
        let field = details.groups.flatMap(\.fields).first { $0.name == "Date Time Captured" }?.value
        #expect(details.captureTimeDisplay == field)
        if captured == nil { #expect(details.captureTimeDisplay == nil) }
    }
}

/// Ensures Gallery Preview retains the original abbreviated date and short time for offset and timezone-less captures.
@Test(arguments: [nil, "+02:00", "-07:00"] as [String?])
func abbreviatedCaptureTime(_ offset: String?) throws {
    try withFolder { folder in
        let url = folder.appendingPathComponent("capture.jpg")
        try fixture(at: url, type: .jpeg, captured: "2025:03:13 09:43:12", offset: offset)
        let details = try ImageLoader.details(at: url)
        let caption = details.abbreviatedCaptureTime(locale: Locale(identifier: "en_US"))
        #expect(caption == "Mar 13, 2025 at 9:43\u{202F}AM")
        #expect(details.captureTimeDisplay == "2025/03/13 09:43:12")
        #expect(details.entry.capturedAt == ImageLoader.captureDate("2025:03:13 09:43:12", offset: offset))
    }
}
