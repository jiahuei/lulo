import Foundation
import Testing

@testable import LuloImaging

/// Ensures transfers preserve bytes, skip unselected files and allow retrying just the failed file after a conflict.
@Test(arguments: [MediaTransfer.Action.copy, .move])
func transferGalleryFiles(_ action: MediaTransfer.Action) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("Shortlist", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let image = folder.appendingPathComponent("photo.png")
    let movie = folder.appendingPathComponent("clip.MOV")
    let skipped = folder.appendingPathComponent("skip.png")
    let conflict = folder.appendingPathComponent("duplicate.png")
    let existing = destination.appendingPathComponent("duplicate.png")
    try fixture(at: image)
    let bytes = try Data(contentsOf: image)
    try Data([1, 2, 3]).write(to: movie)
    try bytes.write(to: skipped)
    try bytes.write(to: conflict)
    try Data([4]).write(to: existing)

    let files = [image, conflict, movie]
    let source = FileAccess(url: folder)
    let target = FileAccess(url: destination)
    let transfer = MediaTransfer()
    let result = await transfer.perform(action, files: files, from: source, to: target)
    #expect(result.completed == [image, movie])
    #expect(result.failures.count == 1)
    #expect(result.failures.first?.contains("duplicate.png") == true)
    #expect(try Data(contentsOf: conflict) == bytes)
    #expect(try Data(contentsOf: existing) == Data([4]))
    #expect(try Data(contentsOf: skipped) == bytes)
    #expect(try Data(contentsOf: destination.appendingPathComponent("photo.png")) == bytes)
    #expect(try Data(contentsOf: destination.appendingPathComponent("clip.MOV")) == Data([1, 2, 3]))
    let retryFiles = files.filter { !result.completed.contains($0) }
    try FileManager.default.removeItem(at: existing)
    let retry = await transfer.perform(action, files: retryFiles, from: source, to: target)
    #expect(retry.failures.isEmpty)
    #expect(retry.completed == [conflict])
    #expect(try Data(contentsOf: existing) == bytes)
    for file in files {
        #expect(FileManager.default.fileExists(atPath: file.path) == (action == .copy))
    }
}

/// Ensures missing, unsupported, linked, directory and out-of-scope sources cannot enter a batch.
@Test(arguments: [MediaTransfer.Action.copy, .move])
func transferRejectsInvalidSources(_ action: MediaTransfer.Action) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("Source", isDirectory: true)
    let destination = folder.appendingPathComponent("Target", isDirectory: true)
    let directory = source.appendingPathComponent("album.png", isDirectory: true)
    let outside = folder.appendingPathComponent("outside.png")
    let link = source.appendingPathComponent("link.png")
    let unsupported = source.appendingPathComponent("metadata.txt")
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    try manager.createDirectory(at: destination, withIntermediateDirectories: false)
    try fixture(at: outside)
    try manager.createSymbolicLink(at: link, withDestinationURL: outside)
    try Data().write(to: unsupported)
    let files = [link, directory, unsupported, outside, source.appendingPathComponent("missing.png")]
    let result = await MediaTransfer().perform(
        action, files: files, from: FileAccess(url: source), to: FileAccess(url: destination))
    #expect(result.completed.isEmpty)
    #expect(result.failures.count == files.count)
    #expect(try manager.contentsOfDirectory(atPath: destination.path).isEmpty)
    for file in files.dropLast() { #expect(manager.fileExists(atPath: file.path)) }
}
