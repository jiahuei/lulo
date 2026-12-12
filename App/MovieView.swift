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

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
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
        isHidden = true
    }

    override func keyDown(with event: NSEvent) {
        // Keep folder navigation consistent with the image canvas. AVKit handles Space and scrubbing.
        switch event.keyCode {
        case 123: navigate?(-1)
        case 124: navigate?(1)
        default: super.keyDown(with: event)
        }
    }
}
