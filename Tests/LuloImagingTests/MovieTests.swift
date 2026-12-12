import Foundation
import LuloCore
import Testing

@testable import LuloImaging

/// Ensures discovery and thumbnail extraction preserve a rotated movie and share its bounded frame across requests.
@Test
func movieDiscoveryAndThumbnails() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try #require(Bundle.module.url(forResource: "pattern", withExtension: "mov", subdirectory: "Fixtures"))
    let movie = folder.appendingPathComponent("video.MOV")
    try FileManager.default.copyItem(at: source, to: movie)
    try fixture(at: folder.appendingPathComponent("photo.png"))
    let entries = try ImageLoader.discover(in: folder)
    #expect(Set(entries.map(\.format)) == [.mov, .png])
    let entry = try #require(entries.first { $0.url == movie })
    #expect(entry.rating == nil)
    #expect(entry.createdAt != nil)
    #expect(throws: ImageLoadError.self) { try ImageLoader.decode(at: movie) }

    let loader = ThumbnailLoader()
    let access = FileAccess(url: folder)
    async let first = loader.load(at: movie, access: access)
    async let second = loader.load(at: movie, access: access)
    let (frame, reused) = try await (first, second)
    #expect(frame.image === reused.image)
    #expect(frame.image.height <= 320)
    #expect(abs(Double(frame.image.width) / Double(frame.image.height) - 9.0 / 16.0) < 0.01)
    #expect(await loader.cachedBytes == frame.image.bytesPerRow * frame.image.height)
    #expect(try Data(contentsOf: source) == Data(contentsOf: movie))
}

/// Ensures a damaged movie remains selectable, invalidates cached pixels and can recover after replacement.
@Test
func movieThumbnailRecovery() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = folder.appendingPathComponent("video.mov")
    let source = try #require(Bundle.module.url(forResource: "pattern", withExtension: "mov", subdirectory: "Fixtures"))
    let bytes = try Data(contentsOf: source)
    try bytes.write(to: movie)
    let access = FileAccess(url: movie)
    let loader = ThumbnailLoader()
    let frame = try await loader.load(at: movie, access: access)
    try Data("damaged movie".utf8).write(to: movie)
    #expect(try ImageLoader.discover(in: folder).first?.url == movie)
    await #expect(throws: (any Error).self) { try await loader.load(at: movie, access: access) }
    #expect(await loader.cachedBytes == 0)
    try bytes.write(to: movie)
    let recovered = try await loader.load(at: movie, access: access)
    #expect(recovered.image !== frame.image)
}
