import Foundation
import Testing

@testable import LuloImaging

enum TrashGrant: CaseIterable { case image, folderWithSlash, folderWithoutSlash }

/// Ensures native Trash preserves a synthetic image's bytes and removes only the requested authorized file,
/// whether the grant covers the image or its folder, with or without a trailing slash in the folder URL.
@Test(arguments: TrashGrant.allCases)
func trashSyntheticImage(_ grant: TrashGrant) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = folder.appendingPathComponent("image.png")
    let sibling = folder.appendingPathComponent("sibling.png")
    try fixture(at: image)
    try fixture(at: sibling)
    let bytes = try Data(contentsOf: image)
    let granted =
        grant == .image ? image : URL(fileURLWithPath: folder.path, isDirectory: grant == .folderWithSlash)
    let access = FileAccess(url: granted)
    let destination = try #require(try await ImageTrash().move(at: image, access: access))
    defer { try? FileManager.default.removeItem(at: destination) }
    #expect(!FileManager.default.fileExists(atPath: image.path))
    #expect(try Data(contentsOf: destination) == bytes)
    #expect(try Data(contentsOf: sibling) == bytes)
}

/// Ensures movies, missing files, image-named directories/symlinks, and files outside the grant are never removed.
@Test
func trashRejectsInvalidTargets() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = folder.appendingPathComponent("image.png")
    let directory = folder.appendingPathComponent("directory.png")
    let link = folder.appendingPathComponent("link.png")
    let movies = ["video.MOV", "video.mp4"].map { folder.appendingPathComponent($0) }
    for movie in movies { try Data().write(to: movie) }
    let missing = folder.appendingPathComponent("missing.png")
    try fixture(at: image)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
    let bytes = try Data(contentsOf: image)
    let trash = ImageTrash()
    for url in [directory, link, missing] + movies {
        await #expect(throws: (any Error).self) {
            try await trash.move(at: url, access: FileAccess(url: folder))
        }
    }
    await #expect(throws: (any Error).self) {
        try await trash.move(at: image, access: FileAccess(url: missing))
    }
    await #expect(throws: (any Error).self) {
        try await trash.move(at: image, access: FileAccess(url: directory))
    }
    #expect(try Data(contentsOf: image) == bytes)
    #expect(FileManager.default.fileExists(atPath: directory.path))
    for movie in movies { #expect(FileManager.default.fileExists(atPath: movie.path)) }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == image.path)
}
