import AVFoundation

@MainActor
final class MusicCrossfade {
    struct Prepared {
        let id: String
        let player: AVPlayer
        let resolution: StreamResolution?
        let segments: [SponsorBlockSegment]
    }

    private var preparation: Task<Void, Never>?
    private var candidate: Prepared?
    private var targetID: String?
    private weak var source: AVPlayer?
    private var observer: Any?
    private var started = false
    private var sourceStatus: NSKeyValueObservation?

    func update(source: AVPlayer, next: VideoItem, remaining: Double, seconds: Double) {
        guard remaining > 0, remaining <= seconds + 10 else { return }
        if targetID != next.id {
            cancel()
            targetID = next.id
            self.source = source
            preparation = Task { [weak self] in
                let store = LocalStore.shared
                let item: AVPlayerItem
                let resolution: StreamResolution?
                let segments: [SponsorBlockSegment]
                if let file = store.download(for: next.id), file.isAudioOnly {
                    item = AVPlayerItem(url: store.localURL(for: file))
                    resolution = nil
                    segments = file.sponsorSegments
                } else {
                    guard store.download(for: next.id) == nil,
                          let result = try? await InnerTubeService.shared.resolveStreams(
                            videoId: next.id, preferHLS: store.settings.preferHLS
                          ), !Task.isCancelled, !result.isLive,
                          let option = result.audioOptions.first, let url = option.parsedURL else { return }
                    resolution = result
                    item = AVPlayerItem(asset: AVURLAsset(url: url, options: [
                        "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": option.userAgent]
                    ]))
                    segments = []
                }
                guard !Task.isCancelled, let self, self.targetID == next.id else { return }
                let incoming = AVPlayer(playerItem: item)
                incoming.volume = 0
                item.preferredForwardBufferDuration = seconds + 2
                self.candidate = Prepared(id: next.id, player: incoming, resolution: resolution, segments: segments)
            }
        }
        guard !started, remaining <= seconds, remaining > 0.5,
              let incoming = candidate?.player, let item = incoming.currentItem,
              item.status == .readyToPlay, item.duration.seconds > seconds * 2,
              source.timeControlStatus == .playing,
              item.isPlaybackLikelyToKeepUp || (item.asset as? AVURLAsset)?.url.isFileURL == true
        else { return }
        started = true
        sourceStatus = source.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, observed === self.source,
                      observed.timeControlStatus != .playing,
                      let duration = observed.currentItem?.duration.seconds,
                      duration - observed.currentTime().seconds > 0.2 else { return }
                self.cancel()
            }
        }
        incoming.play()
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        observer = source.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let source = self.source, let incoming = self.candidate?.player else { return }
                guard incoming.timeControlStatus == .playing else {
                    source.volume = 1
                    incoming.volume = 0
                    return
                }
                let elapsed = incoming.currentTime().seconds
                guard elapsed.isFinite else { return }
                // Ease both ends of the equal-power curve to avoid abrupt level changes.
                let progress = min(1, max(0, elapsed / remaining))
                let angle = progress * progress * (3 - 2 * progress) * .pi / 2
                source.volume = Float(cos(angle))
                incoming.volume = Float(sin(angle))
            }
        }
    }

    func take(id: String) -> Prepared? {
        guard started, let candidate, candidate.id == id,
              candidate.player.timeControlStatus == .playing else { return nil }
        self.candidate = nil
        cancel()
        candidate.player.volume = 1
        return candidate
    }

    func cancel() {
        sourceStatus?.invalidate()
        sourceStatus = nil
        preparation?.cancel()
        preparation = nil
        if let observer { source?.removeTimeObserver(observer) }
        observer = nil
        source?.volume = 1
        source = nil
        candidate?.player.pause()
        candidate = nil
        started = false
        targetID = nil
    }
}
