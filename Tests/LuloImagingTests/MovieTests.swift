import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import LuloCore
import Testing

@testable import LuloImaging

private func movieFixture(_ name: String = "pattern.mov") throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
}

/// Ensures playback and preview assets cannot follow external media references or open remote URLs.
@Test
func movieAssetRestrictions() throws {
    let remote = try #require(URL(string: "https://example.invalid/clip.mov"))
    #expect(throws: MediaLoadError.self) { try MovieLoader.asset(at: remote) }
    let asset = try MovieLoader.asset(at: movieFixture())
    #expect(asset.referenceRestrictions == .forbidAll)
}

/// Ensures discovery and thumbnail extraction preserve a rotated movie and share its bounded frame across requests.
@Test
func movieDiscoveryAndThumbnails() async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try movieFixture()
    let movie = folder.appendingPathComponent("video.MOV")
    try FileManager.default.copyItem(at: source, to: movie)
    try fixture(at: folder.appendingPathComponent("photo.png"))
    let album = folder.appendingPathComponent("album.mov", isDirectory: true)
    try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
    let (entries, folders) = try MediaLoader.contents(
        of: folder,
        onListing: { listing in
            #expect(listing.media.filter(\.metadataPending).map(\.format) == [.png])
            #expect(listing.media.contains { $0.url == movie })
        })
    #expect(!entries.contains { $0.metadataPending })
    #expect(folders == [album])
    #expect(Set(entries.map(\.format)) == [.mov, .png])
    let entry = try #require(entries.first { $0.url == movie })
    #expect(entry.rating == nil)
    #expect(entry.createdAt != nil)
    #expect(throws: MediaLoadError.self) { try ImageLoader.decode(at: movie) }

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

/// Ensures the supplied 4K H.264 and HEVC clips have playable tracks and bounded movie previews.
@Test(arguments: [
    ("H264-420-8bit-LongGOP-AAC.mp4", MediaFormat.mp4),
    ("H264-420-8bit-LongGOP-PCM.MOV", MediaFormat.mov),
    ("H265-420-10bit-LongGOP-PCM.MOV", MediaFormat.mov),
])
func suppliedMoviePreviews(_ name: String, format: MediaFormat) async throws {
    let url = try movieFixture(name)
    let original = try Data(contentsOf: url)
    #expect(try MediaLoader.validateFormat(url) == format)
    #expect(throws: MediaLoadError.self) { try ImageLoader.decode(at: url) }
    let asset = try MovieLoader.asset(at: url)
    let playable = try await asset.load(.isPlayable)
    #expect(playable)
    let videos = try await asset.loadTracks(withMediaType: .video)
    let video = try #require(videos.first)
    let size = try await video.load(.naturalSize)
    #expect(size == CGSize(width: 3840, height: 2160))
    let audio = try await asset.loadTracks(withMediaType: .audio)
    #expect(!audio.isEmpty)

    let loader = ThumbnailLoader()
    let access = FileAccess(url: url)
    let animation = try await loader.load(at: url, access: access, animateMovie: true)
    #expect(animation.frames.count == 5)
    #expect(animation.frames.allSatisfy { $0.width == 320 && $0.height == 180 })
    #expect(try Data(contentsOf: url) == original)
}

/// Ensures a damaged movie remains selectable, invalidates cached pixels and can recover after replacement.
@Test(arguments: ["pattern.mov", "H264-420-8bit-LongGOP-AAC.mp4"])
func movieThumbnailRecovery(_ name: String) async throws {
    let folder = try temporaryTestFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = folder.appendingPathComponent(name)
    let source = try movieFixture(name)
    let bytes = try Data(contentsOf: source)
    try bytes.write(to: movie)
    let access = FileAccess(url: movie)
    let loader = ThumbnailLoader()
    let frame = try await loader.load(at: movie, access: access)
    try Data("damaged movie".utf8).write(to: movie)
    #expect(try MediaLoader.discover(in: folder).first?.url == movie)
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
    #expect(MovieLoader.samples(for: duration).times.map(\.seconds) == [1, 3, 5, 7, 9])
    for invalid in [CMTime.zero, .indefinite, .invalid] {
        let samples = MovieLoader.samples(for: invalid)
        #expect(samples.times.isEmpty)
        #expect(samples.tolerance == .zero)
    }
}

/// Ensures the five sample windows stay separate and extend at most half a second from their targets.
@Test
func movieSampleTolerance() {
    for (duration, expected) in [(0.5, 0.025), (10.0, 0.5), (120.0, 0.5)] {
        let (times, tolerance) = MovieLoader.samples(for: CMTime(seconds: duration, preferredTimescale: 600))
        #expect(tolerance.seconds == expected)
        for (earlier, later) in zip(times, times.dropFirst()) {
            #expect(earlier + tolerance < later - tolerance)
        }
    }
}

/// Ensures nearby frames from a single long GOP remain distinct and in chronological order.
@Test
func longGOPAnimationOrder() async throws {
    let url = try movieFixture("long-gop.mp4")
    let animation = try await ThumbnailLoader().load(at: url, access: FileAccess(url: url), animateMovie: true)
    // Every frame of the synthetic clip is a uniform gray, brighter than the previous frame.
    let context = try #require(
        CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    let pixel = try #require(context.data)
    let levels = animation.frames.map { frame in
        context.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel.load(as: UInt8.self)
    }
    #expect(levels.count == 5)
    for (earlier, later) in zip(levels, levels.dropFirst()) {
        #expect(earlier < later)
    }
}

/// Ensures adding motion reuses the rotated still and charges every retained frame exactly once.
@Test
func movieAnimationCache() async throws {
    let url = try movieFixture()
    let access = FileAccess(url: url)
    let loader = ThumbnailLoader()
    let still = try await loader.load(at: url, access: access)
    #expect(still.frames.count == 1)
    let animated = try await loader.load(at: url, access: access, animateMovie: true)
    let frames = animated.frames
    #expect(frames.count == 5)
    #expect(frames.first === still.image)
    #expect(frames.allSatisfy { $0.width < $0.height && $0.height <= 320 })
    let cost = animated.byteCost
    #expect(cost == frames.reduce(0) { $0 + $1.bytesPerRow * $1.height })
    #expect(await loader.cachedBytes == cost)
    let reused = try await loader.load(at: url, access: access, animateMovie: true)
    #expect(reused.frames.last === frames.last)
}

/// Ensures callers with a poster-only byte budget retain it when a larger animation cannot be cached.
@Test
func oversizedMovieAnimationKeepsPoster() async throws {
    let url = try movieFixture()
    let access = FileAccess(url: url)
    let still = try await ThumbnailLoader().load(at: url, access: access)
    let small = ThumbnailLoader(byteLimit: still.byteCost)
    let poster = try await small.load(at: url, access: access)
    let uncached = try await small.load(at: url, access: access, animateMovie: true)
    #expect(uncached.frames.count == 5)
    #expect(await small.cachedBytes == poster.byteCost)
    let retained = try await small.load(at: url, access: access)
    #expect(retained.image === poster.image)
}

/// Ensures cancelling an in-progress animation reaches its decoder and preserves the cached poster.
@Test
func cancelledMovieAnimationKeepsPoster() async throws {
    let url = try movieFixture()
    let access = FileAccess(url: url)
    let started = AsyncStream<Void>.makeStream()
    let finish = AsyncStream<Void>.makeStream()
    let loader = ThumbnailLoader(
        byteLimit: 4 * 1024 * 1024,
        decodeMovie: { url, still, preview in
            guard preview == .animation else {
                return try await MovieLoader.thumbnail(at: url, still: nil, preview: preview)
            }
            started.continuation.yield()
            for await _ in finish.stream { break }
            #expect(Task.isCancelled)
            try Task.checkCancellation()
            return try #require(still)
        },
        decode: { try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0)) })
    let poster = try await loader.load(at: url, access: access)
    let request = Task { try await loader.load(at: url, access: access, animateMovie: true) }
    for await _ in started.stream { break }
    request.cancel()
    finish.continuation.finish()
    await #expect(throws: CancellationError.self) { try await request.value }
    let retained = try await loader.load(at: url, access: access)
    #expect(retained.image === poster.image)
    #expect(retained.frames.count == 1)
    #expect(await loader.cachedBytes == poster.byteCost)
}
