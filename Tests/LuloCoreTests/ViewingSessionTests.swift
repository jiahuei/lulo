import Foundation
import Testing

@testable import LuloCore

private func entry(
    _ name: String, rating: Int? = nil, captured: Double? = nil, created: Double? = nil, read: Bool = false
) -> MediaEntry {
    let url = URL(fileURLWithPath: "/synthetic/\(name)")
    // Reading a file records its pixel dimensions, so `read` marks metadata that a listing keeps.
    return MediaEntry(
        url: url, format: MediaFormat(url: url)!,
        capturedAt: captured.map(Date.init(timeIntervalSince1970:)),
        createdAt: created.map(Date.init(timeIntervalSince1970:)), rating: rating,
        pixelSize: read ? CGSize(width: 3, height: 2) : nil)
}

private func names(_ session: ViewingSession) -> [String] {
    session.visibleEntries.map { $0.url.lastPathComponent }
}

/// Ensures gallery selection uses the current visible order and preserves viewer preferences and filters.
@Test
func gallerySelection() {
    let first = entry("a.png", rating: 5)
    let second = entry("b.png", rating: 5)
    let excluded = entry("c.jpg", rating: 1)
    var session = ViewingSession(preferences: Preferences(ascending: false))
    session.open(first)
    session.replaceEntries([first, second, excluded])
    session.filter = MediaFilter(ratings: [5], formats: [.png])
    session.sidebarVisible = true
    let generation = session.generation
    session.select(second.url)
    #expect(session.selectedURL == second.url)
    #expect(names(session) == ["b.png", "a.png"])
    #expect(session.filter == MediaFilter(ratings: [5], formats: [.png]))
    #expect(!session.preferences.ascending)
    #expect(session.sidebarVisible)
    #expect(session.generation == generation)
    session.select(excluded.url)
    session.select(entry("outside.png").url)
    #expect(session.selectedURL == second.url)
    session.navigate(1)
    #expect(session.selectedURL == first.url)
    session.filter.ratings = [2]
    session.reconcileSelection()
    session.select(first.url)
    #expect(session.selectedURL == nil)
}

/// Ensures every sort key reverses primary ordering and filename tie-breaks together.
@Test(arguments: SortMethod.allCases)
func sortInBothDirections(_ method: SortMethod) {
    let entries = [
        entry("b.png", rating: 2, captured: 20), entry("a.png", rating: 2, captured: 20),
        entry("c.jpg", rating: 1, captured: 10),
    ]
    var session = ViewingSession(preferences: Preferences(sort: method))
    session.replaceEntries(entries)
    let expected = method == .name ? ["a.png", "b.png", "c.jpg"] : ["c.jpg", "a.png", "b.png"]
    #expect(names(session) == expected)
    session.preferences.ascending = false
    #expect(names(session) == Array(expected.reversed()))
}

/// Ensures both parts of the thumbnail pass follow Gallery, including tie breaks and missing metadata.
@Test(arguments: SortMethod.allCases)
func entriesInDisplayOrderFollowsGallery(_ method: SortMethod) {
    let files = [
        entry("photo10.png", rating: 4, captured: 10), entry("photo3.jpg", rating: 4, created: 5),
        entry("photo2.png", rating: 4, captured: 10), entry("photo1.png", rating: 2, captured: 30),
        entry("photo11.jpg"), entry("photo5.png", rating: 5, captured: 20),
    ]
    for ascending in [true, false] {
        var session = ViewingSession(preferences: Preferences(sort: method, ascending: ascending))
        session.replaceEntries(files)
        let all = session.visibleEntries
        #expect(session.entriesInDisplayOrder == all)
        session.filter = MediaFilter(ratings: [4, 5], formats: [.png])
        let matches = session.visibleEntries
        #expect(matches.count == 3)
        #expect(session.entriesInDisplayOrder == matches + all.filter { !matches.contains($0) })
        session.filter = MediaFilter(formats: [.mov])
        #expect(session.visibleEntries.isEmpty)
        #expect(session.entriesInDisplayOrder == all)
    }
}

/// Ensures rating filters and order change together when a provisional listing receives its details.
@Test
func entriesInDisplayOrderAfterMetadata() {
    var session = ViewingSession(preferences: Preferences(sort: .rating, ascending: false))
    session.filter = MediaFilter(ratings: [3])
    session.showListing([pending("a.png"), pending("c.png"), pending("b.png")])
    #expect(session.entriesInDisplayOrder.map { $0.url.lastPathComponent } == ["c.png", "b.png", "a.png"])
    session.replaceEntries([entry("a.png", rating: 3), entry("c.png"), entry("b.png", rating: 5)])
    #expect(session.entriesInDisplayOrder.map { $0.url.lastPathComponent } == ["a.png", "b.png", "c.png"])
}

/// Ensures capture dates take precedence, creation dates provide fallback, and missing dates sort by filename.
@Test
func timeFallbackAndMissingValues() {
    var session = ViewingSession(preferences: Preferences(sort: .timeTaken))
    session.replaceEntries([
        entry("d.jpg"), entry("b.jpg", created: 20), entry("c.jpg"),
        entry("a.jpg", captured: 20, created: 100), entry("e.jpg", captured: 10),
    ])
    #expect(names(session) == ["e.jpg", "a.jpg", "b.jpg", "c.jpg", "d.jpg"])
    session.preferences.ascending = false
    #expect(names(session) == ["b.jpg", "a.jpg", "e.jpg", "d.jpg", "c.jpg"])
}

/// Ensures missing ratings remain a filename-ordered group after known ratings in either direction.
@Test
func missingRatings() {
    var session = ViewingSession(preferences: Preferences(sort: .rating))
    session.replaceEntries([entry("b.jpg"), entry("a.jpg"), entry("c.jpg", rating: 0), entry("d.jpg", rating: 5)])
    #expect(names(session) == ["c.jpg", "d.jpg", "a.jpg", "b.jpg"])
    session.preferences.ascending = false
    #expect(names(session) == ["d.jpg", "c.jpg", "b.jpg", "a.jpg"])
}

/// Ensures numeric filename ordering is natural and format aliases share one sort/filter type.
@Test
func filenamesAndAliases() {
    var session = ViewingSession()
    session.replaceEntries([entry("photo10.JPG"), entry("photo2.jpeg"), entry("photo1.jpg")])
    #expect(names(session) == ["photo1.jpg", "photo2.jpeg", "photo10.JPG"])
    #expect(MediaFormat(url: URL(fileURLWithPath: "/test.HEIC")) == .heif)
    #expect(MediaFormat(url: URL(fileURLWithPath: "/test.heif")) == .heif)
    #expect(MediaFormat(url: URL(fileURLWithPath: "/test.dng")) == nil)
}

/// Ensures exact ratings and file types intersect and excluding the selection picks the first remaining image.
@Test
func filteringAndSelection() {
    var session = ViewingSession()
    session.open(entry("a.jpg", rating: 5))
    session.replaceEntries([
        entry("a.jpg", rating: 5), entry("b.png", rating: 5), entry("c.png", rating: 3), entry("d.png"),
    ])
    session.filter = MediaFilter(ratings: [5], formats: [.png])
    session.reconcileSelection()
    #expect(names(session) == ["b.png"])
    #expect(session.selectedURL?.lastPathComponent == "b.png")
    session.filter.ratings = [0]
    session.reconcileSelection()
    #expect(names(session) == ["d.png"])
    session.filter.ratings = [4]
    session.reconcileSelection()
    #expect(session.visibleEntries.isEmpty)
    #expect(session.selectedURL == nil)
    session.navigate(1)
    #expect(session.selectedURL == nil)
    session.filter = MediaFilter()
    session.reconcileSelection()
    #expect(session.selectedURL?.lastPathComponent == "a.jpg")
}

/// Ensures checked values combine with OR within each group and AND across groups, including aliases and unrated.
@Test
func multipleFilterSelections() {
    var session = ViewingSession()
    let entries = [
        entry("a.jpg", rating: 4), entry("b.jpeg", rating: 5), entry("c.png", rating: 4),
        entry("d.heic", rating: 5), entry("e.heif", rating: 3), entry("f.png"), entry("g.png", rating: 0),
    ]
    session.open(entries[1])
    session.replaceEntries(entries)
    session.filter = MediaFilter(ratings: [4, 5], formats: [.jpeg, .png])
    session.reconcileSelection()
    #expect(names(session) == ["a.jpg", "b.jpeg", "c.png"])
    #expect(session.selectedURL == entries[1].url)
    session.navigate(1)
    #expect(session.selectedURL == entries[2].url)
    session.navigate(1)
    #expect(session.selectedURL == entries[0].url)

    session.filter.ratings.remove(4)
    session.reconcileSelection()
    #expect(names(session) == ["b.jpeg"])
    #expect(session.selectedURL == entries[1].url)
    session.filter.formats.insert(.heif)
    #expect(names(session) == ["b.jpeg", "d.heic"])
    session.filter.ratings = [0, 3]
    #expect(names(session) == ["e.heif", "f.png", "g.png"])

    session.filter.ratings = []
    #expect(names(session) == entries.map { $0.url.lastPathComponent })
    session.filter.formats = [.heif]
    #expect(names(session) == ["d.heic", "e.heif"])
    session.filter.formats.remove(.heif)
    #expect(names(session) == entries.map { $0.url.lastPathComponent })
    session.filter.ratings = [4, 5]
    #expect(names(session) == ["a.jpg", "b.jpeg", "c.png", "d.heic"])
    session.filter = MediaFilter()
    #expect(names(session) == entries.map { $0.url.lastPathComponent })
}

/// Ensures navigation wraps at both ends, preserves filters/preferences/sidebar, and handles a single match.
@Test
func wrappingNavigation() {
    var session = ViewingSession(preferences: Preferences(sort: .name, ascending: false))
    session.open(entry("b.png", rating: 5))
    session.replaceEntries([entry("a.png", rating: 5), entry("b.png", rating: 5), entry("c.jpg", rating: 5)])
    session.filter = MediaFilter(ratings: [5], formats: [.png])
    session.sidebarVisible = true
    session.navigate(-1)
    #expect(session.selectedURL?.lastPathComponent == "a.png")
    session.navigate(1)
    #expect(session.selectedURL?.lastPathComponent == "b.png")
    #expect(session.filter == MediaFilter(ratings: [5], formats: [.png]))
    #expect(session.sidebarVisible)
    #expect(!session.preferences.ascending)
    session.replaceEntries([entry("b.png", rating: 5)])
    session.navigate(1)
    session.navigate(-1)
    #expect(session.selectedURL?.lastPathComponent == "b.png")
}

/// Ensures saved preferences survive reconstruction and explicit opens while transient session state resets.
@Test
func preferencePersistenceAndSessionReset() throws {
    let name = "LuloTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(Preferences(defaults: defaults) == Preferences())
    // Legacy zoom defaults must not influence new viewer sessions.
    defaults.set("100%", forKey: "displayDefault")
    #expect(Preferences(defaults: defaults) == Preferences())
    let saved = Preferences(sort: .rating, ascending: false)
    saved.save(to: defaults)
    var session = ViewingSession(preferences: Preferences(defaults: defaults))
    #expect(session.preferences == saved)
    #expect(session.filter == MediaFilter())
    #expect(!session.sidebarVisible)
    session.filter = MediaFilter(ratings: [4, 5], formats: [.jpeg, .png])
    session.sidebarVisible = true
    let previousGeneration = session.generation
    session.open(entry("new.jpg"))
    #expect(session.generation != previousGeneration)
    #expect(session.preferences == saved)
    #expect(session.filter == MediaFilter())
    #expect(!session.sidebarVisible)
    #expect(session.selectedURL?.lastPathComponent == "new.jpg")
    defaults.set("invalid", forKey: "sortMethod")
    #expect(Preferences(defaults: defaults).sort == .name)
}

/// Ensures mixed missing and present metadata produces a transitive total ordering for every input permutation.
@Test
func missingMetadataOrderIsStable() {
    let a = entry("a.jpg", captured: 30)
    let b = entry("b.jpg")
    let c = entry("c.jpg", captured: 10)
    for input in [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]] {
        var session = ViewingSession(preferences: Preferences(sort: .timeTaken))
        session.replaceEntries(input)
        #expect(names(session) == ["c.jpg", "a.jpg", "b.jpg"])
    }
}

/// Ensures retained ordering refreshes for entry metadata, nested filter/sort changes, replacement, and reopen.
@Test
func retainedOrderTracksEveryInput() {
    var session = ViewingSession(preferences: Preferences(sort: .rating))
    session.open(entry("a.jpg", rating: 1))
    session.replaceEntries([entry("a.jpg", rating: 1), entry("b.jpg", rating: 2)])
    session.updateEntry(entry("a.jpg", rating: 3))
    #expect(names(session) == ["b.jpg", "a.jpg"])
    session.filter.ratings = [2]
    session.reconcileSelection()
    #expect(names(session) == ["b.jpg"])
    session.updateEntry(entry("b.jpg", rating: 4))
    #expect(session.visibleEntries.isEmpty)
    #expect(session.selectedURL == nil)
    session.filter = MediaFilter()
    session.reconcileSelection()
    session.preferences.ascending = false
    #expect(names(session) == ["b.jpg", "a.jpg"])
    session.updateEntry(entry("a.jpg", rating: 5))
    #expect(names(session) == ["a.jpg", "b.jpg"])
    var copy = session
    copy.preferences.sort = .name
    #expect(names(copy) == ["b.jpg", "a.jpg"])
    session.replaceEntries([entry("c.jpg", rating: 5)])
    #expect(names(copy) == ["b.jpg", "a.jpg"])
    #expect(names(session) == ["c.jpg"])
    session.open(entry("new.png"))
    #expect(names(session) == ["new.png"])
    session.open(nil)
    #expect(session.visibleEntries.isEmpty)
}

/// Ensures Trash selects the next image matching multiple ratings/types, wraps, and preserves preferences.
@Test(arguments: [true, false])
func removalPreservesNavigation(_ ascending: Bool) {
    var session = ViewingSession(preferences: Preferences(ascending: ascending))
    let first = entry("a.png", rating: 4)
    let middle = entry("b.jpeg", rating: 5)
    let last = entry("c.png", rating: 5)
    let excluded = entry("d.jpg", rating: 1)
    session.open(middle)
    session.replaceEntries([first, middle, last, excluded])
    session.filter = MediaFilter(ratings: [4, 5], formats: [.jpeg, .png])
    session.sidebarVisible = true
    let generation = session.generation
    session.removeEntry(at: middle.url)
    #expect(session.selectedURL == (ascending ? last.url : first.url))
    #expect(names(session) == (ascending ? ["a.png", "c.png"] : ["c.png", "a.png"]))
    session.removeEntry(at: session.selectedURL!)
    #expect(session.selectedURL == (ascending ? first.url : last.url))
    session.removeEntry(at: session.selectedURL!)
    #expect(session.selectedURL == nil)
    #expect(session.visibleEntries.isEmpty)
    #expect(session.entries == [excluded])
    #expect(session.filter == MediaFilter(ratings: [4, 5], formats: [.jpeg, .png]))
    #expect(session.preferences == Preferences(ascending: ascending))
    #expect(session.sidebarVisible)
    #expect(session.generation == generation)
    session.filter = MediaFilter()
    session.reconcileSelection()
    #expect(session.selectedURL == excluded.url)
    session.removeEntry(at: excluded.url)
    #expect(session.entries.isEmpty)
    #expect(session.selectedURL == nil)
}

/// Ensures completing a trash operation after navigation does not replace a still-valid selection.
@Test
func removalRetainsAnotherSelection() {
    let first = entry("a.png")
    let second = entry("b.png")
    var session = ViewingSession()
    session.open(second)
    session.replaceEntries([first, second])
    session.removeEntry(at: first.url)
    #expect(session.selectedURL == second.url)
    session.removeEntry(at: first.url)
    #expect(session.entries == [second])
    #expect(session.selectedURL == second.url)
}

private func pending(_ name: String, created: Double? = nil) -> MediaEntry {
    let url = URL(fileURLWithPath: "/synthetic/\(name)")
    return MediaEntry(
        url: url, format: MediaFormat(url: url)!, createdAt: created.map(Date.init(timeIntervalSince1970:)),
        metadataPending: true)
}

/// Ensures a folder listing shows every file at once, and that a default selection follows the final order.
@Test
func listingDefaultSelectionFollowsFinalOrder() {
    var session = ViewingSession(preferences: Preferences(sort: .rating, ascending: false))
    session.open(nil)
    session.showListing([pending("a.png"), pending("b.png"), pending("c.png")])
    #expect(names(session) == ["c.png", "b.png", "a.png"])
    #expect(session.selectedURL?.lastPathComponent == "c.png")
    // A restarted scan lists the folder again. The selection is still the default one.
    session.showListing([pending("a.png"), pending("b.png"), pending("c.png"), pending("d.png")])
    #expect(session.selectedURL?.lastPathComponent == "d.png")
    session.replaceEntries([
        entry("a.png", rating: 5), entry("b.png", rating: 1), entry("c.png", rating: 3), entry("d.png"),
    ])
    #expect(names(session) == ["a.png", "c.png", "b.png", "d.png"])
    #expect(session.selectedURL?.lastPathComponent == "a.png")
    // A later refresh keeps the selection, as before.
    session.replaceEntries([entry("a.png", rating: 1), entry("c.png", rating: 3)])
    #expect(session.selectedURL?.lastPathComponent == "a.png")
}

/// Ensures an image that the user selected or opened before the metadata arrived stays selected.
@Test
func listingKeepsChosenSelection() {
    let files = [entry("a.png", rating: 5), entry("b.png", rating: 1), entry("c.png", rating: 3)]
    let listing = files.map { pending($0.url.lastPathComponent) }
    var session = ViewingSession(preferences: Preferences(sort: .rating, ascending: false))
    session.open(nil)
    session.showListing(listing)
    // Selecting the image that is already the default counts as a choice.
    session.select(files[2].url)
    session.replaceEntries(files)
    #expect(session.selectedURL == files[2].url)

    session.open(nil)
    session.showListing(listing)
    session.navigate(1)
    session.replaceEntries(files)
    #expect(session.selectedURL == files[1].url)

    session.open(entry("b.png", rating: 1, read: true))
    session.showListing(listing)
    #expect(session.entries.first { $0.url == files[1].url }?.rating == 1)
    session.replaceEntries(files)
    #expect(session.selectedURL == files[1].url)
}

/// Ensures a rating that is not read yet matches no rating filter, including the filter for unrated images.
@Test
func pendingRatingMatchesNoRatingFilter() {
    var session = ViewingSession()
    // A directly opened image's rating is unknown until it is read.
    session.open(pending("a.png"))
    session.filter = MediaFilter(ratings: [0])
    #expect(session.visibleEntries.isEmpty)
    session.updateEntry(entry("a.png", read: true))
    #expect(names(session) == ["a.png"])
    session.open(nil)
    session.filter = MediaFilter(ratings: [0])
    session.showListing([pending("a.png"), pending("b.jpg")])
    #expect(session.visibleEntries.isEmpty)
    #expect(session.selectedURL == nil)
    session.replaceEntries([entry("a.png"), entry("b.jpg", rating: 4)])
    #expect(names(session) == ["a.png"])
    #expect(session.selectedURL?.lastPathComponent == "a.png")
    session.filter = MediaFilter(formats: [.jpeg])
    session.showListing([pending("a.png"), pending("b.jpg"), pending("c.jpg")])
    #expect(names(session) == ["b.jpg", "c.jpg"])
}

/// Ensures decoding one image during a scan does not move it, so Next continues in the listed order.
@Test
func openingImageKeepsListingOrder() {
    var session = ViewingSession(preferences: Preferences(sort: .rating, ascending: false))
    session.open(nil)
    session.showListing([pending("a.png"), pending("b.png"), pending("c.png")])
    #expect(names(session) == ["c.png", "b.png", "a.png"])
    session.select(URL(fileURLWithPath: "/synthetic/b.png"))
    session.updateEntry(entry("b.png", rating: 1))
    #expect(names(session) == ["c.png", "b.png", "a.png"])
    session.navigate(1)
    #expect(session.selectedURL?.lastPathComponent == "a.png")

    session.preferences = Preferences(sort: .timeTaken)
    session.open(nil)
    session.showListing([pending("a.png", created: 10), pending("b.png", created: 20), pending("c.png", created: 30)])
    session.select(URL(fileURLWithPath: "/synthetic/b.png"))
    // The capture date is earlier than every creation date, but the other files' capture dates are unknown.
    session.updateEntry(entry("b.png", captured: 5, created: 20))
    #expect(names(session) == ["a.png", "b.png", "c.png"])
    session.navigate(1)
    #expect(session.selectedURL?.lastPathComponent == "c.png")
    session.select(URL(fileURLWithPath: "/synthetic/b.png"))
    session.replaceEntries([
        entry("a.png", created: 10), entry("b.png", captured: 5, created: 20), entry("c.png", created: 30),
    ])
    #expect(names(session) == ["b.png", "a.png", "c.png"])
    #expect(session.selectedURL?.lastPathComponent == "b.png")
}

/// Ensures decoding every image before the scan finishes, including the last pending one, keeps the listed order
/// until the scan's result arrives, and that the final order keeps the image the user reached.
@Test
func decodingEveryImageKeepsListingOrder() {
    let ratings = [
        entry("c.png", rating: 1, read: true), entry("b.png", rating: 3, read: true),
        entry("a.png", rating: 5, read: true),
    ]
    let times = [
        entry("a.png", captured: 30, created: 1, read: true), entry("b.png", captured: 20, created: 2, read: true),
        entry("c.png", captured: 10, created: 3, read: true),
    ]
    let cases: [(Preferences, [MediaEntry], listed: [String], final: [String])] = [
        (
            Preferences(sort: .rating, ascending: false), ratings, ["c.png", "b.png", "a.png"],
            ["a.png", "b.png", "c.png"]
        ),
        (Preferences(sort: .timeTaken), times, ["a.png", "b.png", "c.png"], ["c.png", "b.png", "a.png"]),
    ]
    for (preferences, decoded, listed, final) in cases {
        var session = ViewingSession(preferences: preferences)
        session.open(nil)
        session.showListing(
            decoded.map {
                MediaEntry(url: $0.url, format: $0.format, createdAt: $0.createdAt, metadataPending: true)
            })
        // Open each image in the listed order. The last decode leaves no pending entry, but the scan is not done.
        for entry in decoded {
            session.select(entry.url)
            session.updateEntry(entry)
            #expect(names(session) == listed)
        }
        session.navigate(1)
        #expect(session.selectedURL?.lastPathComponent == listed[0])
        session.replaceEntries(decoded)
        #expect(names(session) == final)
        #expect(session.selectedURL?.lastPathComponent == listed[0])
    }
}

/// Ensures a listing replaces entries whose metadata is still unknown, such as a directly opened image or an earlier listing.
@Test
func listingReplacesPendingEntries() {
    var session = ViewingSession(preferences: Preferences(sort: .timeTaken))
    // The directly opened image is not decoded yet, so the listing's creation date applies.
    session.open(entry("b.png"))
    session.showListing([pending("a.png", created: 10), pending("b.png", created: 5)])
    #expect(names(session) == ["b.png", "a.png"])
    session.filter = MediaFilter(ratings: [0])
    #expect(session.visibleEntries.isEmpty)

    // A restarted scan lists a file that was replaced after the first listing.
    session.filter = MediaFilter()
    session.showListing([pending("a.png", created: 30), pending("b.png", created: 5)])
    #expect(names(session) == ["b.png", "a.png"])
    session.showListing([pending("a.png", created: 1), pending("b.png", created: 5)])
    #expect(names(session) == ["a.png", "b.png"])
}

/// Ensures a selection that a filter moved during a scan still follows the final order, unless the user chose it.
@Test
func filterKeepsSelectionAutomatic() {
    let files = [entry("a.png", rating: 5), entry("b.png", rating: 1), entry("c.jpg", rating: 3)]
    let listing = [pending("a.png"), pending("b.png"), pending("c.jpg")]
    for (choosesImage, choosesHidden) in [(false, false), (true, false), (false, true)] {
        var session = ViewingSession(preferences: Preferences(sort: .rating, ascending: false))
        session.open(nil)
        session.showListing(listing)
        #expect(session.selectedURL == files[2].url)
        // An explicit choice that the filter hides no longer counts once the filter picks another image.
        if choosesHidden { session.select(files[2].url) }
        session.filter = MediaFilter(formats: [.png])
        session.reconcileSelection()
        #expect(session.selectedURL == files[1].url)
        if choosesImage { session.select(files[1].url) }
        session.replaceEntries(files)
        #expect(names(session) == ["a.png", "b.png"])
        #expect(session.selectedURL == (choosesImage ? files[1].url : files[0].url))
    }
}

/// Ensures a restarted scan keeps metadata read from an unchanged file, but not from a file that was replaced.
@Test
func listingDropsMetadataOfReplacedFiles() {
    var session = ViewingSession(preferences: Preferences(sort: .timeTaken))
    session.open(nil)
    session.showListing([pending("a.png", created: 1), pending("b.png", created: 2)])
    session.updateEntry(entry("a.png", rating: 5, created: 1, read: true))
    session.showListing([pending("a.png", created: 1), pending("b.png", created: 2)])
    #expect(session.entries.first?.rating == 5)
    // The replacement has a later creation date, so the rating read from the old file no longer applies.
    session.showListing([pending("a.png", created: 3), pending("b.png", created: 2)])
    #expect(names(session) == ["b.png", "a.png"])
    session.filter = MediaFilter(ratings: [5])
    #expect(session.visibleEntries.isEmpty)
}

/// Ensures Shift ranges grow, shrink and reverse around the original anchor in the filtered sort order.
@Test
func galleryRangeSelection() {
    let files = (1...5).map { entry("photo\($0).jpg", rating: $0) }
    var session = ViewingSession(preferences: Preferences(ascending: false))
    session.filter.ratings = [1, 3, 4, 5]
    session.replaceEntries(files)
    session.select(files[3].url)
    session.select(files[0].url, extending: true)
    #expect(session.selectedURLs == [files[3].url, files[2].url, files[0].url])
    session.select(files[2].url, extending: true)
    #expect(session.selectedURLs == [files[3].url, files[2].url])
    session.select(files[4].url, extending: true)
    #expect(session.selectedURLs == [files[3].url, files[4].url])
    #expect(session.selectedURL == files[4].url)
    session.navigate(1)
    #expect(session.selectedURLs == [files[3].url])
}

/// Ensures a shortlist survives reordering, loses hidden files and never adds new matches on refresh.
@Test
func gallerySelectionTracksVisibleFiles() {
    let files = (1...5).map { entry("photo\($0).jpg", rating: $0) }
    var session = ViewingSession()
    session.filter.ratings = [3, 4, 5]
    session.replaceEntries(files)
    session.selectFiles([files[0].url, files[2].url, files[4].url], focusing: files[4].url)
    session.preferences.ascending = false
    session.replaceEntries(files + [entry("new.jpg", rating: 5)])
    #expect(session.selectedURLs == [files[2].url, files[4].url])
    session.filter.ratings = [3, 4]
    session.reconcileSelection()
    #expect(session.selectedURLs == [files[2].url])
    #expect(session.selectedURL == files[2].url)
    session.filter.ratings = []
    session.reconcileSelection()
    #expect(session.selectedURLs == [files[2].url])
    session.changeFolder()
    #expect(session.selectedURLs.isEmpty)
}

/// Ensures a partial move keeps failures selected and a complete move advances to the next match.
@Test
func galleryMoveSelection() {
    let files = (1...5).map { entry("photo\($0).jpg", rating: $0) }
    var session = ViewingSession()
    session.filter.ratings = [1, 2, 3, 5]
    session.replaceEntries(files)
    session.select(files[1].url)
    session.select(files[2].url, extending: true)
    session.removeEntries(at: [files[2].url])
    #expect(session.selectedURLs == [files[1].url])
    #expect(session.selectedURL == files[1].url)
    session.removeEntries(at: [files[1].url])
    #expect(session.selectedURLs == [files[4].url])
    session.select(files[0].url, extending: true)
    session.removeEntries(at: session.selectedURLs)
    #expect(session.selectedURLs.isEmpty)
    #expect(session.entries == [files[3]])
}
