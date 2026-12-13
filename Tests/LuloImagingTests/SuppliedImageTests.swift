import CryptoKit
import Foundation
import ImageIO
import LuloCore
import Testing

@testable import LuloImaging

private struct SuppliedImage: Sendable {
    let name: String
    let format: ImageFormat
    let width: Int
    let height: Int

    static let supported = [
        SuppliedImage(name: "DSCF2180-LR-16.bmp", format: .bmp, width: 156, height: 104),
        SuppliedImage(name: "DSCF2180-LR-24.bmp", format: .bmp, width: 156, height: 104),
        SuppliedImage(name: "DSCF2180-LR-24-OS2.bmp", format: .bmp, width: 156, height: 104),
        SuppliedImage(name: "DSCF2180-LR-32.bmp", format: .bmp, width: 156, height: 104),
        SuppliedImage(name: "DSCF2180-LR.jxl", format: .jpegXL, width: 624, height: 416),
        SuppliedImage(name: "DSCF2180-LR.webp", format: .webP, width: 624, height: 416),
        SuppliedImage(name: "IMG_0308.heic", format: .heif, width: 1576, height: 2100),
    ]

    static let unsupported = [
        (name: "DSCF2180-LR.gif", width: 312, height: 208),
        (name: "DSCF2180-LR.avif", width: 624, height: 416),
    ]
}

private func suppliedImageURL(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
}

/// Ensures supported encodings render at full size and as bounded thumbnails without modifying their bytes.
@Test(arguments: SuppliedImage.supported)
private func suppliedImageRendering(_ fixture: SuppliedImage) throws {
    let url = try suppliedImageURL(fixture.name)
    let before = SHA256.hash(data: try Data(contentsOf: url))
    #expect(try ImageLoader.validateFormat(url) == fixture.format)
    let details = try ImageLoader.details(at: url)
    #expect(details.entry.format == fixture.format)
    #expect(details.width == fixture.width)
    #expect(details.height == fixture.height)
    let image = try ImageLoader.decode(at: url)
    #expect(image.width == fixture.width)
    #expect(image.height == fixture.height)
    #expect(image.colorSpace != nil)
    let thumbnail = try ImageLoader.thumbnail(at: url)
    #expect(max(thumbnail.width, thumbnail.height) == min(320, max(fixture.width, fixture.height)))
    #expect(
        abs(Double(thumbnail.width) / Double(thumbnail.height) - Double(fixture.width) / Double(fixture.height)) < 0.01)
    #expect(thumbnail.colorSpace != nil)
    if fixture.format == .heif {
        let alpha: [CGImageAlphaInfo] = [.premultipliedLast, .premultipliedFirst, .last, .first]
        #expect(alpha.contains(image.alphaInfo))
        #expect(alpha.contains(thumbnail.alphaInfo))
    }
    #expect(SHA256.hash(data: try Data(contentsOf: url)) == before)
}

/// Ensures Lulo reports valid GIF and AVIF files as unsupported even when Image I/O can decode them.
@Test(arguments: SuppliedImage.unsupported)
private func unsupportedSuppliedImage(name: String, width: Int, height: Int) throws {
    let url = try suppliedImageURL(name)
    let before = SHA256.hash(data: try Data(contentsOf: url))
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == width)
    #expect(image.height == height)
    #expect(throws: ImageLoadError.unsupported) { try ImageLoader.details(at: url) }
    #expect(throws: ImageLoadError.unsupported) { try ImageLoader.decode(at: url) }
    #expect(throws: ImageLoadError.unsupported) { try ImageLoader.thumbnail(at: url) }
    #expect(SHA256.hash(data: try Data(contentsOf: url)) == before)
}

/// Ensures discovery skips unsupported images and records the format and dimensions of every supported image.
@Test
private func suppliedImageDiscovery() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let supportedNames = SuppliedImage.supported.map(\.name)
    for name in supportedNames + SuppliedImage.unsupported.map(\.name) {
        try FileManager.default.copyItem(at: suppliedImageURL(name), to: folder.appendingPathComponent(name))
    }
    let entries = try ImageLoader.discover(in: folder)
    #expect(Set(entries.map { $0.url.lastPathComponent }) == Set(supportedNames))
    for fixture in SuppliedImage.supported {
        let entry = try #require(entries.first { $0.url.lastPathComponent == fixture.name })
        #expect(entry.format == fixture.format)
        #expect(entry.pixelSize == CGSize(width: fixture.width, height: fixture.height))
    }
}

/// Ensures corrupt and missing new formats fail recoverably while discovery and subsequent loading stay usable.
@Test(arguments: ["bmp", "jxl", "webp", "heic"])
private func extendedFormatFailures(_ suffix: String) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let corrupt = folder.appendingPathComponent("corrupt.\(suffix)")
    try Data("invalid image".utf8).write(to: corrupt)
    for url in [corrupt, folder.appendingPathComponent("missing.\(suffix)")] {
        #expect(throws: ImageLoadError.self) { try ImageLoader.decode(at: url) }
        #expect(throws: ImageLoadError.self) { try ImageLoader.thumbnail(at: url) }
        #expect(throws: ImageLoadError.self) { try ImageLoader.details(at: url) }
    }
    let valid = folder.appendingPathComponent("valid.png")
    try fixture(at: valid)
    let entries = try ImageLoader.discover(in: folder)
    #expect(Set(entries.map(\.url)) == [corrupt, valid])
    #expect(try ImageLoader.decode(at: valid).width == 12)
    #expect(try ImageLoader.thumbnail(at: valid).width == 12)
}
