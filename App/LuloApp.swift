import AppKit
import LuloCore

// The native preview harness supplies its own entry point and exercises this delegate's menus.
#if !LULO_PREVIEWS
    @main
#endif
@MainActor
final class LuloApp: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var viewer: ViewerController?

    init(viewer: ViewerController? = nil) {
        self.viewer = viewer
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = LuloApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        showViewer()
    }

    private func showViewer() {
        if viewer == nil { viewer = ViewerController() }
        viewer?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let url = urls.last else { return }
        showViewer()
        viewer?.open(url)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showViewer()
        return true
    }

    private func makeMenu() {
        let menu = NSMenu()
        let application = NSMenuItem()
        application.submenu = NSMenu(title: "Lulo")
        application.submenu?.addItem(
            withTitle: "About Lulo", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        application.submenu?.addItem(.separator())
        application.submenu?.addItem(
            withTitle: "Quit Lulo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(application)
        let file = NSMenuItem()
        file.submenu = NSMenu(title: "File")
        file.submenu?.addItem(withTitle: "Open…", action: #selector(openMedia), keyEquivalent: "o")
        file.submenu?.addItem(withTitle: "Allow Folder Navigation…", action: #selector(allowFolder), keyEquivalent: "")
        file.submenu?.addItem(withTitle: "Copy to Folder…", action: #selector(copySelection), keyEquivalent: "")
        file.submenu?.addItem(withTitle: "Move to Folder…", action: #selector(moveSelection), keyEquivalent: "")
        file.submenu?.addItem(withTitle: "Move to Trash…", action: #selector(trashMedia), keyEquivalent: "\u{8}")
        file.submenu?.addItem(
            withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(file)
        menu.addEditMenu()
        let view = NSMenuItem()
        view.submenu = NSMenu(title: "View")
        view.submenu?.addItem(withTitle: "Refresh", action: #selector(refreshMedia), keyEquivalent: "r")
        // The window controller also responds to toggleGallery. Target the delegate so its menu
        // validation runs even when the viewer is first in the responder chain.
        view.submenu?.addItem(withTitle: "Toggle Gallery", action: #selector(toggleGallery), keyEquivalent: "g")
            .target = self
        view.submenu?.addItem(
            withTitle: "Parent Folder", action: #selector(openParentFolder),
            keyEquivalent: "\u{F700}")
        view.submenu?.addItem(withTitle: "Previous File", action: #selector(previousItem), keyEquivalent: "[")
        view.submenu?.addItem(withTitle: "Next File", action: #selector(nextItem), keyEquivalent: "]")
        view.submenu?.addItem(withTitle: "Toggle Metadata", action: #selector(toggleMetadata), keyEquivalent: "i")
        view.submenu?.addItem(.separator())
        view.submenu?.addItem(withTitle: "as Rows", action: #selector(showRows), keyEquivalent: "1")
        view.submenu?.addItem(withTitle: "as Preview", action: #selector(showPreview), keyEquivalent: "2")
        view.submenu?.addItem(withTitle: "Larger Thumbnails", action: #selector(largerThumbnails), keyEquivalent: "+")
        let largerWithoutShift = view.submenu?.addItem(
            withTitle: "Larger Thumbnails", action: #selector(largerThumbnails), keyEquivalent: "=")
        largerWithoutShift?.isHidden = true
        largerWithoutShift?.allowsKeyEquivalentWhenHidden = true
        view.submenu?.addItem(withTitle: "Smaller Thumbnails", action: #selector(smallerThumbnails), keyEquivalent: "-")
        let blurred = view.submenu?.addItem(
            withTitle: "Blurred Background", action: #selector(toggleBlurredBackground), keyEquivalent: "b")
        blurred?.keyEquivalentModifierMask = [.command, .option]
        view.submenu?.addItem(
            withTitle: "Animate Video Thumbnails", action: #selector(toggleVideoThumbnails), keyEquivalent: "")
        menu.addItem(view)
        NSApp.mainMenu = menu
    }

    @objc private func openMedia() {
        showViewer()
        viewer?.openPanel()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleGallery) { return viewer?.canToggleGallery == true }
        if menuItem.action == #selector(allowFolder) { return viewer?.canAllowFolderNavigation == true }
        if menuItem.action == #selector(toggleMetadata) { return viewer?.imageControlsEnabled == true }
        if menuItem.action == #selector(openParentFolder) { return viewer?.canOpenParentFolder == true }
        if menuItem.action == #selector(copySelection) || menuItem.action == #selector(moveSelection) {
            return viewer?.canTransferSelection == true
        }
        if menuItem.action == #selector(trashMedia) { return viewer?.canTrashCurrentMedia == true }
        if menuItem.action == #selector(refreshMedia) { return viewer?.canRefresh == true }
        // In Gallery, these commands step through folders as well as files.
        let item = viewer?.isGalleryVisible == true ? "Item" : "File"
        if menuItem.action == #selector(previousItem) { menuItem.title = "Previous \(item)" }
        if menuItem.action == #selector(nextItem) { menuItem.title = "Next \(item)" }
        if menuItem.action == #selector(showRows) || menuItem.action == #selector(showPreview) {
            let selected = menuItem.action == #selector(showRows) ? GalleryLayout.rows : .preview
            menuItem.state = viewer?.isGalleryVisible == true && viewer?.selectedGalleryLayout == selected ? .on : .off
        }
        if menuItem.action == #selector(largerThumbnails) || menuItem.action == #selector(smallerThumbnails) {
            return viewer?.isGalleryVisible == true
        }
        if menuItem.action == #selector(toggleVideoThumbnails) {
            menuItem.state = viewer?.animatesVideoThumbnails == true ? .on : .off
        }
        if menuItem.action == #selector(toggleBlurredBackground) {
            menuItem.state = viewer?.isBlurredBackground == true ? .on : .off
        }
        return true
    }

    @objc private func showRows() { viewer?.showRows() }
    @objc private func showPreview() { viewer?.showPreview() }
    @objc private func largerThumbnails() { viewer?.largerThumbnails() }
    @objc private func smallerThumbnails() { viewer?.smallerThumbnails() }
    @objc private func toggleVideoThumbnails() { viewer?.toggleVideoThumbnails() }
    @objc private func toggleBlurredBackground() { viewer?.toggleBlurredBackground() }
    @objc private func copySelection() { viewer?.copySelection() }
    @objc private func moveSelection() { viewer?.moveSelection() }
    @objc private func trashMedia() { viewer?.trashCurrentMedia() }
    @objc private func refreshMedia() { viewer?.refreshMedia() }
    @objc private func allowFolder() { viewer?.allowFolderNavigation() }
    @objc private func openParentFolder() { viewer?.openParentFolder() }
    @objc private func previousItem() { viewer?.previousItem() }
    @objc private func nextItem() { viewer?.nextItem() }
    @objc private func toggleMetadata() { viewer?.toggleSidebar() }
    @objc private func toggleGallery() { viewer?.toggleGallery() }
}
