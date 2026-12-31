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

/// Ensures shared RAW files and sidecars follow the selection once, even with dots in the base name.
@Test(arguments: [MediaTransfer.Action.copy, .move, .trash])
func galleryCompanions(_ action: MediaTransfer.Action) async throws {
    let root = try temporaryTestFolder()
    let manager = FileManager.default
    defer { try? manager.removeItem(at: root) }
    let destination = root.appendingPathComponent("Output", isDirectory: true)
    try manager.createDirectory(at: destination, withIntermediateDirectories: false)
    let selected = ["IMG.1.JPG", "IMG.1.png", "clip.MOV", "DSC.jpg"]
    let companions = [
        "IMG.1.RAF", "IMG.1.XmP", "IMG.1.JPG.pp3", "IMG.1.RAF.xmp", "clip.thm", "DSC.NEF", "DSC.AAE", "DSC.NEF.dop",
    ]
    let skipped = [
        "IMG.10.RAF", "IMG.1.txt", "IMG.1.MOV", "IMG.1.MOV.xmp", "clip.jpg", "clip.lrv", "elsewhere.xmp", ".DSC.xmp",
    ]
    for name in selected + companions + skipped {
        try Data(name.utf8).write(to: root.appendingPathComponent(name))
    }
    let link = root.appendingPathComponent("DSC.xmp")
    try manager.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("elsewhere.xmp"))
    let directory = root.appendingPathComponent("DSC.RAF", isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    let transfer = MediaTransfer { url in
        try FileManager.default.moveItem(at: url, to: destination.appendingPathComponent(url.lastPathComponent))
    }
    let files = selected.map { root.appendingPathComponent($0) }
    let batch = await transfer.prepare(files + [files[0]], from: FileAccess(url: root))
    #expect(batch.files.count == selected.count + companions.count)
    #expect(Set(batch.files.map(\.lastPathComponent)) == Set(selected + companions))
    // A file created while the confirmation sheet is open was never confirmed.
    let late = root.appendingPathComponent("DSC.dng")
    try Data([42]).write(to: late)
    let target = action == .trash ? nil : FileAccess(url: destination)
    let result = await transfer.perform(action, batch: batch, to: target)
    #expect(result.failures.isEmpty)
    #expect(result.completed == Set(batch.files))
    #expect(try Set(manager.contentsOfDirectory(atPath: destination.path)) == Set(selected + companions))
    for name in selected + companions {
        #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == Data(name.utf8))
        #expect(manager.fileExists(atPath: root.appendingPathComponent(name).path) == (action == .copy))
    }
    for name in skipped {
        #expect(try Data(contentsOf: root.appendingPathComponent(name)) == Data(name.utf8))
    }
    #expect(try Data(contentsOf: late) == Data([42]))
    #expect(manager.fileExists(atPath: directory.path))
    #expect(try manager.destinationOfSymbolicLink(atPath: link.path).hasSuffix("elsewhere.xmp"))
}

/// Ensures unchecked companions stay at the source and their destination names cannot block the selection.
@Test(arguments: [MediaTransfer.Action.copy, .move, .trash])
func transferWithoutCompanions(_ action: MediaTransfer.Action) async throws {
    let folder = try temporaryTestFolder()
    let manager = FileManager.default
    defer { try? manager.removeItem(at: folder) }
    let target = folder.appendingPathComponent("Output", isDirectory: true)
    try manager.createDirectory(at: target, withIntermediateDirectories: false)
    let photo = folder.appendingPathComponent("photo.jpg")
    let raw = folder.appendingPathComponent("photo.RAF")
    let xmp = folder.appendingPathComponent("photo.xmp")
    for file in [photo, raw, xmp] { try Data([1]).write(to: file) }
    let conflict = target.appendingPathComponent("photo.RAF")
    try Data([2]).write(to: conflict)
    let transfer = MediaTransfer { file in
        try FileManager.default.moveItem(at: file, to: target.appendingPathComponent(file.lastPathComponent))
    }
    let batch = await transfer.prepare([photo], from: FileAccess(url: folder))
    #expect(Set(batch.files) == [photo, raw, xmp])
    let destination = action == .trash ? nil : FileAccess(url: target)
    let result = await transfer.perform(action, batch: batch.limited(to: [photo]), to: destination)
    #expect(result.failures.isEmpty)
    #expect(result.completed == [photo])
    #expect(manager.fileExists(atPath: photo.path) == (action == .copy))
    #expect(try Data(contentsOf: raw) == Data([1]))
    #expect(try Data(contentsOf: xmp) == Data([1]))
    #expect(try Data(contentsOf: conflict) == Data([2]))
    #expect(try Set(manager.contentsOfDirectory(atPath: target.path)) == ["photo.jpg", "photo.RAF"])
}

/// Ensures a collision on any member leaves the whole set at the source while other sets still transfer.
@Test(arguments: [MediaTransfer.Action.copy, .move], ["a.jpg", "a.RAF", "a.xmp"])
func companionConflict(_ action: MediaTransfer.Action, conflict: String) async throws {
    let folder = try temporaryTestFolder()
    let manager = FileManager.default
    defer { try? manager.removeItem(at: folder) }
    let target = folder.appendingPathComponent("Target", isDirectory: true)
    try manager.createDirectory(at: target, withIntermediateDirectories: false)
    let names = ["a.jpg", "a.RAF", "a.xmp"]
    for name in names + ["b.jpg", "b.dng"] {
        try Data([1]).write(to: folder.appendingPathComponent(name))
    }
    let existing = target.appendingPathComponent(conflict)
    try Data([2]).write(to: existing)
    let files = ["a.jpg", "b.jpg"].map { folder.appendingPathComponent($0) }
    let result = await MediaTransfer().perform(
        action, files: files, from: FileAccess(url: folder), to: FileAccess(url: target))
    #expect(result.failures.count == 1)
    #expect(result.failures.first?.contains(conflict) == true)
    #expect(try Set(manager.contentsOfDirectory(atPath: target.path)) == [conflict, "b.jpg", "b.dng"])
    #expect(try Data(contentsOf: existing) == Data([2]))
    for name in names {
        #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data([1]))
    }
}

/// Ensures a replaced companion cannot redirect a confirmed deletion or remove its selected image.
@Test
func changedCompanionBeforeTrash() async throws {
    let root = try temporaryTestFolder()
    let manager = FileManager.default
    defer { try? manager.removeItem(at: root) }
    let image = root.appendingPathComponent("a.png")
    let raw = root.appendingPathComponent("a.RAF")
    let other = root.appendingPathComponent("b.mov")
    for file in [image, raw, other] { try Data([1]).write(to: file) }
    let transfer = MediaTransfer { _ in Issue.record("An invalid group reached Trash") }
    let batch = await transfer.prepare([image], from: FileAccess(url: root))
    try manager.removeItem(at: raw)
    try manager.createSymbolicLink(at: raw, withDestinationURL: other)
    let result = await transfer.perform(.trash, batch: batch)
    #expect(result.completed.isEmpty)
    #expect(result.failures.count == 1)
    #expect(try Data(contentsOf: image) == Data([1]))
    #expect(try Data(contentsOf: other) == Data([1]))
}
