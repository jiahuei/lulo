import AVFoundation
import AppKit
import Darwin
import ImageIO
import LuloCore
import UniformTypeIdentifiers
import os

// render-previews.sh links the testable Debug modules so checks can instrument the real decoders.
@testable import LuloImaging

/// Renders the actual viewer with synthetic data and checks that controls and metadata fit its window.
@main
@MainActor
enum RenderPreviews {
    private static let movieFixture = URL(fileURLWithPath: "Tests/LuloImagingTests/Fixtures/pattern.mov")

    static func main() {
        do { try render() } catch {
            FileHandle.standardError.write(Data("Native preview verification failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func render() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = output.appendingPathComponent("synthetic.png")
        try makeFixture(at: fixture)
        Preferences().save(to: .standard)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        let viewer = ViewerController(automaticallyRefresh: false)
        viewer.showWindow(nil)
        guard let window = viewer.window else { throw PreviewError.missingWindow }
        window.setContentSize(NSSize(width: 1000, height: 680))
        window.appearance = NSAppearance(named: .aqua)
        settle()
        try capture(window, to: output.appendingPathComponent("empty-light.png"))

        viewer.open(fixture)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            // Preview rendering is unsandboxed. Decline the real sheet rather than bypassing
            // authorization in application code; these captures do not verify sandbox behavior.
            if let panel = window.attachedSheet as? NSOpenPanel { panel.cancel(nil) }
            if descendants(window.contentView!).compactMap({ $0 as? ImageCanvas }).first?.image != nil { break }
            settle()
        }
        guard descendants(window.contentView!).compactMap({ $0 as? ImageCanvas }).first?.image != nil else {
            throw PreviewError.imageDidNotLoad
        }
        settle()
        try verifyTransparentCanvas(window)
        try verifyDisplayToggle(viewer)
        try verifyReviewRegressions(viewer)
        try verifySmallCanvasImages()
        try verifyMetadataAndCaptionPresentation(fixture: fixture)
        try verifyBackgroundColorSpace()
        try capture(window, to: output.appendingPathComponent("image-light.png"))
        viewer.toggleSidebar()
        settle()
        try capture(window, to: output.appendingPathComponent("metadata-light.png"))
        viewer.toggleBlurredBackground()
        for _ in 0..<5 { settle() }
        try capture(window, to: output.appendingPathComponent("metadata-blurred-light.png"))
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 720, height: 480))
        settle()
        guard abs(window.contentView!.bounds.width - 720) < 0.5 else { throw PreviewError.clippedCanvas }
        try capture(window, to: output.appendingPathComponent("metadata-blurred-compact-dark.png"))
        viewer.toggleBlurredBackground()
        for _ in 0..<3 { settle() }
        try capture(window, to: output.appendingPathComponent("metadata-compact-dark.png"))
        try verifyLoadingOverlay(window, output: output)
        FileHandle.standardError.write(Data("Checking D9 Sort & Filter popover.\n".utf8))
        let (browse, popover, _) = try openFilterPopover(in: window)
        try capture(popover, to: output.appendingPathComponent("browse-dark.png"))
        try verifyFilterCheckboxes(popover: popover, viewer: window)
        try capture(popover, to: output.appendingPathComponent("browse-selected-dark.png"))
        try capture(window, to: output.appendingPathComponent("filter-badge-dark.png"), activate: false)
        browse.performClick(nil)
        settle()
        guard let canvas = descendants(window.contentView!).compactMap({ $0 as? ImageCanvas }).first,
            canvas.image == nil,
            let clear = descendants(canvas).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Clear Filters" && !$0.isHidden })
        else {
            throw PreviewError.filterDidNotApply
        }
        // Empty-state copy must use the available canvas width beside the metadata panel.
        guard
            let title = descendants(canvas).compactMap({ $0 as? NSTextField })
                .first(where: { $0.stringValue == "No files match the current filters." }),
            let textHeight = title.cell?.cellSize(
                forBounds: NSRect(
                    x: 0, y: 0, width: title.bounds.width, height: .greatestFiniteMagnitude)
            ).height,
            title.bounds.height + 1 >= textHeight,
            canvas.bounds.contains(canvas.convert(title.bounds, from: title)),
            canvas.bounds.contains(canvas.convert(clear.bounds, from: clear))
        else { throw PreviewError.clippedCanvas }
        try capture(window, to: output.appendingPathComponent("filtered-empty-dark.png"))
        clear.performClick(nil)
        let restoredDeadline = Date().addingTimeInterval(15)
        while canvas.image == nil && Date() < restoredDeadline { settle() }
        guard canvas.image != nil else { throw PreviewError.filterDidNotClear }
        try verifyArrowNavigation(viewer, output: output)
        try verifyCachedNavigation(fixture: fixture)
        try verifyObsoleteFolderScan(fixture: fixture)
        try verifyObsoleteRefresh(fixture: fixture)
        try verifyGallery(fixture: fixture, output: output)
        try verifySingleGalleryPass(fixture: fixture)
        // Exercise a jump into both a single column and a row shared by multiple tiles.
        for width in [720.0, 820] {
            try verifyGalleryThumbnailOrder(fixture: fixture, width: width)
        }
        try verifyGalleryTransfers(output: output)
        try verifyPreviewRetention()
        try verifyPreviewFallback(fixture: fixture)
        try verifyTilesBeforeMetadata()
        try verifyScrollAndOpenDuringScan()
        try verifyFailedRetryAfterListing()
        try verifyOpenedHiddenFileDuringScan()
        try verifyFilterDuringDirectLoad()
        try verifyRefreshAnimation(fixture: fixture)
        try verifyRefreshAndRatings(output: output)
        try verifyAutomaticRefresh()
        try verifyTrashAction(fixture: fixture, output: output)
        try verifyMovieScroll(fixture: fixture)
        try verifyMoviePlayback(fixture: fixture)
        try verifyMovieNavigation(fixture: fixture)
        try verifyCameraMovies()
        print("Rendered native viewer previews and verified real-photo arrow navigation.")
        window.close()
    }

    /// Ensures both capture displays preserve the date in Los Angeles and Rows captions darken toward the bottom edge.
    private static func verifyMetadataAndCaptionPresentation(fixture: URL) throws {
        let savedTimeZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        defer { NSTimeZone.default = savedTimeZone }
        let details = try ImageLoader.details(at: fixture)
        let panel = MetadataPanel(frame: NSRect(x: 0, y: 0, width: 314, height: 600))
        panel.show(details)
        let gallery = GalleryView()
        gallery.showPreview(try ImageLoader.decode(at: fixture), details: details)
        let expectedCapture = ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z")!.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: TimeZone(secondsFromGMT: 0)!))
        guard
            descendants(gallery).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue.hasPrefix(expectedCapture + ", ")
            })
        else { throw PreviewError.captureFailed }
        guard panel.text.string.contains("2026/01/02 03:04:05"),
            descendants(panel).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue == "2026/01/02 03:04:05" && !$0.isHidden
            })
        else { throw PreviewError.captureFailed }

        let tile = GalleryThumbnailView(frame: NSRect(x: 0, y: 0, width: 160, height: 100))
        tile.format = .png
        tile.image = NSImage(cgImage: try solidImage(width: 160, height: 100), size: .zero)
        tile.filename = "photo.png"
        tile.presentation = .rows
        guard
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        else { throw PreviewError.galleryFailed(line: #line) }
        for selected in [true, false] {
            tile.selected = selected
            if !selected { tile.mouseEntered(with: event) }
            guard let bitmap = tile.bitmapImageRepForCachingDisplay(in: tile.bounds) else {
                throw PreviewError.captureFailed
            }
            tile.cacheDisplay(in: tile.bounds, to: bitmap)
            let x = bitmap.pixelsWide * 7 / 8
            let bottomY = bitmap.pixelsHigh * 94 / 100
            let topY = bitmap.pixelsHigh * 74 / 100
            guard let bottom = bitmap.colorAt(x: x, y: bottomY)?.usingColorSpace(.sRGB),
                let top = bitmap.colorAt(x: x, y: topY)?.usingColorSpace(.sRGB),
                bottom.redComponent + 0.1 < top.redComponent
            else { throw PreviewError.galleryFailed(line: #line) }
            tile.resetHover()
        }
    }

    /// Ensures tiny icons, thin panoramas and minimum zoom paint at both raster scales without invalid corners.
    private static func verifySmallCanvasImages() throws {
        let canvas = ImageCanvas(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        // Zoom uses backing pixels. At 1%, keep the fixture one point wide even when the host
        // display is 2x, so the 1x bitmap still has a full pixel to sample.
        let minimumZoomSide = Int(canvas.convertToBacking(NSSize(width: 100, height: 100)).width)
        for (width, height, mode) in [
            (2, 2, "actual"), (10000, 20, "fit"), (minimumZoomSide, minimumZoomSide, "minimum"),
        ] {
            canvas.image = try solidImage(width: width, height: height)
            canvas.resetZoom(to: mode == "actual" ? .actualSize : .fit)
            if mode == "minimum" {
                for _ in 0..<100 { canvas.zoom.scroll(up: false, currentScale: canvas.zoom.scale ?? 1) }
            }
            let rect = canvas.displayedImageRect
            guard min(rect.width, rect.height) < 6 else { throw PreviewError.clippedCanvas }
            if mode == "minimum", rect.size != NSSize(width: 1, height: 1) { throw PreviewError.clippedCanvas }
            for scale in [1, 2] {
                guard
                    let context = CGContext(
                        data: nil, width: 1000 * scale, height: 700 * scale, bitsPerComponent: 8,
                        bytesPerRow: 4000 * scale,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { throw PreviewError.captureFailed }
                context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                canvas.draw(canvas.bounds)
                NSGraphicsContext.restoreGraphicsState()
                guard let image = context.makeImage(),
                    let center = NSBitmapImageRep(cgImage: image).colorAt(x: 500 * scale, y: 350 * scale),
                    // A centered one-point image can straddle four pixels.
                    center.alphaComponent > 0
                else { throw PreviewError.smallImageFailed(mode: mode, scale: scale, rect: rect) }
            }
        }
        print("Verified tiny-icon, thin-panorama and minimum-zoom canvas painting at 1x/2x raster scales.")
    }

    /// Ensures background brightness multiplies encoded sRGB values, catching accidental linear-light filtering.
    private static func verifyBackgroundColorSpace() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try solidImage(width: 32, height: 32)
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw PreviewError.captureFailed
        }
        try data.write(to: url)
        let loader = ThumbnailLoader()
        let renderer = BackgroundRenderer()
        var finished = false
        var images: BackgroundImages?
        let task = Task {
            defer { finished = true }
            if let thumbnail = try? await loader.load(at: url, access: FileAccess(url: url)) {
                images = await renderer.render(thumbnail)
            }
        }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(15)
        while !finished && Date() < deadline { settle() }
        guard let images else { throw PreviewError.captureFailed }
        for (image, multiplier) in [(images.light, 1.06), (images.dark, 0.55)] {
            guard let color = NSBitmapImageRep(cgImage: image).colorAt(x: 16, y: 16)?.usingColorSpace(.sRGB),
                [color.redComponent, color.greenComponent, color.blueComponent].allSatisfy({
                    abs($0 - 0.5 * multiplier) < 0.015
                })
            else { throw PreviewError.captureFailed }
        }
        print("Verified light/dark background brightness in gamma-encoded sRGB.")
    }

    /// Provides neutral sRGB pixels without metadata for canvas and background rendering regressions.
    private static func solidImage(width: Int, height: Int) throws -> CGImage {
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PreviewError.captureFailed }
        context.setFillColor(CGColor(colorSpace: context.colorSpace!, components: [0.5, 0.5, 0.5, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw PreviewError.captureFailed }
        return image
    }

    /// Ensures navigation never blanks the poster, failures clear it, and sorting and filtering keep its details.
    private static func verifyPreviewRetention() throws {
        let saved = Preferences(defaults: .standard)
        Preferences().save(to: .standard)
        defer { saved.save(to: .standard) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("a.png")
        try makeFixture(at: first, rating: 1)
        let second = folder.appendingPathComponent("b.png")
        try makeFixture(at: second, rating: 2)
        let viewer = ViewerController(automaticallyRefresh: false)
        guard let window = viewer.window, let root = window.contentView,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first
        else { throw PreviewError.galleryFailed(line: #line) }
        defer { window.close() }
        viewer.open(first)
        try waitForSingleFile(in: window) { canvas.image != nil && !canvas.isLoading }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        viewer.showPreview()
        guard
            let poster = descendants(gallery).compactMap({ $0 as? NSImageView })
                .first(where: { !($0 is GalleryThumbnailView) }), let container = poster.superview,
            let caption = container.subviews.compactMap({ $0 as? NSTextField })
                .first(where: { !($0 is RatingChip) && $0.stringValue != "a.png" })
        else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { collection.numberOfItems(inSection: 0) == 2 && poster.image?.size.width == 1200 }
        guard let original = poster.image, !caption.stringValue.isEmpty else {
            throw PreviewError.galleryFailed(line: #line)
        }
        let originalCaption = caption.stringValue
        let (browse, _, buttons) = try openFilterPopover(in: window)
        guard let descending = buttons["Descending"], let oneStar = buttons["1 Star"] else {
            throw PreviewError.missingFilterControls(line: #line)
        }
        descending.performClick(nil)
        guard poster.image === original, caption.stringValue == originalCaption,
            collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)]
        else { throw PreviewError.galleryFailed(line: #line) }
        oneStar.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 1, poster.image === original,
            caption.stringValue == originalCaption
        else { throw PreviewError.galleryFailed(line: #line) }
        oneStar.performClick(nil)
        browse.performClick(nil)
        try waitUntil { galleryTiles(collection).count == 2 && galleryTiles(collection).allSatisfy { $0.image != nil } }
        let originalTiles = galleryTiles(collection).compactMap(\.image)
        try makeFixture(at: first, rating: 1, orientation: 6, aperture: 7.1)
        viewer.refreshMedia()
        // Deliver the thumbnail first, before either asynchronous task gets back to the main actor.
        gallery.showPreview(try ImageLoader.thumbnail(at: first))
        let refreshedTiles = galleryTiles(collection)
        guard poster.image === original, caption.stringValue == originalCaption, refreshedTiles.count == 2,
            zip(refreshedTiles, originalTiles).allSatisfy({ $0.image === $1 })
        else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { poster.image?.size.width == 800 && poster.image?.size.height == 1200 }
        guard poster.image !== original, caption.stringValue.contains("f/7.1") else {
            throw PreviewError.galleryFailed(line: #line)
        }
        // Check synchronously, before either the thumbnail or full image can reach the main actor.
        guard let refreshed = poster.image else { throw PreviewError.galleryFailed(line: #line) }
        gallery.selectAdjacent(1)
        guard poster.image === refreshed, caption.stringValue.isEmpty else {
            throw PreviewError.galleryFailed(line: #line)
        }
        try waitUntil { poster.image?.size.width == 1200 && !caption.stringValue.isEmpty }
        let secondPoster = poster.image
        gallery.selectAdjacent(-1)
        gallery.selectAdjacent(1)
        gallery.selectAdjacent(-1)
        guard poster.image === secondPoster else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { caption.stringValue.contains("f/7.1") }
        try Data().write(to: second)
        gallery.selectAdjacent(1)
        try waitUntil { poster.image == nil && caption.stringValue == "Preview unavailable" }
        guard poster.accessibilityLabel() == "b.png", caption.isAccessibilityElement(),
            caption.accessibilityLabel() == "b.png", caption.accessibilityValue() == "Preview unavailable"
        else { throw PreviewError.galleryFailed(line: #line) }
        gallery.selectAdjacent(-1)
        try waitUntil { poster.image != nil && caption.stringValue.contains("f/7.1") }
        try Data().write(to: first)
        viewer.refreshMedia()
        try waitUntil {
            poster.image == nil && caption.stringValue == "Preview unavailable"
                && galleryTiles(collection).contains { $0.filename == "a.png" && $0.image == nil && $0.failed }
        }
        guard caption.accessibilityLabel() == "a.png" else { throw PreviewError.galleryFailed(line: #line) }
        print("Verified Preview retention during navigation, sorting and filtering, refresh and corrupt-file recovery.")
    }

    /// Ensures a same-file refresh can fall back to its thumbnail whichever decode finishes first.
    private static func verifyPreviewFallback(fixture: URL) throws {
        let gallery = GalleryView()
        let details = try ImageLoader.details(at: fixture)
        let full = try ImageLoader.decode(at: fixture)
        let small = try ImageLoader.thumbnail(at: fixture)
        let access = FileAccess(url: fixture.deletingLastPathComponent())
        guard
            let poster = descendants(gallery).compactMap({ $0 as? NSImageView })
                .first(where: { !($0 is GalleryThumbnailView) })
        else { throw PreviewError.galleryFailed(line: #line) }
        func refresh(_ number: Int) {
            gallery.update(
                media: [details.entry], folders: [], selectedURL: fixture, selectedURLs: [fixture],
                folderAccess: access, fileAccess: nil, thumbnailGeneration: 0, reloadToken: number,
                preferences: Preferences(),
                totalCount: 1, readingFolder: false, readingDetails: false, filterSummary: "")
        }
        refresh(0)
        for (index, thumbnailFirst) in [true, false].enumerated() {
            gallery.showPreview(full, details: details)
            refresh(index + 1)
            gallery.beginPreview(loadFullSize: true)
            if thumbnailFirst { gallery.showPreview(small) } else { gallery.previewFailed(fullSize: true) }
            guard poster.image?.size.width == CGFloat(full.width) else { throw PreviewError.galleryFailed(line: #line) }
            if thumbnailFirst { gallery.previewFailed(fullSize: true) } else { gallery.showPreview(small) }
            guard poster.image?.size.width == CGFloat(small.width) else {
                throw PreviewError.galleryFailed(line: #line)
            }
        }
        // Both failures are required for photos, regardless of completion order.
        for (index, fullFirst) in [true, false].enumerated() {
            gallery.showPreview(full, details: details)
            refresh(index + 3)
            gallery.beginPreview(loadFullSize: true)
            gallery.previewFailed(fullSize: fullFirst)
            guard poster.image?.size.width == CGFloat(full.width) else { throw PreviewError.galleryFailed(line: #line) }
            gallery.previewFailed(fullSize: !fullFirst)
            guard poster.image == nil else { throw PreviewError.galleryFailed(line: #line) }
        }
    }

    /// Ensures native click states, unobscured layout, larger fit images, and painting without status mutations.
    private static func verifyReviewRegressions(_ viewer: ViewerController) throws {
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)
        else { throw PreviewError.captureFailed }
        for identifier in ["Metadata", "Blurred Background"] {
            guard let button = toolbarControl(window, identifier) as? CapsuleButton, button.showsSelection else {
                throw PreviewError.captureFailed
            }
            let initial = button.state
            for _ in 0..<3 {
                button.performClick(nil)
                guard button.state != initial, button.isVisuallySelected == (button.state == .on),
                    !button.isHighlighted
                else { throw PreviewError.captureFailed }
                button.performClick(nil)
                guard button.state == initial, !button.isHighlighted else { throw PreviewError.captureFailed }
            }
        }
        settle()
        let callback = canvas.zoomChanged
        var updates = 0
        canvas.zoomChanged = {
            updates += 1
            callback?()
        }
        defer { canvas.zoomChanged = callback }
        canvas.resetZoom()
        guard updates > 0 else { throw PreviewError.displayToggleFailed }
        updates = 0
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        guard updates == 0 else { throw PreviewError.displayToggleFailed }
        let rect = canvas.displayedImageRect
        guard abs(min(rect.minX, rect.minY) - 8) < 1 else { throw PreviewError.clippedCanvas }
        window.toolbar?.isVisible = false
        settle()
        let top = root.convert(canvas.bounds, from: canvas).maxY
        guard abs(top - root.safeAreaRect.maxY) < 1 else { throw PreviewError.clippedCanvas }
        window.toolbar?.isVisible = true
        settle()

        let tile = GalleryThumbnailView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        tile.format = .png
        tile.image = NSImage(cgImage: canvas.image!, size: .zero)
        tile.presentation = .preview
        let area = NSTrackingArea(
            rect: tile.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: tile, userInfo: nil)
        tile.addTrackingArea(area)
        tile.updateTrackingAreas()
        guard tile.trackingAreas.contains(area) else { throw PreviewError.galleryFailed(line: #line) }
        let original = tile.displayedImageRect
        guard
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        else { throw PreviewError.galleryFailed(line: #line) }
        tile.mouseEntered(with: event)
        tile.resetHover()
        guard tile.displayedImageRect == original else { throw PreviewError.galleryFailed(line: #line) }
        print(
            "Verified native toggle release, safe-area layout, 8-point fit inset, pure canvas painting, and hover reset."
        )
    }

    /// Ensures the canvas preserves transparent source pixels against the window background.
    private static func verifyTransparentCanvas(_ window: NSWindow) throws {
        guard let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let original = canvas.image,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PreviewError.captureFailed }
        context.clear(CGRect(x: 0, y: 0, width: 32, height: 32))
        canvas.image = context.makeImage()
        defer { canvas.image = original }
        settle()
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
            throw PreviewError.captureFailed
        }
        root.cacheDisplay(in: root.bounds, to: bitmap)
        guard let center = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB),
            center.redComponent > 0.8, center.greenComponent > 0.8, center.blueComponent > 0.8
        else { throw PreviewError.captureFailed }
    }

    /// Ensures the toolbar selects the current mode, double-click stays in sync, and new viewers always start in fit.
    private static func verifyDisplayToggle(_ viewer: ViewerController) throws {
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let display = toolbarControl(window, "Display")
                as? ButtonChoices,
            display.selectedIndex == 0, display.buttons[1].glyph == nil, display.buttons[1].title == "100%",
            canvas.zoom.mode == .fit, canvas.zoom.scale == nil
        else { throw PreviewError.displayToggleFailed }
        for (segment, expected) in [(1, ViewingMode.actualSize), (1, .actualSize), (0, .fit), (0, .fit)] {
            canvas.zoom.scroll(up: true, currentScale: 2)
            display.buttons[segment].performClick(nil)
            guard display.buttons[segment].accessibilityRole() == .radioButton,
                display.buttons[segment].accessibilityValue() as? NSNumber == NSNumber(value: true),
                !display.buttons[segment].isHighlighted, display.buttons[segment].isVisuallySelected,
                canvas.zoom.mode == expected,
                canvas.zoom.scale == (expected == .fit ? nil : 1)
            else { throw PreviewError.displayToggleFailed }
            let cursor = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
            try doubleClick(canvas, at: cursor)
            guard display.selectedIndex == (segment == 0 ? 1 : 0),
                canvas.zoom.scale == (expected == .fit ? 1 : nil)
            else { throw PreviewError.displayToggleFailed }
            try doubleClick(canvas, at: cursor)
            guard display.selectedIndex == segment else { throw PreviewError.displayToggleFailed }
            let restored = ViewerController()
            defer { restored.window?.close() }
            guard
                let restoredDisplay = toolbarControl(restored.window, "Display") as? ButtonChoices,
                restoredDisplay.selectedIndex == 0
            else { throw PreviewError.displayToggleFailed }
        }
        canvas.resetZoom(to: .actualSize)
        window.close()
        viewer.showWindow(nil)
        guard canvas.zoom.mode == .fit, canvas.zoom.scale == nil, display.selectedIndex == 0 else {
            throw PreviewError.displayToggleFailed
        }
    }

    private static func doubleClick(_ canvas: ImageCanvas, at point: CGPoint) throws {
        guard let window = canvas.window,
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1)
        else { throw PreviewError.displayToggleFailed }
        canvas.mouseDown(with: event)
    }

    private static func focusForKeyEvents(_ window: NSWindow, line: Int = #line) throws {
        // The preview tool runs without NSApplication.run(), so it must dispatch activation events itself.
        NSApp.activate(ignoringOtherApps: true)
        try waitUntil(line: line) {
            while let event = NSApp.nextEvent(matching: .appKitDefined, until: Date(), inMode: .default, dequeue: true)
            {
                NSApp.sendEvent(event)
            }
            window.makeKeyAndOrderFront(nil)
            return window.isKeyWindow
        }
    }

    private static func keyEvent(
        _ code: UInt16, in window: NSWindow, type: NSEvent.EventType = .keyDown, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        let keys: [UInt16: String] = [
            0: "a", 36: "\r", 49: " ", 123: "\u{F702}", 124: "\u{F703}", 125: "\u{F701}", 126: "\u{F700}",
        ]
        let flags = (123...126).contains(code) ? modifiers.union([.numericPad, .function]) : modifiers
        guard let characters = keys[code],
            let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        else { throw PreviewError.navigationFailed }
        return event
    }

    private static func press(_ code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.sendEvent(try keyEvent(code, in: window, type: type, modifiers: modifiers))
        }
    }

    /// Ensures modified arrows leave the current image or movie selected.
    private static func verifyModifiedArrows(in window: NSWindow, file: URL) throws {
        for modifier: NSEvent.ModifierFlags in [.shift, .option, .control, .command] {
            try press(124, in: window, modifiers: modifier)
            guard window.title == file.lastPathComponent else { throw PreviewError.navigationFailed }
        }
    }

    /// Records keys that reach a focused control after application event monitoring.
    private final class KeyReceiver: NSView {
        override var acceptsFirstResponder: Bool { true }
        var keyCode: UInt16?
        override func keyDown(with event: NSEvent) { keyCode = event.keyCode }

        func focus(in parent: NSView, line: Int = #line) throws {
            keyCode = nil
            removeFromSuperview()
            parent.addSubview(self)
            guard let window, window.makeFirstResponder(self), window.firstResponder === self else {
                throw PreviewError.movieFailed(line: line)
            }
        }
    }

    private static func clickSheetButton(in window: NSWindow, _ title: String, line: Int = #line) throws {
        guard let sheet = window.attachedSheet, let content = sheet.contentView,
            let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title })
        else { throw PreviewError.missingSheetButton(line: line) }
        button.performClick(nil)
        // A transfer failure can present a second sheet before the next run loop iteration.
        try waitUntil(line: line) { window.attachedSheet !== sheet }
    }

    /// Ensures each prompt starts checked and the count and list track the companion checkbox.
    private static func checkTransferPrompt(
        in window: NSWindow, _ progress: String, selected: Set<String>, companions: Set<String> = [],
        includeCompanions: Bool = true, line: Int = #line
    ) throws {
        try waitUntil(line: line) { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet?.contentView,
            let checkbox = descendants(sheet).compactMap({ $0 as? NSButton }).first(where: {
                $0.title == "Include sidecar and companion files"
            }),
            checkbox.state == .on, checkbox.isEnabled == !companions.isEmpty
        else { throw PreviewError.transferPromptFailed(line: line) }
        @MainActor
        func verify(_ files: Set<String>) throws {
            let summary = "\(progress) \(files.count.formatted()) \(files.count == 1 ? "file" : "files")"
            guard descendants(sheet).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == summary }),
                descendants(sheet).compactMap({ $0 as? NSTextView }).contains(where: {
                    Set($0.string.components(separatedBy: "\n")) == files
                })
            else { throw PreviewError.transferPromptFailed(line: line) }
        }
        try verify(selected.union(companions))
        guard !companions.isEmpty else { return }
        checkbox.performClick(nil)
        try verify(selected)
        if includeCompanions {
            checkbox.performClick(nil)
            try verify(selected.union(companions))
        }
    }

    /// Ensures a four-digit file count fits the sheet and updates without touching any files.
    private static func verifyLargeConfirmation(in window: NSWindow, folder: URL, output: URL) throws {
        let photos = (1...600).map { folder.appendingPathComponent("IMG_\($0).jpg", isDirectory: false) }
        let raw = (1...600).map { folder.appendingPathComponent("IMG_\($0).RAF", isDirectory: false) }
        let prompt = TransferConfirmation(.trash, files: photos + raw, selection: Set(photos))
        Task { _ = await prompt.confirm(in: window) }
        try checkTransferPrompt(
            in: window, "Deleting", selected: Set(photos.map(\.lastPathComponent)),
            companions: Set(raw.map(\.lastPathComponent)))
        guard let sheet = window.attachedSheet else { throw PreviewError.transferPromptFailed(line: #line) }
        settle()
        try capture(sheet, to: output.appendingPathComponent("delete-confirmation-large.png"))
        try clickSheetButton(in: window, "Cancel")
    }

    /// Ensures both layouts transfer the filtered selection and Trash only the confirmed files and companions.
    private static func verifyGalleryTransfers(output: URL) throws {
        Preferences().save(to: .standard)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = FileManager.default
        let copies = folder.appendingPathComponent("Copies", isDirectory: true)
        let moves = folder.appendingPathComponent("Moves", isDirectory: true)
        for directory in [copies, moves] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let ratings = [3, 1, 4, 5, 3, 2, 4, 5, 3, 4]
        var matches = Set<String>()
        for (index, rating) in ratings.enumerated() {
            let name = "photo\(index).png"
            try makeFixture(at: folder.appendingPathComponent(name), rating: rating)
            if rating >= 3 { matches.insert(name) }
        }
        let discarded = try temporaryFolder()
        defer { try? manager.removeItem(at: discarded) }
        let transfer = MediaTransfer { file in
            try FileManager.default.moveItem(at: file, to: discarded.appendingPathComponent(file.lastPathComponent))
        }
        let viewer = ViewerController(mediaTransfer: transfer, automaticallyRefresh: false)
        guard let window = viewer.window, let root = window.contentView,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.galleryFailed(line: #line) }
        defer { window.close() }
        viewer.open(folder)
        window.setContentSize(NSSize(width: 1000, height: 780))
        try waitForGallery { collection.numberOfItems(inSection: 0) == 12 && !galleryReadsDetails(gallery) }
        let (browse, _, buttons) = try openFilterPopover(in: window)
        for rating in 3...5 { buttons["\(rating) Stars"]?.performClick(nil) }
        browse.performClick(nil)
        try focusForKeyEvents(window)
        try waitForGallery { collection.numberOfItems(inSection: 0) == 10 }
        func center(_ item: Int) throws -> CGPoint {
            guard let frame = collection.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame
            else { throw PreviewError.galleryFailed(line: #line) }
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        func selected() -> [Int] { collection.selectionIndexPaths.map(\.item).sorted() }
        func showsStatus(_ text: String) -> Bool {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(text) }
        }
        let footer = descendants(root).compactMap { $0 as? NSButton }
        guard let copy = footer.first(where: { $0.title == "Copy to…" }),
            let move = footer.first(where: { $0.title == "Move to…" }),
            let delete = footer.first(where: { $0.title == "Delete selected" })
        else { throw PreviewError.galleryFailed(line: #line) }

        for mode in [GalleryLayout.preview, .rows] {
            if mode == .preview { viewer.showPreview() } else { viewer.showRows() }
            settle()
            try sendMouseGesture(to: collection, at: center(2))
            try sendMouseGesture(to: collection, at: center(4), modifiers: .shift)
            guard selected() == [2, 3, 4] else { throw PreviewError.galleryFailed(line: #line) }
            try press(123, in: window, modifiers: .shift)
            guard selected() == [2, 3] else { throw PreviewError.galleryFailed(line: #line) }
            try press(124, in: window, modifiers: .shift)
            guard selected() == [2, 3, 4] else { throw PreviewError.galleryFailed(line: #line) }
            try sendMouseGesture(to: collection, at: center(2))
            try press(125, in: window, modifiers: .shift)
            guard let below = selected().last, below >= 5, selected() == Array(2...below)
            else { throw PreviewError.galleryFailed(line: #line) }
            try press(126, in: window, modifiers: .shift)
            guard selected() == [2] else { throw PreviewError.galleryFailed(line: #line) }
            // A narrow box across two rows must skip the files between its endpoints in reading order.
            try sendMouseGesture(to: collection, at: center(2), releaseAt: center(below))
            guard selected() == [2, below] else { throw PreviewError.galleryFailed(line: #line) }
            let gap = try CGPoint(x: (center(2).x + center(3).x) / 2, y: center(2).y)
            try sendMouseGesture(to: collection, at: gap, releaseAt: center(3))
            guard selected() == [3] else { throw PreviewError.galleryFailed(line: #line) }
            try sendMouseGesture(to: collection, at: center(3), modifiers: .command)
            guard selected() == [3] else { throw PreviewError.galleryFailed(line: #line) }
            for modifier in [NSEvent.ModifierFlags.shift, .command] {
                try sendMouseGesture(to: collection, at: center(2), releaseAt: center(below), modifiers: modifier)
                guard selected() == [2, 3, below] else { throw PreviewError.galleryFailed(line: #line) }
                try sendMouseGesture(to: collection, at: center(3))
            }
            try sendMouseGesture(to: collection, at: center(3), releaseAt: center(2))
            guard selected() == [2, 3] else { throw PreviewError.galleryFailed(line: #line) }
            try sendMouseGesture(to: collection, at: center(3), modifiers: .command)
            guard selected() == [2] else { throw PreviewError.galleryFailed(line: #line) }
            try sendMouseGesture(to: collection, at: center(3), modifiers: .command)
            try sendMouseGesture(to: collection, at: center(4), modifiers: .command)
            guard selected() == [2, 3, 4] else { throw PreviewError.galleryFailed(line: #line) }
            try capture(window, to: output.appendingPathComponent("shortlist-\(mode.rawValue).png"))
        }
        viewer.showPreview()
        guard selected() == [2, 3, 4] else { throw PreviewError.galleryFailed(line: #line) }
        try sendMouseGesture(to: collection, at: center(0))
        guard !viewer.canTransferSelection, !copy.isEnabled, !move.isEnabled, !delete.isEnabled else {
            throw PreviewError.galleryFailed(line: #line)
        }
        // Use the production Edit menu so Command-A must reach the focused collection through AppKit.
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }
        let menu = NSMenu()
        menu.addItem(NSMenuItem())
        menu.addEditMenu()
        NSApp.mainMenu = menu
        try press(0, in: window, modifiers: .command)
        guard selected() == Array(2...9), showsStatus("8 selected"), copy.isEnabled, move.isEnabled,
            descendants(gallery).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == "photo0.png" })
        else { throw PreviewError.galleryFailed(line: #line) }
        move.performClick(nil)
        try waitUntil { window.attachedSheet is NSOpenPanel }
        (window.attachedSheet as? NSOpenPanel)?.cancel(nil)
        try waitUntil { viewer.canTransferSelection }
        guard selected() == Array(2...9), try manager.contentsOfDirectory(atPath: moves.path).isEmpty else {
            throw PreviewError.galleryFailed(line: #line)
        }
        let raw = folder.appendingPathComponent("photo8.RAF")
        try Data([42]).write(to: raw)
        viewer.transferSelection(.copy, to: FileAccess(url: copies))
        try checkTransferPrompt(in: window, "Copying", selected: matches, companions: ["photo8.RAF"])
        guard let copySheet = window.attachedSheet else { throw PreviewError.galleryFailed(line: #line) }
        try capture(copySheet, to: output.appendingPathComponent("copy-confirmation.png"))
        try clickSheetButton(in: window, "Cancel")
        try waitUntil { viewer.canTransferSelection }
        guard try manager.contentsOfDirectory(atPath: copies.path).isEmpty else {
            throw PreviewError.galleryFailed(line: #line)
        }
        viewer.transferSelection(.copy, to: FileAccess(url: copies))
        try checkTransferPrompt(
            in: window, "Copying", selected: matches, companions: ["photo8.RAF"], includeCompanions: false)
        try clickSheetButton(in: window, "Copy")
        try waitUntil { viewer.canTransferSelection }
        viewer.showRows()
        guard selected() == Array(2...9), showsStatus("Copied 8 files"),
            try Set(manager.contentsOfDirectory(atPath: copies.path)) == matches
        else { throw PreviewError.galleryFailed(line: #line) }

        // Move two files at the end of the filtered order. Only the conflicting one should be selected for retry.
        for _ in 0..<6 { viewer.nextItem() }
        collection.keyDown(with: try keyEvent(124, in: window, modifiers: .shift))
        guard selected() == [8, 9], !showsStatus("Copied 8 files") else {
            throw PreviewError.galleryFailed(line: #line)
        }
        let conflict = moves.appendingPathComponent("photo9.png")
        let original = folder.appendingPathComponent("photo9.png")
        let bytes = try Data(contentsOf: original)
        try Data([42]).write(to: conflict)
        viewer.transferSelection(.move, to: FileAccess(url: moves))
        try checkTransferPrompt(
            in: window, "Moving", selected: ["photo8.png", "photo9.png"], companions: ["photo8.RAF"])
        try clickSheetButton(in: window, "Move")
        try waitUntil { window.attachedSheet != nil && collection.numberOfItems(inSection: 0) == 9 }
        guard let sheet = window.attachedSheet?.contentView,
            descendants(sheet).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue.contains("photo9.png")
            }),
            selected() == [8], try Data(contentsOf: conflict) == Data([42]), try Data(contentsOf: original) == bytes,
            manager.fileExists(atPath: moves.appendingPathComponent("photo8.png").path)
        else { throw PreviewError.galleryFailed(line: #line) }
        try clickSheetButton(in: window, "OK")
        try waitUntil { move.isEnabled && copy.isEnabled }
        try manager.removeItem(at: conflict)
        viewer.transferSelection(.move, to: FileAccess(url: moves))
        try checkTransferPrompt(in: window, "Moving", selected: ["photo9.png"])
        try clickSheetButton(in: window, "Move")
        try waitUntil { viewer.canTransferSelection && collection.numberOfItems(inSection: 0) == 8 }
        viewer.showPreview()
        guard selected() == [2], showsStatus("Moved 1 file"), try Data(contentsOf: conflict) == bytes,
            !manager.fileExists(atPath: original.path)
        else { throw PreviewError.galleryFailed(line: #line) }
        collection.selectAll(nil)
        viewer.transferSelection(.move, to: FileAccess(url: moves))
        try checkTransferPrompt(in: window, "Moving", selected: matches.subtracting(["photo8.png", "photo9.png"]))
        try clickSheetButton(in: window, "Move")
        try waitUntil { viewer.canRefresh && collection.numberOfItems(inSection: 0) == 2 }
        guard !viewer.canTransferSelection,
            try Set(manager.contentsOfDirectory(atPath: moves.path)) == matches.union(["photo8.RAF"]),
            try Set(manager.contentsOfDirectory(atPath: folder.path)) == [
                "Copies", "Moves", "photo1.png", "photo5.png",
            ]
        else { throw PreviewError.galleryFailed(line: #line) }

        // Reopen without filters. Preview and Rows must confirm the same set, including non-viewable files.
        let names: Set<String> = ["photo1.png", "photo1.RAF", "photo1.xmp", "photo5.png"]
        for name in ["photo1.RAF", "photo1.xmp"] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
        }
        viewer.open(folder)
        window.setContentSize(NSSize(width: 720, height: 640))
        try waitForGallery { collection.numberOfItems(inSection: 0) == 4 && !galleryReadsDetails(gallery) }
        collection.selectAll(nil)
        try waitUntil { selected() == [2, 3] && delete.isEnabled }
        try capture(window, to: output.appendingPathComponent("delete-selected.png"))
        for confirm in [false, true] {
            if confirm { viewer.showRows() }
            delete.performClick(nil)
            try checkTransferPrompt(
                in: window, "Deleting", selected: ["photo1.png", "photo5.png"],
                companions: ["photo1.RAF", "photo1.xmp"])
            guard !delete.isEnabled else { throw PreviewError.galleryFailed(line: #line) }
            try clickSheetButton(in: window, confirm ? "Move to Trash" : "Cancel")
            if !confirm {
                try waitUntil { delete.isEnabled }
                guard selected() == [2, 3], try manager.contentsOfDirectory(atPath: discarded.path).isEmpty else {
                    throw PreviewError.galleryFailed(line: #line)
                }
            }
        }
        try waitUntil { viewer.canRefresh && collection.numberOfItems(inSection: 0) == 2 }
        guard !delete.isEnabled, try Set(manager.contentsOfDirectory(atPath: discarded.path)) == names,
            try Set(manager.contentsOfDirectory(atPath: folder.path)) == ["Copies", "Moves"]
        else { throw PreviewError.galleryFailed(line: #line) }
        try verifyLargeConfirmation(in: window, folder: folder, output: output)
        print("Verified Gallery transfer confirmations, companion choices, partial moves, retry and Trash.")
    }

    /// Ensures returning to a completed listing skips prefetch, while repairing an offscreen file reloads it.
    private static func verifySingleGalleryPass(fixture: URL) throws {
        let saved = Preferences(defaults: .standard)
        Preferences().save(to: .standard)
        defer { saved.save(to: .standard) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photos = (1...39).map { folder.appendingPathComponent("photo\($0).png") }
        for url in photos { try FileManager.default.copyItem(at: fixture, to: url) }
        // A corrupt file has no cache entry, so even a pass that hits every valid thumbnail is observable.
        let broken = folder.appendingPathComponent("z.png")
        try Data().write(to: broken)
        let attempts = OSAllocatedUnfairLock(initialState: [URL]())
        let loader = ThumbnailLoader { url in
            attempts.withLock { $0.append(url) }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        }
        let viewer = ViewerController(thumbnailLoader: loader)
        guard let window = viewer.window, let root = window.contentView,
            let collection = descendants(root).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.missingWindow }
        defer { window.close() }
        window.setContentSize(NSSize(width: 720, height: 480))
        func completedAttempts() throws -> [URL] {
            try waitForAsync {
                await viewer.waitForFolderThumbnails()
                return attempts.withLock { $0 }
            }
        }
        viewer.open(folder)
        try waitUntil { viewer.recordedEntry(at: photos[0])?.pixelSize != nil }
        let initial = try completedAttempts()
        guard initial.count == 40, Set(initial) == Set(photos + [broken]),
            !collection.visibleItems().contains(where: { $0.textField?.stringValue == broken.lastPathComponent })
        else { throw PreviewError.galleryFailed(line: #line) }
        viewer.toggleGallery()
        try waitUntil { viewer.canTrashCurrentMedia }
        viewer.toggleGallery()
        guard viewer.isGalleryVisible, try completedAttempts() == initial else {
            throw PreviewError.galleryFailed(line: #line)
        }
        try Data(contentsOf: fixture).write(to: broken, options: .atomic)
        try waitUntil { viewer.recordedEntry(at: broken)?.pixelSize != nil }
        guard try completedAttempts() == initial + [broken] else { throw PreviewError.galleryFailed(line: #line) }
        print("Verified a single Gallery pass across viewer navigation and one decode after an offscreen repair.")
    }

    /// Ensures sorting and filtering redirect a running pass while newly visible tiles can load immediately.
    private static func verifyGalleryThumbnailOrder(fixture: URL, width: CGFloat) throws {
        let saved = Preferences(defaults: .standard)
        Preferences(previewTileSize: 220).save(to: .standard)
        let folder = try temporaryFolder()
        defer {
            saved.save(to: .standard)
            try? FileManager.default.removeItem(at: folder)
        }
        let files = (1...60).map { folder.appendingPathComponent("photo\($0).png") }
        for file in files { try FileManager.default.copyItem(at: fixture, to: file) }
        // Supply the files backwards to distinguish Gallery order from directory order.
        let entries = files.enumerated().reversed().map { index, url in
            MediaEntry(url: url, format: .png, rating: index.isMultiple(of: 2) ? 5 : 2)
        }
        let attempts = OSAllocatedUnfairLock(initialState: [URL]())
        let resume = DispatchSemaphore(value: 0)
        let loader = ThumbnailLoader(maxConcurrentDecodes: 2) { url in
            attempts.withLock { $0.append(url) }
            if url == files[19], resume.wait(timeout: .now() + 30) == .timedOut {
                throw PreviewError.galleryFailed(line: #line)
            }
            return try LoadedThumbnail(image: ImageLoader.thumbnail(at: url))
        }
        let viewer = ViewerController(
            thumbnailLoader: loader, discoverContents: { _, _, _ in (entries, []) }, automaticallyRefresh: false)
        defer {
            resume.signal()
            viewer.window?.close()
        }
        guard let window = viewer.window, let root = window.contentView,
            let collection = descendants(root).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.missingWindow }
        window.setContentSize(NSSize(width: width, height: 480))
        let controls = try filterCheckboxes(window)
        guard let descending = controls["Descending"], let five = controls["5 Stars"] else {
            throw PreviewError.missingFilterControls(line: #line)
        }
        viewer.open(folder)
        try waitUntil { attempts.withLock { $0.contains(files[19]) } }
        guard attempts.withLock({ Array($0.suffix(10)) }) == Array(files[10..<20]) else {
            throw PreviewError.galleryFailed(line: #line)
        }
        // With one worker held, the next decode must serve the viewport. Any visible tile may start first.
        let jump = IndexPath(item: 45, section: 0)
        guard let frame = collection.layoutAttributesForItem(at: jump)?.frame else {
            throw PreviewError.galleryFailed(line: #line)
        }
        let beforeJump = attempts.withLock { $0.count }
        collection.scroll(NSPoint(x: 0, y: frame.minY))
        try waitForGallery { collection.item(at: jump)?.imageView?.image != nil }
        guard let first = attempts.withLock({ $0.dropFirst(beforeJump).first }),
            let index = files.firstIndex(of: first),
            let decoded = collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0)),
            decoded.frame.intersects(collection.visibleRect)
        else { throw PreviewError.galleryFailed(line: #line) }

        descending.performClick(nil)
        setFilter(five)
        collection.scrollToItems(at: [IndexPath(item: 0, section: 0)], scrollPosition: .top)
        // The first matching tile can use the second worker while the background decode is held.
        try waitUntil {
            collection.visibleItems().contains {
                $0.textField?.stringValue == "photo59.png" && $0.imageView?.image != nil
            }
        }
        resume.signal()
        try waitUntil { attempts.withLock { $0.count == files.count } }
        // Compare a range that stayed offscreen throughout the control changes.
        let middle = files[20..<40]
        let matching = stride(from: 38, through: 20, by: -2).map { files[$0] }
        let hidden = stride(from: 39, through: 21, by: -2).map { files[$0] }
        let actual = attempts.withLock { $0 }
        guard Set(actual) == Set(files), actual.filter({ middle.contains($0) }) == matching + hidden else {
            throw PreviewError.galleryFailed(line: #line)
        }
        print("Verified visible tile priority and Gallery reordering with filtered files last at \(Int(width)) points.")
    }

    /// Ensures Gallery loads the whole folder and preserves ratings, selection, filters, and Trash restrictions.
    private static func verifyGallery(fixture: URL, output: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = (1...80).map { folder.appendingPathComponent("photo\($0).png") }
        for (index, url) in urls.dropLast().enumerated() {
            if index < 6 {
                try makeFixture(at: url, rating: (index + 1) % 6, orientation: index == 1 ? 6 : 1)
            } else {
                try FileManager.default.copyItem(at: fixture, to: url)
            }
        }
        try Data().write(to: folder.appendingPathComponent("broken.jpg"))
        let loader = ThumbnailLoader()
        let viewer = ViewerController(thumbnailLoader: loader, automaticallyRefresh: false)
        guard let window = viewer.window, let root = window.contentView,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let display = toolbarControl(window, "Display")
                as? ButtonChoices,
            let layouts = toolbarControl(window, "GalleryLayout") as? ButtonChoices,
            let trash = toolbarControl(window, "Trash") as? NSButton
        else { throw PreviewError.galleryFailed(line: #line) }
        defer { window.close() }
        window.setContentSize(NSSize(width: 1000, height: 680))
        func key(_ code: UInt16) throws {
            collection.keyDown(with: try keyEvent(code, in: window))
        }
        /// Ensures loaded and reused cells announce their own rating, including zero and missing ratings.
        func thumbnailsReady() -> Bool {
            let items = collection.visibleItems().filter { $0.textField?.stringValue != "broken.jpg" }
            return !items.isEmpty
                && items.allSatisfy {
                    guard let name = $0.textField?.stringValue, let preview = $0.imageView,
                        let image = preview.image
                    else { return false }
                    let rating = (1...5).first { name == "photo\($0).png" }
                    let label = name + (rating.map { ", \($0) of 5 stars" } ?? "")
                    return image.size.width <= 320 && image.size.height <= 320 && preview.accessibilityLabel() == label
                }
        }
        viewer.open(urls[0])
        try waitForSingleFile(in: window) { !canvas.isLoading && canvas.image != nil }
        canvas.resetZoom(to: .actualSize)
        viewer.toggleGallery()
        guard gallery.isHidden, collection.numberOfItems(inSection: 0) == 0, canvas.zoom.mode == .actualSize else {
            throw PreviewError.galleryFailed(line: #line)
        }
        (window.attachedSheet as? NSOpenPanel)?.cancel(nil)
        settle()
        // A grant for a different folder must be rejected and leave the image visible.
        guard !viewer.useAuthorizedFolder(FileAccess(url: folder.deletingLastPathComponent())),
            gallery.isHidden, !canvas.isHidden, canvas.image != nil
        else { throw PreviewError.galleryFailed(line: #line) }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil { viewer.recordedEntry(at: urls[1])?.rating == 2 }
        // Enter Gallery before the rescan returns. Prefetch must include the new offscreen file.
        try FileManager.default.copyItem(at: fixture, to: urls[urls.count - 1])
        viewer.refreshMedia()
        viewer.toggleGallery()
        guard viewer.selectedGalleryLayout == .preview, layouts.selectedIndex == 0,
            layouts.buttons.map({ $0.accessibilityLabel() }) == ["Preview (⌘2)", "Rows (⌘1)"]
        else { throw PreviewError.galleryFailed(line: #line) }
        // The following aspect-ratio checks exercise Rows rather than Preview's square crops.
        layouts.buttons[1].performClick(nil)
        for _ in 0..<4 { viewer.smallerThumbnails() }
        try waitUntil {
            collection.numberOfItems(inSection: 0) == 81
                && collection.visibleItems().contains { $0.imageView?.image != nil }
        }
        guard let parent = toolbarControl(window, "BreadcrumbParent") as? NSButton,
            !gallery.isHidden, canvas.isHidden, collection.visibleItems().count < 81,
            collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)],
            !viewer.canTrashCurrentMedia, !trash.isEnabled, !display.isEnabled,
            display.selectedIndex == 0, canvas.zoom.mode == .fit, canvas.zoom.scale == nil
        else { throw PreviewError.galleryFailed(line: #line) }
        viewer.trashCurrentMedia()
        guard window.attachedSheet == nil else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil {
            descendants(gallery).compactMap { $0 as? GalleryThumbnailView }.contains { $0.failed }
        }
        try waitUntil { thumbnailsReady() }
        // All but one synthetic photo are landscape. Check the entire cache before scrolling the grid.
        let landscape = try ImageLoader.thumbnail(at: urls[0])
        let portrait = try ImageLoader.thumbnail(at: urls[1])
        let expectedBytes =
            landscape.bytesPerRow * landscape.height * (urls.count - 1)
            + portrait.bytesPerRow * portrait.height
        try waitForAsync { await loader.cachedBytes == expectedBytes ? () : nil }
        // Overlay geometry must locate the actual pixels, including the rotated portrait fixture.
        for index in 1...6 {
            guard
                let preview = collection.item(at: IndexPath(item: index, section: 0))?.imageView
                    as? GalleryThumbnailView, let image = preview.image
            else { throw PreviewError.galleryRatingPlacementFailed }
            let rect = preview.displayedImageRect
            guard abs(rect.width / rect.height - image.size.width / image.size.height) < 0.02,
                abs(rect.midX - preview.bounds.midX) < 0.01,
                abs(rect.midY - preview.bounds.midY) < 0.01,
                index != 2 || rect.height > rect.width
            else { throw PreviewError.galleryRatingPlacementFailed }
        }
        window.appearance = NSAppearance(named: .aqua)
        settle()
        try capture(window, to: output.appendingPathComponent("gallery-light.png"))
        try verifyD9Gallery(viewer, output: output)

        try key(124)
        guard collection.selectionIndexPaths == [IndexPath(item: 2, section: 0)] else {
            throw PreviewError.galleryFailed(line: #line)
        }
        try key(36)
        try waitUntil { gallery.isHidden && viewer.canTrashCurrentMedia && window.title == "photo2.png" }
        guard display.isEnabled, display.selectedIndex == 0, canvas.zoom.mode == .fit, canvas.zoom.scale == nil else {
            throw PreviewError.displayToggleFailed
        }
        viewer.toggleGallery()
        guard collection.selectionIndexPaths == [IndexPath(item: 2, section: 0)] else {
            throw PreviewError.galleryFailed(line: #line)
        }
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 720, height: 480))
        settle()
        try waitUntil { thumbnailsReady() }
        try capture(window, to: output.appendingPathComponent("gallery-compact-dark.png"))
        try verifyGalleryAutoscroll(collection)
        for index in [80, 1, 70, 2] {
            collection.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
            settle()
            try waitUntil { thumbnailsReady() }
        }
        // The existing filter controls must affect both views, including recovery from no matches.
        let (browse, _, buttons) = try openFilterPopover(in: window)
        guard let fiveStars = buttons["5 Stars"],
            let fourStars = buttons["4 Stars"], let jpeg = buttons["JPEG"], let png = buttons["PNG"]
        else { throw PreviewError.galleryFailed(line: #line) }
        fiveStars.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 1 else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { thumbnailsReady() }
        guard collection.item(at: IndexPath(item: 0, section: 0))?.textField?.stringValue == "photo5.png" else {
            throw PreviewError.galleryFailed(line: #line)
        }
        fourStars.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 2 else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { thumbnailsReady() }
        jpeg.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 0 else { throw PreviewError.galleryFailed(line: #line) }
        png.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 2 else { throw PreviewError.galleryFailed(line: #line) }
        try waitUntil { thumbnailsReady() }
        png.performClick(nil)
        browse.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 0,
            let clear = descendants(gallery).compactMap({ $0 as? NSButton }).first(where: {
                $0.title == "Clear Filters"
            })
        else { throw PreviewError.galleryFailed(line: #line) }
        for layout in [GalleryLayout.rows, .preview] {
            if layout == .rows { viewer.showRows() } else { viewer.showPreview() }
            guard let message = descendants(gallery).compactMap({ $0 as? MessageView }).first,
                !message.isHidden, message.headline == "No files match the current filters.",
                message.button.title == "Clear Filters"
            else { throw PreviewError.galleryFailed(line: #line) }
        }
        clear.performClick(nil)
        try waitUntil { collection.numberOfItems(inSection: 0) == 81 }

        /// Clicks the named parent through the window so the toolbar must hit-test the breadcrumb button.
        func clickParent(_ name: String, line: Int = #line) throws {
            window.layoutIfNeeded()
            guard !parent.isHiddenOrHasHiddenAncestor, parent.title == name,
                parent.accessibilityLabel() == "Open parent folder, \(name)"
            else { throw PreviewError.galleryFailed(line: line) }
            try sendMouseGesture(to: parent, at: CGPoint(x: parent.bounds.midX, y: parent.bounds.midY))
        }

        // Folders stay navigable even when the active filters hide every image.
        let child = folder.appendingPathComponent("Album", isDirectory: true)
        let empty = child.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: child.appendingPathComponent("inside.png"))
        jpeg.performClick(nil)
        viewer.refreshMedia()
        try waitUntil { collection.visibleItems().contains { $0.imageView?.accessibilityLabel() == "Album, folder" } }
        // The corrupt JPEG still matches the format filter. Move left from it to the folder.
        try key(123)
        try key(36)
        try waitUntil { window.title == "Album" && collection.numberOfItems(inSection: 0) == 1 }
        guard collection.visibleItems().first?.textField?.stringValue == "Empty",
            viewer.canOpenParentFolder, !viewer.canTrashCurrentMedia
        else { throw PreviewError.galleryFailed(line: #line) }
        viewer.showRows()
        try key(36)
        // The title and item count are already correct during the scan. The message confirms that it finished.
        try waitUntil {
            window.title == "Empty" && collection.numberOfItems(inSection: 0) == 0
                && descendants(gallery).compactMap { $0 as? MessageView }
                    .contains { !$0.isHidden && $0.headline == "No files remaining" }
        }
        guard parent.isHidden else { throw PreviewError.galleryFailed(line: #line) }
        window.setContentSize(NSSize(width: 1000, height: 680))
        try clickParent("Album")
        try waitUntil { window.title == "Album" && collection.numberOfItems(inSection: 0) == 1 }
        viewer.openParentFolder()
        try waitUntil {
            window.title == folder.lastPathComponent && collection.numberOfItems(inSection: 0) == 2
                && collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)]
        }
        let selectionBeforeCancel = collection.selectionIndexPaths
        viewer.openParentFolder()
        guard let parentPanel = window.attachedSheet as? NSOpenPanel else {
            throw PreviewError.galleryFailed(line: #line)
        }
        parentPanel.cancel(nil)
        try waitUntil { window.attachedSheet == nil }
        guard !gallery.isHidden, window.title == folder.lastPathComponent, collection.numberOfItems(inSection: 0) == 2,
            collection.selectionIndexPaths == selectionBeforeCancel
        else { throw PreviewError.galleryFailed(line: #line) }
        // A refresh that adds the first image must keep the default folder selection.
        try FileManager.default.createDirectory(
            at: empty.appendingPathComponent("Nested", isDirectory: true), withIntermediateDirectories: false)
        viewer.open(empty)
        try waitUntil { window.title == "Empty" && collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] }
        try FileManager.default.copyItem(at: fixture, to: empty.appendingPathComponent("cover.png"))
        viewer.refreshMedia()
        try waitUntil { collection.numberOfItems(inSection: 0) == 2 }
        guard collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] else {
            throw PreviewError.galleryFailed(line: #line)
        }
        viewer.open(child)
        try waitUntil { window.title == "Album" && collection.numberOfItems(inSection: 0) == 2 }
        // Folders form their own group, so the first image starts a new row in both layouts.
        func imagesStartNewRow() -> Bool {
            guard let folderFrame = collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame,
                let imageFrame = collection.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))?.frame
            else { return false }
            return imageFrame.minX == folderFrame.minX && imageFrame.minY > folderFrame.maxY
        }
        for size in [NSSize(width: 720, height: 480), NSSize(width: 1000, height: 680)] {
            window.setContentSize(size)
            for layout in [GalleryLayout.preview, .rows] {
                if layout == .rows { viewer.showRows() } else { viewer.showPreview() }
                window.layoutIfNeeded()
                try waitUntil { imagesStartNewRow() }
                // Up and Down move between the only file and the folder above it in both layouts.
                try key(126)
                guard collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] else {
                    throw PreviewError.galleryFailed(line: #line)
                }
                try key(125)
                guard collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)] else {
                    throw PreviewError.galleryFailed(line: #line)
                }
            }
            // A selected folder shows a capped folder icon, centred in the Preview poster.
            viewer.showPreview()
            guard
                let folderPoster = descendants(gallery).compactMap({ $0 as? NSImageView })
                    .first(where: { !($0 is GalleryThumbnailView) }), let posterArea = folderPoster.superview
            else { throw PreviewError.galleryFailed(line: #line) }
            try key(123)
            try waitUntil {
                let frame = folderPoster.frame
                return collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] && folderPoster.image != nil
                    && frame.width == 128 && frame.height == 128 && abs(frame.midX - posterArea.bounds.midX) < 1
            }
            try key(124)
            try waitUntil { collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)] }
        }
        try key(36)
        try waitUntil { window.title == "inside.png" && viewer.canTrashCurrentMedia }
        // Album was opened directly. Canceling the parent request must leave the file in the viewer.
        try clickParent(folder.lastPathComponent)
        try waitForSingleFile(in: window) { gallery.isHidden && window.title == "inside.png" && canvas.image != nil }
        // In image view, Command-Up Arrow shows the image's folder in Gallery with the image selected.
        guard viewer.canOpenParentFolder,
            let previous = toolbarControl(window, "Previous") as? NSButton,
            let next = toolbarControl(window, "Next") as? NSButton,
            previous.accessibilityLabel() == "Previous file", next.accessibilityLabel() == "Next file"
        else { throw PreviewError.galleryFailed(line: #line) }
        viewer.openParentFolder()
        guard !gallery.isHidden, window.title == "Album",
            collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)],
            previous.accessibilityLabel() == "Previous item", next.accessibilityLabel() == "Next item"
        else { throw PreviewError.galleryFailed(line: #line) }
        // When a filter hides every image, Gallery highlights the folder.
        // A refresh that adds a matching image must keep that folder selected, and Return must open it.
        jpeg.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 1 else { throw PreviewError.galleryFailed(line: #line) }
        try Data().write(to: child.appendingPathComponent("added.jpg"))
        viewer.refreshMedia()
        try waitUntil { collection.numberOfItems(inSection: 0) == 2 }
        guard collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] else {
            throw PreviewError.galleryFailed(line: #line)
        }
        try key(36)
        try waitUntil { window.title == "Empty" && collection.numberOfItems(inSection: 0) == 1 }
        // From a file, the parent breadcrumb skips its containing folder and selects it in the parent.
        jpeg.performClick(nil)
        try key(124)
        try key(36)
        try waitUntil { window.title == "cover.png" && viewer.canTrashCurrentMedia }
        try clickParent("Album")
        try waitUntil {
            window.title == "Album" && collection.numberOfItems(inSection: 0) == 3
                && collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)]
        }
        // Previous and Next cross between the folder and the images, and wrap at both ends.
        for (button, index) in [(next, 1), (next, 2), (next, 0), (previous, 2), (previous, 1), (previous, 0)] {
            button.performClick(nil)
            guard collection.selectionIndexPaths == [IndexPath(item: index, section: 0)] else {
                throw PreviewError.galleryFailed(line: #line)
            }
        }
        // Deleting the selected folder moves the selection to an image.
        try FileManager.default.removeItem(at: empty)
        viewer.refreshMedia()
        try waitUntil { collection.numberOfItems(inSection: 0) == 2 }
        guard collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)] else {
            throw PreviewError.galleryFailed(line: #line)
        }
        // A new explicit open must close the gallery and discard its old cells and thumbnail requests.
        viewer.open(fixture)
        try waitForSingleFile(in: window) {
            gallery.isHidden && !canvas.isLoading && window.title == fixture.lastPathComponent
        }
        guard parent.isHidden, collection.numberOfItems(inSection: 0) == 0 else {
            throw PreviewError.galleryFailed(line: #line)
        }
        print(
            "Verified gallery permissions, parent breadcrumb clicks, ratings, keyboard opening, reuse, filters, Trash availability, and session reset."
        )
    }

    /// Ensures animation follows visibility when scrolling or a late portrait thumbnail moves a movie across the edge.
    private static func verifyMovieScroll(fixture: URL) throws {
        enum Scenario: CaseIterable { case scroll, reflowIn, reflowOut }
        let saved = Preferences(defaults: .standard)
        defer { saved.save(to: .standard) }
        for scenario in Scenario.allCases {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let movieIndex = 6
            let files = (0..<12).map { index in
                let isMovie = index == movieIndex || (scenario == .reflowOut && index == 1)
                return folder.appendingPathComponent("photo\(index)." + (isMovie ? "mov" : "png"))
            }
            for file in files {
                try FileManager.default.copyItem(at: MediaFormat.isMovie(file) ? movieFixture : fixture, to: file)
            }

            // Hold the portrait thumbnail until the viewport is in position.
            let held = files[scenario == .reflowOut ? 1 : movieIndex]
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            if scenario == .scroll { release.finish() }
            let loader = ThumbnailLoader(
                maxConcurrentDecodes: 4,
                decodeMovie: { url, still, preview in
                    if url == held, preview == .poster {
                        var iterator = gate.makeAsyncIterator()
                        _ = await iterator.next()
                    }
                    return try await MovieLoader.thumbnail(at: url, still: still, preview: preview)
                }, decode: { try LoadedThumbnail(image: ImageLoader.thumbnail(at: $0)) })
            Preferences(galleryLayout: scenario == .scroll ? .preview : .rows, rowsTargetHeight: 200)
                .save(to: .standard)
            let viewer = ViewerController(thumbnailLoader: loader, automaticallyRefresh: false)
            guard let window = viewer.window, let root = window.contentView,
                let collection = descendants(root).compactMap({ $0 as? NSCollectionView }).first
            else { throw PreviewError.missingWindow }
            defer { window.close() }
            // At a 200-point row target, a 1056-point window lets the portrait move from the start
            // of row three to the end of row two. At 900 points, an earlier portrait makes row one
            // about 49 points taller, pushing the movie down past the bottom edge.
            let width: CGFloat =
                switch scenario {
                case .scroll: 720
                case .reflowIn: 1056
                case .reflowOut: 900
                }
            window.setContentSize(NSSize(width: width, height: 500))
            viewer.open(folder)
            try focusForKeyEvents(window)
            try waitForGallery { viewer.recordedEntry(at: files[0])?.pixelSize != nil }
            let path = IndexPath(item: movieIndex, section: 0)
            guard let frame = collection.layoutAttributesForItem(at: path)?.frame else {
                throw PreviewError.movieFailed(line: #line)
            }
            // Start 32 points below the viewport, or expose just 24 points for the downward shift.
            try scrollToTile(frame, in: collection, gap: scenario == .reflowOut ? -24 : 32)
            let viewport = collection.visibleRect
            try waitForGallery { collection.item(at: path) != nil }
            guard let tile = collection.item(at: path)?.imageView as? GalleryThumbnailView,
                tile.isMovie, tile.visibleRect.isEmpty == (scenario != .reflowOut)
            else { throw PreviewError.movieFailed(line: #line) }
            if scenario == .reflowIn { release.finish() }
            try waitForGallery { tile.image != nil }
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { continue }
            let still = tile.image
            if scenario == .scroll {
                RunLoop.current.run(until: Date().addingTimeInterval(2.5))
                guard tile.image === still else { throw PreviewError.movieFailed(line: #line) }
                // Show 88 points of the movie, then reverse while the tile is still partially visible.
                try scrollToTile(frame, in: collection, gap: -88)
            }
            try waitForGallery { !tile.visibleRect.isEmpty && tile.image != nil && tile.image !== still }
            if scenario == .reflowIn {
                guard collection.visibleRect == viewport else { throw PreviewError.movieFailed(line: #line) }
                continue
            }
            if scenario == .reflowOut {
                release.finish()
            } else {
                try scrollToTile(frame, in: collection)
            }
            try waitForGallery { tile.visibleRect.isEmpty }
            let last = tile.image
            RunLoop.current.run(until: Date().addingTimeInterval(1.3))
            guard collection.visibleRect == viewport, collection.item(at: path)?.imageView === tile,
                last != nil, tile.image === last
            else { throw PreviewError.movieFailed(line: #line) }
        }
    }

    /// Ensures a lone movie keeps its position, navigation survives focus loss, and failed movies are recoverable.
    private static func verifyMoviePlayback(fixture: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("a.MOV")
        let photo = folder.appendingPathComponent("b.png")
        let broken = folder.appendingPathComponent("c.mov")
        try FileManager.default.copyItem(at: movieFixture, to: movie)
        try Data("invalid".utf8).write(to: broken)
        Preferences().save(to: .standard)
        let viewer = ViewerController()
        var view: MovieView { viewer.movie }
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.movieFailed(line: #line) }
        defer { window.close() }

        func hasStatus(_ text: String) -> Bool {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == text }
        }

        func verifyPlaybackAndRefresh() throws {
            viewer.open(movie)
            try waitForSingleFile(in: window) { !view.isHidden }
            guard let player = view.player, let item = player.currentItem, item.status == .readyToPlay,
                let overlay = view.contentOverlayView,
                player.rate == 0,
                canvas.isHidden, canvas.image == nil, !viewer.imageControlsEnabled, !viewer.canTrashCurrentMedia
            else { throw PreviewError.movieFailed(line: #line) }
            try focusForKeyEvents(window)
            let control = KeyReceiver()
            try control.focus(in: overlay)
            try press(124, in: window, modifiers: .shift)
            guard control.keyCode == 124 else { throw PreviewError.movieFailed(line: #line) }

            control.keyCode = nil
            let start = player.currentTime()
            try press(124, in: window)
            settle()
            guard window.firstResponder === control, control.keyCode == nil, view.player?.currentItem === item,
                player.currentTime() == start, player.rate == 0
            else { throw PreviewError.movieFailed(line: #line) }
            control.removeFromSuperview()
            guard let unrated = try filterCheckboxes(window)["Unrated / 0 Stars"] else {
                throw PreviewError.missingFilterControls(line: #line)
            }
            setFilter(unrated)
            guard !view.isHidden, view.player?.currentItem === item else { throw PreviewError.movieFailed(line: #line) }
            setFilter(unrated, on: false)
            player.play()
            try waitUntil { player.currentTime().seconds > 0 }
            let position = player.currentTime().seconds
            viewer.nextItem()
            viewer.previousItem()
            guard view.player?.currentItem === item, player.currentTime().seconds >= position else {
                throw PreviewError.movieFailed(line: #line)
            }
            viewer.useAuthorizedFolder(FileAccess(url: folder))
            try waitUntil { hasStatus("1 of 2") }
            try FileManager.default.copyItem(at: fixture, to: photo)
            try waitUntil { hasStatus("1 of 3") }
            // The short fixture can finish before a coalesced folder event reaches the viewer.
            guard view.player?.currentItem === item, player.currentTime().seconds >= position else {
                throw PreviewError.movieFailed(line: #line)
            }
            try Data(contentsOf: movieFixture).write(to: movie, options: .atomic)
            try waitUntil { !view.isHidden && view.player?.currentItem !== item }
            guard let replacement = view.player, replacement.rate == 0 else {
                throw PreviewError.movieFailed(line: #line)
            }
            viewer.refreshMedia()
            try waitUntil { !view.isHidden && view.player !== replacement }
            guard let refreshed = view.player, refreshed.rate == 0 else { throw PreviewError.movieFailed(line: #line) }

            viewer.toggleGallery()
            guard view.isHidden, refreshed.currentItem == nil else { throw PreviewError.movieFailed(line: #line) }
        }

        func verifyGalleryAnimation() throws {
            try waitUntil {
                collection.numberOfItems(inSection: 0) == 3
                    && collection.visibleItems().contains {
                        $0.textField?.stringValue == movie.lastPathComponent && $0.imageView?.image != nil
                    }
            }
            // The poster and tile should cycle without a mouse event and freeze when disabled.
            window.makeKeyAndOrderFront(nil)
            func movieTile() -> NSImageView? {
                collection.visibleItems().first { $0.textField?.stringValue == movie.lastPathComponent }?.imageView
            }
            guard let tile = movieTile(),
                let poster = descendants(gallery).compactMap({ $0 as? NSImageView }).first(where: {
                    !($0 is GalleryThumbnailView)
                }), viewer.animatesVideoThumbnails
            else { throw PreviewError.movieFailed(line: #line) }
            try waitUntil { poster.image != nil }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if !reduceMotion {
                let first = tile.image
                let firstPoster = poster.image
                try waitUntil { tile.image !== first && poster.image !== firstPoster }
            }
            viewer.toggleVideoThumbnails()
            let frozen = tile.image
            let frozenPoster = poster.image
            RunLoop.current.run(until: Date().addingTimeInterval(1.3))
            guard !Preferences(defaults: .standard).animateVideoThumbnails, tile.image === frozen,
                poster.image === frozenPoster, view.player == nil
            else { throw PreviewError.movieFailed(line: #line) }
            viewer.showRows()
            viewer.toggleVideoThumbnails()
            try waitUntil {
                guard let tile = movieTile(), tile.image != nil else { return false }
                return abs(tile.bounds.width / tile.bounds.height - 9.0 / 16.0) < 0.01
            }
            let before = movieTile()?.image
            if reduceMotion {
                RunLoop.current.run(until: Date().addingTimeInterval(2.5))
                guard movieTile()?.image === before else { throw PreviewError.movieFailed(line: #line) }
            } else {
                try waitUntil { movieTile()?.image !== before && movieTile()?.image != nil }
                window.orderOut(nil)
                let hidden = movieTile()?.image
                RunLoop.current.run(until: Date().addingTimeInterval(1.3))
                guard movieTile()?.image === hidden else { throw PreviewError.movieFailed(line: #line) }
                window.makeKeyAndOrderFront(nil)
                try waitUntil { movieTile()?.image !== hidden && movieTile()?.image != nil }
            }
            try verifyMovieRowRetention(viewer, window: window, collection: collection)
            viewer.toggleGallery()
            try waitUntil { !view.isHidden }
        }

        func verifyRecovery() throws {
            try focusForKeyEvents(window)
            guard let overlay = view.contentOverlayView else { throw PreviewError.movieFailed(line: #line) }
            let control = KeyReceiver()
            try control.focus(in: overlay)
            try verifyModifiedArrows(in: window, file: movie)
            // Keep navigation working when a focused control disappears while the movie is still visible.
            control.removeFromSuperview()
            guard window.firstResponder === window else { throw PreviewError.movieFailed(line: #line) }
            try press(124, in: window)
            try waitUntil { !canvas.isLoading && canvas.image != nil && window.title == photo.lastPathComponent }
            guard view.player == nil, !canvas.isHidden, viewer.imageControlsEnabled, viewer.canTrashCurrentMedia
            else { throw PreviewError.movieFailed(line: #line) }
            viewer.nextItem()
            try waitUntil { !canvas.isLoading && canvas.message.headline == "Can’t play this movie." }
            guard view.player == nil, !viewer.canTrashCurrentMedia else { throw PreviewError.movieFailed(line: #line) }
            viewer.nextItem()
            viewer.nextItem()
            try waitUntil { canvas.image != nil && !canvas.isLoading }
            guard window.title == photo.lastPathComponent, view.isHidden, view.player == nil,
                try Data(contentsOf: movie) == Data(contentsOf: movieFixture)
            else { throw PreviewError.movieFailed(line: #line) }
        }

        try verifyPlaybackAndRefresh()
        try verifyGalleryAnimation()
        try verifyRecovery()
        print("Verified movie playback, automatic and manual refresh, thumbnail motion, Rows sizing and recovery.")
    }

    /// Ensures navigation retains the last picture until a photo or the next movie's first frame is ready.
    private static func verifyMovieNavigation(fixture: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("a.mp4")
        let next = folder.appendingPathComponent("b.png")
        let previous = folder.appendingPathComponent("e.png")
        let second = folder.appendingPathComponent("c.mp4")
        let third = folder.appendingPathComponent("d.mov")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "Tests/LuloImagingTests/Fixtures/long-gop.mp4"), to: movie)
        try FileManager.default.copyItem(at: fixture, to: next)
        try FileManager.default.copyItem(at: fixture, to: previous)
        try FileManager.default.copyItem(at: movie, to: second)
        try FileManager.default.copyItem(at: movieFixture, to: third)
        Preferences(galleryLayout: .rows).save(to: .standard)
        let store = ImageStore()
        let viewer = ViewerController(imageStore: store, automaticallyRefresh: false)
        defer { viewer.window?.close() }
        var view: MovieView { viewer.movie }
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let info = toolbarControl(window, "Metadata") as? CapsuleButton
        else { throw PreviewError.movieFailed(line: #line) }

        // Finish discovery in Rows so only the movie's ready callback can warm the full-resolution cache.
        viewer.open(folder)
        try waitForGallery { viewer.recordedEntry(at: next)?.pixelSize != nil }
        viewer.toggleGallery()
        try waitUntil { !view.isHidden }
        try waitForAsync { await store.cachedBytes > 0 ? () : nil }
        try focusForKeyEvents(window)
        guard let firstPlayer = view.player, let item = firstPlayer.currentItem, firstPlayer.rate == 0 else {
            throw PreviewError.movieFailed(line: #line)
        }
        try press(49, in: window)
        try waitUntil { firstPlayer.rate > 0 && firstPlayer.currentTime().seconds > 0 }
        try press(49, in: window)
        try waitUntil { firstPlayer.rate == 0 && firstPlayer.currentTime() < item.duration }
        // AVKit currently focuses a subview after Space. Recheck this assumption when upgrading macOS.
        guard let focus = window.firstResponder as? NSView, focus !== view, focus.isDescendant(of: view)
        else { throw PreviewError.movieFailed(line: #line) }
        try press(124, in: window)
        try waitUntil { window.title == next.lastPathComponent && !canvas.isLoading && canvas.image != nil }
        viewer.toggleSidebar()
        guard let panel = descendants(root).compactMap({ $0 as? MetadataPanel }).first, !panel.isHidden,
            info.isEnabled, info.state == .on, info.toolTip == "Hide metadata",
            info.accessibilityLabel() == info.toolTip
        else { throw PreviewError.movieFailed(line: #line) }
        guard let photo = canvas.image else { throw PreviewError.movieFailed(line: #line) }
        try press(123, in: window)
        guard canvas.isLoading, !canvas.loadingBox.isHidden, !canvas.isHidden, canvas.image === photo,
            !panel.isHidden, view.isHidden, !viewer.canTrashCurrentMedia
        else { throw PreviewError.movieFailed(line: #line) }
        try waitUntil { !view.isHidden }
        guard let player = view.player, let overlay = view.contentOverlayView, view.isReadyForDisplay,
            canvas.image == nil, canvas.isHidden, panel.isHidden, !info.isEnabled, info.state == .off,
            info.toolTip == "Show metadata", info.accessibilityLabel() == info.toolTip
        else { throw PreviewError.movieFailed(line: #line) }

        // The same control should receive arrows outside the player but yield them inside it.
        let control = KeyReceiver()
        try control.focus(in: root)
        try press(124, in: window)
        guard control.keyCode == 124 else { throw PreviewError.movieFailed(line: #line) }

        player.play()
        try waitUntil { player.rate > 0 && player.currentTime().seconds > 0 }
        try control.focus(in: overlay)
        let playing = view
        try press(123, in: window)
        guard canvas.isLoading, !canvas.isHidden, panel.isHidden, !playing.isHidden, playing.isReadyForDisplay,
            player.rate == 0, player.currentItem != nil
        else { throw PreviewError.movieFailed(line: #line) }
        try waitUntil { window.title == previous.lastPathComponent && !canvas.isLoading && canvas.image != nil }
        guard control.keyCode == nil, player.currentItem == nil, view.isHidden, !canvas.isHidden,
            !panel.isHidden, info.isEnabled, info.state == .on,
            info.toolTip == "Hide metadata", info.accessibilityLabel() == info.toolTip
        else { throw PreviewError.movieFailed(line: #line) }
        try press(123, in: window)
        try waitUntil { window.title == third.lastPathComponent && !view.isHidden }
        let outgoing = view
        try press(123, in: window)
        // Skip a pending selection and reverse before the next player can deliver a frame.
        try press(123, in: window)
        try press(124, in: window)
        guard window.title == second.lastPathComponent, !outgoing.isHidden, outgoing.isReadyForDisplay,
            outgoing.player?.rate == 0, view.isHidden, !canvas.isHidden, !canvas.loadingBox.isHidden
        else { throw PreviewError.movieFailed(line: #line) }
        try waitUntil { !view.isHidden }
        guard view.isReadyForDisplay, view.player?.rate == 0, outgoing.isHidden, outgoing.player == nil,
            canvas.isHidden, !canvas.isLoading, window.title == second.lastPathComponent
        else { throw PreviewError.movieFailed(line: #line) }
        print("Verified native Space playback, arrow navigation, picture retention, prefetch and metadata controls.")
    }

    /// Ensures the three supplied movies appear under their own filters and play through the native viewer.
    private static func verifyCameraMovies() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixtures = URL(fileURLWithPath: "Tests/LuloImagingTests/Fixtures", isDirectory: true)
        let names = [
            "H264-420-8bit-LongGOP-AAC.mp4", "H264-420-8bit-LongGOP-PCM.MOV", "H265-420-10bit-LongGOP-PCM.MOV",
        ]
        for name in names {
            try FileManager.default.copyItem(
                at: fixtures.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        Preferences().save(to: .standard)
        let viewer = ViewerController(automaticallyRefresh: false)
        defer { viewer.window?.close() }
        var view: MovieView { viewer.movie }
        guard let window = viewer.window, let root = window.contentView,
            let collection = descendants(root).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.missingWindow }
        viewer.open(folder)
        try waitForGallery {
            let tiles = galleryTiles(collection)
            return tiles.count == names.count && tiles.allSatisfy { $0.isMovie && $0.image != nil }
        }
        let buttons = try filterCheckboxes(window)
        guard let mp4 = buttons["MP4"], let mov = buttons["MOV"] else {
            throw PreviewError.missingFilterControls(line: #line)
        }
        setFilter(mp4)
        try waitForGallery { galleryTiles(collection).map(\.filename) == [names[0]] }
        setFilter(mov)
        try waitForGallery { galleryTiles(collection).count == names.count }
        setFilter(mp4, on: false)
        try waitForGallery { galleryTiles(collection).map(\.filename) == Array(names.dropFirst()) }
        for name in names {
            viewer.open(folder.appendingPathComponent(name))
            try waitForGallery { !view.isHidden && view.player?.currentItem?.status == .readyToPlay }
            guard let player = view.player, player.rate == 0, !viewer.imageControlsEnabled,
                !viewer.canTrashCurrentMedia, window.title == name
            else { throw PreviewError.movieFailed(line: #line) }
            player.isMuted = true
            player.play()
            try waitForGallery { player.currentTime().seconds > 0 }
        }
        print("Verified MP4 and MOV filters and native playback of all three supplied 4K clips.")
    }

    /// Ensures Rows keeps a known portrait ratio across size, layout, order, filter and refresh changes.
    private static func verifyMovieRowRetention(
        _ viewer: ViewerController, window: NSWindow, collection: NSCollectionView
    ) throws {
        // Inspect the layout synchronously, before a reloaded thumbnail can repair a 3:2 placeholder.
        func checkPortrait(at index: Int, line: Int = #line) throws {
            collection.layoutSubtreeIfNeeded()
            let path = IndexPath(item: index, section: 0)
            guard let frame = collection.layoutAttributesForItem(at: path)?.frame,
                abs(frame.width / frame.height - 9.0 / 16.0) < 0.01
            else { throw PreviewError.movieFailed(line: line) }
        }
        viewer.largerThumbnails()
        try checkPortrait(at: 0)
        viewer.smallerThumbnails()
        viewer.showPreview()
        viewer.showRows()
        try checkPortrait(at: 0)

        let (browse, _, buttons) = try openFilterPopover(in: window)
        guard let descending = buttons["Descending"],
            let ascending = buttons["Ascending"], let png = buttons["PNG"]
        else { throw PreviewError.missingFilterControls(line: #line) }
        descending.performClick(nil)
        try checkPortrait(at: 2)
        png.performClick(nil)
        guard collection.numberOfItems(inSection: 0) == 1 else { throw PreviewError.filterDidNotApply }
        png.performClick(nil)
        try checkPortrait(at: 2)
        ascending.performClick(nil)
        browse.performClick(nil)
        viewer.previousItem()
        viewer.refreshMedia()
        try checkPortrait(at: 0)
    }

    /// Checks the same menu items AppKit validates when the user opens File or View.
    private static func verifyNavigationCommands(
        in window: NSWindow, gallery: Bool, allowFolder: Bool, line: Int = #line
    ) throws {
        guard let menu = NSApp.mainMenu,
            let file = menu.items.compactMap(\.submenu).first(where: { $0.title == "File" }),
            let view = menu.items.compactMap(\.submenu).first(where: { $0.title == "View" }),
            let toggle = view.item(withTitle: "Toggle Gallery"),
            let allow = file.item(withTitle: "Allow Folder Navigation…"),
            let button = toolbarControl(window, "Gallery") as? NSButton
        else { throw PreviewError.navigationCommandsFailed(line: line) }
        file.update()
        view.update()
        guard toggle.isEnabled == gallery, button.isEnabled == gallery, allow.isEnabled == allowFolder else {
            throw PreviewError.navigationCommandsFailed(line: line)
        }
    }

    /// Ensures viewer Trash respects folder grants, confirmation, cancellation, failure and changes of selection.
    private static func verifyTrashAction(fixture: URL, output: URL) throws {
        let root = try temporaryFolder()
        let folder = root.appendingPathComponent("images")
        let discarded = root.appendingPathComponent("discarded")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: discarded, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = folder.appendingPathComponent("a.png")
        let second = folder.appendingPathComponent("b.png")
        let replacement = root.appendingPathComponent("new.png")
        for url in [first, second, replacement] { try FileManager.default.copyItem(at: fixture, to: url) }
        let excluded = folder.appendingPathComponent("a.RAF")
        try Data([1]).write(to: excluded)
        let ungranted = root.appendingPathComponent("new.RAF")
        try Data([42]).write(to: ungranted)
        let operation = TrashPreviewOperation(destination: discarded)
        let transfer = MediaTransfer { file in
            try FileManager.default.moveItem(at: file, to: discarded.appendingPathComponent(file.lastPathComponent))
        }
        let viewer = ViewerController(
            mediaTransfer: transfer, moveToTrash: { try await operation.move($0, access: $1) })
        let app = LuloApp(viewer: viewer)
        let previousDelegate = NSApp.delegate
        let previousMenu = NSApp.mainMenu
        NSApp.delegate = app
        defer {
            NSApp.mainMenu = previousMenu
            NSApp.delegate = previousDelegate
            withExtendedLifetime(app) {}
        }
        app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        guard let window = viewer.window, let content = window.contentView,
            let canvas = descendants(content).compactMap({ $0 as? ImageCanvas }).first,
            let trash = toolbarControl(window, "Trash") as? NSButton
        else { throw PreviewError.trashFailed }
        defer { window.close() }
        func confirmTrash(excluding companions: Set<String> = []) throws {
            viewer.trashCurrentMedia()
            try checkTransferPrompt(
                in: window, "Deleting", selected: [window.title], companions: companions, includeCompanions: false)
            try clickSheetButton(in: window, "Move to Trash")
            try waitUntil { operation.pendingURL != nil }
            guard !viewer.canTrashCurrentMedia else { throw PreviewError.trashFailed }
        }
        guard !viewer.canTrashCurrentMedia, !trash.isEnabled else { throw PreviewError.trashFailed }
        viewer.open(first)
        guard !viewer.canTrashCurrentMedia else { throw PreviewError.trashFailed }
        try waitForSingleFile(in: window) { viewer.canTrashCurrentMedia }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil {
            descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "1 of 2" }
        }
        try verifyNavigationCommands(in: window, gallery: true, allowFolder: false)
        trash.performClick(nil)
        try waitUntil { window.attachedSheet != nil }
        settle()
        guard let sheet = window.attachedSheet else { throw PreviewError.trashFailed }
        try capture(sheet, to: output.appendingPathComponent("trash-confirmation.png"))
        try clickSheetButton(in: window, "Cancel")
        try waitUntil { viewer.canTrashCurrentMedia }
        guard operation.pendingURL == nil, FileManager.default.fileExists(atPath: first.path) else {
            throw PreviewError.trashFailed
        }

        try confirmTrash(excluding: ["a.RAF"])
        operation.fail()
        try waitUntil { window.attachedSheet != nil }
        try clickSheetButton(in: window, "OK")
        try waitUntil { viewer.canTrashCurrentMedia }
        guard window.title == "a.png", canvas.image != nil, FileManager.default.fileExists(atPath: first.path) else {
            throw PreviewError.trashFailed
        }
        try confirmTrash(excluding: ["a.RAF"])
        try operation.succeed()
        try waitUntil { window.title == "b.png" && viewer.canTrashCurrentMedia }
        guard try Data(contentsOf: excluded) == Data([1]),
            !FileManager.default.fileExists(atPath: first.path), FileManager.default.fileExists(atPath: second.path)
        else { throw PreviewError.trashFailed }

        try confirmTrash()
        viewer.open(replacement)
        try waitForSingleFile(in: window) { !canvas.isLoading }
        guard operation.pendingURL == second, window.title == "new.png" else { throw PreviewError.trashFailed }
        try operation.succeed()
        try waitUntil { viewer.canTrashCurrentMedia }
        guard window.title == "new.png", FileManager.default.fileExists(atPath: replacement.path) else {
            throw PreviewError.trashFailed
        }
        // Only the replacement file is authorized. Its parent is still available to request before Trash.
        try verifyNavigationCommands(in: window, gallery: true, allowFolder: true)
        try confirmTrash()
        try operation.succeed()
        try waitUntil {
            descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "No files remaining" }
        }
        try verifyNavigationCommands(in: window, gallery: false, allowFolder: false)
        let formats = MediaFormat.allCases.map(\.rawValue).joined(separator: " · ")
        guard try Data(contentsOf: ungranted) == Data([42]),
            !viewer.canTrashCurrentMedia, !trash.isEnabled, canvas.image == nil, !viewer.canRefresh,
            canvas.message.button.title == "Open File", !canvas.message.button.isHiddenOrHasHiddenAncestor,
            canvas.message.button.isEnabled,
            descendants(content).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == formats })
        else { throw PreviewError.trashFailed }
        // A folder grant includes RAW and sidecar files and keeps Gallery available after the last image.
        let last = folder.appendingPathComponent("last.png")
        try FileManager.default.copyItem(at: fixture, to: last)
        for name in ["last.RAF", "last.xmp", "last.txt"] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
        }
        let names: Set<String> = ["last.png", "last.RAF", "last.xmp"]
        viewer.open(folder)
        try waitUntil { viewer.recordedEntry(at: last)?.pixelSize != nil }
        viewer.toggleGallery()
        try waitUntil { viewer.canTrashCurrentMedia }
        for confirm in [false, true] {
            trash.performClick(nil)
            try checkTransferPrompt(
                in: window, "Deleting", selected: ["last.png"], companions: ["last.RAF", "last.xmp"])
            guard let sheet = window.attachedSheet else { throw PreviewError.trashFailed }
            if !confirm {
                settle()
                try capture(sheet, to: output.appendingPathComponent("trash-companions.png"))
            }
            try clickSheetButton(in: window, confirm ? "Move to Trash" : "Cancel")
            if !confirm {
                try waitUntil { viewer.canTrashCurrentMedia }
                let remaining = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
                guard remaining == names.union(["last.txt", "a.RAF"]) else { throw PreviewError.trashFailed }
            }
        }
        try waitUntil { canvas.message.headline == "No files remaining" && viewer.canRefresh }
        guard try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["last.txt", "a.RAF"],
            try names.isSubset(of: FileManager.default.contentsOfDirectory(atPath: discarded.path))
        else { throw PreviewError.trashFailed }
        try verifyNavigationCommands(in: window, gallery: true, allowFolder: false)
        print("Verified viewer Trash with and without folder access, cancellation, failure and stale completion.")
    }

    /// Ensures mouse hit testing and native tracking select each layout once, including after a toolbar update.
    private static func verifyGalleryMouseTracking(_ viewer: ViewerController) throws {
        guard let window = viewer.window, let root = window.contentView,
            let layouts = toolbarControl(window, "GalleryLayout") as? ButtonChoices,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
            let posterButton = descendants(gallery).compactMap({ $0 as? ProminentButton })
                .first(where: { $0.title == "View" }),
            let slider = toolbarControl(window, "ThumbnailSize") as? NSSlider
        else { throw PreviewError.galleryFailed(line: #line) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        settle()
        let selected = collection.selectionIndexPaths
        for index in layouts.buttons.indices {
            let button = layouts.buttons[index]
            let mode: GalleryLayout = index == 0 ? .preview : .rows
            let bounds = button.bounds
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let points = [
                center, CGPoint(x: bounds.minX + 2, y: bounds.midY),
                CGPoint(x: bounds.maxX - 2, y: bounds.midY),
                CGPoint(x: bounds.midX, y: bounds.minY + 2),
                CGPoint(x: bounds.midX, y: bounds.maxY - 2),
            ]
            for point in points {
                if mode == .preview { viewer.showRows() } else { viewer.showPreview() }
                try sendMouseGesture(to: button, at: point)
                guard viewer.selectedGalleryLayout == mode, layouts.selectedIndex == index,
                    button.state == .on, !button.isHighlighted,
                    collection.selectionIndexPaths == selected,
                    posterButton.isHiddenOrHasHiddenAncestor == (mode == .rows),
                    slider.accessibilityLabel() == (mode == .preview ? "Thumbnail size" : "Row height")
                else {
                    throw PreviewError.galleryMouseFailed(layout: mode.rawValue, point: point, line: #line)
                }
            }
            let outsidePoints = [
                CGPoint(x: center.x, y: bounds.minY - 20), CGPoint(x: center.x, y: bounds.maxY + 20),
                CGPoint(x: bounds.minX - 20, y: center.y), CGPoint(x: bounds.maxX + 20, y: center.y),
            ]
            for outside in outsidePoints {
                if mode == .preview { viewer.showRows() } else { viewer.showPreview() }
                let previous = viewer.selectedGalleryLayout
                try sendMouseGesture(to: button, at: center, releaseAt: outside)
                guard viewer.selectedGalleryLayout == previous, !button.isHighlighted, button.state == .off,
                    collection.selectionIndexPaths == selected,
                    posterButton.isHiddenOrHasHiddenAncestor == (previous == .rows)
                else {
                    throw PreviewError.galleryMouseFailed(layout: mode.rawValue, point: outside, line: #line)
                }
            }
            try sendMouseGesture(to: button, at: center) {
                precondition(button.isHighlighted, "The toolbar update must run while the layout button is pressed")
                viewer.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
            }
            guard viewer.selectedGalleryLayout == mode, layouts.selectedIndex == index,
                collection.selectionIndexPaths == selected,
                posterButton.isHiddenOrHasHiddenAncestor == (mode == .rows)
            else { throw PreviewError.galleryMouseFailed(layout: mode.rawValue, point: center, line: #line) }
        }
        print("Verified gallery mouse centers/edges, release-outside cancellation, and updates during tracking.")
    }

    /// Ensures a stationary pointer below the grid keeps extending a selection past the first scroll step.
    private static func verifyGalleryAutoscroll(_ collection: NSCollectionView) throws {
        guard let window = collection.window else { throw PreviewError.missingWindow }
        let visible = collection.visibleRect
        let start = collection.convert(CGPoint(x: 10, y: visible.minY + 10), to: nil)
        let end = collection.convert(CGPoint(x: visible.midX, y: visible.maxY + 20), to: nil)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw PreviewError.galleryFailed(line: #line) }
            return event
        }
        collection.mouseDown(with: try event(.leftMouseDown, start))
        collection.mouseDragged(with: try event(.leftMouseDragged, end))
        let initialScroll = collection.visibleRect.minY
        try waitUntil { collection.visibleRect.minY > initialScroll }
        collection.mouseUp(with: try event(.leftMouseUp, end))
        guard collection.selectionIndexPaths.count > 1 else { throw PreviewError.galleryFailed(line: #line) }
    }

    /// Sends queued mouse events through NSApplication for native hit testing and tracking.
    private static func sendMouseGesture(
        to view: NSView, at point: CGPoint, releaseAt end: CGPoint? = nil, modifiers: NSEvent.ModifierFlags = [],
        duringTracking: (@MainActor @Sendable () -> Void)? = nil
    ) throws {
        guard let window = view.window else { throw PreviewError.missingWindow }
        // Native tracking can block this call. Report a missing release before the CI job times out.
        let description =
            "\(view.accessibilityLabel() ?? "view") at \(point), release \(end ?? point), held \(duringTracking != nil)"
        let fail: @Sendable () -> Void = {
            FileHandle.standardError.write(Data("Mouse tracking timed out: \(description)\n".utf8))
            exit(1)
        }
        let timeout = DispatchWorkItem(block: fail)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: view.convert(point, to: nil), modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw PreviewError.galleryFailed(line: #line) }
            return event
        }
        // Resizing the window and switching layouts can move the toolbar before the next display pass.
        // Resolve its constraints before converting view coordinates to window coordinates.
        window.layoutIfNeeded()
        let down = try event(.leftMouseDown, at: point)
        let drag = try end.map { try event(.leftMouseDragged, at: $0) }
        let up = try event(.leftMouseUp, at: end ?? point)
        var timer: Timer?
        defer {
            timer?.invalidate()
            // A rejected mouse-down can leave its release queued; do not contaminate the next gesture.
            while let event = NSApp.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp], until: Date(), inMode: .default, dequeue: true)
            {
                NSApp.sendEvent(event)
            }
        }
        if duringTracking != nil {
            // If AppKit tracks the press in a nested loop, run the toolbar update there before mouse-up.
            let complete: @MainActor @Sendable () -> Void = {
                duringTracking?()
                NSApp.postEvent(up, atStart: false)
            }
            let release = Timer(timeInterval: 0.01, repeats: false) { _ in
                MainActor.assumeIsolated { complete() }
            }
            timer = release
            RunLoop.main.add(release, forMode: .eventTracking)
            RunLoop.main.add(release, forMode: .default)
        } else {
            NSApp.postEvent(up, atStart: true)
        }
        // Prepend in reverse order so even an immediate release follows the drag. A timed
        // mouse-up inserted at the front can overtake the drag and invalidate cancellation checks.
        if let drag { NSApp.postEvent(drag, atStart: true) }
        NSApp.postEvent(down, atStart: true)
        guard
            let queued = NSApp.nextEvent(
                matching: .leftMouseDown, until: Date(), inMode: .default, dequeue: true)
        else { throw PreviewError.galleryFailed(line: #line) }
        NSApp.sendEvent(queued)
        // AppKit can also return from mouse-down with the button still pressed.
        // Run the same update before dispatching the queued release in the defer block.
        if (view as? NSButton)?.isHighlighted == true { timer?.fire() }
        guard timer?.isValid != true else { throw PreviewError.galleryFailed(line: #line) }
    }

    // A positive gap leaves the tile below the viewport. Wheel events let AppKit decide when to
    // prepare more content, including when scrolling reverses before the next row is fully visible.
    private static func scrollToTile(_ frame: NSRect, in collection: NSCollectionView, gap: CGFloat = 32) throws {
        guard let scroll = collection.enclosingScrollView else { throw PreviewError.missingWindow }
        let distance = Int((collection.visibleRect.maxY + gap - frame.minY).rounded())
        for offset in stride(from: 0, to: abs(distance), by: 32) {
            let delta = distance.signum() * min(32, abs(distance) - offset)
            guard
                let wheel = CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0,
                    wheel3: 0)
            else { throw PreviewError.galleryFailed(line: #line) }
            wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            guard let event = NSEvent(cgEvent: wheel) else { throw PreviewError.galleryFailed(line: #line) }
            scroll.scrollWheel(with: event)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard abs(collection.visibleRect.maxY + gap - frame.minY) <= 1 else {
            throw PreviewError.galleryFailed(line: #line)
        }
    }

    /// Ensures scrolling prepares the next row while each tile draws only inside its own bounds.
    private static func verifyGalleryScrollPreparation(_ collection: NSCollectionView) throws {
        let viewport = collection.visibleRect
        defer { collection.scroll(viewport.origin) }
        // Scroll across multiple row boundaries so AppKit must replenish the prepared area.
        let paths = (0..<collection.numberOfItems(inSection: 0)).lazy.map { IndexPath(item: $0, section: 0) }
        guard
            let next = paths.compactMap({ collection.layoutAttributesForItem(at: $0) })
                .first(where: { $0.frame.minY > viewport.maxY + 2 * $0.frame.height }), let path = next.indexPath
        else { throw PreviewError.galleryFailed(line: #line) }
        try scrollToTile(next.frame, in: collection)
        try waitForGallery { collection.item(at: path)?.imageView?.image != nil }
        let items = collection.visibleItems().filter { $0.view.frame.intersects(collection.visibleRect) }
        guard !next.frame.intersects(collection.visibleRect), !items.isEmpty,
            items.allSatisfy({ $0.view.bounds.contains($0.view.visibleRect) })
        else { throw PreviewError.galleryFailed(line: #line) }
    }

    /// Ensures Preview and Rows preserve selection and keep the custom toolbar items visible and borderless at 720 pt.
    private static func verifyD9Gallery(_ viewer: ViewerController, output: URL) throws {
        guard let window = viewer.window, let root = window.contentView,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
            let layouts = toolbarControl(window, "GalleryLayout") as? ButtonChoices,
            let slider = toolbarControl(window, "ThumbnailSize") as? NSSlider
        else { throw PreviewError.galleryFailed(line: #line) }
        let selected = collection.selectionIndexPaths
        for width in [1000.0, 720] {
            window.setContentSize(NSSize(width: width, height: 680))
            try verifyGalleryMouseTracking(viewer)
            for preview in [true, false] {
                layouts.buttons[preview ? 0 : 1].performClick(nil)
                settle()
                guard collection.selectionIndexPaths == selected,
                    viewer.selectedGalleryLayout == (preview ? .preview : .rows),
                    layouts.selectedIndex == (preview ? 0 : 1),
                    layouts.buttons[layouts.selectedIndex].accessibilityValue() as? NSNumber == NSNumber(value: true),
                    slider.accessibilityLabel() == (preview ? "Thumbnail size" : "Row height"),
                    let galleryButton = toolbarControl(window, "Gallery") as? CapsuleButton,
                    !galleryButton.isVisuallySelected,
                    layouts.buttons.allSatisfy({ !$0.isVisuallySelected && !$0.isHighlighted })
                else { throw PreviewError.galleryFailed(line: #line) }
                try verifyGalleryScrollPreparation(collection)
                let before = slider.doubleValue
                let mode = preview ? GalleryLayout.preview : .rows
                slider.doubleValue = mode.sizeRange.lowerBound
                slider.sendAction(slider.action, to: slider.target)
                guard slider.accessibilityPerformIncrement(),
                    slider.doubleValue == mode.adjustedSize(mode.sizeRange.lowerBound, steps: 1),
                    slider.accessibilityPerformDecrement(), slider.doubleValue == mode.sizeRange.lowerBound
                else { throw PreviewError.galleryFailed(line: #line) }
                slider.doubleValue = before
                slider.sendAction(slider.action, to: slider.target)
                window.makeFirstResponder(slider)
                // Up and Right increase the size. Down and Left decrease it without moving the selection.
                let larger = before + (preview ? 6 : 10)
                let arrows: [(UInt16, Double)] = [
                    (126, larger), (125, before), (124, larger), (123, before), (124, larger),
                ]
                for (code, expected) in arrows {
                    slider.keyDown(with: try keyEvent(code, in: window))
                    guard slider.doubleValue == expected,
                        collection.selectionIndexPaths == selected
                    else { throw PreviewError.galleryFailed(line: #line) }
                }
                viewer.smallerThumbnails()
                viewer.largerThumbnails()
                guard slider.doubleValue > before, collection.selectionIndexPaths == selected else {
                    throw PreviewError.galleryFailed(line: #line)
                }
                slider.doubleValue = before
                slider.sendAction(slider.action, to: slider.target)
                guard abs(root.bounds.width - width) < 0.5 else { throw PreviewError.galleryFailed(line: #line) }
                let required = ["Breadcrumb", "Display", "Navigation", "Files", "Actions"]
                let items = window.toolbar?.visibleItems?.filter { required.contains($0.itemIdentifier.rawValue) } ?? []
                guard items.map({ $0.itemIdentifier.rawValue }) == required, items.allSatisfy({ !$0.isBordered }) else {
                    let widths =
                        window.toolbar?.items.map {
                            "\($0.itemIdentifier.rawValue): bordered=\($0.isBordered), fit=\($0.view?.fittingSize.width ?? 0), frame=\($0.view?.frame.width ?? 0)"
                        } ?? []
                    FileHandle.standardError.write(Data("Toolbar layout: \(widths)\n".utf8))
                    throw PreviewError.galleryFailed(line: #line)
                }
                if preview {
                    let chips = descendants(gallery).compactMap { $0 as? RatingChip }.filter { !$0.isHidden }
                    guard let chip = chips.first,
                        let caption = descendants(gallery).compactMap({ $0 as? NSTextField })
                            .first(where: { $0.stringValue == "photo1.png" && $0.superview === chip.superview }),
                        abs(chip.frame.midY - caption.frame.midY) < 0.5,
                        abs(chip.bounds.width - chip.intrinsicContentSize.width) < 0.5
                    else { throw PreviewError.galleryRatingPlacementFailed }
                    guard let poster = caption.superview,
                        let metadata = poster.subviews.compactMap({ $0 as? NSTextField })
                            .first(where: { $0 !== caption && !($0 is RatingChip) }),
                        let viewButton = poster.subviews.compactMap({ $0 as? NSButton }).first,
                        abs(metadata.frame.midY - viewButton.frame.midY) < 0.5,
                        metadata.frame.maxX + 16 <= viewButton.frame.minX,
                        max(metadata.frame.maxY, viewButton.frame.maxY) < caption.frame.minY,
                        min(metadata.frame.minY, viewButton.frame.minY) == 0
                    else { throw PreviewError.galleryFailed(line: #line) }
                }
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    window.appearance = NSAppearance(named: appearance)
                    for blur in [false, true] {
                        if viewer.isBlurredBackground != blur { viewer.toggleBlurredBackground() }
                        // Let the thumbnail, Core Image worker, and crossfade finish before capturing pixels.
                        for _ in 0..<5 { settle() }
                        try capture(
                            window,
                            to: output.appendingPathComponent(
                                "d9-\(preview ? "preview" : "rows")-\(Int(width))-\(appearance.rawValue)-\(blur ? "blur" : "plain").png"
                            ))
                    }
                }
            }
        }
        viewer.showPreview()
        guard layouts.selectedIndex == 0 else { throw PreviewError.galleryFailed(line: #line) }
        viewer.showRows()
        guard layouts.selectedIndex == 1 else { throw PreviewError.galleryFailed(line: #line) }
        if viewer.isBlurredBackground { viewer.toggleBlurredBackground() }
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 1000, height: 680))
        settle()
        guard collection.selectionIndexPaths == selected else { throw PreviewError.galleryFailed(line: #line) }
    }

    /// Ensures real checkbox actions retain multiple choices, intersect groups, and recover after deselection.
    private static func verifyFilterCheckboxes(popover: NSWindow, viewer: NSWindow) throws {
        let buttons = descendants(popover.contentView!).compactMap { $0 as? NSButton }
        guard let unrated = buttons.first(where: { $0.title == "Unrated / 0 Stars" }),
            let fiveStars = buttons.first(where: { $0.title == "5 Stars" }),
            let jpeg = buttons.first(where: { $0.title == "JPEG" }),
            let png = buttons.first(where: { $0.title == "PNG" }),
            let clear = buttons.first(where: { $0.title == "Clear Filters" }),
            let canvas = descendants(viewer.contentView!).compactMap({ $0 as? ImageCanvas }).first,
            let browse = toolbarControl(viewer, "Browse")
                as? NSButton
        else { throw PreviewError.missingFilterControls(line: #line) }
        for choices in descendants(popover.contentView!).compactMap({ $0 as? ButtonChoices }) {
            let original = choices.selectedIndex
            for button in choices.buttons {
                button.performClick(nil)
                guard choices.selectedIndex == button.tag,
                    button.accessibilityValue() as? NSNumber == NSNumber(value: true),
                    choices.buttons.allSatisfy({ !$0.isVisuallySelected && !$0.isHighlighted })
                else { throw PreviewError.filterDidNotApply }
            }
            choices.buttons[original].performClick(nil)
        }
        let choices = buttons.filter { $0.action == fiveStars.action }
        let formatChoices = buttons.filter { MediaFormat(rawValue: $0.title) != nil }
        guard Set(formatChoices.map(\.title)) == Set(MediaFormat.allCases.map(\.rawValue)),
            choices.count == 6 + MediaFormat.allCases.count, choices.allSatisfy({ $0.state == .off })
        else {
            throw PreviewError.filterDidNotClear
        }
        guard
            (choices + [clear]).allSatisfy({
                popover.contentView!.bounds.contains($0.convert($0.bounds, to: popover.contentView))
            })
        else { throw PreviewError.missingFilterControls(line: #line) }
        unrated.performClick(nil)
        fiveStars.performClick(nil)
        png.performClick(nil)
        jpeg.performClick(nil)
        guard unrated.state == .on, fiveStars.state == .on, png.state == .on, jpeg.state == .on,
            canvas.image != nil, browse.accessibilityLabel() == "Sort & Filter, 4 active filters",
            browse.toolTip == browse.accessibilityLabel(),
            descendants(viewer.contentView!).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue == "Filtered by Unrated / 0 Stars, 5 Stars · JPEG, PNG"
            })
        else { throw PreviewError.filterDidNotApply }
        // The synthetic PNG is unrated: either group's exclusion must hide it.
        png.performClick(nil)
        guard canvas.image == nil else { throw PreviewError.filterDidNotApply }
        jpeg.performClick(nil)
        let deadline = Date().addingTimeInterval(15)
        while canvas.image == nil && Date() < deadline { settle() }
        guard canvas.image != nil, browse.accessibilityLabel() == "Sort & Filter, 2 active filters" else {
            throw PreviewError.filterDidNotClear
        }
        clear.performClick(nil)
        guard choices.allSatisfy({ $0.state == .off }), browse.accessibilityLabel() == "Sort & Filter" else {
            throw PreviewError.filterDidNotClear
        }
        unrated.performClick(nil)
        fiveStars.performClick(nil)
        unrated.performClick(nil)
        guard canvas.image == nil, fiveStars.state == .on,
            browse.accessibilityLabel() == "Sort & Filter, 1 active filter",
            (browse as? CapsuleButton)?.badgeCount == 1,
            descendants(canvas).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue == "Filtered by 5 Stars"
            })
        else { throw PreviewError.filterDidNotApply }
        if viewer.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            guard let background = descendants(viewer.contentView!).compactMap({ $0 as? ViewerBackground }).first,
                let color = background.layer?.backgroundColor,
                let resolved = NSColor(cgColor: color)?.usingColorSpace(.sRGB), resolved.redComponent < 0.2
            else { throw PreviewError.filterDidNotApply }
        }
    }

    /// Ensures the loading card stays compact and legible over retained pixels in both appearances.
    private static func verifyLoadingOverlay(_ window: NSWindow, output: URL) throws {
        guard let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let image = canvas.image
        else { throw PreviewError.imageDidNotLoad }
        let filename = "A very long incoming photo filename with shooting details and a sequence number 123456789.jpg"
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            canvas.showLoading(filename: filename)
            settle()
            root.layoutSubtreeIfNeeded()
            guard canvas.image === image, canvas.isLoading,
                let box = descendants(canvas).compactMap({ $0 as? PanelView }).first,
                !box.isHidden, box.frame.width <= 360, box.frame.height <= 80,
                canvas.bounds.contains(box.frame),
                descendants(box).compactMap({ $0 as? NSTextField }).contains(where: {
                    $0.stringValue == "Loading " + filename
                }),
                descendants(box).contains(where: { $0 is NSProgressIndicator && !$0.isHidden })
            else { throw PreviewError.loadingOverlayFailed(line: #line) }
            try capture(window, to: output.appendingPathComponent("loading-\(appearance.rawValue).png"))
        }
        canvas.image = image
        guard !canvas.isLoading else { throw PreviewError.loadingOverlayFailed(line: #line) }
    }

    /// Ensures real arrow events keep image/metadata selection consistent through reversals and rapid repeats.
    private static func verifyArrowNavigation(_ viewer: ViewerController, output: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = URL(fileURLWithPath: "Tests/LuloImagingTests/Fixtures/DSCF2143-LR-light.jpg")
        let urls = ["a.jpg", "b.jpg", "c.jpg"].map { folder.appendingPathComponent($0) }
        for url in urls { try FileManager.default.copyItem(at: photo, to: url) }
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let metadata = descendants(root).compactMap({ $0 as? NSTextView }).first
        else { throw PreviewError.missingWindow }
        func waitUntil(_ stage: String, _ ready: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(15)
            while !ready() && Date() < deadline {
                if let panel = window.attachedSheet as? NSOpenPanel { panel.cancel(nil) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            }
            guard ready() else {
                let diagnostic =
                    "Navigation timeout: \(stage), title=\(window.title), image=\(canvas.image?.width ?? 0)x\(canvas.image?.height ?? 0), metadataCharacters=\(metadata.string.count), labels=\(descendants(root).compactMap { ($0 as? NSTextField)?.stringValue })\n"
                FileHandle.standardError.write(Data(diagnostic.utf8))
                throw PreviewError.navigationFailed
            }
        }
        viewer.open(urls[0])
        try waitUntil("initial photo") { canvas.image != nil && metadata.string.contains("a.jpg") }
        // Only this temporary, harness-owned folder is granted; the real sandbox sheet is tested manually.
        guard folder.standardizedFileURL == urls[0].deletingLastPathComponent().standardizedFileURL else {
            FileHandle.standardError.write(Data("Navigation test grant does not match the opened parent.\n".utf8))
            throw PreviewError.navigationFailed
        }
        let discovered = try MediaLoader.discover(in: folder)
        guard discovered.count == 3, discovered.contains(where: { $0.url == urls[0] }) else {
            throw PreviewError.navigationFailed
        }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil("folder discovery") {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "1 of 3" }
        }
        try focusForKeyEvents(window)
        guard window.firstResponder === canvas else { throw PreviewError.navigationFailed }
        try verifyModifiedArrows(in: window, file: urls[0])
        guard !canvas.isLoading else { throw PreviewError.navigationFailed }
        func arrow(_ direction: Int) throws {
            let retainedImage = canvas.image
            let retainedScale = canvas.zoom.scale
            try press(direction > 0 ? 124 : 123, in: window)
            // Keep the previous pixels while checking the cache; a miss may show the overlay after yielding.
            guard canvas.image === retainedImage, canvas.zoom.scale == retainedScale, canvas.isLoading,
                metadata.string.isEmpty,
                descendants(canvas).compactMap({ $0 as? PanelView }).allSatisfy(\.isHidden)
            else { throw PreviewError.loadingOverlayFailed(line: #line) }
        }
        var index = 0
        for direction in [1, 1, -1, -1] {
            canvas.zoom.scroll(up: true, currentScale: 1)
            try arrow(direction)
            index = (index + direction + urls.count) % urls.count
            try waitUntil("arrow to \(urls[index].lastPathComponent)") {
                canvas.image != nil && !canvas.isLoading && metadata.string.contains(urls[index].lastPathComponent)
            }
            guard canvas.image?.width == 4085, canvas.image?.height == 6128, canvas.zoom.scale == nil else {
                throw PreviewError.navigationFailed
            }
        }
        // An off-center double-click must preserve the image point under the cursor in AppKit coordinates.
        let fitRect = canvas.displayedImageRect
        let imagePoint = CGPoint(x: 0.6, y: 0.65)
        let cursor = CGPoint(
            x: fitRect.minX + fitRect.width * imagePoint.x,
            y: fitRect.minY + fitRect.height * imagePoint.y)
        try doubleClick(canvas, at: cursor)
        let zoomedRect = canvas.displayedImageRect
        guard canvas.zoom.mode == .actualSize, canvas.zoom.scale == 1,
            abs(zoomedRect.minX + zoomedRect.width * imagePoint.x - cursor.x) < 0.01,
            abs(zoomedRect.minY + zoomedRect.height * imagePoint.y - cursor.y) < 0.01
        else { throw PreviewError.displayToggleFailed }
        let dragEnd = CGPoint(x: cursor.x + 20, y: cursor.y - 15)
        for (type, point) in [
            (NSEvent.EventType.leftMouseDown, cursor), (.leftMouseDragged, dragEnd), (.leftMouseUp, dragEnd),
        ] {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw PreviewError.displayToggleFailed }
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        let actualRect = canvas.displayedImageRect
        guard abs(actualRect.minX - zoomedRect.minX - 20) < 0.01,
            abs(actualRect.minY - zoomedRect.minY + 15) < 0.01
        else { throw PreviewError.displayToggleFailed }
        let center = canvas.zoom.center
        for direction in [1, 1, -1, -1] {
            try arrow(direction)
            index = (index + direction + urls.count) % urls.count
            try waitUntil("zoomed arrow") {
                !canvas.isLoading && metadata.string.contains(urls[index].lastPathComponent)
            }
            guard canvas.zoom.mode == .actualSize, canvas.zoom.scale == 1,
                canvas.zoom.center == center, canvas.displayedImageRect == actualRect
            else { throw PreviewError.displayToggleFailed }
        }
        // Queue rapid selections without waiting for intermediate decodes, including a direction reversal.
        for direction in [1, 1, 1, -1, 1, -1, -1] {
            try arrow(direction)
            index = (index + direction + urls.count) % urls.count
        }
        try waitUntil("arrow to \(urls[index].lastPathComponent)") {
            canvas.image != nil && !canvas.isLoading && metadata.string.contains(urls[index].lastPathComponent)
        }
        guard window.title == urls[index].lastPathComponent, canvas.zoom.scale == 1,
            canvas.zoom.center == center
        else { throw PreviewError.navigationFailed }
        viewer.open(urls[0])
        viewer.open(urls[2])
        try waitUntil("superseded open") { canvas.image != nil && metadata.string.contains("c.jpg") }
        guard window.title == "c.jpg", canvas.zoom.mode == .fit, canvas.zoom.scale == nil,
            canvas.zoom.center == CGPoint(x: 0.5, y: 0.5)
        else { throw PreviewError.navigationFailed }
        try waitUntil("rediscovery after explicit opens") {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "3 of 3" }
        }
        // Invalidating a cached neighbor must clear the retained pixels without losing the viewing mode/region.
        try doubleClick(canvas, at: cursor)
        let errorCenter = canvas.zoom.center
        try Data("corrupt image".utf8).write(to: urls[1])
        try arrow(-1)
        try waitUntil("recoverable error") { !canvas.isLoading && canvas.image == nil }
        try capture(window, to: output.appendingPathComponent("error-dark.png"))
        guard
            descendants(canvas).compactMap({ $0 as? NSTextField }).contains(where: {
                $0.stringValue == "Can’t open this file." && !$0.isHiddenOrHasHiddenAncestor
            })
        else { throw PreviewError.loadingOverlayFailed(line: #line) }
        try arrow(-1)
        try waitUntil("navigation after error") {
            !canvas.isLoading && canvas.image != nil && metadata.string.contains("a.jpg")
        }
        settle()
        guard !canvas.isLoading, canvas.zoom.mode == .actualSize, canvas.zoom.scale == 1,
            canvas.zoom.center == errorCenter
        else { throw PreviewError.loadingOverlayFailed(line: #line) }
        print("Verified arrow wrapping/reversal, rapid selections, and superseded explicit opens with the real photo.")
    }

    /// Ensures cached next/previous images replace the canvas without ever presenting a loading overlay.
    private static func verifyCachedNavigation(fixture: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = ["a.png", "b.png"].map { folder.appendingPathComponent($0) }
        for url in urls { try FileManager.default.copyItem(at: fixture, to: url) }
        let store = ImageStore()
        let viewer = ViewerController(imageStore: store, automaticallyRefresh: false)
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let overlay = descendants(canvas).compactMap({ $0 as? PanelView }).first
        else { throw PreviewError.navigationFailed }
        defer { window.close() }
        func waitWithoutOverlay(_ ready: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(15)
            while !ready() && Date() < deadline {
                guard overlay.isHidden else { throw PreviewError.loadingOverlayFailed(line: #line) }
                if let panel = window.attachedSheet as? NSOpenPanel { panel.cancel(nil) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            }
            guard ready(), overlay.isHidden else { throw PreviewError.loadingOverlayFailed(line: #line) }
        }
        var warmed: Result<Void, Error>?
        let warmup = Task {
            do {
                // The first explicit open starts generation 1; prewarm that same viewer session.
                for url in urls { _ = try await store.load(at: url, generation: 1, access: FileAccess(url: folder)) }
                warmed = .success(())
            } catch { warmed = .failure(error) }
        }
        defer { warmup.cancel() }
        try waitWithoutOverlay { warmed != nil }
        try warmed?.get()
        viewer.open(urls[0])
        try waitWithoutOverlay { !canvas.isLoading && canvas.image != nil && window.attachedSheet == nil }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitWithoutOverlay {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "1 of 2" }
        }
        for forward in [true, false, true, false] {
            let previous = canvas.image
            // A cached selection must also dismiss loading feedback left by the previous selection.
            canvas.showLoading(filename: "previous-request.png")
            if forward { viewer.nextItem() } else { viewer.previousItem() }
            guard canvas.isLoading, overlay.isHidden, canvas.image === previous else {
                throw PreviewError.loadingOverlayFailed(line: #line)
            }
            try waitWithoutOverlay { !canvas.isLoading }
            guard canvas.image != nil, canvas.image !== previous,
                window.title == (forward ? "b.png" : "a.png")
            else { throw PreviewError.navigationFailed }
        }
        // Drain any queued notifications: completion must not be followed by a stale loading overlay.
        settle()
        guard !canvas.isLoading, overlay.isHidden else { throw PreviewError.loadingOverlayFailed(line: #line) }
        print("Verified cached next/previous navigation skips the loading overlay.")
    }

    /// Ensures a new explicit open cancels an active scan, retains its grant until exit, and rejects its results.
    private static func verifyObsoleteFolderScan(fixture: URL) throws {
        let root = try temporaryFolder()
        let oldFolder = root.appendingPathComponent("old", isDirectory: true)
        let newFolder = root.appendingPathComponent("new", isDirectory: true)
        for folder in [oldFolder, newFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<8 {
            try FileManager.default.copyItem(at: fixture, to: oldFolder.appendingPathComponent("image\(index).png"))
        }
        let newImage = newFolder.appendingPathComponent("new.png")
        try FileManager.default.copyItem(at: fixture, to: newImage)
        let gate = ScanCheckpointGate()
        let viewer = ViewerController(discoverContents: gate.contents)
        defer {
            gate.release()
            viewer.window?.close()
        }
        guard let window = viewer.window, let content = window.contentView,
            let canvas = descendants(content).compactMap({ $0 as? ImageCanvas }).first
        else { throw PreviewError.missingWindow }
        func waitUntil(_ stage: String, _ ready: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(15)
            while !ready() && Date() < deadline {
                if let panel = window.attachedSheet as? NSOpenPanel { panel.cancel(nil) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            }
            guard ready() else {
                FileHandle.standardError.write(Data("Scan cancellation timeout: \(stage), state=\(gate.state)\n".utf8))
                throw PreviewError.navigationFailed
            }
        }
        viewer.open(oldFolder.appendingPathComponent("image0.png"))
        try waitUntil("initial image") { canvas.image != nil && !canvas.isLoading }
        weak var retainedGrant: FileAccess?
        // AppKit drains autoreleased Objective-C blocks/operation arrays after each real event.
        // Match that lifetime here instead of retaining them in the command-line harness's outer pool.
        autoreleasepool {
            let grant = FileAccess(url: oldFolder)
            retainedGrant = grant
            viewer.useAuthorizedFolder(grant)
        }
        // The gate holds the scan once its metadata reads start. No sleeps or disk-speed assumptions.
        try waitUntil("scan checkpoint") { gate.state.paused }
        autoreleasepool { viewer.open(newImage) }
        try waitUntil("new image while scan is blocked") {
            canvas.image != nil && !canvas.isLoading && window.title == "new.png"
        }
        guard retainedGrant != nil else { throw PreviewError.navigationFailed }
        gate.release()
        try waitUntil("scan exit and grant release") { gate.state.finished && retainedGrant == nil }
        guard !gate.state.timedOut, window.title == "new.png",
            descendants(content).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == "1 of 1" })
        else { throw PreviewError.navigationFailed }
        print(
            "Verified a cancelled scan exits, preserves the new session, and releases its grant.")
    }

    /// Ensures a completed scan waiting on the main actor cannot publish its result after a newer refresh.
    private static func verifyObsoleteRefresh(fixture: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("old.png")
        try FileManager.default.copyItem(at: fixture, to: file)
        let finished = DispatchSemaphore(value: 0)
        let gate = ScanCheckpointGate(ungatedScans: [1], holdsListing: true)
        let viewer = ViewerController(
            discoverContents: { folder, cancelled, listing in
                let result = try gate.contents(of: folder, isCancelled: cancelled, onListing: listing)
                // The serial worker runs this signal after the scan has queued its UI update and finished.
                OperationQueue.current?.addOperation { finished.signal() }
                return result
            }, automaticallyRefresh: false)
        defer {
            gate.release()
            viewer.window?.close()
        }
        viewer.open(folder)
        guard finished.wait(timeout: .now() + 5) == .success else { throw PreviewError.refreshFailed(line: #line) }
        viewer.refreshMedia()
        try waitUntil { gate.state.listingHeld }
        settle()
        guard viewer.recordedEntry(at: file) == nil else { throw PreviewError.refreshFailed(line: #line) }
        gate.release()
        try waitUntil { viewer.recordedEntry(at: file)?.pixelSize != nil }
    }

    /// Ensures Gallery shows a folder's tiles and thumbnails while its metadata is still being read,
    /// then adds ratings and the final order without reloading tiles that keep their place.
    private static func verifyTilesBeforeMetadata() throws {
        let folder = try temporaryFolder()
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Album", isDirectory: true), withIntermediateDirectories: true)
        let saved = Preferences(defaults: .standard)
        defer {
            saved.save(to: .standard)
            try? FileManager.default.removeItem(at: folder)
        }
        for (name, rating) in [("a", 3), ("b", 1), ("c", 2)] {
            try makeFixture(at: folder.appendingPathComponent("\(name).png"), rating: rating)
        }
        for sort in [SortMethod.rating, .name] {
            Preferences(sort: sort, ascending: sort == .name).save(to: .standard)
            let gate = ScanCheckpointGate()
            let viewer = ViewerController(
                discoverContents: gate.contents,
                automaticallyRefresh: false)
            defer {
                gate.release()
                viewer.window?.close()
            }
            guard let window = viewer.window, let root = window.contentView,
                let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
                let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
                let next = toolbarControl(window, "Next") as? NSButton
            else { throw PreviewError.missingWindow }
            window.setContentSize(NSSize(width: 1000, height: 680))
            func tiles() -> [GalleryThumbnailView] { galleryTiles(collection) }
            func labels() -> [String?] { tiles().map { $0.accessibilityLabel() } }
            func readsDetails() -> Bool { galleryReadsDetails(gallery) }
            viewer.open(folder)
            let names = sort == .name ? ["a.png", "b.png", "c.png"] : ["c.png", "b.png", "a.png"]
            do {
                try waitForGallery {
                    labels() == ["Album, folder"] + names && tiles().dropFirst().allSatisfy { $0.image != nil }
                }
            } catch {
                print("Early Gallery tiles (\(sort)): scan=\(gate.state), reading=\(readsDetails())")
                print("Items=\(collection.numberOfItems(inSection: 0)), visible=\(collection.visibleItems().count)")
                print("Labels=\(labels()), images=\(tiles().map { $0.image != nil }), failed=\(tiles().map(\.failed))")
                throw error
            }
            collection.selectAll(nil)
            guard gate.state.paused, !gate.state.finished, readsDetails(), !viewer.canTransferSelection,
                collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)]
            else { throw PreviewError.galleryFailed(line: #line) }
            // With the name order, choose the second image. With the rating order, leave the default selection.
            if sort == .name { next.performClick(nil) }
            let images = tiles().map(\.image)
            gate.release()
            let ratings =
                sort == .name
                ? ["a.png, 3 of 5 stars", "b.png, 1 of 5 stars", "c.png, 2 of 5 stars"]
                : ["a.png, 3 of 5 stars", "c.png, 2 of 5 stars", "b.png, 1 of 5 stars"]
            try waitForGallery { labels() == ["Album, folder"] + ratings && !readsDetails() }
            guard !gate.state.timedOut, viewer.canTransferSelection,
                collection.selectionIndexPaths == [IndexPath(item: sort == .name ? 2 : 1, section: 0)],
                sort == .rating || zip(tiles(), images).allSatisfy({ $0.image === $1 })
            else { throw PreviewError.galleryFailed(line: #line) }
        }
        print("Verified folder tiles and thumbnails before metadata, then ratings, final order, and selection.")
    }

    private static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func waitUntil(timeout: TimeInterval = 15, line: Int = #line, _ ready: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !ready() && Date() < deadline { settle() }
        guard ready() else { throw PreviewError.timedOut(line: line) }
    }

    /// Pumps AppKit while an asynchronous check runs. Only a nil result requests another poll.
    @discardableResult
    private static func waitForAsync<T>(
        line: Int = #line, _ body: @escaping @MainActor () async throws -> T?
    ) throws -> T {
        var result: Result<T, Error>?
        let task = Task {
            do {
                while !Task.isCancelled {
                    if let value = try await body() {
                        result = .success(value)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            } catch {
                result = .failure(error)
            }
        }
        defer { task.cancel() }
        try waitUntil(line: line) { result != nil }
        guard let result else { throw PreviewError.timedOut(line: line) }
        return try result.get()
    }

    /// A direct open can set the title and retain the previous image before the folder request appears.
    /// Decline the actual sheet before checking the new file so it cannot block later automatic refreshes.
    private static func waitForSingleFile(in window: NSWindow, line: Int = #line, _ ready: () -> Bool) throws {
        try waitUntil(line: line) { window.attachedSheet is NSOpenPanel }
        (window.attachedSheet as? NSOpenPanel)?.cancel(nil)
        try waitUntil(line: line) { window.attachedSheet == nil && ready() }
    }

    private static func waitForGallery(line: Int = #line, _ ready: () -> Bool) throws {
        try waitUntil(timeout: 12, line: line, ready)
    }

    /// The tiles that Gallery currently displays, in order.
    private static func galleryTiles(_ collection: NSCollectionView) -> [GalleryThumbnailView] {
        (0..<collection.numberOfItems(inSection: 0)).compactMap {
            collection.item(at: IndexPath(item: $0, section: 0))?.imageView as? GalleryThumbnailView
        }
    }

    /// Whether Gallery's count says that metadata is still being read, in Preview or Rows.
    private static func galleryReadsDetails(_ gallery: GalleryView) -> Bool {
        descendants(gallery).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.lowercased().contains("reading details") }
    }

    /// Ensures metadata arriving after the tiles keeps a scrolled-away position in Preview and Rows,
    /// and that an image opened during the scan stays open when the final order puts another image first.
    private static func verifyScrollAndOpenDuringScan() throws {
        let folder = try temporaryFolder()
        let saved = Preferences(defaults: .standard)
        defer {
            saved.save(to: .standard)
            try? FileManager.default.removeItem(at: folder)
        }
        // The listing sorts by name, putting image47 first. The ratings put image00 first.
        for index in 0..<48 {
            let name = String(format: "image%02d.png", index)
            try makeFixture(at: folder.appendingPathComponent(name), rating: index == 0 ? 5 : index % 4 + 1)
        }
        for (layout, opensImage) in [(GalleryLayout.preview, false), (.rows, false), (.preview, true)] {
            Preferences(sort: .rating, ascending: false, galleryLayout: layout).save(to: .standard)
            let gate = ScanCheckpointGate()
            let viewer = ViewerController(
                discoverContents: gate.contents,
                automaticallyRefresh: false)
            defer {
                gate.release()
                viewer.window?.close()
            }
            guard let window = viewer.window, let root = window.contentView,
                let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
                let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
            else { throw PreviewError.missingWindow }
            window.setContentSize(NSSize(width: 1000, height: 680))
            viewer.open(folder)
            try waitForGallery {
                gate.state.paused && galleryReadsDetails(gallery) && collection.numberOfItems(inSection: 0) == 48
            }
            guard collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)],
                galleryTiles(collection).first?.accessibilityLabel() == "image47.png"
            else { throw PreviewError.galleryFailed(line: #line) }
            if opensImage {
                viewer.toggleGallery()
                try waitForGallery { window.title == "image47.png" }
                gate.release()
                try waitForGallery { gate.state.finished }
                settle()
                guard window.title == "image47.png", !gate.state.timedOut else {
                    throw PreviewError.galleryFailed(line: #line)
                }
                viewer.toggleGallery()
                try waitForGallery { !galleryReadsDetails(gallery) && !collection.selectionIndexPaths.isEmpty }
                // image47 has 4 stars and follows image00, which has 5.
                guard collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)] else {
                    throw PreviewError.galleryFailed(line: #line)
                }
                continue
            }
            collection.scrollToVisible(NSRect(x: 0, y: collection.bounds.maxY - 1, width: 1, height: 1))
            settle()
            let position = collection.visibleRect.minY
            func selectionVisible() -> Bool {
                collection.selectionIndexPaths.contains {
                    collection.layoutAttributesForItem(at: $0)?.frame.intersects(collection.visibleRect) == true
                }
            }
            guard position > 0, !selectionVisible() else { throw PreviewError.galleryFailed(line: #line) }
            gate.release()
            // The final order ends with the one-star images, the last of which is image04.
            try waitForGallery {
                !galleryReadsDetails(gallery)
                    && galleryTiles(collection).last?.accessibilityLabel() == "image04.png, 1 of 5 stars"
            }
            settle()
            // The default selection moved to image00, which is now first and still out of view.
            guard !gate.state.timedOut, abs(collection.visibleRect.minY - position) < 1, !selectionVisible(),
                collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)]
            else { throw PreviewError.galleryFailed(line: #line) }
        }
        print("Verified metadata keeps a scrolled-away Gallery position and an image opened during the scan.")
    }

    /// Ensures a refresh that fails after the listing appeared stops reporting progress,
    /// and that the next successful refresh shows the final order and ratings.
    private static func verifyFailedRetryAfterListing() throws {
        let folder = try temporaryFolder()
        let saved = Preferences(defaults: .standard)
        defer {
            saved.save(to: .standard)
            try? FileManager.default.removeItem(at: folder)
        }
        for (name, rating) in [("a", 3), ("b", 1), ("c", 2)] {
            try makeFixture(at: folder.appendingPathComponent("\(name).png"), rating: rating)
        }
        Preferences(sort: .rating, ascending: false).save(to: .standard)
        let gate = ScanCheckpointGate(failingScan: 2)
        let viewer = ViewerController(
            discoverContents: gate.contents,
            automaticallyRefresh: false)
        defer {
            gate.release()
            viewer.window?.close()
        }
        guard let window = viewer.window, let root = window.contentView,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.missingWindow }
        window.setContentSize(NSSize(width: 1000, height: 680))
        func labels() -> [String?] { galleryTiles(collection).map { $0.accessibilityLabel() } }
        viewer.open(folder)
        try waitForGallery {
            gate.state.paused && galleryReadsDetails(gallery) && labels() == ["c.png", "b.png", "a.png"]
        }
        // The refresh cancels the held scan, then fails to read the folder.
        viewer.refreshMedia()
        gate.release()
        func showsRetry() -> Bool {
            descendants(root).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue == "Folder could not be read. Refresh to try again." }
        }
        try waitForGallery { gate.state.scans == 2 && !galleryReadsDetails(gallery) && showsRetry() }
        settle()
        guard labels() == ["c.png", "b.png", "a.png"], !galleryReadsDetails(gallery), gate.state.scans == 2 else {
            throw PreviewError.galleryFailed(line: #line)
        }
        viewer.refreshMedia()
        try waitForGallery {
            !galleryReadsDetails(gallery)
                && labels() == ["a.png, 3 of 5 stars", "c.png, 2 of 5 stars", "b.png, 1 of 5 stars"]
        }
        guard !gate.state.timedOut, gate.state.scans == 3 else { throw PreviewError.galleryFailed(line: #line) }
        print("Verified a failed refresh after the listing stops reading details and a retry completes the scan.")
    }

    /// Click once and wait for the rating controls, since the permission sheet can still be relinquishing focus.
    private static func openFilterPopover(in window: NSWindow, line: Int = #line) throws -> (
        browse: NSButton, popover: NSWindow, buttons: [String: NSButton]
    ) {
        try focusForKeyEvents(window, line: line)
        guard let browse = toolbarControl(window, "Browse") as? NSButton else {
            throw PreviewError.missingBrowseButton(line: line)
        }
        browse.performClick(nil)
        let deadline = Date().addingTimeInterval(5)
        repeat {
            settle()
            for candidate in NSApp.windows where candidate !== window && candidate.isVisible {
                guard let content = candidate.contentView else { continue }
                let buttons = descendants(content).compactMap { $0 as? NSButton }
                guard buttons.contains(where: { $0.title == "5 Stars" }) else { continue }
                let byTitle = Dictionary(buttons.map { ($0.title, $0) }, uniquingKeysWith: { first, _ in first })
                return (browse, candidate, byTitle)
            }
        } while Date() < deadline
        throw PreviewError.missingPopover(line: line)
    }

    /// The checkboxes keep the controller as their target after the popover closes.
    private static func filterCheckboxes(_ window: NSWindow, line: Int = #line) throws -> [String: NSButton] {
        let (browse, popover, buttons) = try openFilterPopover(in: window, line: line)
        browse.performClick(nil)
        try waitUntil(line: line) { !popover.isVisible }
        return buttons
    }

    /// Sets a filter checkbox the way a click does, without waiting for the popover to open.
    private static func setFilter(_ button: NSButton, on: Bool = true) {
        button.state = on ? .on : .off
        if let action = button.action { NSApp.sendAction(action, to: button.target, from: button) }
    }

    /// Ensures a directly opened symbolic link or hidden file, which the folder listing does not enumerate,
    /// keeps its decoded rating and selection when the scan started before the image was decoded.
    private static func verifyOpenedHiddenFileDuringScan() throws {
        let folder = try temporaryFolder()
        let saved = Preferences(defaults: .standard)
        defer {
            saved.save(to: .standard)
            try? FileManager.default.removeItem(at: folder)
        }
        let target = folder.appendingPathComponent("aaa.png")
        try makeFixture(at: target, rating: 5)
        for name in ["bbb.png", "ccc.png", "ddd.png"] {
            try makeFixture(at: folder.appendingPathComponent(name), rating: 1)
        }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.png"), withDestinationURL: target)
        try makeFixture(at: folder.appendingPathComponent(".hidden.png"), rating: 5)
        Preferences(sort: .name).save(to: .standard)
        for name in ["link.png", ".hidden.png"] {
            // The first scan reads the folder normally. The second starts when the image opens, before it decodes.
            let gate = ScanCheckpointGate(ungatedScans: [1], holdsListing: true)
            let viewer = ViewerController(discoverContents: gate.contents, automaticallyRefresh: false)
            defer {
                gate.release()
                viewer.window?.close()
            }
            guard let window = viewer.window, let root = window.contentView,
                let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
                let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
                let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
            else { throw PreviewError.missingWindow }
            window.setContentSize(NSSize(width: 1000, height: 680))
            viewer.open(folder)
            try waitForGallery {
                gate.state.finished && collection.numberOfItems(inSection: 0) == 4 && !galleryReadsDetails(gallery)
            }
            guard let fiveStars = try filterCheckboxes(window)["5 Stars"] else {
                throw PreviewError.missingFilterControls(line: #line)
            }
            viewer.open(folder.appendingPathComponent(name))
            // The scan has listed the files while the image's entry was still a placeholder.
            // Report the listing only after the image has decoded.
            try waitForGallery {
                gate.state.listingHeld && canvas.image != nil && !canvas.isLoading && window.title == name
            }
            gate.releaseListing()
            try waitForGallery { gate.state.paused }
            viewer.toggleGallery()
            setFilter(fiveStars)
            func selectedLabel() -> String? {
                collection.selectionIndexPaths.first.flatMap { collection.item(at: $0) }?.imageView?
                    .accessibilityLabel()
            }
            // Only the opened image's rating is known, so it is the only match until the scan finishes.
            let rated = "\(name), 5 of 5 stars"
            try waitForGallery {
                galleryReadsDetails(gallery) && collection.numberOfItems(inSection: 0) == 1 && selectedLabel() == rated
            }
            gate.release()
            try waitForGallery { !galleryReadsDetails(gallery) && collection.numberOfItems(inSection: 0) == 2 }
            settle()
            guard !gate.state.timedOut, selectedLabel() == rated else { throw PreviewError.galleryFailed(line: #line) }
        }
        print("Verified a directly opened symbolic link and hidden file keep their rating and selection during a scan.")
    }

    /// Ensures filters checked while a directly opened image is decoding clear the previous image at once,
    /// let the read finish so a matching rating shows the image, keep the filter message for a nonmatching rating,
    /// and that opening another file still cancels the read.
    private static func verifyFilterDuringDirectLoad() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let five = folder.appendingPathComponent("five.png")
        let one = folder.appendingPathComponent("one.png")
        let unrated = folder.appendingPathComponent("unrated.png")
        let other = folder.appendingPathComponent("other.png")
        try makeFixture(at: five, rating: 5)
        try makeFixture(at: one, rating: 1)
        try makeFixture(at: unrated)
        try makeFixture(at: other, rating: 3)
        let viewer = ViewerController(automaticallyRefresh: false)
        defer { viewer.window?.close() }
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first
        else { throw PreviewError.missingWindow }
        func shows(_ name: String) -> Bool { canvas.image != nil && !canvas.isLoading && window.title == name }
        func showsNoMatch() -> Bool {
            canvas.image == nil && !canvas.isLoading && window.title == "Lulo"
                && descendants(canvas).compactMap { $0 as? NSTextField }
                    .contains { $0.stringValue == "No files match the current filters." }
        }
        // Collect the checkboxes before the first direct open shows the folder-access sheet.
        // Cancelling that sheet returns key focus to the viewer late,
        // and the focus change can dismiss the transient popover before the rating controls are found.
        let boxes = try filterCheckboxes(window)
        guard let fiveStars = boxes["5 Stars"], let zeroStars = boxes["Unrated / 0 Stars"], let jpeg = boxes["JPEG"]
        else {
            throw PreviewError.missingFilterControls(line: #line)
        }
        viewer.open(other)
        try waitForSingleFile(in: window) { shows("other.png") }
        // The filters apply before the decode finishes, so other.png must leave the canvas at once.
        viewer.open(five)
        setFilter(fiveStars)
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        setFilter(jpeg)
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        // Without JPEG, only the unknown rating hides five.png. Its read finishes and the rating matches.
        setFilter(jpeg, on: false)
        try waitForSingleFile(in: window) { shows("five.png") }
        // A rating that the read reveals does not match keeps the filter message.
        func recordsRating(_ url: URL, _ rating: Int?) -> Bool {
            viewer.recordedEntry(at: url).map { !$0.metadataPending && $0.rating == rating } == true
        }
        viewer.open(one)
        setFilter(fiveStars)
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        try waitForSingleFile(in: window) { recordsRating(one, 1) }
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        // Unrated also waits for the read: an unknown rating is not zero.
        viewer.open(five)
        setFilter(zeroStars)
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        try waitForSingleFile(in: window) { recordsRating(five, 5) }
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        viewer.open(unrated)
        setFilter(zeroStars)
        guard showsNoMatch() else { throw PreviewError.galleryFailed(line: #line) }
        try waitForSingleFile(in: window) { shows("unrated.png") }
        viewer.open(five)
        setFilter(fiveStars)
        viewer.open(other)
        try waitForSingleFile(in: window) { shows("other.png") }
        settle()
        guard shows("other.png") else { throw PreviewError.galleryFailed(line: #line) }
        print("Verified filters during a direct load clear the old image and let the read decide whether it shows.")
    }

    /// Ensures the Refresh glyph advances while a manual scan is blocked, stays still for automatic work,
    /// and returns to its idle frame after the scan/load finish, without retaining selected styling.
    private static func verifyRefreshAnimation(fixture: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let imageURL = folder.appendingPathComponent("image.png")
        try FileManager.default.copyItem(at: fixture, to: imageURL)
        let gate = ScanCheckpointGate()
        let viewer = ViewerController(
            discoverContents: gate.contents,
            automaticallyRefresh: false)
        defer {
            gate.release()
            viewer.window?.close()
        }
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let refresh = toolbarControl(window, "Refresh") as? CapsuleButton,
            let idle = refresh.glyph
        else { throw PreviewError.refreshFailed(line: #line) }
        viewer.open(imageURL)
        try waitForSingleFile(in: window) { canvas.image != nil && !canvas.isLoading }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil { gate.state.paused }
        settle()
        guard refresh.glyph === idle else { throw PreviewError.refreshFailed(line: #line) }
        refresh.performClick(nil)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            settle()
            guard refresh.glyph === idle else { throw PreviewError.refreshFailed(line: #line) }
        } else {
            try waitUntil { refresh.glyph !== idle }
            guard refresh.glyph?.tiffRepresentation != idle.tiffRepresentation else {
                throw PreviewError.refreshFailed(line: #line)
            }
        }
        guard !refresh.isVisuallySelected, !refresh.isHighlighted else {
            throw PreviewError.refreshFailed(line: #line)
        }
        gate.release()
        try waitUntil { !canvas.isLoading && refresh.glyph === idle }
        settle()
        guard refresh.glyph === idle, !gate.state.timedOut else { throw PreviewError.refreshFailed(line: #line) }
        print("Verified manual Refresh glyph animation, idle automatic scans, and animation cleanup.")
    }

    /// Ensures Refresh updates pixels, ratings, and folder membership while keeping the current view and selection.
    private static func verifyRefreshAndRatings(output: URL) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("a.png")
        let second = folder.appendingPathComponent("b.png")
        let third = folder.appendingPathComponent("c.png")
        try makeFixture(at: first, rating: 1)
        try makeFixture(at: second, rating: 2)
        let viewer = ViewerController(automaticallyRefresh: false)
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first,
            let refresh = toolbarControl(window, "Refresh")
                as? NSButton
        else { throw PreviewError.refreshFailed(line: #line) }
        defer { window.close() }
        func hasStatus(_ text: String) -> Bool {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == text }
        }
        viewer.open(first)
        try waitForSingleFile(in: window) { canvas.image != nil && !canvas.isLoading }
        guard refresh.isEnabled, hasStatus("1 of 1"),
            let rating = toolbarControl(window, "BreadcrumbRating") as? RatingChip,
            rating.stringValue == "★ 1"
        else {
            let labels = descendants(root).compactMap { ($0 as? NSTextField)?.stringValue }
            FileHandle.standardError.write(
                Data(
                    "Refresh setup: enabled=\(refresh.isEnabled), canRefresh=\(viewer.canRefresh), labels=\(labels)\n"
                        .utf8))
            throw PreviewError.refreshFailed(line: #line)
        }
        viewer.toggleSidebar()
        for stars in [2, 3, 4, 5, 0, nil, 1] as [Int?] {
            try makeFixture(at: first, rating: stars)
            let previous = canvas.image
            refresh.performClick(nil)
            guard rating.isHidden else { throw PreviewError.refreshFailed(line: #line) }
            try waitUntil { canvas.image != nil && canvas.image !== previous && !canvas.isLoading }
            let count = stars ?? 0
            guard rating.stringValue == (count == 0 ? "" : "★ \(count)"), rating.isHidden == (count == 0),
                hasStatus("1 of 1"), window.title == "a.png"
            else { throw PreviewError.refreshFailed(line: #line) }
            if count > 0 {
                guard rating.accessibilityLabel() == "\(count) \(count == 1 ? "star" : "stars")" else {
                    throw PreviewError.refreshFailed(line: #line)
                }
            }
        }
        // A filtered-out single file must reappear when its refreshed rating now matches.
        let (browse, _, buttons) = try openFilterPopover(in: window)
        guard let fiveStars = buttons["5 Stars"],
            let clearFilters = buttons["Clear Filters"]
        else { throw PreviewError.refreshFailed(line: #line) }
        fiveStars.performClick(nil)
        guard canvas.image == nil, rating.isHidden else { throw PreviewError.refreshFailed(line: #line) }
        try makeFixture(at: first, rating: 5)
        viewer.refreshMedia()
        try waitUntil { canvas.image != nil && !canvas.isLoading }
        guard fiveStars.state == .on, rating.stringValue == "★ 5" else {
            throw PreviewError.refreshFailed(line: #line)
        }
        clearFilters.performClick(nil)
        browse.performClick(nil)
        try makeFixture(at: first, rating: 1)
        viewer.refreshMedia()
        try waitUntil { !canvas.isLoading && rating.stringValue == "★ 1" }
        // Refresh must bypass the cache even when no file attributes changed.
        let previous = canvas.image
        refresh.performClick(nil)
        try waitUntil { canvas.image !== previous && !canvas.isLoading }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 720, height: 480))
            settle()
            guard let breadcrumb = window.toolbar?.items.compactMap(\.view).compactMap({ $0 as? BreadcrumbView }).first,
                let filename = descendants(breadcrumb).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.stringValue == "a.png" })
            else { throw PreviewError.refreshFailed(line: #line) }
            let ratingRect = breadcrumb.convert(rating.bounds, from: rating)
            let filenameRect = breadcrumb.convert(filename.bounds, from: filename)
            guard breadcrumb.bounds.contains(ratingRect), ratingRect.minX >= filenameRect.maxX,
                abs(ratingRect.midY - filenameRect.midY) < 1
            else { throw PreviewError.refreshFailed(line: #line) }
            try capture(window, to: output.appendingPathComponent("viewer-rating-\(appearance.rawValue).png"))
        }
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil { hasStatus("1 of 2") }
        viewer.toggleGallery()
        try waitUntil {
            collection.visibleItems().count == 2 && collection.visibleItems().allSatisfy { $0.imageView?.image != nil }
        }
        guard rating.isHidden, refresh.isEnabled else { throw PreviewError.refreshFailed(line: #line) }
        let originalThumbnail = collection.item(at: IndexPath(item: 0, section: 0))?.imageView?.image
        // Refresh must replace cached thumbnail pixels when the file changes in place.
        try makeFixture(at: first, rating: 1, orientation: 6)
        refresh.performClick(nil)
        try waitUntil {
            guard let image = collection.item(at: IndexPath(item: 0, section: 0))?.imageView?.image else {
                return false
            }
            return image !== originalThumbnail && image.size.height > image.size.width
        }
        try makeFixture(at: third, rating: 5)
        try FileManager.default.removeItem(at: second)
        refresh.performClick(nil)
        try waitUntil { collection.visibleItems().contains { $0.textField?.stringValue == "c.png" } }
        guard collection.numberOfItems(inSection: 0) == 2,
            collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)], !gallery.isHidden
        else { throw PreviewError.refreshFailed(line: #line) }
        // The directly opened file must disappear too, rather than being appended back into discovery.
        try FileManager.default.removeItem(at: first)
        refresh.performClick(nil)
        try waitUntil { collection.numberOfItems(inSection: 0) == 1 }
        for layout in [GalleryLayout.rows, .preview] {
            if layout == .rows { viewer.showRows() } else { viewer.showPreview() }
            try FileManager.default.removeItem(at: third)
            refresh.performClick(nil)
            try waitUntil { collection.numberOfItems(inSection: 0) == 0 }
            guard !gallery.isHidden,
                let message = descendants(gallery).compactMap({ $0 as? MessageView }).first,
                !message.isHidden, message.headline == "No files remaining",
                let open = descendants(message).compactMap({ $0 as? NSButton }).first,
                open.title == "Open File", open.isEnabled
            else { throw PreviewError.refreshFailed(line: #line) }
            let openMedia = gallery.openMedia
            var requestedOpen = false
            gallery.openMedia = { requestedOpen = true }
            open.performClick(nil)
            gallery.openMedia = openMedia
            guard requestedOpen else { throw PreviewError.refreshFailed(line: #line) }
            try makeFixture(at: third, rating: 5)
            refresh.performClick(nil)
            try waitUntil { collection.numberOfItems(inSection: 0) == 1 && message.isHidden }
        }
        viewer.toggleGallery()
        try waitUntil { !canvas.isLoading && canvas.image != nil && window.title == "c.png" }
        guard rating.stringValue == "★ 5", !rating.isHidden else { throw PreviewError.refreshFailed(line: #line) }
        try Data("corrupt".utf8).write(to: third)
        refresh.performClick(nil)
        try waitUntil { !canvas.isLoading && canvas.image == nil }
        guard rating.isHidden else { throw PreviewError.refreshFailed(line: #line) }
        try FileManager.default.removeItem(at: third)
        refresh.performClick(nil)
        try waitUntil { hasStatus("0 files") && hasStatus("No files remaining") }
        print("Verified manual refresh, folder additions/deletions, thumbnail replacement, and viewer ratings.")
    }

    /// Ensures actual filesystem changes refresh single-file and folder sessions without a button click.
    private static func verifyAutomaticRefresh() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("a.png")
        let second = folder.appendingPathComponent("b.png")
        try makeFixture(at: first, rating: 1)
        let loader = ThumbnailLoader()
        let viewer = ViewerController(thumbnailLoader: loader)
        guard let window = viewer.window, let root = window.contentView,
            let canvas = descendants(root).compactMap({ $0 as? ImageCanvas }).first,
            let gallery = descendants(root).compactMap({ $0 as? GalleryView }).first,
            let collection = descendants(gallery).compactMap({ $0 as? NSCollectionView }).first
        else { throw PreviewError.refreshFailed(line: #line) }
        defer { window.close() }
        func hasLabel(_ text: String) -> Bool {
            descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue == text }
        }
        viewer.open(first)
        try waitForSingleFile(in: window) { canvas.image != nil && !canvas.isLoading }
        // Give the single-file monitor its initial snapshot before replacing the file.
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        try makeFixture(at: second, rating: 2)
        try makeFixture(at: first, rating: 5, orientation: 6)
        try waitUntil { hasLabel("★ 5") && canvas.image?.height == 1200 && !canvas.isLoading }
        guard hasLabel("1 of 1") else { throw PreviewError.refreshFailed(line: #line) }
        try FileManager.default.removeItem(at: first)
        try waitUntil { !canvas.isLoading && canvas.image == nil }
        try makeFixture(at: first, rating: 3)
        try waitUntil { canvas.image != nil && !canvas.isLoading && hasLabel("★ 3") }
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        viewer.open(link)
        try waitForSingleFile(in: window) { window.title == "link.png" && canvas.image != nil && !canvas.isLoading }
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        try makeFixture(at: first, rating: 5, orientation: 6)
        try waitUntil { hasLabel("★ 5") && canvas.image?.height == 1200 && !canvas.isLoading }
        guard hasLabel("1 of 1") else { throw PreviewError.refreshFailed(line: #line) }
        try FileManager.default.removeItem(at: first)
        try waitUntil { !canvas.isLoading && canvas.image == nil }
        try makeFixture(at: first, rating: 3)
        try waitUntil { canvas.image != nil && !canvas.isLoading && hasLabel("★ 3") }
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
        try waitUntil { hasLabel("★ 2") && !canvas.isLoading }
        viewer.open(first)
        try waitForSingleFile(in: window) { window.title == "a.png" && canvas.image != nil && !canvas.isLoading }
        try FileManager.default.removeItem(at: link)
        viewer.useAuthorizedFolder(FileAccess(url: folder))
        try waitUntil { hasLabel("1 of 2") }
        viewer.toggleGallery()
        // Hold the actual cached pixels to detect an unnecessary decode of an unchanged sibling.
        func firstThumbnail() throws -> CGImage {
            try waitForAsync { try await loader.load(at: first, access: FileAccess(url: folder)).image }
        }
        let original = try firstThumbnail()
        let third = folder.appendingPathComponent("c.png")
        try makeFixture(at: third, rating: 4)
        try FileManager.default.removeItem(at: second)
        try waitUntil {
            collection.visibleItems().contains { $0.textField?.stringValue == "c.png" && $0.imageView?.image != nil }
        }
        guard collection.numberOfItems(inSection: 0) == 2, try firstThumbnail() === original else {
            throw PreviewError.refreshFailed(line: #line)
        }
        // A replacement can change the pixels without changing the tile order.
        try makeFixture(at: third, rating: 4, orientation: 6)
        try waitUntil {
            collection.visibleItems().contains {
                $0.textField?.stringValue == "c.png" && $0.imageView?.image?.size.height == 320
            }
        }
        try FileManager.default.removeItem(at: first)
        try waitUntil { collection.numberOfItems(inSection: 0) == 1 }
        // Adding or removing a child folder refreshes Gallery without a manual refresh.
        let album = folder.appendingPathComponent("Album", isDirectory: true)
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
        try waitUntil { collection.visibleItems().contains { $0.imageView?.accessibilityLabel() == "Album, folder" } }
        try FileManager.default.removeItem(at: album)
        try waitUntil { collection.numberOfItems(inSection: 0) == 1 }
        viewer.toggleGallery()
        try waitUntil { window.title == "c.png" && !canvas.isLoading && canvas.image != nil && hasLabel("★ 4") }
        // A new session must stop observing the previous folder and reject already queued callbacks.
        let otherFolder = folder.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let other = otherFolder.appendingPathComponent("new.png")
        try makeFixture(at: other)
        viewer.open(other)
        try waitForSingleFile(in: window) { window.title == "new.png" && !canvas.isLoading }
        try FileManager.default.removeItem(at: third)
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        guard window.title == "new.png", canvas.image != nil, hasLabel("1 of 1") else {
            throw PreviewError.refreshFailed(line: #line)
        }
        print("Verified automatic replacement, deletion/recreation, folder discovery, and session isolation.")
    }

    private static func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }

    private static func toolbarControl(_ window: NSWindow?, _ name: String) -> NSView? {
        window?.toolbar?.items.compactMap(\.view).flatMap(descendants).first { $0.identifier?.rawValue == name }
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private static func capture(_ window: NSWindow, to url: URL, activate: Bool = true) throws {
        if activate && window.canBecomeKey {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            settle()
        }
        guard let view = window.contentView?.superview else { throw PreviewError.missingWindow }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw PreviewError.captureFailed
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw PreviewError.captureFailed }
        try data.write(to: url)
        // Verify the rendered window contains a usable image area even with the inspector visible.
        if let canvas = descendants(view).compactMap({ $0 as? ImageCanvas }).first, !canvas.isHiddenOrHasHiddenAncestor
        {
            guard canvas.frame.width >= 300, canvas.frame.height >= 250 else { throw PreviewError.clippedCanvas }
        }
    }

    private static func makeFixture(at url: URL, rating: Int? = nil, orientation: Int = 1, aperture: Double = 2.8)
        throws
    {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 4800,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            throw PreviewError.captureFailed
        }
        context.setFillColor(CGColor(red: 0.14, green: 0.24, blue: 0.33, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        context.setFillColor(CGColor(red: 0.83, green: 0.72, blue: 0.48, alpha: 1))
        context.fillEllipse(in: CGRect(x: 800, y: 470, width: 180, height: 180))
        context.setFillColor(CGColor(red: 0.28, green: 0.43, blue: 0.42, alpha: 1))
        context.move(to: CGPoint(x: 0, y: 0))
        context.addLines(between: [
            CGPoint(x: 0, y: 180), CGPoint(x: 360, y: 520), CGPoint(x: 720, y: 160),
            CGPoint(x: 1000, y: 360), CGPoint(x: 1200, y: 180), CGPoint(x: 1200, y: 0),
        ])
        context.closePath()
        context.fillPath()
        guard let image = context.makeImage(),
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            throw PreviewError.captureFailed
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: [
                "DateTimeOriginal": "2026:01:02 03:04:05", "FNumber": aperture, "FocalLength": 35,
            ],
            kCGImagePropertyTIFFDictionary: ["Make": "Synthetic Camera", "Model": "Preview Fixture", "Artist": "Lulo"],
        ]
        if let rating {
            let metadata = CGImageMetadataCreateMutable()
            guard CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, String(rating) as CFString)
            else { throw PreviewError.captureFailed }
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw PreviewError.captureFailed }
    }

    private enum PreviewError: Error {
        case displayToggleFailed
        case smallImageFailed(mode: String, scale: Int, rect: CGRect)
        case missingWindow, imageDidNotLoad, captureFailed, clippedCanvas
        case missingBrowseButton(line: Int)
        case missingPopover(line: Int)
        case missingFilterControls(line: Int)
        case timedOut(line: Int)
        case galleryFailed(line: Int)
        case galleryMouseFailed(layout: String, point: CGPoint, line: Int)
        case galleryRatingPlacementFailed
        case missingSheetButton(line: Int)
        case transferPromptFailed(line: Int)
        case navigationCommandsFailed(line: Int)
        case trashFailed
        case movieFailed(line: Int)
        case refreshFailed(line: Int)
        case filterDidNotApply, filterDidNotClear, navigationFailed
        case loadingOverlayFailed(line: Int)
    }
}

// NSCondition protects every state access shared by the UI harness and the discovery worker.
private final class ScanCheckpointGate: @unchecked Sendable {
    private let condition = NSCondition()
    /// The scan, counted from 1, that fails as if the folder could not be read.
    private let failingScan: Int?
    /// Scans, counted from 1, that run without being held.
    private let ungatedScans: Set<Int>
    /// Whether a held scan also waits after listing the files, before it reports them.
    private let holdsListing: Bool
    private var scans = 0
    private var checks = 0
    private var paused = false
    private var released = false
    private var listingHeld = false
    private var listingReleased = false
    private var finished = false
    private var timedOut = false

    init(failingScan: Int? = nil, ungatedScans: Set<Int> = [], holdsListing: Bool = false) {
        self.failingScan = failingScan
        self.ungatedScans = ungatedScans
        self.holdsListing = holdsListing
    }

    var state: (scans: Int, checks: Int, listingHeld: Bool, paused: Bool, finished: Bool, timedOut: Bool) {
        condition.lock()
        defer { condition.unlock() }
        return (scans, checks, listingHeld, paused, finished, timedOut)
    }

    /// Reads a folder like the app, holding the scan at its third cancellation check until released.
    func contents(
        of folder: URL, isCancelled: @Sendable () -> Bool, onListing: (MediaLoader.FolderContents) -> Void
    ) throws -> MediaLoader.FolderContents {
        condition.lock()
        scans += 1
        let fails = scans == failingScan
        let gated = !ungatedScans.contains(scans)
        condition.unlock()
        defer { finish() }
        if fails { throw CocoaError(.fileReadNoPermission) }
        guard gated else { return try MediaLoader.contents(of: folder, isCancelled: isCancelled, onListing: onListing) }
        return try MediaLoader.contents(
            of: folder,
            isCancelled: {
                checkpoint()
                return isCancelled()
            },
            onListing: { files in
                if holdsListing { holdListing() }
                onListing(files)
            })
    }

    private func holdListing() {
        condition.lock()
        defer { condition.unlock() }
        listingHeld = true
        wait { $0.listingReleased }
    }

    /// Waits under the lock until `released` holds, recording a timeout after 15 seconds.
    private func wait(until released: (ScanCheckpointGate) -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while !released(self) {
            if !condition.wait(until: deadline) {
                timedOut = true
                break
            }
        }
    }

    func releaseListing() {
        condition.lock()
        defer { condition.unlock() }
        listingReleased = true
        condition.broadcast()
    }

    func checkpoint() {
        condition.lock()
        defer { condition.unlock() }
        checks += 1
        // Metadata reads run in parallel, so hold every later check, not only the third.
        guard checks >= 3 else { return }
        paused = true
        wait { $0.released }
    }

    func release() {
        condition.lock()
        defer { condition.unlock() }
        released = true
        listingReleased = true
        condition.broadcast()
    }

    func finish() {
        condition.lock()
        defer { condition.unlock() }
        finished = true
    }
}

/// Holds an operation at its asynchronous boundary; only owned synthetic files are moved within the test directory.
@MainActor
private final class TrashPreviewOperation {
    private let destination: URL
    private var continuation: CheckedContinuation<Void, Error>?
    private(set) var pendingURL: URL?

    init(destination: URL) { self.destination = destination }

    func move(_ url: URL, access: FileAccess) async throws {
        defer { withExtendedLifetime(access) {} }
        try await withCheckedThrowingContinuation { continuation in
            self.pendingURL = url
            self.continuation = continuation
        }
    }

    func fail() {
        pendingURL = nil
        continuation?.resume(throwing: CocoaError(.fileWriteNoPermission))
        continuation = nil
    }

    func succeed() throws {
        guard let url = pendingURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.moveItem(at: url, to: destination.appendingPathComponent(url.lastPathComponent))
        pendingURL = nil
        continuation?.resume()
        continuation = nil
    }
}
