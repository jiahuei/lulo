import AppKit
import LuloCore
import LuloImaging
import QuartzCore

private struct GalleryEntry: Equatable {
    let url: URL
    let media: MediaEntry?

    init(folder: URL) {
        url = folder
        media = nil
    }

    init(media: MediaEntry) {
        url = media.url
        self.media = media
    }
}

@MainActor
final class GalleryView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private let collection = GalleryCollectionView()
    private let scroll = NSScrollView()
    private let emptyState = MessageView()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private let poster = NSView()
    private let posterImage = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let exposure = NSTextField(wrappingLabelWithString: "")
    private let posterRating = RatingChip()
    private let viewButton = ProminentButton(title: "View", target: nil, action: nil)
    private let collectionLayout = GalleryCollectionLayout()
    private let loader: ThumbnailLoader
    private var entries: [GalleryEntry] = []
    private var folderAccess: FileAccess? {
        didSet {
            if oldValue?.url != folderAccess?.url { movieAspectRatios.removeAll() }
        }
    }
    private var fileAccess: FileAccess?
    private var thumbnailGeneration = 0
    private var lastReloadToken = 0
    private var reloadingImages: [URL: NSImage] = [:]
    // Keep this index paired with the current entries. Replace both before AppKit can ask for
    // selectedURL during a reload, and reset the index before clearing the entries.
    private var selectedIndex: Int?
    private var selectedURL: URL? { selectedIndex.map { entries[$0].url } }
    private var lastSize = NSSize.zero
    private var presentation = GalleryLayout.rows
    private var targetSize = 200.0
    // While pending, the image view may still hold the previous selection's pixels.
    private enum PosterState { case pending, folder, thumbnail, full, refreshing }
    private var posterState = PosterState.pending
    private var fallbackThumbnail: CGImage?
    private var remainingPreviewAttempts = 0
    private var animateVideoThumbnails = false
    // Keep the last known shape across reloads, even while a filter hides the movie.
    private var movieAspectRatios: [URL: Double] = [:]
    private var movieTiles: [URL: NSImageView] = [:]
    private var movieAnimations: [URL: Task<Void, Never>] = [:]
    /// The largest side of the folder icon in the Preview poster, in points.
    private static let folderIconSide: CGFloat = 128
    var selectionChanged: ((URL, Bool) -> Void)?
    var filesSelected: ((Set<URL>, URL) -> Void)?
    var openSelection: (() -> Void)?
    var clearFilters: (() -> Void)?
    var openMedia: (() -> Void)?

    init(loader: ThumbnailLoader = ThumbnailLoader()) {
        self.loader = loader
        super.init(frame: .zero)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateMovieAnimations(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        collection.collectionViewLayout = collectionLayout
        collection.register(GalleryItem.self, forItemWithIdentifier: .init("Thumbnail"))
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.allowsEmptySelection = false
        collection.backgroundColors = [.clear]
        collection.autoresizingMask = [.width]
        collection.setAccessibilityLabel("Folder gallery")
        collection.openSelection = { [weak self] in self?.openSelection?() }
        collection.navigate = { [weak self] in self?.selectAdjacent($0, extending: $1) }
        collection.navigateVertically = { [weak self] in self?.selectVertical($0, extending: $1) }
        collection.clicked = { [weak self] in self?.clickItem($0, modifiers: $1) }
        collection.selectedFiles = { [weak self] in self?.selectFiles(at: $0, preferred: $1) }
        scroll.documentView = collection
        // Prepared tiles can enter or leave the viewport without a collection delegate callback.
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateMovieAnimations(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        addSubview(scroll)
        heading.font = .systemFont(ofSize: 34, weight: .semibold)
        heading.textColor = Theme.textPrimary
        heading.lineBreakMode = .byTruncatingTail
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        count.lineBreakMode = .byTruncatingTail
        addSubview(heading)
        addSubview(count)
        addSubview(poster)
        posterImage.imageScaling = .scaleProportionallyUpOrDown
        posterImage.imageAlignment = .alignLeft
        posterImage.wantsLayer = true
        posterImage.shadow = NSShadow()
        posterImage.shadow?.shadowColor = NSColor.black.withAlphaComponent(0.3)
        posterImage.shadow?.shadowBlurRadius = 16
        posterImage.shadow?.shadowOffset = NSSize(width: 0, height: -8)
        caption.font = .systemFont(ofSize: 16, weight: .semibold)
        caption.textColor = Theme.textPrimary
        caption.lineBreakMode = .byTruncatingMiddle
        exposure.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        exposure.setAccessibilityRole(.staticText)
        viewButton.setAccessibilityLabel("View selected file")
        viewButton.target = self
        viewButton.action = #selector(openPoster)
        for view in [posterImage, caption, exposure, posterRating, viewButton] { poster.addSubview(view) }
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyState)
        NSLayoutConstraint.activate([
            emptyState.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -56),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        let compact = (window?.frame.width ?? bounds.width) < 900
        let side: CGFloat = compact ? 18 : 28
        emptyState.updateHeadlineSize()
        let titleSize = presentation == .rows ? 34 : min(44, max(30, bounds.width * 0.031))
        heading.font = .systemFont(ofSize: titleSize, weight: presentation == .rows ? .semibold : .bold)
        let headline = Theme.headline(
            heading.stringValue, size: titleSize, weight: presentation == .rows ? .semibold : .bold,
            tracking: presentation == .rows ? -0.035 : -0.022,
            lineBreak: presentation == .rows ? .byTruncatingTail : .byWordWrapping)
        if heading.attributedStringValue != headline { heading.attributedStringValue = headline }
        count.font =
            presentation == .rows
            ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 14)
        if presentation == .rows {
            heading.frame = NSRect(
                x: side, y: bounds.height - 68, width: max(1, bounds.width - side * 2 - 160), height: 46)
            count.frame = NSRect(x: bounds.width - side - 160, y: bounds.height - 56, width: 160, height: 20)
            count.alignment = .right
            scroll.frame = NSRect(
                x: side, y: 0, width: max(1, bounds.width - side * 2), height: max(1, bounds.height - 82))
        } else {
            let posterWidth: CGFloat = compact ? 300 : max(340, bounds.width * 0.4)
            let leftInset: CGFloat = compact ? 22 : 32
            let titleWidth = posterWidth - leftInset - 28
            let titleHeight = min(
                140,
                max(
                    44,
                    heading.cell?.cellSize(
                        forBounds:
                            NSRect(x: 0, y: 0, width: titleWidth, height: 140)
                    ).height ?? 44))
            heading.frame = NSRect(
                x: leftInset, y: bounds.height - titleHeight - 10, width: titleWidth, height: titleHeight)
            count.frame = NSRect(x: leftInset, y: heading.frame.minY - 30, width: titleWidth, height: 22)
            count.alignment = .left
            poster.frame = NSRect(x: leftInset, y: 10, width: titleWidth, height: max(1, count.frame.minY - 20))
            let buttonSize = viewButton.intrinsicContentSize
            let exposureWidth = max(1, poster.bounds.width - buttonSize.width - 16)
            let exposureHeight = ceil(
                exposure.cell?.cellSize(
                    forBounds: NSRect(x: 0, y: 0, width: exposureWidth, height: .greatestFiniteMagnitude)
                ).height ?? 16)
            let metadataHeight = max(buttonSize.height, exposureHeight)
            exposure.frame = NSRect(
                x: 0, y: (metadataHeight - exposureHeight) / 2, width: exposureWidth, height: exposureHeight)
            viewButton.frame = NSRect(
                x: poster.bounds.width - buttonSize.width, y: (metadataHeight - buttonSize.height) / 2,
                width: buttonSize.width, height: buttonSize.height)
            let ratingSize = posterRating.intrinsicContentSize
            let ratingWidth = posterRating.isHidden ? 0 : ratingSize.width + 8
            caption.frame = NSRect(
                x: 0, y: metadataHeight + 4, width: max(1, poster.bounds.width - ratingWidth), height: 24)
            posterRating.frame = NSRect(
                x: poster.bounds.width - ratingSize.width, y: caption.frame.midY - ratingSize.height / 2,
                width: ratingSize.width, height: ratingSize.height)
            let imageBottom = caption.frame.maxY + 16
            let availableHeight = max(1, poster.bounds.height - imageBottom)
            if posterState == .folder {
                // A folder icon does not fill the poster. Cap it and centre it in the poster area.
                let iconSide = min(Self.folderIconSide, availableHeight, poster.bounds.width)
                posterImage.frame = NSRect(
                    x: (poster.bounds.width - iconSide) / 2, y: imageBottom + (availableHeight - iconSide) / 2,
                    width: iconSide, height: iconSide)
            } else {
                let sourceSize = posterImage.image?.size ?? NSSize(width: 3, height: 2)
                let imageHeight = min(
                    availableHeight, poster.bounds.width * sourceSize.height / max(1, sourceSize.width))
                posterImage.frame = NSRect(
                    x: 0, y: imageBottom + (availableHeight - imageHeight) / 2,
                    width: poster.bounds.width, height: imageHeight)
            }
            scroll.frame = NSRect(
                x: posterWidth + 8, y: 0, width: max(1, bounds.width - posterWidth - 30),
                height: max(1, bounds.height - 10))
        }
        if lastSize != scroll.contentSize {
            lastSize = scroll.contentSize
            collectionLayout.invalidateLayout()
            collection.layoutSubtreeIfNeeded()
            scrollSelectionIntoView()
            updateMovieAnimations()
        }
    }

    func update(
        media: [MediaEntry], folders: [URL], selectedURL: URL?, selectedURLs: Set<URL>, folderAccess: FileAccess,
        fileAccess: FileAccess?,
        thumbnailGeneration: Int, reloadToken: Int,
        preferences: Preferences, totalCount: Int, readingFolder: Bool, readingDetails: Bool, filterSummary: String
    ) {
        animateVideoThumbnails = preferences.animateVideoThumbnails
        let entries = folders.map(GalleryEntry.init(folder:)) + media.map(GalleryEntry.init(media:))
        self.folderAccess = folderAccess
        self.fileAccess = fileAccess
        let mode = preferences.galleryLayout
        let size = mode == .rows ? preferences.rowsTargetHeight : preferences.previewTileSize
        // Automatic refresh must reload visible cells even when the cache can reuse unchanged files.
        let refreshed = lastReloadToken != reloadToken
        lastReloadToken = reloadToken
        let changed = self.entries != entries || refreshed
        let layoutChanged = mode != presentation || size != targetSize
        let reordered = refreshed || (changed && !self.entries.elementsEqual(entries, by: { $0.url == $1.url }))
        // Metadata arrives after the tiles. If the user has scrolled away from the selection, keep their place.
        let keepsScrollPosition =
            collection.readingDetails && !readingDetails
            && !collection.selectionIndexPaths.contains {
                collectionLayout.layoutAttributesForItem(at: $0)?.frame.intersects(collection.visibleRect) == true
            }
        collection.readingDetails = readingDetails
        let previousSelection = self.selectedURL
        self.entries = entries
        selectedIndex = entries.firstIndex { $0.url == selectedURL }
        presentation = mode
        targetSize = size
        collectionLayout.presentation = mode
        collectionLayout.targetSize = size
        collectionLayout.folderCount = folders.count
        if changed || layoutChanged {
            self.thumbnailGeneration = thumbnailGeneration
            if changed {
                collectionLayout.aspectRatios = entries.map { entry in
                    guard let size = entry.media?.pixelSize, size.height > 0 else {
                        return movieAspectRatios[entry.url] ?? 1.5
                    }
                    return Double(size.width / size.height)
                }
            }
            if reordered {
                // A refresh can rebuild the collection twice, first to revalidate the visible tiles
                // and then to show the new listing. Carry pixels across each reload by URL, never by index.
                for case let item as GalleryItem in collection.visibleItems() {
                    if let url = item.url, let image = item.imageView?.image { reloadingImages[url] = image }
                }
                cancelVisibleThumbnails()
                collection.reloadData()
            } else {
                // New metadata or a layout change reuses cells and their already decoded thumbnails.
                for item in collection.visibleItems() {
                    guard let item = item as? GalleryItem, let path = collection.indexPath(for: item) else { continue }
                    item.presentation = mode
                    item.showRating(of: entries[path.item])
                }
            }
            collectionLayout.invalidateLayout()
        }
        heading.stringValue = folderAccess.url.lastPathComponent
        heading.maximumNumberOfLines = mode == .rows ? 1 : 3
        heading.lineBreakMode = mode == .rows ? .byTruncatingTail : .byWordWrapping
        let fileCount = media.count == totalCount ? "\(totalCount) files" : "\(media.count) of \(totalCount) files"
        let number =
            folders.isEmpty
            ? fileCount : "\(folders.count) \(folders.count == 1 ? "folder" : "folders"), " + fileCount
        // Until the metadata arrives, the order and filter results are not final.
        if mode == .rows {
            count.stringValue = readingDetails ? "Reading details…" : number
        } else if readingDetails {
            count.stringValue = number + ", reading details…"
        } else {
            count.stringValue =
                number + (media.count == totalCount ? "" : " shown") + ", sorted by "
                + preferences.sort.rawValue.lowercased()
        }
        count.textColor = preferences.blurredBackground ? Theme.textPrimary : Theme.textSecondary
        exposure.textColor = count.textColor
        if entries.isEmpty {
            if readingFolder {
                emptyState.show("Reading folder…", detail: "", actionTitle: nil, action: nil)
            } else if totalCount == 0 {
                emptyState.show("No files remaining", detail: "", actionTitle: "Open File") {
                    [weak self] in self?.openMedia?()
                }
            } else {
                emptyState.show(
                    "No files match the current filters.", detail: filterSummary, actionTitle: "Clear Filters"
                ) { [weak self] in self?.clearFilters?() }
            }
        }
        scroll.isHidden = entries.isEmpty
        emptyState.isHidden = !entries.isEmpty
        poster.isHidden = mode != .preview || entries.isEmpty
        heading.isHidden = entries.isEmpty
        count.isHidden = entries.isEmpty
        // Reordering/filtering does not invalidate the selected file; refresh still does.
        let selected = selectedIndex.map { entries[$0] }
        let folderSelected = selected != nil && selected?.media == nil
        if previousSelection != selected?.url || refreshed {
            posterImage.layer?.removeAnimation(forKey: "movieFrame")
            fallbackThumbnail = nil
            if folderSelected {
                posterState = .folder
                posterImage.image = NSImage(named: NSImage.folderName)
            } else if mode == .preview, previousSelection == selected?.url,
                posterState == .full || posterState == .refreshing
            {
                posterState = .refreshing
            } else {
                if selected == nil || mode != .preview || posterState == .folder { posterImage.image = nil }
                posterState = .pending
            }
            posterImage.setAccessibilityLabel(posterState == .pending ? nil : selectedURL?.lastPathComponent)
            viewButton.title = folderSelected ? "Open" : "View"
            viewButton.setAccessibilityLabel(folderSelected ? "Open folder" : "View file")
            caption.stringValue = selectedURL?.lastPathComponent ?? ""
            if posterState != .refreshing { setPreviewDetails("") }
        }
        posterRating.setRating(selected?.media?.rating)
        let paths: Set<IndexPath>
        if selectedURLs.count > 1 {
            paths = Set(
                entries.indices.compactMap { index in
                    selectedURLs.contains(entries[index].url) ? IndexPath(item: index, section: 0) : nil
                })
        } else {
            paths = selectedIndex.map { [IndexPath(item: $0, section: 0)] } ?? []
        }
        let selectionChanged = collection.selectionIndexPaths != paths
        if selectionChanged { collection.selectionIndexPaths = paths }
        needsLayout = true
        layoutSubtreeIfNeeded()
        if (changed || layoutChanged || selectionChanged) && !keepsScrollPosition { scrollSelectionIntoView() }
        reloadingImages.removeAll()
        updateMovieAnimations()
    }

    func beginPreview(loadFullSize: Bool) {
        remainingPreviewAttempts = loadFullSize ? 2 : 1
        fallbackThumbnail = nil
    }

    func showPreview(_ image: CGImage, details: ImageDetails? = nil) {
        guard posterState != .full || details != nil else { return }
        // A refresh should never briefly downsample the same picture. Keep the new thumbnail
        // only as a fallback in case its full-resolution decode fails.
        if posterState == .refreshing, details == nil {
            fallbackThumbnail = image
            return
        }
        fallbackThumbnail = nil
        posterState = details == nil ? .thumbnail : .full
        posterImage.image = NSImage(cgImage: image, size: .zero)
        posterImage.setAccessibilityLabel(caption.stringValue)
        updateMovieAnimations()
        needsLayout = true
        if let details {
            let fields = details.groups.first(where: { $0.name == "Exposure" })?.fields ?? []
            let captured = details.abbreviatedCaptureTime()
            let summary = [
                captured, fields.first(where: { $0.name == "Exposure" })?.value,
                fields.first(where: { $0.name == "ISO Speed Rating" }).map { "ISO \($0.value)" },
            ]
            .compactMap { $0 }.joined(separator: ", ")
            setPreviewDetails(summary)
        } else {
            setPreviewDetails("")
        }
    }

    func previewFailed(fullSize: Bool) {
        guard posterState == .pending || posterState == .refreshing else { return }
        if fullSize, posterState == .refreshing {
            posterState = .pending
            if let fallbackThumbnail {
                showPreview(fallbackThumbnail)
                return
            }
        }
        // A photo can still arrive at the other size. Keep the old picture and details until then.
        remainingPreviewAttempts -= 1
        guard remainingPreviewAttempts == 0 else { return }
        posterImage.image = nil
        posterImage.setAccessibilityLabel(caption.stringValue)
        // AppKit omits the empty image view from the accessibility tree. Name the visible error too.
        setPreviewDetails("Preview unavailable", label: caption.stringValue)
        needsLayout = true
    }

    private func setPreviewDetails(_ text: String, label: String? = nil) {
        exposure.stringValue = text
        exposure.setAccessibilityLabel(label)
        exposure.setAccessibilityElement(!text.isEmpty)
    }

    func focusSelection() {
        window?.makeFirstResponder(collection)
        scrollSelectionIntoView()
    }

    private func scrollSelectionIntoView() {
        guard let index = selectedIndex else { return }
        collection.scrollToItems(
            at: [IndexPath(item: index, section: 0)], scrollPosition: [.nearestHorizontalEdge, .nearestVerticalEdge])
    }

    func clear() {
        cancelVisibleThumbnails()
        selectedIndex = nil
        entries = []
        collection.readingDetails = false
        collectionLayout.folderCount = 0
        collectionLayout.aspectRatios = []
        collectionLayout.invalidateLayout()
        posterImage.layer?.removeAnimation(forKey: "movieFrame")
        posterState = .pending
        fallbackThumbnail = nil
        posterImage.image = nil
        collection.reloadData()
        folderAccess = nil
        fileAccess = nil
    }

    private func cancelVisibleThumbnails() {
        for task in movieAnimations.values { task.cancel() }
        movieAnimations.removeAll()
        movieTiles.removeAll()
        for item in collection.visibleItems() { (item as? GalleryItem)?.cancelThumbnail() }
    }

    // A movie can be visible in both the grid and the poster. Share a single loop so they stay in sync.
    @objc func updateMovieAnimations(_ notification: Notification? = nil) {
        if notification?.name == NSView.boundsDidChangeNotification, movieTiles.isEmpty { return }
        var wanted = Set<URL>()
        if animateVideoThumbnails, !isHidden, window?.isKeyWindow == true,
            window?.occlusionState.contains(.visible) == true,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        {
            wanted = Set(movieTiles.compactMap { url, tile in tile.visibleRect.isEmpty ? nil : url })
            if !poster.isHidden, posterState == .thumbnail, let selectedURL,
                MediaFormat.isMovie(selectedURL)
            {
                wanted.insert(selectedURL)
            }
        }
        for url in movieAnimations.keys where !wanted.contains(url) {
            movieAnimations.removeValue(forKey: url)?.cancel()
        }
        for url in wanted where movieAnimations[url] == nil {
            guard let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess) else { continue }
            movieAnimations[url] = Task { [weak self, loader, thumbnailGeneration] in
                do {
                    // Give stills priority while scrolling and stagger neighboring movies.
                    try await Task.sleep(for: .milliseconds(Int.random(in: 200...1000)))
                    let thumbnail = try await loader.load(
                        at: url, access: access, generation: thumbnailGeneration, animateMovie: true)
                    let frames = thumbnail.frames.map { NSImage(cgImage: $0, size: .zero) }
                    guard frames.count > 1 else { return }
                    var index = 0
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(1))
                        guard let self, !Task.isCancelled else { return }
                        index = (index + 1) % frames.count
                        self.showMovieFrame(frames[index], at: url)
                    }
                } catch {
                    // Keep the original thumbnail if additional frames are unavailable.
                }
            }
        }
    }

    private func showMovieFrame(_ image: NSImage, at url: URL) {
        func crossfade(_ view: NSImageView) {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.15
            view.layer?.add(fade, forKey: "movieFrame")
            view.image = image
        }
        if let tile = movieTiles[url] { crossfade(tile) }
        if selectedURL == url, !poster.isHidden, posterState == .thumbnail { crossfade(posterImage) }
    }

    /// Plain navigation wraps through all tiles. Shift stops at the ends of the file group.
    func selectAdjacent(_ delta: Int, extending: Bool = false) {
        guard let index = selectedIndex else { return }
        if extending && !entries.indices.contains(index + delta) { return }
        selectItem((index + delta + entries.count) % entries.count, extending: extending)
    }

    private func selectVertical(_ direction: Int, extending: Bool) {
        guard let index = selectedIndex,
            let next = collectionLayout.geometry.verticalNeighbor(of: index, direction: direction)
        else { return }
        selectItem(next, extending: extending)
    }

    private func selectItem(_ index: Int, extending: Bool) {
        guard entries.indices.contains(index), !extending || entries[index].media != nil else { return }
        selectionChanged?(entries[index].url, extending)
    }

    private func clickItem(_ index: Int, modifiers: NSEvent.ModifierFlags) {
        guard entries.indices.contains(index) else { return }
        if modifiers.contains(.command), entries[index].media != nil {
            var indices = IndexSet(collection.selectionIndexPaths.map(\.item))
            indices.formSymmetricDifference(IndexSet(integer: index))
            selectFiles(at: indices, preferred: index)
        } else {
            selectItem(index, extending: modifiers.contains(.shift))
        }
    }

    private func selectFiles(at indices: IndexSet, preferred: Int?) {
        let files = indices.intersection(IndexSet(integersIn: collectionLayout.folderCount..<entries.count))
        guard let first = files.first else { return }
        let focus = (preferred ?? selectedIndex).flatMap { files.contains($0) ? $0 : nil } ?? first
        filesSelected?(Set(files.map { entries[$0].url }), entries[focus].url)
    }

    @objc private func openPoster() { openSelection?() }
    @objc private func resetFilters() { clearFilters?() }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        entries.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
        -> NSCollectionViewItem
    {
        let item = collectionView.makeItem(withIdentifier: .init("Thumbnail"), for: indexPath)
        let entry = entries[indexPath.item]
        (item as? GalleryItem)?.configure(entry: entry, presentation: presentation, image: reloadingImages[entry.url])
        return item
    }

    func collectionView(
        _ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        guard let url = entries[indexPath.item].media?.url else { return }
        guard let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess) else { return }
        guard let item = item as? GalleryItem else { return }
        item.presentation = presentation
        item.showRating(of: entries[indexPath.item])
        item.loadThumbnail(loader: loader, access: access, generation: thumbnailGeneration) {
            [weak self] tile in
            guard let self, let size = tile.image?.size, self.entries.indices.contains(indexPath.item),
                self.entries[indexPath.item].url == url
            else { return }
            // Use the transformed thumbnail so folder discovery needn't open every movie to size Rows.
            let ratio = Double(size.width / size.height)
            self.movieAspectRatios[url] = ratio
            // Register first so didEndDisplaying can remove the tile if it leaves the prepared area during layout.
            self.movieTiles[url] = tile
            if self.collectionLayout.aspectRatios[indexPath.item] != ratio {
                self.collectionLayout.aspectRatios[indexPath.item] = ratio
                if self.presentation == .rows {
                    // Reflow can change which movies are visible without moving the scroll view.
                    self.collectionLayout.invalidateLayout()
                    self.collection.layoutSubtreeIfNeeded()
                }
            }
            self.updateMovieAnimations()
        }
    }

    func collectionView(
        _ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        guard let item = item as? GalleryItem else { return }
        item.cancelThumbnail()
        if let url = item.url, let tile = movieTiles[url], tile === item.imageView {
            movieTiles[url] = nil
            updateMovieAnimations()
        }
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        // Accessibility actions can change selection without sending a mouse or keyboard event.
        guard let path = indexPaths.min() else { return }
        if collectionView.selectionIndexPaths.count > 1 {
            selectFiles(at: IndexSet(collectionView.selectionIndexPaths.map(\.item)), preferred: path.item)
        } else {
            selectItem(path.item, extending: false)
        }
    }
}

@MainActor
private final class GalleryCollectionLayout: NSCollectionViewLayout {
    var aspectRatios: [Double] = []
    var folderCount = 0
    var presentation = GalleryLayout.rows
    var targetSize = 200.0
    private(set) var geometry = GalleryGeometry(aspectRatios: [], width: 1, targetSize: 200, layout: .rows)
    private var attributes: [NSCollectionViewLayoutAttributes] = []
    override func prepare() {
        super.prepare()
        geometry = GalleryGeometry(
            aspectRatios: aspectRatios,
            width: Double(collectionView?.enclosingScrollView?.contentSize.width ?? 1), targetSize: targetSize,
            layout: presentation, leadingGroupCount: folderCount)
        attributes = geometry.frames.enumerated().map { index, frame in
            let value = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
            value.frame = frame.offsetBy(dx: 0, dy: 3)
            return value
        }
    }
    override var collectionViewContentSize: NSSize {
        NSSize(width: collectionView?.enclosingScrollView?.contentSize.width ?? 1, height: geometry.height + 30)
    }
    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        attributes.filter { $0.frame.intersects(rect) }
    }
    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        attributes.indices.contains(indexPath.item) ? attributes[indexPath.item] : nil
    }
    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}

@MainActor
private final class GalleryCollectionView: NSCollectionView, NSMenuItemValidation {
    var openSelection: (() -> Void)?
    var navigate: ((Int, Bool) -> Void)?
    var navigateVertically: ((Int, Bool) -> Void)?
    var clicked: ((Int, NSEvent.ModifierFlags) -> Void)?
    var selectedFiles: ((IndexSet, Int?) -> Void)?
    var readingDetails = false
    private var dragOrigin: NSPoint?
    private var addsToSelection = false
    private var scrollTask: Task<Void, Never>?
    private let marquee = NSBox()

    override func prepareContent(in rect: NSRect) {
        // After a jump, the row above the viewport would queue its decodes before the visible rows.
        // On the first small scroll the prepared rect can be empty even though tiles are already visible.
        let viewport = visibleRect
        guard
            preparedContentRect.intersects(viewport)
                || visibleItems().contains(where: { $0.view.frame.intersects(viewport) })
        else {
            super.prepareContent(in: rect)
            return
        }
        let margin = (collectionViewLayout as? GalleryCollectionLayout)?.targetSize ?? 0
        let nearby = viewport.insetBy(dx: 0, dy: -margin).intersection(bounds)
        super.prepareContent(in: rect.union(nearby))
        // Even cache hits need asynchronous validation. Reporting the extra rows as ready can
        // delay AppKit's next request until a new row is already visible with blank tiles.
        preparedContentRect = rect
    }

    // With native multiple selection in both layouts, Shift-click selected just the two endpoints.
    // Even without a pasteboard writer, dragging from a tile selected only that tile. Track both here
    // so the box can start on a thumbnail and Shift-click shares the keyboard range anchor.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, let path = indexPathForItem(at: point) {
            clicked?(path.item, [])
            openSelection?()
        } else {
            // A press can become a box drag. Wait for mouse-up before replacing the current selection.
            dragOrigin = point
            addsToSelection = !event.modifierFlags.isDisjoint(with: [.shift, .command])
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let point = convert(event.locationInWindow, from: nil)
        if marquee.superview == nil {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return }
            marquee.boxType = .custom
            marquee.titlePosition = .noTitle
            marquee.borderColor = .controlAccentColor
            marquee.fillColor = .controlAccentColor.withAlphaComponent(0.15)
            addSubview(marquee)
        }
        scrollTask?.cancel()
        if autoscroll(with: event) {
            // AppKit stops delivering drag events while the pointer rests outside the viewport.
            scrollTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    guard let self, self.autoscroll(with: event) else { return }
                    self.updateMarquee(from: origin, with: event)
                }
            }
        }
        updateMarquee(from: origin, with: event)
    }

    private func updateMarquee(from origin: NSPoint, with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        marquee.frame = NSRect(
            x: min(origin.x, point.x), y: min(origin.y, point.y),
            width: max(1, abs(point.x - origin.x)), height: max(1, abs(point.y - origin.y)))
        // Preview only visible tiles while dragging. Commit the whole box once to avoid loading a poster per event.
        for case let item as GalleryItem in visibleItems() {
            item.showMarquee(marquee.frame, additive: addsToSelection)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        dragOrigin = nil
        scrollTask?.cancel()
        if marquee.superview != nil {
            updateMarquee(from: origin, with: event)
            let attributes = collectionViewLayout?.layoutAttributesForElements(in: marquee.frame) ?? []
            var indices = IndexSet(attributes.compactMap { $0.indexPath?.item })
            if addsToSelection { indices.formUnion(IndexSet(selectionIndexPaths.map(\.item))) }
            marquee.removeFromSuperview()
            for case let item as GalleryItem in visibleItems() { item.showMarquee(nil) }
            let point = convert(event.locationInWindow, from: nil)
            selectedFiles?(indices, indexPathForItem(at: point)?.item)
        } else if let path = indexPathForItem(at: origin) {
            clicked?(path.item, event.modifierFlags)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(selectAll(_:)) || !readingDetails
    }

    override func selectAll(_ sender: Any?) {
        guard !readingDetails else { return }
        selectedFiles?(IndexSet(integersIn: 0..<numberOfItems(inSection: 0)), nil)
    }

    override func keyDown(with event: NSEvent) {
        let extending = event.modifierFlags.contains(.shift)
        if [36, 76].contains(event.keyCode) {
            openSelection?()
        } else if let delta = event.horizontalArrowDelta {
            navigate?(delta, extending)
        } else if let delta = event.verticalArrowDelta {
            navigateVertically?(delta, extending)
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
private final class GalleryItem: NSCollectionViewItem {
    private let preview = GalleryThumbnailView()
    private let filename = NSTextField(labelWithString: "")
    private(set) var url: URL?
    private var task: Task<Void, Never>?
    var presentation = GalleryLayout.rows { didSet { preview.presentation = presentation } }
    override var isSelected: Bool { didSet { preview.selected = isSelected } }
    func showMarquee(_ rect: NSRect?, additive: Bool = false) {
        preview.selected =
            rect.map {
                !preview.isFolder && ((additive && isSelected) || $0.intersects(view.frame))
            } ?? isSelected
    }
    override func loadView() {
        view = preview
        // Without clipping, each tile's drawing area can span the entire scrolling viewport.
        preview.clipsToBounds = true
        preview.imageScaling = .scaleProportionallyUpOrDown
        imageView = preview
        textField = filename
    }
    func configure(entry: GalleryEntry, presentation: GalleryLayout, image: NSImage?) {
        _ = view
        cancelThumbnail()
        preview.image = image
        url = entry.url
        self.presentation = presentation
        preview.format = entry.media?.format
        preview.filename = entry.url.lastPathComponent
        filename.stringValue = preview.filename
        showRating(of: entry)
        view.toolTip = preview.filename
        preview.selected = isSelected
    }
    func showRating(of entry: GalleryEntry) {
        preview.rating = entry.media?.rating
        let ratingDescription = entry.media?.rating.flatMap { (1...5).contains($0) ? ", \($0) of 5 stars" : nil } ?? ""
        preview.setAccessibilityLabel(preview.filename + (preview.isFolder ? ", folder" : ratingDescription))
    }

    func loadThumbnail(
        loader: ThumbnailLoader, access: FileAccess, generation: Int, movieReady: @escaping (NSImageView) -> Void
    ) {
        task?.cancel()
        guard let url else { return }
        task = Task { [weak self] in
            do {
                let loaded = try await loader.load(at: url, access: access, generation: generation)
                guard !Task.isCancelled, let self, self.url == url else { return }
                self.preview.image = NSImage(cgImage: loaded.image, size: .zero)
                if self.preview.isMovie {
                    self.preview.wantsLayer = true
                    movieReady(self.preview)
                }
            } catch is CancellationError { return } catch {
                guard !Task.isCancelled, let self, self.url == url else { return }
                self.preview.image = nil
                self.preview.failed = true
                self.view.toolTip = "\(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }
    func cancelThumbnail() {
        task?.cancel()
        task = nil
        preview.layer?.removeAnimation(forKey: "movieFrame")
        preview.image = nil
        preview.failed = false
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        cancelThumbnail()
        url = nil
        preview.rating = nil
        preview.resetHover()
    }
}

@MainActor
final class GalleryThumbnailView: NSImageView {
    var format: MediaFormat? { didSet { needsDisplay = true } }
    var isMovie: Bool { format?.isMovie == true }
    var rating: Int? { didSet { needsDisplay = true } }
    var isFolder: Bool { format == nil }
    var filename = "" { didSet { needsDisplay = true } }
    var failed = false { didSet { needsDisplay = true } }
    var presentation = GalleryLayout.rows { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true } }
    private var hovered = false
    private var hoverTrackingArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverTrackingArea == nil {
            let area = NSTrackingArea(
                rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self,
                userInfo: nil)
            hoverTrackingArea = area
            addTrackingArea(area)
        }
    }
    func resetHover() {
        hovered = false
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }
    var displayedImageRect: NSRect {
        guard let image else { return .zero }
        let widthScale = bounds.width / image.size.width
        let heightScale = bounds.height / image.size.height
        let scale = presentation == .preview ? max(widthScale, heightScale) : min(widthScale, heightScale)
        let hoverScale =
            hovered && presentation == .preview && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1.04 : 1
        let size = NSSize(width: image.size.width * scale * hoverScale, height: image.size.height * scale * hoverScale)
        return NSRect(
            x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }
    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = presentation == .preview ? 1 : 0
        let tile = bounds.insetBy(dx: inset, dy: inset)
        let corner: CGFloat = presentation == .preview ? 10 : 3
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: tile, xRadius: corner, yRadius: corner).addClip()
        Theme.tilePlaceholder.setFill()
        tile.fill()
        image?.draw(
            in: displayedImageRect, from: .zero, operation: .sourceOver,
            fraction: hovered && presentation == .rows ? 0.88 : 1, respectFlipped: true, hints: nil)
        if isFolder {
            let size = min(64, tile.width * 0.55, tile.height * 0.5)
            let icon = NSRect(x: tile.midX - size / 2, y: tile.midY - size / 2, width: size, height: size)
            NSImage(named: NSImage.folderName)?.draw(in: icon)
        }
        if isFolder || failed || (presentation == .rows && (hovered || selected) && image != nil) {
            let captionHeight: CGFloat = failed ? 42 : 32
            let bottom = NSRect(
                x: tile.minX, y: isFlipped ? tile.maxY - captionHeight : tile.minY, width: tile.width,
                height: captionHeight)
            if !failed {
                NSGradient(starting: .black.withAlphaComponent(0.82), ending: .clear)?.draw(
                    in: bottom, angle: isFlipped ? -90 : 90)
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            let caption = NSMutableAttributedString(
                string: filename,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: failed ? Theme.textPrimary : NSColor.white,
                    .paragraphStyle: paragraph,
                ])
            if failed {
                caption.append(
                    NSAttributedString(
                        string: "\nPreview unavailable",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 10), .foregroundColor: Theme.textSecondary,
                            .paragraphStyle: paragraph,
                        ]))
            }
            caption.draw(in: bottom.insetBy(dx: 10, dy: 9))
        }
        if image != nil, isMovie || (1...5).contains(rating ?? 0) {
            let text = NSMutableAttributedString(
                string: isMovie ? "▶ \(format?.rawValue ?? "")" : "★ \(rating ?? 0)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ])
            if !isMovie {
                text.addAttribute(
                    .foregroundColor, value: NSColor(srgbRed: 1, green: 0.835, blue: 0.29, alpha: 1),
                    range: NSRange(location: 0, length: 1))
            }
            let size = text.size()
            let pill = NSRect(
                x: tile.maxX - size.width - 17, y: isFlipped ? tile.minY + 7 : tile.maxY - size.height - 13,
                width: size.width + 10, height: size.height + 6)
            NSColor.black.withAlphaComponent(0.52).setFill()
            let path = NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5)
            path.fill()
            NSColor.white.withAlphaComponent(0.16).setStroke()
            path.lineWidth = 0.5
            path.stroke()
            text.draw(at: NSPoint(x: pill.minX + 5, y: pill.minY + 3))
        }
        if selected && presentation == .rows {
            NSColor.black.withAlphaComponent(0.55).setStroke()
            let inner = NSBezierPath(roundedRect: tile.insetBy(dx: 3, dy: 3), xRadius: corner, yRadius: corner)
            inner.lineWidth = 2
            inner.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        if selected {
            Theme.accent.setStroke()
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: corner, yRadius: corner)
            outline.lineWidth = 2
            outline.stroke()
        }
    }
}
