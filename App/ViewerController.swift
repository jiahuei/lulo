import AppKit
import LuloCore
import LuloImaging
import UniformTypeIdentifiers

extension MediaTransfer.Action {
    fileprivate var verb: String {
        switch self {
        case .copy: "Copy"
        case .move: "Move"
        case .trash: "Move to Trash"
        }
    }

    fileprivate var progress: String {
        switch self {
        case .copy: "Copying"
        case .move: "Moving"
        case .trash: "Deleting"
        }
    }

    fileprivate var completed: String { self == .copy ? "Copied" : "Moved" }
}

@MainActor
final class TransferConfirmation: NSObject {
    private let action: MediaTransfer.Action
    private let planned: [URL]
    private let selected: [URL]
    private let summary = NSTextField(labelWithString: "")
    private let include = NSButton(checkboxWithTitle: "Include sidecar and companion files", target: nil, action: nil)
    private let list = NSTextView.scrollableTextView()

    init(_ action: MediaTransfer.Action, files: [URL], selection: Set<URL>) {
        self.action = action
        planned = files
        selected = files.filter(selection.contains)
        super.init()
        summary.font = .boldSystemFont(ofSize: 13)
        include.state = .on
        include.isEnabled = planned.count > selected.count
        include.target = self
        include.action = #selector(updateFiles)
        list.translatesAutoresizingMaskIntoConstraints = false
        list.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let height = min(132, CGFloat(files.count) * 18 + 12)
        list.heightAnchor.constraint(equalToConstant: height).isActive = true
        if let names = list.documentView as? NSTextView {
            names.isEditable = false
            names.font = .systemFont(ofSize: 12)
            names.setAccessibilityLabel("Files to \(action.verb.lowercased())")
        }
        updateFiles()
    }

    private var files: [URL] { include.state == .on ? planned : selected }

    static func count(_ total: Int) -> String {
        "\(total.formatted()) \(total == 1 ? "file" : "files")"
    }

    @objc private func updateFiles() {
        summary.stringValue = "\(action.progress) \(Self.count(files.count))"
        if let names = list.documentView as? NSTextView {
            names.string = files.map(\.lastPathComponent).joined(separator: "\n")
            names.scrollToBeginningOfDocument(nil)
        }
    }

    func confirm(in window: NSWindow, destination: URL? = nil, folderAccess: Bool = true) async -> Set<URL>? {
        let alert = NSAlert()
        if let destination {
            alert.messageText = "\(action.verb) to “\(destination.lastPathComponent)”?"
            alert.informativeText = "If a name is taken, Lulo skips the matching set."
        } else {
            alert.alertStyle = .warning
            alert.messageText = "Move to Trash?"
            alert.informativeText =
                folderAccess
                ? "You can restore files from the Trash in Finder."
                : "Only this image is accessible. Allow folder navigation to include companions."
        }
        let stack = NSStackView(views: [summary, include, list])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action.verb).hasDestructiveAction = action == .trash
        guard await alert.beginSheetModal(for: window) == .alertSecondButtonReturn else { return nil }
        return Set(files)
    }
}

@MainActor
final class ViewerController: NSWindowController, NSWindowDelegate {
    private var session = ViewingSession(preferences: Preferences(defaults: .standard))
    private let canvas = ImageCanvas()
    private(set) var movie = MovieView(frame: .zero)
    private var previousMovie = MovieView(frame: .zero)
    private let thumbnailLoader: ThumbnailLoader
    private lazy var gallery = GalleryView(loader: thumbnailLoader)
    private let galleryButton = CapsuleButton()
    private var galleryVisible = false
    private let display = ButtonChoices(
        labels: ["Fit to Window", "100%"], symbols: ["arrow.down.right.and.arrow.up.left", nil])
    private let sorting = ButtonChoices(labels: SortMethod.allCases.map(\.rawValue), track: true)
    private let direction = ButtonChoices(labels: ["Ascending", "Descending"], track: true)
    private var ratingButtons: [NSButton] = []
    private var formatButtons: [NSButton] = []
    private let info = CapsuleButton()
    private let browse = CapsuleButton()
    private let parentFolder = CapsuleButton()
    private let previous = CapsuleButton()
    private let next = CapsuleButton()
    private let trash = CapsuleButton()
    private let refresh = CapsuleButton()
    private let browsePopover = NSPopover()
    private let filterSummary = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let copyFiles = NSButton(title: "Copy to…", target: nil, action: nil)
    private let moveFiles = NSButton(title: "Move to…", target: nil, action: nil)
    private let deleteFiles = NSButton(title: "Delete selected", target: nil, action: nil)
    private let mediaTransfer: MediaTransfer
    private var transferStatus: String?
    private var transferResult: (selection: Set<URL>, message: String)?
    private let zoomLabel = NSTextField(labelWithString: "")
    private let metadataPanel = MetadataPanel()
    private let breadcrumb = BreadcrumbView()
    private let background = ViewerBackground()
    private let backgroundRenderer = BackgroundRenderer()
    private let blurred = CapsuleButton()
    private let galleryLayout = ButtonChoices(
        labels: ["Preview", "Rows"], symbols: ["sidebar.squares.left", "rectangle.grid.1x2"])
    private let sizeSlider = ThumbnailSizeSlider()
    private var gallerySizeControls: NSStackView?
    private let smaller = CapsuleButton()
    private let larger = CapsuleButton()
    private var refreshTimer: Timer?
    private var refreshPhase = 0
    private let refreshGlyph = Theme.refreshGlyph(phase: 0)
    private var sliderWidth: NSLayoutConstraint?
    private var breadcrumbWidth: NSLayoutConstraint?
    private var thumbnailTask: Task<Void, Never>?
    private var orderVersion = 0
    private var reorderTask: Task<Void, Never>?
    private var folderThumbnailTask: Task<Void, Never>? {
        didSet {
            oldValue?.cancel()
            reorderTask?.cancel()
        }
    }
    private var prefetchedListing = false
    private var posterTask: Task<Void, Never>?
    private var presentationKey = ""
    private var manualRefresh = false
    private var refreshingFolder = false
    private var refreshRequest = 0
    /// Whether a scan of the current folder has finished, so every entry has its metadata.
    private var folderScanned = false
    /// Whether Gallery shows a listing whose metadata a running scan is still reading.
    private var readingDetails = false
    typealias DiscoverContents =
        @Sendable (
            URL, _ isCancelled: @Sendable () -> Bool, _ onListing: (MediaLoader.FolderContents) -> Void
        ) throws -> MediaLoader.FolderContents
    typealias MoveToTrash = @Sendable (URL, FileAccess) async throws -> Void
    private let moveToTrash: MoveToTrash
    private var trashInProgress = false
    private let discoverContents: DiscoverContents
    private let worker = OperationQueue()
    private var fileAccess: FileAccess?
    private var folderAccess: FileAccess?
    private var folders: [URL] = []
    private var selectedFolder: URL?
    private var selectedGalleryFolder: URL? {
        selectedFolder ?? (session.selectedURL == nil ? folders.first : nil)
    }

    private var gallerySelection: Set<URL> {
        selectedGalleryFolder.map { [$0] } ?? session.selectedURLs
    }

    private var folderPanel: NSOpenPanel?
    private let imageStore: ImageStore
    private var loadTask: Task<Void, Never>?
    /// The image that the current load request is reading, until it finishes.
    private var activeLoad: (url: URL, request: Int)?
    private var prefetchTask: Task<Void, Never>?
    private var navigationDirection = 1
    private var request = 0
    private var cacheGeneration = 0
    private var thumbnailGeneration = 0
    private var openedURL: URL? { fileAccess?.url }
    private let automaticallyRefresh: Bool
    private var changeMonitor: MediaChangeMonitor?
    private var automaticRefreshTask: Task<Void, Never>?

    // Swift 6.4 warns that `await` is unnecessary when this actor call is in a default argument closure.
    private nonisolated static func defaultMoveToTrash(at url: URL, access: FileAccess) async throws {
        _ = try await MediaTrash().move(at: url, access: access)
    }

    init(
        imageStore: ImageStore = ImageStore(),
        thumbnailLoader: ThumbnailLoader = ThumbnailLoader(),
        discoverContents: @escaping DiscoverContents = {
            try MediaLoader.contents(of: $0, isCancelled: $1, onListing: $2)
        },
        mediaTransfer: MediaTransfer = MediaTransfer(),
        moveToTrash: @escaping MoveToTrash = ViewerController.defaultMoveToTrash,
        automaticallyRefresh: Bool = true
    ) {
        self.imageStore = imageStore
        self.thumbnailLoader = thumbnailLoader
        self.mediaTransfer = mediaTransfer
        self.moveToTrash = moveToTrash
        self.discoverContents = discoverContents
        self.automaticallyRefresh = automaticallyRefresh
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        window.title = "Lulo"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 400)
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.wall
        super.init(window: window)
        window.delegate = self
        worker.maxConcurrentOperationCount = 1
        worker.qualityOfService = .userInitiated
        buildInterface()
        if let screen = window.screen ?? NSScreen.main { window.setFrame(screen.visibleFrame, display: true) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        if window?.isVisible == false { canvas.resetZoom() }
        super.showWindow(sender)
        prefetchGalleryThumbnails()
    }

    private func buildInterface() {
        guard let window else { return }
        display.identifier = .init("Display")
        galleryLayout.identifier = .init("GalleryLayout")
        sizeSlider.identifier = .init("ThumbnailSize")
        for (control, label, action) in [
            (display, "Viewing mode", #selector(viewingModeChanged)),
            (sorting, "Sort files by", #selector(preferencesChanged)),
            (direction, "Sort direction", #selector(preferencesChanged)),
            (galleryLayout, "Gallery layout", #selector(layoutChanged)),
        ] {
            control.setAccessibilityLabel(label)
            control.target = self
            control.action = action
        }
        ratingButtons = ["Unrated / 0 Stars", "1 Star", "2 Stars", "3 Stars", "4 Stars", "5 Stars"].map {
            NSButton(checkboxWithTitle: $0, target: self, action: #selector(filtersChanged))
        }
        formatButtons = MediaFormat.allCases.map {
            NSButton(checkboxWithTitle: $0.rawValue, target: self, action: #selector(filtersChanged))
        }
        display.selectedIndex = 0
        sorting.selectedIndex = SortMethod.allCases.firstIndex(of: session.preferences.sort) ?? 0
        direction.selectedIndex = session.preferences.ascending ? 0 : 1
        configureButton(
            parentFolder, title: "Parent Folder (⌘↑)", symbol: "arrow.up", action: #selector(openParentFolder))
        configureButton(previous, title: "Previous file", symbol: "chevron.left", action: #selector(previousItem))
        configureButton(next, title: "Next file", symbol: "chevron.right", action: #selector(nextItem))
        configureButton(info, title: "Show metadata", symbol: "sidebar.right", action: #selector(toggleSidebar))
        info.setButtonType(.toggle)
        info.showsSelection = true
        configureButton(trash, title: "Move to Trash", symbol: "trash", action: #selector(trashCurrentMedia))
        configureButton(
            refresh, title: "Refresh (⌘R)", symbol: "arrow.clockwise", action: #selector(refreshMedia))
        configureButton(
            galleryButton, title: "Show gallery", symbol: "square.grid.2x2", action: #selector(toggleGallery))
        configureButton(
            browse, title: "Sort & Filter", symbol: "line.3.horizontal.decrease.circle", action: #selector(showBrowse))
        refresh.glyph = refreshGlyph
        configureButton(
            blurred, title: "Blurred Background", symbol: "drop.halffull", action: #selector(toggleBlurredBackground))
        blurred.setButtonType(.toggle)
        blurred.showsSelection = true
        for button in display.buttons { button.showsSelection = true }
        configureButton(
            smaller, title: "Smaller thumbnails", symbol: "square.grid.3x3", action: #selector(smallerThumbnails))
        configureButton(larger, title: "Larger thumbnails", symbol: "square", action: #selector(largerThumbnails))
        galleryLayout.buttons[0].setLabel("Preview (⌘2)")
        galleryLayout.buttons[1].setLabel("Rows (⌘1)")
        sizeSlider.controlSize = .small
        sizeSlider.isContinuous = true
        sizeSlider.target = self
        sizeSlider.action = #selector(thumbnailSizeChanged)
        breadcrumb.showParentFolder = { [weak self] in self?.openParentOfCurrentFolder() }
        breadcrumb.showGallery = { [weak self] in self?.setGalleryVisible(true) }
        makeBrowsePopover()
        let toolbar = NSToolbar(identifier: "Viewer")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar

        let workspace = NSView()
        // The transparent canvas can show its loading box over either player's last frame.
        for view in [previousMovie, movie, canvas, gallery] { pin(view, in: workspace) }
        previousMovie.isHidden = true
        let content = NSStackView(views: [workspace, metadataPanel])
        content.orientation = .horizontal
        content.alignment = .top
        content.distribution = .fill
        content.spacing = 0
        workspace.setContentHuggingPriority(.defaultLow, for: .horizontal)

        status.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        status.textColor = .secondaryLabelColor
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        zoomLabel.textColor = Theme.textSecondary
        zoomLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        filterSummary.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        filterSummary.textColor = Theme.accentText
        filterSummary.lineBreakMode = .byTruncatingTail
        filterSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        status.lineBreakMode = .byTruncatingMiddle
        for button in [copyFiles, moveFiles, deleteFiles] {
            button.target = self
            button.controlSize = .small
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        copyFiles.action = #selector(copySelection)
        moveFiles.action = #selector(moveSelection)
        deleteFiles.action = #selector(deleteSelection)
        let footer = NSStackView(views: [status, filterSummary, spacer, copyFiles, moveFiles, deleteFiles, zoomLabel])
        footer.setCustomSpacing(6, after: copyFiles)
        footer.setCustomSpacing(6, after: moveFiles)
        footer.spacing = 14
        footer.detachesHiddenViews = true
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 4, right: 20)
        footer.setCustomSpacing(10, after: status)
        let root = NSView()
        window.contentView = root
        background.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(background)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            background.topAnchor.constraint(equalTo: root.topAnchor),
            background.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        for view in [content, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: footer.topAnchor),
            workspace.heightAnchor.constraint(equalTo: content.heightAnchor),
            metadataPanel.heightAnchor.constraint(equalTo: content.heightAnchor),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 34),
        ])
        canvas.zoomChanged = { [weak self] in self?.updateZoomStatus() }
        canvas.navigate = { [weak self] delta in self?.navigate(delta) }
        movie.navigate = canvas.navigate
        previousMovie.navigate = canvas.navigate
        canvas.modeChanged = { [weak self] mode in self?.display.selectedIndex = mode == .fit ? 0 : 1 }
        gallery.selectionChanged = { [weak self] url, extending in
            guard let self else { return }
            let fromFolder = self.selectedGalleryFolder != nil
            self.selectedFolder = self.folders.contains(url) ? url : nil
            if self.selectedFolder == nil {
                self.session.select(url, extending: extending && !fromFolder)
            } else if let focus = self.session.selectedURL {
                self.session.select(focus)
            }
            self.updateStatus()
        }
        gallery.filesSelected = { [weak self] files, focus in
            guard let self else { return }
            self.selectedFolder = nil
            self.session.selectFiles(files, focusing: focus)
            self.updateStatus()
        }
        gallery.openSelection = { [weak self] in self?.openGallerySelection() }
        gallery.clearFilters = { [weak self] in self?.clearFilters() }
        gallery.openMedia = { [weak self] in self?.openPanel() }
        canvas.resetZoom()
        canvas.showMessage(
            "Open an image, movie or folder.",
            detail: "View JPEG/JPG, PNG, HEIF/HEIC, BMP, JPEG XL, WebP, MOV, and MP4 files.",
            actionTitle: "Open…", action: { [weak self] in self?.openPanel() })
        updateStatus(focusViewer: true)
    }

    private func configureButton(_ button: CapsuleButton, title: String, symbol: String, action: Selector) {
        let identifiers = [
            "Show gallery": "Gallery", "Previous file": "Previous", "Next file": "Next",
            "Show metadata": "Metadata", "Move to Trash": "Trash", "Refresh (⌘R)": "Refresh", "Sort & Filter": "Browse",
        ]
        button.identifier = .init(identifiers[title] ?? title)
        button.title = ""
        button.glyph = Theme.symbol(symbol)
        button.imagePosition = .imageOnly
        button.bezelStyle = .texturedRounded
        button.isBordered = false
        button.setButtonType(.momentaryPushIn)
        button.imageScaling = .scaleProportionallyDown
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = self
        button.action = action
    }

    private func makeBrowsePopover() {
        func label(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .labelColor
            return label
        }
        let heading = NSTextField(labelWithString: "Sort & Filter")
        heading.font = .systemFont(ofSize: 15, weight: .bold)
        let ratings = NSGridView(views: [
            [ratingButtons[0], ratingButtons[3]],
            [ratingButtons[1], ratingButtons[4]],
            [ratingButtons[2], ratingButtons[5]],
        ])
        ratings.rowSpacing = 6
        ratings.columnSpacing = 10
        ratings.xPlacement = .fill
        ratingButtons[0].widthAnchor.constraint(equalTo: ratingButtons[3].widthAnchor).isActive = true
        let formats = NSGridView(views: [
            [formatButtons[0], formatButtons[3]],
            [formatButtons[1], formatButtons[4]],
            [formatButtons[2], formatButtons[5]],
            [formatButtons[6], formatButtons[7]],
        ])
        formats.rowSpacing = 6
        formats.columnSpacing = 10
        formats.xPlacement = .fill
        formatButtons[0].widthAnchor.constraint(equalTo: formatButtons[3].widthAnchor).isActive = true
        let note = NSTextField(
            wrappingLabelWithString:
                "Select any matching values in each group. No checkmarks means all values. Rating and file type apply together."
        )
        note.font = .systemFont(ofSize: 11)
        note.textColor = Theme.textSecondary
        let separator = NSBox()
        separator.boxType = .separator
        let reset = NSButton(title: "Clear Filters", target: self, action: #selector(clearFilters))
        reset.bezelStyle = .rounded
        let footer = NSStackView()
        footer.setViews([reset], in: .trailing)
        let sections: [[NSView]] = [
            [heading], [label("Sort by"), sorting], [label("Direction"), direction],
            [label("Rating"), ratings], [label("File type"), formats], [note], [separator, footer],
        ]
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        for views in sections {
            let section = NSStackView(views: views)
            section.orientation = .vertical
            section.alignment = .leading
            section.spacing = 7
            stack.addArrangedSubview(section)
            for view in views + [section] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        let container = NSView()
        pin(stack, in: container, insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
        container.widthAnchor.constraint(equalToConstant: 330).isActive = true
        let controller = NSViewController()
        controller.view = container
        browsePopover.contentViewController = controller
        browsePopover.behavior = .transient
        browsePopover.contentSize = container.fittingSize
    }

    @objc private func showBrowse() {
        if browsePopover.isShown {
            browsePopover.performClose(nil)
        } else {
            // Toolbar overflow detaches the button; anchor its popover inside the window in that case.
            guard let anchor = browse.window == nil ? window?.contentView : browse else { return }
            let bounds =
                anchor === browse
                ? browse.bounds : NSRect(x: anchor.bounds.maxX - 20, y: anchor.bounds.maxY - 1, width: 1, height: 1)
            browsePopover.show(relativeTo: bounds, of: anchor, preferredEdge: .minY)
        }
    }

    @objc private func clearFilters() {
        for button in ratingButtons + formatButtons { button.state = .off }
        filtersChanged()
    }

    private func showMetadata(_ details: ImageDetails) { metadataPanel.show(details) }

    private var fileOperationsIdle: Bool { !trashInProgress && transferStatus == nil }

    private var hasTransferableSelection: Bool {
        galleryVisible && selectedGalleryFolder == nil && !session.selectedURLs.isEmpty && !readingDetails
    }

    var canTransferSelection: Bool {
        hasTransferableSelection && window?.isVisible == true && canRefresh
    }

    @objc func copySelection() { transferSelection(.copy) }
    @objc func moveSelection() { transferSelection(.move) }
    @objc private func deleteSelection() { transferSelection(.trash) }

    private func chooseDestination(in window: NSWindow) async -> FileAccess? {
        let panel = NSOpenPanel()
        folderPanel = panel
        panel.prompt = "Choose"
        panel.message = "Choose a destination folder."
        panel.directoryURL = folderAccess?.url
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        let response = await panel.beginSheetModal(for: window)
        guard folderPanel === panel else { return nil }
        folderPanel = nil
        guard response == .OK, let url = panel.url else { return nil }
        return FileAccess(url: url)
    }

    /// Native checks can supply a temporary destination instead of using the folder picker.
    func transferSelection(_ action: MediaTransfer.Action, to destination: FileAccess? = nil) {
        guard canTransferSelection, let source = folderAccess, let window else { return }
        let selection = session.selectedURLs
        let files = session.visibleEntries.compactMap { selection.contains($0.url) ? $0.url : nil }
        let generation = session.generation
        transferResult = nil
        transferStatus = "Checking for companion files…"
        updateStatus()
        Task { [weak self, mediaTransfer] in
            let batch = await mediaTransfer.prepare(files, from: source)
            guard let self else { return }
            defer {
                self.transferStatus = nil
                self.updateStatus()
            }
            @MainActor
            func selectionIsCurrent() -> Bool {
                self.session.generation == generation && self.hasTransferableSelection
                    && self.session.selectedURLs == selection && window.isVisible
            }
            guard selectionIsCurrent(), window.attachedSheet == nil else { return }
            let planned = batch.files
            guard !planned.isEmpty else {
                await self.showTransferFailures(batch.failures, in: window)
                return
            }
            self.transferStatus = TransferConfirmation.count(planned.count)
            self.updateStatus()
            var target = destination
            if action != .trash && target == nil {
                target = await self.chooseDestination(in: window)
                guard target != nil, selectionIsCurrent() else { return }
            }
            if let target, source.url.hasSamePath(as: target.url) {
                self.transferResult = (selection, "Choose a different destination folder.")
                return
            }
            let prompt = TransferConfirmation(action, files: planned, selection: selection)
            guard let confirmed = await prompt.confirm(in: window, destination: target?.url) else { return }
            guard selectionIsCurrent() else {
                if self.session.generation == generation {
                    self.transferResult = (self.gallerySelection, "Selection changed. Check the files and try again.")
                }
                return
            }
            let count = TransferConfirmation.count(confirmed.count)
            self.transferStatus = "\(action.progress) \(count)…"
            self.updateStatus()
            let result = await mediaTransfer.perform(action, batch: batch.limited(to: confirmed), to: target)
            guard self.session.generation == generation else { return }
            if action != .copy, !result.completed.isEmpty { self.removeFiles(result.completed) }
            if !result.failures.isEmpty {
                await self.showTransferFailures(result.failures, in: window)
            } else if self.galleryVisible {
                let summary = action == .trash ? "\(count) to Trash" : count
                self.transferResult = (self.gallerySelection, "\(action.completed) \(summary)")
            }
        }
    }

    private func showTransferFailures(_ failures: [String], in window: NSWindow) async {
        let alert = NSAlert()
        alert.messageText = "Could not finish the file operation"
        let more = failures.count - 5
        alert.informativeText =
            failures.prefix(5).joined(separator: "\n")
            + (more > 0 ? "\n…and \(more) more." : "")
        _ = await alert.beginSheetModal(for: window)
    }

    var canTrashCurrentMedia: Bool {
        imageControlsEnabled && session.selectedURL != nil && canvas.image != nil && !canvas.isLoading && canRefresh
            && window?.isVisible == true
    }

    @objc func trashCurrentMedia() {
        guard canTrashCurrentMedia, let window, let url = session.selectedURL,
            let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess)
        else { return }
        let generation = session.generation
        trashInProgress = true
        updateStatus()
        Task { [weak self, folderAccess, mediaTransfer, moveToTrash] in
            // A grant for a single image never authorizes a search for siblings.
            let batch: MediaTransfer.Batch?
            if let folderAccess {
                batch = await mediaTransfer.prepare([url], from: folderAccess)
            } else {
                batch = nil
            }
            guard let self else { return }
            defer {
                self.trashInProgress = false
                self.updateStatus()
            }
            @MainActor
            func imageIsCurrent() -> Bool {
                self.session.generation == generation && self.session.selectedURL == url && window.isVisible
                    && self.imageControlsEnabled && self.canvas.image != nil && !self.canvas.isLoading
            }
            guard imageIsCurrent(), window.attachedSheet == nil else { return }
            if let batch, !batch.failures.isEmpty {
                await self.showTransferFailures(batch.failures, in: window)
                return
            }
            let prompt = TransferConfirmation(.trash, files: batch?.files ?? [url], selection: [url])
            guard let confirmed = await prompt.confirm(in: window, folderAccess: folderAccess != nil), imageIsCurrent()
            else { return }
            self.prefetchTask?.cancel()
            let failures: [String]
            if let batch, confirmed.count > 1 {
                let result = await mediaTransfer.perform(.trash, batch: batch.limited(to: confirmed))
                failures = result.failures
            } else {
                do {
                    try await moveToTrash(url, access)
                    failures = []
                } catch {
                    failures = ["\(url.lastPathComponent) — \(error.localizedDescription)"]
                }
            }
            guard self.session.generation == generation else { return }
            guard failures.isEmpty else {
                await self.showTransferFailures(failures, in: window)
                return
            }
            if self.folderAccess == nil { self.changeMonitor = nil }
            if self.session.selectedURL == url { self.canvas.image = nil }
            self.removeFiles([url])
        }
    }

    private func removeFiles(_ urls: Set<URL>) {
        // Cancellation cannot stop a finished scan whose result is already waiting on the main actor.
        worker.cancelAllOperations()
        refreshRequest += 1
        automaticRefreshTask?.cancel()
        let previous = session.selectedURL
        session.removeEntries(at: urls)
        // Release the removed file's grant so navigation cannot request its old parent.
        // A separate folder grant still permits browsing even when the folder is empty.
        if let openedURL, urls.contains(openedURL) { fileAccess = nil }
        if previous != session.selectedURL { loadSelection() }
        discoverFolder()
    }

    @objc func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .quickTimeMovie, .mpeg4Movie, .folder]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        // Finder and the open panel present packages as single files, so Lulo does not browse into them.
        let isFolder = values?.isDirectory == true && values?.isPackage != true
        beginSession()
        let access = FileAccess(url: url)
        // A still image matches no rating filter until its metadata has been read.
        session.open(
            isFolder ? nil : MediaFormat(url: url).map { MediaEntry(url: url, format: $0, metadataPending: true) })
        for button in ratingButtons + formatButtons { button.state = .off }
        if isFolder {
            showFolder(access)
            return
        }
        fileAccess = access
        setGalleryVisible(false)
        let parent = url.deletingLastPathComponent().standardizedFileURL
        if let access = folderAccess, !access.url.hasSamePath(as: parent) { folderAccess = nil }
        do { _ = try MediaLoader.validateFormat(url) } catch {
            showOpenFailure("Can’t open this file.", detail: error.localizedDescription)
            return
        }
        loadSelection()
        startMonitoring()
        if folderAccess != nil {
            discoverFolder()
        } else {
            // Yield so the directly opened file can display while the permission sheet is shown.
            let generation = session.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session.generation == generation else { return }
                self.requestFolder(parent)
            }
        }
    }

    private enum FolderRequest { case mediaNavigation, gallery, parent }

    private func requestFolder(_ parent: URL, for purpose: FolderRequest = .mediaNavigation) {
        let generation = session.generation
        guard let window, folderPanel == nil else { return }
        let panel = NSOpenPanel()
        folderPanel = panel
        panel.title = "Allow Folder Navigation"
        panel.message =
            purpose == .parent
            ? "Choose the parent folder to open it in Gallery."
            : "Choose the containing folder to browse images and movies. Cancel to view only the opened file."
        panel.prompt = "Allow Folder"
        panel.directoryURL = parent
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if self.folderPanel === panel { self.folderPanel = nil }
            self.updateStatus()
            guard self.session.generation == generation, response == .OK, let url = panel.url else { return }
            guard url.hasSamePath(as: parent) else {
                self.status.stringValue = "Choose “\(parent.lastPathComponent)” to allow folder navigation."
                return
            }
            let access = FileAccess(url: url)
            if purpose == .parent {
                self.browseFolder(access, selecting: self.folderAccess?.url)
                return
            }
            // Keep the file visible if the grant is rejected. Gallery has nothing to show without a folder.
            if self.useAuthorizedFolder(access), purpose == .gallery {
                self.setGalleryVisible(true)
            }
        }
    }

    // The caller supplies the user's grant (or an owned test directory in the unsandboxed harness).
    // Returns whether the grant covers the opened file's folder and is now in use.
    @discardableResult
    func useAuthorizedFolder(_ access: FileAccess) -> Bool {
        guard let openedURL, access.url.hasSamePath(as: openedURL.deletingLastPathComponent()) else {
            status.stringValue = "Choose the containing folder to enable navigation."
            return false
        }
        folderAccess = access
        folderScanned = false
        readingDetails = false
        startMonitoring()
        discoverFolder()
        return true
    }

    var canAllowFolderNavigation: Bool { folderAccess == nil && openedURL != nil }

    @objc func allowFolderNavigation() {
        guard canAllowFolderNavigation, let openedURL else { return }
        requestFolder(openedURL.deletingLastPathComponent().standardizedFileURL)
    }

    var canRefresh: Bool {
        (openedURL != nil || folderAccess != nil) && fileOperationsIdle && window?.attachedSheet == nil
    }

    @objc func refreshMedia() {
        guard canRefresh else { return }
        automaticRefreshTask?.cancel()
        manualRefresh = true
        // Reload thumbnails even for edits that preserved all file attributes.
        thumbnailGeneration += 1
        refreshContents()
    }

    private func refreshContents(keepingMovie: Bool = false) {
        worker.cancelAllOperations()
        refreshRequest += 1
        refreshingFolder = folderAccess != nil
        cacheGeneration += 1
        if !keepingMovie {
            // A single authorized image can become visible again after its embedded rating changes.
            let singleImage = folderAccess == nil && session.entries.first?.format.isMovie == false
            loadSelection(reloadingOpenedImage: singleImage)
        }
        discoverFolder()
    }

    private func startMonitoring() {
        changeMonitor = nil
        automaticRefreshTask?.cancel()
        guard automaticallyRefresh, folderAccess != nil || fileAccess != nil else { return }
        let generation = session.generation
        changeMonitor = MediaChangeMonitor(fileAccess: fileAccess, folderAccess: folderAccess) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.session.generation == generation, self.changeMonitor != nil else { return }
                self.automaticRefreshTask?.cancel()
                self.automaticRefreshTask = Task { [weak self] in
                    // Coalesce saves and defer updates while confirmation/permission sheets are open.
                    repeat {
                        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                        guard let self, self.session.generation == generation else { return }
                        guard self.canRefresh else { continue }
                        guard self.movie.isActive else {
                            self.refreshContents()
                            return
                        }
                        // A sibling edit still needs a rescan, but shouldn't reset playback.
                        let request = self.request
                        let unchanged = await self.movie.isUnchanged(at: self.session.selectedURL)
                        guard !Task.isCancelled else { return }
                        guard self.request == request, self.canRefresh else { continue }
                        self.refreshContents(keepingMovie: unchanged && self.movie.isActive)
                        return
                    } while !Task.isCancelled
                }
            }
        }
    }

    private func discoverFolder() {
        folderThumbnailTask = nil
        prefetchedListing = false
        guard let access = folderAccess else { return }
        let generation = session.generation
        let currentRefresh = refreshRequest
        let opened = session.entries.first(where: { $0.url == openedURL })
        let openedAccess = fileAccess
        let discover = discoverContents
        // Only the first scan of a folder shows its listing. A refresh keeps the current tiles until it finishes.
        let showsListing = !folderScanned
        // The delay counts from the start of the scan, so a scan that finishes within it appears once, complete.
        let listingDeadline = ContinuousClock.now + .milliseconds(100)
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation else { return }
            // Keep directly opened hidden files/symlinks, but never resurrect a deleted file.
            func omitsOpened(_ contents: MediaLoader.FolderContents) -> Bool {
                guard !operation.isCancelled, let opened else { return false }
                return !contents.media.contains { $0.url == opened.url }
                    && FileManager.default.fileExists(atPath: opened.url.path)
            }
            let result = Result {
                var contents = try discover(access.url, { operation.isCancelled }) { files in
                    guard showsListing else { return }
                    var media = files.media
                    // Enumeration skips hidden files and symbolic links. List a directly opened one like the others,
                    // so the listing keeps its decoded details only if they describe the same file.
                    if let opened, omitsOpened(files) {
                        let createdAt = (try? opened.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                        media.append(
                            MediaEntry(
                                url: opened.url, format: opened.format, createdAt: createdAt, metadataPending: true))
                    }
                    let listing = (media: media, folders: files.folders)
                    _ = Task { @MainActor [weak self] in
                        try? await Task.sleep(until: listingDeadline, clock: .continuous)
                        guard let self, self.session.generation == generation, !operation.isCancelled,
                            self.refreshRequest == currentRefresh, !self.folderScanned
                        else { return }
                        self.show(listing, scanned: false)
                    }
                }
                if let opened, omitsOpened(contents) {
                    // A finished scan has no pending entries. An unreadable opened image counts as unrated.
                    let unread = MediaEntry(url: opened.url, format: opened.format, createdAt: opened.createdAt)
                    contents.media.append(
                        (try? ImageLoader.details(at: opened.url).entry) ?? (opened.metadataPending ? unread : opened))
                }
                return contents
            }
            withExtendedLifetime((access, openedAccess)) {
                guard !operation.isCancelled else { return }
                _ = Task { @MainActor [weak self] in
                    guard let self, self.session.generation == generation, !operation.isCancelled else { return }
                    guard self.refreshRequest == currentRefresh else { return }
                    self.refreshingFolder = false
                    switch result {
                    case .success(let contents):
                        self.show(contents, scanned: true)
                    case .failure:
                        // No scan is left to read the listed files' metadata.
                        self.readingDetails = false
                        self.updateStatus()
                        self.status.stringValue = "Folder could not be read. Refresh to try again."
                    }
                }
            }
        }
        worker.addOperation(operation)
    }

    /// Shows a finished scan, or the files listed by a scan that is still reading their metadata.
    private func show(_ contents: MediaLoader.FolderContents, scanned: Bool) {
        // When filters hide every file, Gallery highlights the first folder without storing it.
        // Store it before a refresh changes the entries.
        // Otherwise a new matching file takes the selection from that folder.
        if galleryVisible, folderScanned { selectedFolder = selectedGalleryFolder }
        folders = contents.folders
        if let folder = selectedFolder, !contents.folders.contains(folder) { selectedFolder = nil }
        let selected = session.selectedURL
        if scanned { session.replaceEntries(contents.media) } else { session.showListing(contents.media) }
        folderScanned = scanned
        readingDetails = !scanned
        // Store the default folder selection.
        // Otherwise a later refresh that adds a file moves the selection to that file.
        if scanned, galleryVisible, selectedFolder == nil, session.selectedURL == nil {
            selectedFolder = contents.folders.first
        }
        // Loading a new selection also updates the status and Gallery.
        if session.selectedURL != selected { loadSelection(keepingUnreadImage: true) } else { updateStatus() }
        prefetchGalleryThumbnails()
        prefetchNeighbor()
    }

    /// Loads the selected file. When a folder listing or a filter change hides an image only because its file
    /// has not been read yet, `keepingUnreadImage` shows the empty state at once but lets the running read finish.
    /// Its completion records the rating, then shows the image if it matches the filters.
    private func loadSelection(reloadingOpenedImage: Bool = false, keepingUnreadImage: Bool = false) {
        if keepingUnreadImage, !galleryVisible, session.selectedURL == nil, let load = activeLoad,
            load.request == request, session.entries.contains(where: { $0.url == load.url && $0.pixelSize == nil })
        {
            prefetchTask?.cancel()
            showNoSelection()
            return
        }
        loadTask?.cancel()
        prefetchTask?.cancel()
        request += 1
        guard !galleryVisible else {
            updateStatus()
            return
        }
        if !movie.isHidden {
            // Keep only the last displayed frame, even when several loads are skipped in a row.
            movie.stop(keepingFrame: true)
            swap(&movie, &previousMovie)
        } else if movie.isActive {
            movie.stop()
        }
        let currentRequest = request
        guard let url = session.selectedURL ?? (reloadingOpenedImage ? openedURL : nil) else {
            showNoSelection()
            return
        }
        metadataPanel.clear()
        breadcrumb.rating.stringValue = ""
        window?.title = url.lastPathComponent
        let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess)
        if MediaFormat.isMovie(url), let access {
            loadMovie(at: url, access: access)
            return
        }
        canvas.beginLoading()
        let generation = cacheGeneration
        let store = imageStore
        activeLoad = (url, currentRequest)
        loadTask = Task { [weak self] in
            do {
                let loaded = try await store.load(at: url, generation: generation, access: access) { [weak self] in
                    _ = Task { @MainActor [weak self] in
                        guard let self, self.request == currentRequest, self.canvas.isLoading else { return }
                        self.canvas.showLoading(filename: url.lastPathComponent)
                    }
                }
                guard !Task.isCancelled, let self, self.request == currentRequest else { return }
                self.activeLoad = nil
                self.session.updateEntry(loaded.details.entry)
                guard self.session.selectedURL == url else {
                    self.loadSelection()
                    return
                }
                // A kept read may finish after the empty state replaced the title.
                self.window?.title = url.lastPathComponent
                self.canvas.image = loaded.image
                self.canvas.setAccessibilityLabel(url.lastPathComponent)
                self.showMetadata(loaded.details)
                self.breadcrumb.rating.setRating(loaded.details.entry.rating)
                self.updateStatus()
                self.prefetchNeighbor()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.request == currentRequest else { return }
                self.activeLoad = nil
                // Without a folder scan, nothing else will read the rating. Treat the image as unrated, as before.
                if self.folderAccess == nil,
                    let entry = self.session.entries.first(where: { $0.url == url && $0.metadataPending })
                {
                    self.session.updateEntry(MediaEntry(url: entry.url, format: entry.format))
                }
                // A filter may have hidden the image while its read was kept running.
                guard self.session.selectedURL == url else {
                    self.loadSelection()
                    return
                }
                self.showOpenFailure("Can’t open this file.", detail: error.localizedDescription)
            }
        }
        updateStatus()
    }

    private func showOpenFailure(_ title: String, detail: String) {
        canvas.image = nil
        canvas.showMessage(
            title, detail: detail, actionTitle: "Open Another File…", action: { [weak self] in self?.openPanel() })
        updateStatus()
    }

    private func loadMovie(at url: URL, access: FileAccess) {
        canvas.showLoading(filename: url.lastPathComponent)
        loadTask = Task { [weak self] in
            await self?.movie.prepare(
                at: url, access: access,
                ready: { [weak self] in
                    guard let self else { return }
                    self.canvas.image = nil
                    self.updateStatus()
                    self.prefetchNeighbor()
                },
                failed: { [weak self] in
                    guard let self else { return }
                    self.movie.stop()
                    self.showOpenFailure(
                        "Can’t play this movie.",
                        detail: "The file may be damaged, inaccessible, or use an unsupported codec.")
                })
        }
        updateStatus()
    }

    /// Clears the image and explains why nothing is selected: the folder is empty or the filters match nothing.
    private func showNoSelection() {
        metadataPanel.clear()
        breadcrumb.rating.stringValue = ""
        canvas.image = nil
        window?.title = "Lulo"
        // The message shows the current filter summary, which the status update prepares.
        updateStatus()
        if session.entries.isEmpty {
            canvas.showMessage(
                "No files remaining", detail: "Open another file to continue.",
                actionTitle: "Open File", action: { [weak self] in self?.openPanel() })
        } else {
            canvas.showMessage(
                "No files match the current filters.", detail: filterSummary.stringValue,
                actionTitle: "Clear Filters", action: { [weak self] in self?.clearFilters() })
        }
    }

    /// The session's entry for a file. Preview checks use it to see when a hidden read has recorded the rating.
    func recordedEntry(at url: URL) -> MediaEntry? { session.entries.first { $0.url == url } }

    private func prefetchGalleryThumbnails() {
        // During refresh the grid still displays the previous listing.
        guard !prefetchedListing, galleryVisible, window?.isVisible == true,
            let folderAccess,
            readingDetails || (folderScanned && !refreshingFolder)
        else { return }
        orderVersion += 1
        let version = orderVersion
        if folderThumbnailTask != nil {
            reorderTask?.cancel()
            reorderTask = Task(priority: .utility) { [thumbnailLoader, session] in
                let order = await Self.displayOrder(in: session)
                await thumbnailLoader.reorderPrefetch(order, version: version)
            }
            return
        }
        folderThumbnailTask = Task(priority: .utility) {
            [weak self, thumbnailLoader, session, fileAccess, thumbnailGeneration] in
            let order = await Self.displayOrder(in: session)
            await thumbnailLoader.prefetch(
                order, folderAccess: folderAccess, fileAccess: fileAccess, generation: thumbnailGeneration,
                version: version)
            guard !Task.isCancelled, let self else { return }
            self.prefetchedListing = true
            self.reorderTask?.cancel()
        }
    }

    // The grid already sorted the matching files. Sorting a large hidden group can take much longer.
    @concurrent private static func displayOrder(in session: ViewingSession) async -> [URL] {
        session.entriesInDisplayOrder.map(\.url)
    }

    #if LULO_PREVIEWS
        /// Let the native harness check decode counts after any scheduled folder pass has completed.
        func waitForFolderThumbnails() async {
            await folderThumbnailTask?.value
        }
    #endif

    private func prefetchNeighbor() {
        prefetchTask?.cancel()
        guard !galleryVisible, !canvas.isLoading, canvas.image != nil || movie.isActive,
            session.visibleEntries.count > 1
        else { return }
        var neighbor = session
        neighbor.navigate(navigationDirection)
        guard let url = neighbor.selectedURL, url != session.selectedURL, !MediaFormat.isMovie(url) else {
            return
        }
        let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess)
        guard let access else { return }
        let generation = cacheGeneration
        let store = imageStore
        // One likely next image shares the serial decoder; cancelled queued work is skipped.
        // A prefetch failure is presented only if the user actually selects that file.
        prefetchTask = Task(priority: .utility) {
            _ = try? await store.load(at: url, generation: generation, access: access)
        }
    }

    var imageControlsEnabled: Bool {
        !galleryVisible && !MediaFormat.isMovie(session.selectedURL)
    }

    private func updateSurfaces(focus: Bool) {
        if !previousMovie.isHidden && (galleryVisible || !canvas.isLoading) {
            previousMovie.isHidden = true
            previousMovie.stop()
        }
        // The canvas owns loading and error messages until the first video frame is ready.
        let surface: NSView = galleryVisible ? gallery : (movie.isActive && !canvas.isLoading ? movie : canvas)
        // Status changes on the same surface must leave focus in controls such as the thumbnail slider.
        guard focus || surface.isHidden else { return }
        for view in [canvas, movie, gallery] { view.isHidden = view !== surface }
        if galleryVisible {
            gallery.focusSelection()
        } else {
            window?.makeFirstResponder(surface)
        }
    }

    private func updateStatus(focusViewer: Bool = false) {
        updateSurfaces(focus: focusViewer)
        let entries = session.visibleEntries
        galleryButton.isEnabled = canToggleGallery
        parentFolder.isHidden = !galleryVisible
        parentFolder.isEnabled = canOpenParentFolder
        display.isEnabled = imageControlsEnabled
        info.isEnabled = imageControlsEnabled
        // Opening or closing the sidebar would resize the picture underneath the loading box.
        if galleryVisible || !canvas.isLoading {
            metadataPanel.isHidden = !info.isEnabled || !session.sidebarVisible
        }
        info.state = metadataPanel.isHidden ? .off : .on
        info.setLabel(metadataPanel.isHidden ? "Show metadata" : "Hide metadata")
        refresh.isEnabled = canRefresh
        breadcrumb.rating.isHidden =
            galleryVisible || canvas.image == nil || canvas.isLoading || breadcrumb.rating.stringValue.isEmpty
        if galleryVisible, let folderAccess {
            window?.title = folderAccess.url.lastPathComponent
        }
        for button in [copyFiles, moveFiles, deleteFiles] {
            button.isHidden = !galleryVisible
            button.isEnabled = canTransferSelection
        }
        if galleryVisible, let transferStatus {
            status.stringValue = transferStatus
        } else if galleryVisible, let selectedGalleryFolder {
            status.stringValue = selectedGalleryFolder.lastPathComponent
        } else if galleryVisible && session.selectedURLs.count > 1 {
            status.stringValue = "\(session.selectedURLs.count) selected"
        } else if let index = entries.firstIndex(where: { $0.url == session.selectedURL }) {
            status.stringValue = "\(index + 1) of \(entries.count)"
        } else {
            status.stringValue =
                openedURL == nil && folderAccess == nil
                ? MediaFormat.allCases.map(\.rawValue).joined(separator: " · ") : "\(entries.count) files"
        }
        if let transferResult {
            if galleryVisible, transferResult.selection == gallerySelection {
                status.stringValue += " · " + transferResult.message
            } else {
                self.transferResult = nil
            }
        }
        if changeMonitor?.isActive == false {
            status.stringValue += " · Automatic refresh unavailable; use Refresh"
        }
        previous.isEnabled = !entries.isEmpty || (galleryVisible && !folders.isEmpty)
        next.isEnabled = previous.isEnabled
        // In Gallery, these buttons step through folders as well as files.
        let item = galleryVisible ? "item" : "file"
        for (button, title) in [(previous, "Previous \(item)"), (next, "Next \(item)")] {
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        trash.isEnabled = canTrashCurrentMedia
        var filters: [String] = []
        let ratings = ratingButtons.filter { $0.state == .on }.map(\.title)
        let formats = formatButtons.filter { $0.state == .on }.map(\.title)
        if !ratings.isEmpty { filters.append(ratings.joined(separator: ", ")) }
        if !formats.isEmpty { filters.append(formats.joined(separator: ", ")) }
        filterSummary.stringValue = filters.isEmpty ? "" : "Filtered by " + filters.joined(separator: " · ")
        filterSummary.toolTip = filterSummary.stringValue
        let count = session.filter.activeCount
        let browseLabel =
            count == 0 ? "Sort & Filter" : "Sort & Filter, \(count) active \(count == 1 ? "filter" : "filters")"
        browse.badgeCount = count
        browse.toolTip = browseLabel
        browse.setAccessibilityLabel(browseLabel)
        if galleryVisible, let folderAccess {
            gallery.update(
                media: entries, folders: folders, selectedURL: selectedGalleryFolder ?? session.selectedURL,
                selectedURLs: gallerySelection, folderAccess: folderAccess,
                fileAccess: fileAccess, thumbnailGeneration: thumbnailGeneration, reloadToken: cacheGeneration,
                preferences: session.preferences,
                totalCount: session.entries.count, readingFolder: refreshingFolder || readingDetails,
                readingDetails: readingDetails,
                filterSummary: filterSummary.stringValue)
        }
        updatePresentationControls()
        updateSelectedPresentation()
        if manualRefresh && !refreshingFolder && (galleryVisible || !canvas.isLoading) { manualRefresh = false }
        updateRefreshAnimation()
        updateZoomStatus()
    }

    private func updateRefreshAnimation() {
        guard manualRefresh && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            refreshTimer?.invalidate()
            refreshTimer = nil
            refreshPhase = 0
            refresh.glyph = refreshGlyph
            return
        }
        guard refreshTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            // Installed on the main run loop below; keep animating during native event tracking.
            MainActor.assumeIsolated {
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self.updateRefreshAnimation()
                    return
                }
                self.refreshPhase = (self.refreshPhase + 1) % 8
                self.refresh.glyph = Theme.refreshGlyph(phase: self.refreshPhase)
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func navigate(_ delta: Int) {
        if galleryVisible {
            // Previous and Next follow the gallery tile order, as the arrow keys do, so folders are included.
            gallery.selectAdjacent(delta)
            gallery.focusSelection()
            return
        }
        guard let previous = session.selectedURL else { return }
        navigationDirection = delta < 0 ? -1 : 1
        session.navigate(delta)
        if movie.isActive, session.selectedURL == previous { return }
        loadSelection()
    }

    @objc func previousItem() { navigate(-1) }
    @objc func nextItem() { navigate(1) }

    @objc private func viewingModeChanged() {
        canvas.resetZoom(to: display.selectedIndex == 0 ? .fit : .actualSize)
    }

    @objc private func preferencesChanged() {
        session.preferences.sort = SortMethod.allCases[sorting.selectedIndex]
        session.preferences.ascending = direction.selectedIndex == 0
        session.preferences.save(to: .standard)
        updateStatus()
        prefetchGalleryThumbnails()
        prefetchNeighbor()
    }

    @objc private func filtersChanged() {
        session.filter = MediaFilter(
            ratings: Set(ratingButtons.indices.filter { ratingButtons[$0].state == .on }),
            formats: Set(
                MediaFormat.allCases.enumerated().compactMap { index, format in
                    formatButtons[index].state == .on ? format : nil
                }))
        let previous = session.selectedURL
        session.reconcileSelection()
        // Loading the selection updates the status, including the filter summary.
        if session.selectedURL != previous || (session.selectedURL == nil && !session.entries.isEmpty) {
            loadSelection(keepingUnreadImage: true)
        } else {
            updateStatus()
        }
        prefetchGalleryThumbnails()
        prefetchNeighbor()
    }

    @objc func toggleSidebar() {
        guard imageControlsEnabled else { return }
        session.sidebarVisible.toggle()
        updateStatus()
    }

    var canToggleGallery: Bool {
        galleryVisible ? session.selectedURL != nil : openedURL != nil || folderAccess != nil
    }

    @objc func toggleGallery() {
        if folderAccess == nil {
            guard let openedURL else { return }
            requestFolder(openedURL.deletingLastPathComponent().standardizedFileURL, for: .gallery)
        } else if galleryVisible {
            guard session.selectedURL != nil else { return }
            selectedFolder = nil
            setGalleryVisible(false)
            loadSelection()
        } else {
            setGalleryVisible(true)
        }
    }

    var canOpenParentFolder: Bool {
        guard window?.attachedSheet == nil else { return false }
        guard galleryVisible else { return openedURL != nil || folderAccess != nil }
        return folderAccess?.url.parentFolderURL != nil
    }

    /// Command-Up moves up one level. In the viewer that means showing the file's containing folder.
    @objc func openParentFolder() {
        if galleryVisible {
            openParentOfCurrentFolder()
        } else if canOpenParentFolder {
            toggleGallery()
        }
    }

    /// The parent breadcrumb always names the folder above the current folder, even in the viewer.
    private func openParentOfCurrentFolder() {
        guard window?.attachedSheet == nil, let access = folderAccess, let parentURL = access.url.parentFolderURL
        else { return }
        if let parent = access.parentAccess {
            browseFolder(parent, selecting: access.url)
        } else {
            requestFolder(parentURL, for: .parent)
        }
    }

    /// Ends the current session's background work and clears its state before another file or folder opens.
    private func beginSession() {
        movie.stop()
        changeMonitor = nil
        automaticRefreshTask?.cancel()
        manualRefresh = false
        refreshingFolder = false
        folderScanned = false
        readingDetails = false
        transferResult = nil
        refreshRequest += 1
        presentationKey = ""
        background.setImages(nil)
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        browsePopover.performClose(nil)
        folderPanel?.cancel(nil)
        folderPanel = nil
        worker.cancelAllOperations()
        loadTask?.cancel()
        prefetchTask?.cancel()
        navigationDirection = 1
        request += 1
        cacheGeneration += 1
        fileAccess = nil
        folders = []
        selectedFolder = nil
        canvas.resetZoom()
        metadataPanel.clear()
        breadcrumb.rating.stringValue = ""
        status.stringValue = ""
    }

    private func browseFolder(_ access: FileAccess, selecting child: URL? = nil) {
        beginSession()
        session.changeFolder()
        selectedFolder = child.map { access.url.appendingPathComponent($0.lastPathComponent, isDirectory: true) }
        showFolder(access)
    }

    private func showFolder(_ access: FileAccess) {
        folderAccess = access
        refreshingFolder = true
        canvas.image = nil
        setGalleryVisible(true)
        startMonitoring()
        discoverFolder()
    }

    private func openGallerySelection() {
        guard galleryVisible else { return }
        if let url = selectedGalleryFolder, folders.contains(url), let folderAccess {
            guard let child = FileAccess(childFolder: url, of: folderAccess) else {
                status.stringValue = "Folder could not be opened. Refresh to try again."
                return
            }
            browseFolder(child)
            return
        }
        guard session.selectedURL != nil else { return }
        setGalleryVisible(false)
        loadSelection()
    }

    private func setGalleryVisible(_ visible: Bool) {
        galleryVisible = visible
        galleryButton.setLabel(visible ? "Return to viewer" : "Show gallery")
        if visible {
            movie.stop()
            canvas.resetZoom()
            loadTask?.cancel()
            prefetchTask?.cancel()
            request += 1
        } else {
            folderThumbnailTask = nil
            gallery.clear()
            // Opening the default file makes it the user's choice, so later metadata must not replace it.
            if let url = session.selectedURL { session.select(url) }
        }
        updateStatus(focusViewer: true)
        prefetchGalleryThumbnails()
    }
}

extension ViewerController {
    var isGalleryVisible: Bool { galleryVisible }
    var selectedGalleryLayout: GalleryLayout { session.preferences.galleryLayout }
    var animatesVideoThumbnails: Bool { session.preferences.animateVideoThumbnails }
    var isBlurredBackground: Bool { session.preferences.blurredBackground }

    @objc func showRows() { chooseLayout(.rows) }
    @objc func showPreview() { chooseLayout(.preview) }
    @objc private func layoutChanged() { chooseLayout(galleryLayout.selectedIndex == 0 ? .preview : .rows) }
    private func chooseLayout(_ layout: GalleryLayout) {
        browsePopover.performClose(nil)
        session.preferences.galleryLayout = layout
        session.preferences.save(to: .standard)
        if !galleryVisible {
            toggleGallery()
        } else {
            updateStatus()
            gallery.focusSelection()
        }
    }
    @objc func largerThumbnails() { changeThumbnailSize(2) }
    @objc func smallerThumbnails() { changeThumbnailSize(-2) }
    private func changeThumbnailSize(_ steps: Int) {
        guard galleryVisible else { return }
        let mode = session.preferences.galleryLayout
        saveThumbnailSize(mode.adjustedSize(sizeSlider.doubleValue, steps: steps))
    }
    @objc private func thumbnailSizeChanged() {
        saveThumbnailSize(sizeSlider.doubleValue)
    }
    private func saveThumbnailSize(_ value: Double) {
        let value = session.preferences.galleryLayout.snappedSize(value)
        if session.preferences.galleryLayout == .rows {
            session.preferences.rowsTargetHeight = value
        } else {
            session.preferences.previewTileSize = value
        }
        session.preferences.save(to: .standard)
        updateStatus()
    }

    func toggleVideoThumbnails() {
        session.preferences.animateVideoThumbnails.toggle()
        session.preferences.save(to: .standard)
        updateStatus()
    }

    @objc func toggleBlurredBackground() {
        session.preferences.blurredBackground.toggle()
        session.preferences.save(to: .standard)
        updateStatus()
    }

    private func updatePresentationControls() {
        display.isHidden = galleryVisible
        galleryLayout.isHidden = !galleryVisible
        gallerySizeControls?.isHidden = !galleryVisible
        sizeSlider.isHidden = !galleryVisible
        let width = window?.frame.width ?? 1000
        smaller.isHidden = !galleryVisible || width < 900
        larger.isHidden = smaller.isHidden
        sliderWidth?.constant = width < 900 ? 64 : 92
        let mode = session.preferences.galleryLayout
        galleryLayout.selectedIndex = mode == .preview ? 0 : 1
        sizeSlider.galleryLayout = mode
        sizeSlider.minValue = mode.sizeRange.lowerBound
        sizeSlider.maxValue = mode.sizeRange.upperBound
        sizeSlider.doubleValue =
            mode == .rows ? session.preferences.rowsTargetHeight : session.preferences.previewTileSize
        sizeSlider.setAccessibilityLabel(mode == .rows ? "Row height" : "Thumbnail size")
        sizeSlider.toolTip = mode == .rows ? "Row height" : "Thumbnail size"
        smaller.isEnabled = sizeSlider.doubleValue > sizeSlider.minValue
        larger.isEnabled = sizeSlider.doubleValue < sizeSlider.maxValue
        blurred.state = session.preferences.blurredBackground ? .on : .off
        background.enabled = session.preferences.blurredBackground
        status.textColor = session.preferences.blurredBackground ? Theme.textPrimary : Theme.textSecondary
        zoomLabel.textColor = status.textColor
        breadcrumb.update(
            file: session.selectedURL ?? openedURL, authorizedFolder: folderAccess?.url,
            parentFolder: folderAccess?.url.parentFolderURL,
            gallery: galleryVisible, windowWidth: width)
        let items = window?.toolbar?.items ?? []
        let groups = items.filter {
            ["Files", "Navigation", "Display", "Actions"].contains($0.itemIdentifier.rawValue)
        }
        let controlsWidth = groups.reduce(CGFloat.zero) { $0 + ($1.view?.fittingSize.width ?? 0) }
        let trafficLightsWidth =
            window?.standardWindowButton(.zoomButton).map {
                $0.convert($0.bounds, to: window?.contentView).maxX
            } ?? 0
        let itemSpacing = CGFloat(groups.count + 2) * 16
        breadcrumbWidth?.constant = max(40, width - controlsWidth - trafficLightsWidth - itemSpacing)
    }

    private func updateZoomStatus() {
        zoomLabel.isHidden = galleryVisible || canvas.image == nil
        zoomLabel.stringValue = canvas.zoomDescription
    }

    private func updateSelectedPresentation() {
        let preview = galleryVisible && session.preferences.galleryLayout == .preview
        let blur = session.preferences.blurredBackground
        let url = galleryVisible && selectedFolder != nil ? nil : session.selectedURL
        let key = "\(url?.absoluteString ?? "")|\(thumbnailGeneration)|\(cacheGeneration)|\(preview)|\(blur)"
        guard key != presentationKey else { return }
        presentationKey = key
        thumbnailTask?.cancel()
        posterTask?.cancel()
        guard preview || blur, let url,
            let access = FileAccess.forMedia(at: url, file: fileAccess, folder: folderAccess)
        else {
            if url == nil { background.setImages(nil) }
            return
        }
        let loader = thumbnailLoader
        let renderer = backgroundRenderer
        let generation = thumbnailGeneration
        let loadFullPreview = preview && !MediaFormat.isMovie(url)
        if preview { gallery.beginPreview(loadFullSize: loadFullPreview) }
        thumbnailTask = Task { [weak self] in
            do {
                let thumbnail = try await loader.load(at: url, access: access, generation: generation)
                guard !Task.isCancelled, let self, self.presentationKey == key else { return }
                if preview { self.gallery.showPreview(thumbnail.image) }
                if blur {
                    let images = await renderer.render(thumbnail)
                    guard !Task.isCancelled, self.presentationKey == key else { return }
                    self.background.setImages(images)
                }
            } catch {
                guard !Task.isCancelled, let self, self.presentationKey == key else { return }
                if preview { self.gallery.previewFailed(fullSize: false) }
                if blur { self.background.setImages(nil) }
            }
        }
        if loadFullPreview {
            let store = imageStore
            let generation = cacheGeneration
            posterTask = Task { [weak self] in
                do {
                    let loaded = try await store.load(at: url, generation: generation, access: access)
                    guard !Task.isCancelled, let self, self.presentationKey == key else { return }
                    self.gallery.showPreview(loaded.image, details: loaded.details)
                } catch {
                    guard !Task.isCancelled, let self, self.presentationKey == key else { return }
                    self.gallery.previewFailed(fullSize: true)
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        folderThumbnailTask = nil
        movie.pausePlayback()
        manualRefresh = false
        updateRefreshAnimation()
    }

    func windowDidBecomeKey(_ notification: Notification) { gallery.updateMovieAnimations() }
    func windowDidResignKey(_ notification: Notification) { gallery.updateMovieAnimations() }
    func windowDidChangeOcclusionState(_ notification: Notification) { gallery.updateMovieAnimations() }

    func windowDidResize(_ notification: Notification) { updatePresentationControls() }

    func windowDidEndSheet(_ notification: Notification) {
        // Completion handlers can run while attachedSheet still disables Refresh and file operations.
        updateStatus()
    }
}

extension ViewerController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("Breadcrumb"), .flexibleSpace, .init("Display"), .init("Navigation"), .init("Files"), .init("Actions")]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        // The breadcrumb sits directly on the titlebar, and each control group draws its own capsule.
        item.isBordered = false
        item.visibilityPriority = .high
        // Each group has independently enabled children, updated from the viewer's state.
        item.autovalidates = false
        if identifier.rawValue == "Breadcrumb" {
            breadcrumb.translatesAutoresizingMaskIntoConstraints = false
            breadcrumbWidth = breadcrumb.widthAnchor.constraint(equalToConstant: 200)
            breadcrumbWidth?.isActive = true
            breadcrumb.heightAnchor.constraint(equalToConstant: 34).isActive = true
            item.view = breadcrumb
            item.label = "Current folder and file"
            return item
        }
        let views: [NSView]
        switch identifier.rawValue {
        case "Files":
            let open = CapsuleButton()
            configureButton(open, title: "Open image, movie or folder", symbol: "photo", action: #selector(openPanel))
            views = [galleryButton, open, refresh]
            item.label = "Gallery, Open and Refresh"
        case "Navigation":
            views = [parentFolder, previous, next]
            item.label = "Previous and Next"
        case "Display":
            for control in [display, galleryLayout] {
                control.translatesAutoresizingMaskIntoConstraints = false
                control.widthAnchor.constraint(equalToConstant: control === display ? 78 : 66).isActive = true
                control.heightAnchor.constraint(equalToConstant: 28).isActive = true
            }
            sizeSlider.translatesAutoresizingMaskIntoConstraints = false
            sliderWidth = sizeSlider.widthAnchor.constraint(equalToConstant: 92)
            sliderWidth?.isActive = true
            let sizeDivider = HairlineDivider()
            let layoutDivider = HairlineDivider()
            let sizeControls = NSStackView(views: [galleryLayout, layoutDivider, smaller, sizeSlider, larger])
            gallerySizeControls = sizeControls
            sizeControls.spacing = 2
            sizeControls.alignment = .centerY
            views = [display, sizeControls, sizeDivider, blurred]
            // Hiding every child also collapses the gallery-only stack in the viewer.
            item.label = "Display"
        case "Actions":
            views = [browse, info, trash]
            item.label = "Sort and Filter, Metadata and Trash"
        default: return nil
        }
        let capsule = CapsuleView(views)
        item.view = capsule
        return item
    }
}
