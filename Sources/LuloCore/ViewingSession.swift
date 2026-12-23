import Foundation

public enum MediaFormat: String, CaseIterable, Sendable {
    case jpeg = "JPEG"
    case png = "PNG"
    case heif = "HEIF"
    case bmp = "BMP"
    case jpegXL = "JPEG XL"
    case webP = "WebP"
    case mov = "MOV"
    case mp4 = "MP4"

    public var isMovie: Bool { self == .mov || self == .mp4 }

    public static func isMovie(_ url: URL?) -> Bool {
        url.flatMap(Self.init(url:))?.isMovie == true
    }

    public init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": self = .jpeg
        case "png": self = .png
        case "heic", "heif": self = .heif
        case "bmp": self = .bmp
        case "jxl": self = .jpegXL
        case "webp": self = .webP
        case "mov": self = .mov
        case "mp4": self = .mp4
        default: return nil
        }
    }
}

public struct MediaEntry: Equatable, Sendable {
    public let url: URL
    public let format: MediaFormat
    public let capturedAt: Date?
    public let createdAt: Date?
    public let rating: Int?
    public let pixelSize: CGSize?
    /// The file is listed, but its capture date, rating and dimensions have not been read yet.
    /// Lulo reads no image metadata from movies, so they count as unrated from the first listing.
    public let metadataPending: Bool

    public init(
        url: URL, format: MediaFormat, capturedAt: Date? = nil, createdAt: Date? = nil,
        rating: Int? = nil, pixelSize: CGSize? = nil, metadataPending: Bool = false
    ) {
        self.url = url
        self.format = format
        self.capturedAt = capturedAt
        self.createdAt = createdAt
        self.rating = rating
        self.pixelSize = pixelSize
        self.metadataPending = metadataPending && !format.isMovie
    }
}

public enum SortMethod: String, CaseIterable, Sendable {
    case name = "Name"
    case timeTaken = "Time Taken"
    case rating = "Star Rating"
    case fileType = "File Type"
}

public struct Preferences: Equatable, Sendable {
    public var sort: SortMethod
    public var ascending: Bool
    public var blurredBackground: Bool
    public var animateVideoThumbnails: Bool
    public var galleryLayout: GalleryLayout
    public var rowsTargetHeight: Double
    public var previewTileSize: Double

    public init(
        sort: SortMethod = .name, ascending: Bool = true,
        blurredBackground: Bool = false, animateVideoThumbnails: Bool = true, galleryLayout: GalleryLayout = .preview,
        rowsTargetHeight: Double = 200, previewTileSize: Double = 128
    ) {
        self.sort = sort
        self.ascending = ascending
        self.blurredBackground = blurredBackground
        self.animateVideoThumbnails = animateVideoThumbnails
        self.galleryLayout = galleryLayout
        self.rowsTargetHeight = GalleryLayout.rows.snappedSize(rowsTargetHeight)
        self.previewTileSize = GalleryLayout.preview.snappedSize(previewTileSize)
    }

    public init(defaults: UserDefaults) {
        sort = defaults.string(forKey: "sortMethod").flatMap(SortMethod.init(rawValue:)) ?? .name
        ascending = defaults.object(forKey: "sortAscending") as? Bool ?? true
        blurredBackground = defaults.bool(forKey: "blurredBackground")
        animateVideoThumbnails = defaults.object(forKey: "animateVideoThumbnails") as? Bool ?? true
        galleryLayout = defaults.string(forKey: "galleryLayout").flatMap(GalleryLayout.init(rawValue:)) ?? .preview
        rowsTargetHeight = GalleryLayout.rows.snappedSize(defaults.object(forKey: "rowsTargetHeight") as? Double ?? 200)
        previewTileSize = GalleryLayout.preview.snappedSize(
            defaults.object(forKey: "previewTileSize") as? Double ?? 128)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(sort.rawValue, forKey: "sortMethod")
        defaults.set(ascending, forKey: "sortAscending")
        defaults.set(blurredBackground, forKey: "blurredBackground")
        defaults.set(animateVideoThumbnails, forKey: "animateVideoThumbnails")
        defaults.set(galleryLayout.rawValue, forKey: "galleryLayout")
        defaults.set(rowsTargetHeight, forKey: "rowsTargetHeight")
        defaults.set(previewTileSize, forKey: "previewTileSize")
    }
}

/// Checked values in each group; an empty set leaves that group unrestricted.
public struct MediaFilter: Equatable, Sendable {
    public var ratings: Set<Int>
    public var formats: Set<MediaFormat>

    public var activeCount: Int { ratings.count + formats.count }

    public init(ratings: Set<Int> = [], formats: Set<MediaFormat> = []) {
        self.ratings = ratings
        self.formats = formats
    }
}

public struct ViewingSession: Sendable {
    public var preferences: Preferences {
        didSet {
            if preferences.sort != oldValue.sort || preferences.ascending != oldValue.ascending {
                rebuildVisibleEntries()
            }
        }
    }
    public var filter = MediaFilter() {
        didSet { if filter != oldValue { rebuildVisibleEntries() } }
    }
    public var sidebarVisible = false
    public private(set) var entries: [MediaEntry] = []
    /// The focused file drives the viewer and Preview even when Gallery selects several files.
    public private(set) var selectedURL: URL?
    public private(set) var selectedURLs: Set<URL> = []
    private var rangeAnchor: URL?
    public private(set) var generation = 0
    /// Whether the selection was made automatically while a folder listing waits for metadata.
    /// Selecting, navigating or opening a file makes it the user's choice.
    private var selectionIsAutomatic = false
    /// Whether the entries come from a folder listing whose scan has not finished. Until it finishes, one rule
    /// orders every entry, so decoding images one at a time, including the last pending one, cannot move them.
    private var orderIsProvisional = false

    public init(preferences: Preferences = Preferences()) {
        self.preferences = preferences
    }

    // Navigation and status reads share the same order; only its inputs trigger sorting.
    public private(set) var visibleEntries: [MediaEntry] = []

    /// Match the grid first, then apply the same sort and direction to files hidden by filters.
    public var entriesInDisplayOrder: [MediaEntry] {
        guard visibleEntries.count != entries.count else { return visibleEntries }
        return visibleEntries + sorted(entries.filter { !matchesFilter($0) })
    }

    private mutating func rebuildVisibleEntries() {
        visibleEntries = sorted(entries.filter(matchesFilter))
    }

    private func matchesFilter(_ entry: MediaEntry) -> Bool {
        // A pending rating is unknown, so it must not match the filter for unrated files.
        (filter.ratings.isEmpty || (!entry.metadataPending && filter.ratings.contains(entry.rating ?? 0)))
            && (filter.formats.isEmpty || filter.formats.contains(entry.format))
    }

    private func sorted(_ files: [MediaEntry]) -> [MediaEntry] {
        files.sorted { left, right in
            let comparison: ComparisonResult
            switch preferences.sort {
            case .name: comparison = .orderedSame
            case .fileType: comparison = left.format.rawValue.compare(right.format.rawValue)
            case .rating:
                comparison = orderIsProvisional ? .orderedSame : compareOptional(left.rating, right.rating)
            case .timeTaken:
                comparison =
                    orderIsProvisional
                    ? compareOptional(left.createdAt, right.createdAt)
                    : compareOptional(left.capturedAt ?? left.createdAt, right.capturedAt ?? right.createdAt)
            }
            // A fixed missing-value group keeps the comparator transitive. Pairwise filename
            // fallback between dated and undated files can create cycles in the ordering.
            let leftMissing = isMissingSortValue(left)
            let rightMissing = isMissingSortValue(right)
            if leftMissing != rightMissing { return !leftMissing }
            var result = comparison
            if result == .orderedSame {
                result = left.url.lastPathComponent.localizedStandardCompare(right.url.lastPathComponent)
                if result == .orderedSame { result = left.url.absoluteString.compare(right.url.absoluteString) }
            }
            return preferences.ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    public mutating func open(_ entry: MediaEntry?) {
        generation += 1
        entries = entry.map { [$0] } ?? []
        selectOnly(entry?.url)
        selectionIsAutomatic = false
        orderIsProvisional = false
        filter = MediaFilter()
        visibleEntries = entries
        sidebarVisible = false
    }

    /// A folder change starts a new scan while preserving the current browse settings.
    public mutating func changeFolder() {
        generation += 1
        replaceEntries([])
    }

    /// Shows a folder's files before their metadata is read, keeping metadata that is already known.
    public mutating func showListing(_ listing: [MediaEntry]) {
        // Only an entry whose file was read has pixel dimensions. A directly opened image that is still decoding,
        // a pending entry and an unreadable file have none, so the listing's details replace them.
        let known = Dictionary(
            entries.lazy.filter { $0.pixelSize != nil }.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        setEntries(
            listing.map { listed in
                // A different creation date means the file was replaced since it was read.
                known[listed.url].flatMap { $0.createdAt == listed.createdAt ? $0 : nil } ?? listed
            }, provisional: true)
    }

    /// Shows a finished scan, whose order is final.
    public mutating func replaceEntries(_ entries: [MediaEntry]) {
        setEntries(entries, provisional: false)
    }

    private mutating func setEntries(_ entries: [MediaEntry], provisional: Bool) {
        // Metadata can change the order. Select the new first file unless the user chose one.
        if selectionIsAutomatic { selectOnly(nil) }
        selectionIsAutomatic = false
        orderIsProvisional = provisional
        self.entries = entries
        rebuildVisibleEntries()
        reconcileSelection()
    }

    public mutating func updateEntry(_ entry: MediaEntry) {
        guard let index = entries.firstIndex(where: { $0.url == entry.url }), entries[index] != entry else { return }
        entries[index] = entry
        rebuildVisibleEntries()
        reconcileSelection()
    }

    public mutating func removeEntry(at url: URL) {
        removeEntries(at: [url])
    }

    /// Keep any surviving selection, otherwise advance past the moved files in the previous visible order.
    public mutating func removeEntries(at urls: Set<URL>) {
        if let selectedURL, urls.contains(selectedURL), selectedURLs.isSubset(of: urls),
            let index = visibleEntries.firstIndex(where: { $0.url == selectedURL })
        {
            selectOnly(visibleEntries[index...].first { !urls.contains($0.url) }?.url)
        }
        entries.removeAll { urls.contains($0.url) }
        rebuildVisibleEntries()
        reconcileSelection()
    }

    public mutating func reconcileSelection() {
        let visible = visibleEntries
        if selectedURLs.count > 1 {
            selectedURLs.formIntersection(visible.lazy.map(\.url))
            if let selectedURL, !selectedURLs.contains(selectedURL) {
                self.selectedURL = visible.first { selectedURLs.contains($0.url) }?.url
            }
            if let rangeAnchor, !selectedURLs.contains(rangeAnchor) { self.rangeAnchor = nil }
        }
        guard !visible.contains(where: { $0.url == selectedURL }) else { return }
        selectOnly(visible.first?.url)
        // While a listing waits for metadata, the first file is only provisional, so the final order replaces it.
        if orderIsProvisional { selectionIsAutomatic = true }
    }

    public mutating func navigate(_ delta: Int) {
        let visible = visibleEntries
        selectionIsAutomatic = false
        guard !visible.isEmpty else {
            selectOnly(nil)
            return
        }
        let index = visible.firstIndex(where: { $0.url == selectedURL }) ?? 0
        selectOnly(visible[((index + delta) % visible.count + visible.count) % visible.count].url)
    }

    private mutating func selectOnly(_ url: URL?) {
        selectedURL = url
        selectedURLs = url.map { [$0] } ?? []
        rangeAnchor = nil
    }

    public mutating func select(_ url: URL, extending: Bool = false) {
        guard let end = visibleEntries.firstIndex(where: { $0.url == url }) else { return }
        selectionIsAutomatic = false
        guard extending, let anchor = rangeAnchor ?? selectedURL,
            let start = visibleEntries.firstIndex(where: { $0.url == anchor })
        else {
            selectOnly(url)
            return
        }
        rangeAnchor = anchor
        selectedURL = url
        selectedURLs = Set(visibleEntries[min(start, end)...max(start, end)].map(\.url))
    }

    /// A marquee can select nonconsecutive files. Keep only files in the current filtered list.
    public mutating func selectFiles(_ urls: Set<URL>, focusing url: URL) {
        let selected = urls.intersection(visibleEntries.lazy.map(\.url))
        guard selected.contains(url) else { return }
        selectionIsAutomatic = false
        rangeAnchor = nil
        selectedURL = url
        selectedURLs = selected
    }

    private func isMissingSortValue(_ entry: MediaEntry) -> Bool {
        switch preferences.sort {
        case .rating: return orderIsProvisional || entry.rating == nil
        case .timeTaken: return entry.createdAt == nil && (orderIsProvisional || entry.capturedAt == nil)
        default: return false
        }
    }
}

private func compareOptional<Value: Comparable>(_ left: Value?, _ right: Value?) -> ComparisonResult {
    guard let left, let right else { return .orderedSame }
    return left == right ? .orderedSame : left < right ? .orderedAscending : .orderedDescending
}
