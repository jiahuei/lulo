import AVFoundation
import AVKit
import AppKit
import LuloImaging

@MainActor
final class MovieView: AVPlayerView {
    var navigate: ((Int) -> Void)?
    private var source: (url: URL, stamp: FileStamp?, access: FileAccess)?
    private var statusObservation: NSKeyValueObservation?
    private var failureObserver: NSObjectProtocol?
    private var arrowMonitor: Any?

    override init(frame: NSRect) {
        super.init(frame: frame)
        controlsStyle = .floating
        videoGravity = .resizeAspect
        showsSharingServiceButton = false
        allowsPictureInPicturePlayback = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isActive: Bool { player != nil }

    func pausePlayback() { player?.pause() }

    func isUnchanged(at url: URL?) async -> Bool {
        guard let source, source.url == url, let stamp = source.stamp else { return false }
        let current = await FileStamp.read(at: source.url, access: source.access)
        return stamp == current
    }

    func prepare(
        at url: URL, access: FileAccess, ready: @escaping @MainActor () -> Void,
        failed: @escaping @MainActor () -> Void
    ) async {
        let stamp = await FileStamp.read(at: url, access: access)
        guard !Task.isCancelled else { return }
        guard let asset = try? MovieLoader.asset(at: url) else {
            failed()
            return
        }
        source = (url, stamp, access)
        let item = AVPlayerItem(asset: asset)
        // Both notifications can arrive after navigation, even for a previous open of the same URL.
        let update = { @MainActor [weak self, weak item] (playbackFailed: Bool) in
            guard let item, self?.player?.currentItem === item else { return }
            if playbackFailed || item.status == .failed {
                failed()
            } else if item.status == .readyToPlay {
                if item.tracks.contains(where: { $0.assetTrack?.mediaType == .video }) {
                    ready()
                } else {
                    failed()
                }
            }
        }
        statusObservation = item.observe(\.status, options: [.new]) { _, _ in
            Task { @MainActor in update(false) }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { _ in
            Task { @MainActor in update(true) }
        }
        player = AVPlayer(playerItem: item)
        setAccessibilityLabel(url.lastPathComponent)
    }

    func stop() {
        statusObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        source = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let arrowMonitor { NSEvent.removeMonitor(arrowMonitor) }
        arrowMonitor = nil
        guard newWindow != nil else { return }

        // A focused AVKit control can step frames before keyDown reaches MovieView.
        // Handle plain arrows before dispatch and leave other shortcuts to the player.
        arrowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let delta = event.horizontalArrowDelta,
                event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
                let self, let window = event.window, self.hasPlaybackFocus(in: window), let navigate = self.navigate
            else { return event }
            navigate(delta)
            return nil
        }
    }

    private func hasPlaybackFocus(in window: NSWindow) -> Bool {
        guard window === self.window, window.isKeyWindow, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor
        else { return false }
        // AppKit makes the window first responder if the player declines focus.
        let focus = window.firstResponder
        return focus === self || focus === window || (focus as? NSView)?.isDescendant(of: self) == true
    }
}
