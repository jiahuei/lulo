import CryptoKit
import Foundation
import ImageIO
import LuloCore
import Testing

@testable import LuloImaging

private struct SuppliedImage: Sendable {
    let name: String
    let expected: (format: MediaFormat, width: Int, height: Int)?

    static let all = [
        SuppliedImage(name: "DSCF2180-LR-16.bmp", expected: (.bmp, 156, 104)),
        SuppliedImage(name: "DSCF2180-LR-24.bmp", expected: (.bmp, 156, 104)),
        SuppliedImage(name: "DSCF2180-LR-24-OS2.bmp", expected: (.bmp, 156, 104)),
        SuppliedImage(name: "DSCF2180-LR-32.bmp", expected: (.bmp, 156, 104)),
        SuppliedImage(name: "DSCF2180-LR.jxl", expected: (.jpegXL, 624, 416)),
        SuppliedImage(name: "DSCF2180-LR.webp", expected: (.webP, 624, 416)),
        SuppliedImage(name: "IMG_0308.heic", expected: (.heif, 1576, 2100)),
        SuppliedImage(name: "DSCF2180-LR.gif", expected: nil),
        SuppliedImage(name: "DSCF2180-LR.avif", expected: nil),
    ]
}

/// Ensures Lulo renders supported images and rejects unsupported extensions without changing source bytes.
@Test(arguments: SuppliedImage.all)
private func suppliedImageLoading(_ fixture: SuppliedImage) throws {
    let url = try fixtureURL(fixture.name)
    let before = SHA256.hash(data: try Data(contentsOf: url))
    if let (format, width, height) = fixture.expected {
        #expect(try MediaLoader.validateFormat(url) == format)
        let details = try ImageLoader.details(at: url)
        #expect(details.entry.format == format)
        #expect(details.width == width)
        #expect(details.height == height)
        let image = try ImageLoader.decode(at: url)
        #expect(image.width == width)
        #expect(image.height == height)
        #expect(image.colorSpace != nil)
        let thumbnail = try ImageLoader.thumbnail(at: url)
        #expect(max(thumbnail.width, thumbnail.height) == min(320, max(width, height)))
        #expect(abs(Double(thumbnail.width) / Double(thumbnail.height) - Double(width) / Double(height)) < 0.01)
        #expect(thumbnail.colorSpace != nil)
        if format == .heif {
            let alpha: [CGImageAlphaInfo] = [.premultipliedLast, .premultipliedFirst, .last, .first]
            #expect(alpha.contains(image.alphaInfo))
            #expect(alpha.contains(thumbnail.alphaInfo))
        }
    } else {
        // A missing file must still fail the extension check before Image I/O tries to read it.
        let suffix = url.pathExtension.uppercased()
        let missing = url.deletingLastPathComponent().appendingPathComponent("missing.\(suffix)")
        for candidate in [url, missing] {
            #expect(throws: MediaLoadError.unsupported) { try MediaLoader.validateFormat(candidate) }
            #expect(throws: MediaLoadError.unsupported) { try ImageLoader.details(at: candidate) }
            #expect(throws: MediaLoadError.unsupported) { try ImageLoader.decode(at: candidate) }
            #expect(throws: MediaLoadError.unsupported) { try ImageLoader.thumbnail(at: candidate) }
        }
    }
    #expect(SHA256.hash(data: try Data(contentsOf: url)) == before)
}

/// Ensures discovery skips unsupported images and records the format and dimensions of every supported image.
@Test
private func suppliedImageDiscovery() throws {
    try withFolder { folder in
        for fixture in SuppliedImage.all {
            let destination = folder.appendingPathComponent(fixture.name)
            try FileManager.default.copyItem(at: fixtureURL(fixture.name), to: destination)
        }
        let entries = try MediaLoader.discover(in: folder)
        #expect(entries.count == SuppliedImage.all.compactMap(\.expected).count)
        for fixture in SuppliedImage.all {
            let entry = entries.first { $0.url.lastPathComponent == fixture.name }
            #expect(entry?.format == fixture.expected?.format)
            #expect(entry?.pixelSize == fixture.expected.map { CGSize(width: $0.width, height: $0.height) })
        }
    }
}
