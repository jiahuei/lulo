import AVFoundation
import AVKit
import AppKit
import LuloImaging

@MainActor
final class MovieView: AVPlayerView {
    var navigate: ((Int) -> Void)?
    private var access: FileAccess?
    private var statusObservation: NSKeyValueObservation?
    private var failureObserver: NSObjectProtocol?

    func prepare(
        at url: URL, access: FileAccess, ready: @escaping @MainActor () -> Void,
        failed: @escaping @MainActor () -> Void
    ) {
        guard let asset = try? MovieLoader.asset(at: url) else {
            failed()
            return
        }
        self.access = access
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
        access = nil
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
