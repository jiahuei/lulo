import CoreGraphics
import CoreMedia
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

/// Ensures sampling stays away from the ends and invalid durations use the single-frame fallback.
@Test
func movieSampleTimes() {
    let duration = CMTime(seconds: 10, preferredTimescale: 600)
    #expect(MovieLoader.sampleTimes(duration).map(\.seconds) == [1, 3, 5, 7, 9])
    for invalid in [CMTime.zero, .indefinite, .invalid] {
        #expect(MovieLoader.sampleTimes(invalid).isEmpty)
    }
}

/// Ensures adding motion reuses the still, accounts for every frame and respects byte and refresh limits.
@Test
func movieAnimationCache() async throws {
    let url = try #require(Bundle.module.url(forResource: "pattern", withExtension: "mov", subdirectory: "Fixtures"))
    let access = FileAccess(url: url)
    let loader = ThumbnailLoader()
    let still = try await loader.load(at: url, access: access)
    #expect(still.frames.count == 1)
    let animated = try await loader.load(at: url, access: access, animateMovie: true)
    let frames = animated.frames
    #expect(frames.count == 5)
    #expect(frames.first === still.image)
    #expect(frames.allSatisfy { $0.width < $0.height && $0.height <= 320 })
    let cost = frames.reduce(0) { $0 + $1.bytesPerRow * $1.height }
    #expect(await loader.cachedBytes == cost)
    let reused = try await loader.load(at: url, access: access, animateMovie: true)
    #expect(reused.frames.last === frames.last)
    let refreshed = try await loader.load(at: url, access: access, generation: 1)
    #expect(refreshed.frames.count == 1 && refreshed.image !== still.image)
    #expect(await loader.cachedBytes == refreshed.image.bytesPerRow * refreshed.image.height)

    let small = ThumbnailLoader(byteLimit: cost - 1)
    let uncached = try await small.load(at: url, access: access, animateMovie: true)
    #expect(uncached.frames.count == 5)
    #expect(await small.cachedBytes == 0)
}
