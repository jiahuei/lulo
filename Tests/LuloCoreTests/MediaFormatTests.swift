import Foundation
import Testing

@testable import LuloCore

/// Ensures supported extensions are case-insensitive and retain their sort/filter grouping.
@Test(arguments: ["jpg", "jpeg", "png", "heic", "heif", "bmp", "jxl", "webp", "mov"])
func recognizedMediaExtensions(_ suffix: String) throws {
    let expected: [String: MediaFormat] = [
        "jpg": .jpeg, "jpeg": .jpeg, "png": .png, "heic": .heif, "heif": .heif,
        "bmp": .bmp, "jxl": .jpegXL, "webp": .webP, "mov": .mov,
    ]
    let format = try #require(expected[suffix])
    #expect(format.isMovie == (suffix == "mov"))
    for spelling in [suffix, suffix.uppercased()] {
        #expect(MediaFormat(url: URL(fileURLWithPath: "/image.\(spelling)")) == format)
    }
}

/// Ensures new types participate in type sorting, combined filters, selection, and wrapped navigation.
@Test(arguments: [true, false])
func extendedFormatFilteringAndNavigation(_ ascending: Bool) {
    let files: [(String, MediaFormat)] = [
        ("image.webp", .webP), ("image.png", .png), ("image.jxl", .jpegXL),
        ("image.jpg", .jpeg), ("image.heic", .heif), ("image.bmp", .bmp), ("clip.MOV", .mov),
    ]
    var session = ViewingSession(preferences: Preferences(sort: .fileType, ascending: ascending))
    session.replaceEntries(files.map { ImageEntry(url: URL(fileURLWithPath: "/\($0.0)"), format: $0.1) })
    let sorted: [MediaFormat] = [.bmp, .heif, .jpeg, .jpegXL, .mov, .png, .webP]
    #expect(session.visibleEntries.map(\.format) == (ascending ? sorted : Array(sorted.reversed())))
    session.select(URL(fileURLWithPath: "/image.jxl"))
    session.filter.formats = [.bmp, .jpegXL, .mov, .webP]
    session.reconcileSelection()
    let filtered: [MediaFormat] = [.bmp, .jpegXL, .mov, .webP]
    #expect(session.visibleEntries.map(\.format) == (ascending ? filtered : Array(filtered.reversed())))
    #expect(session.selectedURL?.pathExtension == "jxl")
    session.navigate(1)
    #expect(session.selectedURL?.pathExtension == (ascending ? "MOV" : "bmp"))
    session.navigate(1)
    #expect(session.selectedURL?.pathExtension == "webp")
    session.navigate(1)
    #expect(session.selectedURL?.pathExtension == (ascending ? "bmp" : "MOV"))
    session.filter.formats = [.heif]
    session.reconcileSelection()
    #expect(session.selectedURL?.pathExtension == "heic")
    session.filter = ImageFilter()
    session.reconcileSelection()
    #expect(session.visibleEntries.count == files.count)
}
