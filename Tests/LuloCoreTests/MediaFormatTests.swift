import Foundation
import Testing

@testable import LuloCore

/// Ensures supported extensions are case-insensitive and retain their sort/filter grouping.
@Test(arguments: ["jpg", "jpeg", "png", "heic", "heif", "bmp", "jxl", "webp", "mov", "mp4"])
func recognizedMediaExtensions(_ suffix: String) throws {
    let expected: [String: MediaFormat] = [
        "jpg": .jpeg, "jpeg": .jpeg, "png": .png, "heic": .heif, "heif": .heif,
        "bmp": .bmp, "jxl": .jpegXL, "webp": .webP, "mov": .mov, "mp4": .mp4,
    ]
    let format = try #require(expected[suffix])
    #expect(format.isMovie == (suffix == "mov" || suffix == "mp4"))
    for spelling in [suffix, suffix.uppercased()] {
        let url = URL(fileURLWithPath: "/image.\(spelling)")
        #expect(MediaFormat(url: url) == format)
        #expect(MediaFormat.isMovie(url) == format.isMovie)
    }
}

/// Ensures new types participate in type sorting, combined filters, selection, and wrapped navigation.
@Test(arguments: [true, false])
func extendedFormatFilteringAndNavigation(_ ascending: Bool) {
    let files: [(String, MediaFormat)] = [
        ("image.webp", .webP), ("image.png", .png), ("image.jxl", .jpegXL),
        ("image.jpg", .jpeg), ("image.heic", .heif), ("image.bmp", .bmp), ("clip.MOV", .mov), ("clip.mp4", .mp4),
    ]
    var session = ViewingSession(preferences: Preferences(sort: .fileType, ascending: ascending))
    session.replaceEntries(files.map { MediaEntry(url: URL(fileURLWithPath: "/\($0.0)"), format: $0.1) })
    let sorted: [MediaFormat] = [.bmp, .heif, .jpeg, .jpegXL, .mov, .mp4, .png, .webP]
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
    session.filter.formats = [.mp4]
    session.reconcileSelection()
    #expect(session.visibleEntries.map(\.format) == [.mp4])
    #expect(session.selectedURL?.pathExtension == "mp4")
    session.filter.formats = [.heif]
    session.reconcileSelection()
    #expect(session.selectedURL?.pathExtension == "heic")
    session.filter = MediaFilter()
    session.reconcileSelection()
    #expect(session.visibleEntries.count == files.count)
}

/// Ensures Unrated keeps a directly opened movie selected before, during and after a mixed folder scan.
@Test(arguments: [MediaFormat.mov, .mp4])
func movieIsUnratedWhilePhotosAwaitMetadata(_ format: MediaFormat) {
    let movie = MediaEntry(url: URL(fileURLWithPath: "/clip.\(format.rawValue)"), format: format, metadataPending: true)
    let photo = MediaEntry(url: URL(fileURLWithPath: "/a.png"), format: .png, metadataPending: true)
    var session = ViewingSession()
    session.open(movie)
    session.filter.ratings = [0]
    session.reconcileSelection()
    #expect(!movie.metadataPending)
    #expect(session.selectedURL == movie.url)
    session.showListing([photo, movie])
    #expect(session.visibleEntries == [movie])
    session.replaceEntries([MediaEntry(url: photo.url, format: .png), movie])
    #expect(session.visibleEntries.count == 2)
    #expect(session.selectedURL == movie.url)
}
