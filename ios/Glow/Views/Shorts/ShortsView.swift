import SwiftUI
import AVFoundation
import AVKit
import UIKit
import Combine

/// Unified feed + playback controller owned by `RootTabView` so Shorts ALWAYS load and play
/// the instant the user selects the Shorts tab or opens a Short — even if SwiftUI skips
/// `onAppear` / `.task` inside iOS 26+ `TabView`.
@MainActor
final class ShortsFeedController: ObservableObject {
    let player = AVPlayer()

    // Feed state
    @Published var shorts: [VideoItem] = []
    @Published var activeShortID: String?
    @Published var isFeedLoading = false
    @Published var isLoadingMore = false
    @Published var feedErrorMessage: String?
    @Published var pageIndex = 0
    @Published var lastTrace: String = "init"

    // Playback state
    @Published var isPlaying = false
    @Published var isVideoLoading = false
    @Published var isVideoReady = false
    @Published var isMuted = false
    @Published var isPiPActive = false
    @Published var isImmersiveFullscreen = false
    @Published var activeQualityCap: VideoQualityCap = LocalStore.shared.settings.preferredQuality
    @Published var activeID: String?
    @Published var activeStreamKey: String = ""
    @Published var streamDebugInfo: String?
    @Published var playbackErrorMessage: String?

    @Published private(set) var isTabActive: Bool = false

    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var loadToken = UUID()
    private var candidateQueue: [StreamOption] = []
    private var candidateIndex: Int = 0
    private weak var displayedItem: AVPlayerItem?
    private var videoCheckTask: Task<Void, Never>?
    private var startupDeadline: Task<Void, Never>?
    private var feedDeadline: Task<Void, Never>?
    private var feedTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let endedItem = notification.object as? AVPlayerItem else { return }
            MainActor.assumeIsolated {
                guard let self, endedItem === self.player.currentItem else { return }
                self.recordShortOutcome(looped: true)
                self.player.seek(to: .zero)
                self.player.play()
            }
        }
    }

    deinit {
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    // MARK: - Tab Lifecycle (called synchronously by RootTabView)

    func activateTab(player mainPlayer: GlowPlayerManager, store: LocalStore, neuro: GlowNeuroEngine) {
        if consumePendingShort(mainPlayer: mainPlayer, store: store, neuro: neuro) {
            isTabActive = true
            isImmersiveFullscreen = false
            lastTrace = "pending"
            return
        }

        if shorts.isEmpty && !store.isIncognito && mainPlayer.cachedHomeShorts.isEmpty,
           let cached = HomeFeedCache.shared.feed(for: .home) {
            let saved = cached.shorts.filter {
                $0.id.count == 11 && !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            if !saved.isEmpty { mainPlayer.cachedHomeShorts = saved }
        }
        if isTabActive && shorts.isEmpty && !mainPlayer.cachedHomeShorts.isEmpty {
            feedTask?.cancel()
            isFeedLoading = false
        } else if isTabActive {
            if shorts.isEmpty {
                if !isFeedLoading {
                    startInitialLoad(mainPlayer: mainPlayer, store: store, neuro: neuro)
                }
                return
            }
            if let active = shorts.first(where: { $0.id == activeShortID }) ?? shorts.first {
                if activeID == active.id && (isVideoLoading || (self.player.currentItem != nil && playbackErrorMessage == nil)) {
                    if !isVideoLoading && !isPlaying {
                        resumeIfReady()
                    }
                    return
                }
            }
        }

        isTabActive = true

        if shorts.isEmpty {
            if !mainPlayer.cachedHomeShorts.isEmpty {
                shorts = mainPlayer.cachedHomeShorts
                activeShortID = shorts.first?.id
                feedErrorMessage = nil
                lastTrace = "seed"
                if let first = shorts.first {
                    pauseMainPlayer(mainPlayer)
                    activateShort(first)
                }
                if shorts.count < 8 {
                    startLoadMore(store: store, neuro: neuro)
                }
                return
            }
            lastTrace = "load"
            startInitialLoad(mainPlayer: mainPlayer, store: store, neuro: neuro)
            return
        }

        lastTrace = "resume"
        pauseMainPlayer(mainPlayer)
        if let active = shorts.first(where: { $0.id == activeShortID }) ?? shorts.first {
            activeShortID = active.id
            if activeID == active.id && (isVideoLoading || (self.player.currentItem != nil && playbackErrorMessage == nil)) {
                if !isVideoLoading {
                    resumeIfReady()
                }
            } else {
                activateShort(active)
            }
        }
    }

    @discardableResult
    func consumePendingShort(mainPlayer: GlowPlayerManager, store: LocalStore, neuro: GlowNeuroEngine) -> Bool {
        guard let targetID = mainPlayer.pendingShortID else { return false }
        let incoming = mainPlayer.pendingShortQueue
        mainPlayer.pendingShortID = nil
        mainPlayer.pendingShortQueue = []

        var seen = Set<String>()
        var merged: [VideoItem] = []
        for item in incoming where seen.insert(item.id).inserted {
            merged.append(item)
        }
        for existing in shorts where seen.insert(existing.id).inserted {
            merged.append(existing)
        }
        feedTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false
        shorts = merged
        activeShortID = targetID
        feedErrorMessage = nil
        isFeedLoading = false

        if let match = shorts.first(where: { $0.id == targetID }) {
            pauseMainPlayer(mainPlayer)
            activateShort(match)
        }
        if shorts.count < 8 {
            startLoadMore(store: store, neuro: neuro)
        }
        return true
    }

    private func beginFeedRequest() {
        isFeedLoading = true
        feedDeadline?.cancel()
        feedDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            guard let self, self.isFeedLoading else { return }
            self.feedTask?.cancel()
            self.isFeedLoading = false
            if self.shorts.isEmpty { self.feedErrorMessage = "Shorts didn't respond. Tap Retry to reconnect." }
        }
    }

    func startInitialLoad(mainPlayer: GlowPlayerManager, store: LocalStore, neuro: GlowNeuroEngine) {
        guard !isFeedLoading else { return }
        feedTask?.cancel()
        beginFeedRequest()
        feedErrorMessage = nil
        lastTrace = "fetching"

        feedTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isFeedLoading = false } }

            // Start playback from the first usable search response. Channel fan-out and
            // personalized ranking belong to subsequent pages, not the first frame.
            let topic = store.isIncognito || !store.settings.neuroEnabled ? nil :
                neuro.state.adaptive?.reels.filter { !$0.key.hasPrefix("#") && $0.value > 0.5 }
                    .max { $0.value < $1.value }?.key
            let query = topic.map { "\($0) #shorts" } ?? "trending shorts"
            let batch = (try? await InnerTubeService.shared.fetchShortsFeed(query: query, rotatePool: true)) ?? []
            let fetched = batch.filter {
                store.isIncognito || !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            guard !Task.isCancelled else { return }

            guard !fetched.isEmpty else {
                if self.shorts.isEmpty {
                    self.feedErrorMessage = "No Shorts returned right now."
                    self.lastTrace = "empty"
                }
                return
            }
            self.shorts = fetched
            self.isFeedLoading = false
            self.feedDeadline?.cancel()
            self.pageIndex = 1
            self.lastTrace = "ok"
            if let first = fetched.first {
                self.activeShortID = first.id
                self.pauseMainPlayer(mainPlayer)
                self.activateShort(first)
                if fetched.count < 5 { self.startLoadMore(store: store, neuro: neuro) }
            }
        }
    }

    func refresh(mainPlayer: GlowPlayerManager, store: LocalStore, neuro: GlowNeuroEngine) {
        guard !isFeedLoading else { return }
        feedTask?.cancel()
        beginFeedRequest()
        feedErrorMessage = nil
        lastTrace = "refresh"

        let previousIDs = Set(shorts.map(\.id))
        let page = pageIndex
        pageIndex += 1

        feedTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isFeedLoading = false } }

            let ordered = await GlowFeedEngine.shared.fetchPersonalizedShorts(
                store: store,
                neuro: neuro,
                pageIndex: page,
                excludeIDs: previousIDs,
                limit: 20
            )
            guard !Task.isCancelled else { return }

            guard !ordered.isEmpty else {
                if self.shorts.isEmpty {
                    self.feedErrorMessage = "No Shorts returned right now."
                    self.lastTrace = "empty"
                }
                return
            }
            self.shorts = ordered
            self.lastTrace = "ok"
            if let first = ordered.first {
                self.activeShortID = first.id
                self.pauseMainPlayer(mainPlayer)
                self.activateShort(first)
            }
        }
    }

    func startLoadMore(store: LocalStore, neuro: GlowNeuroEngine) {
        guard !isFeedLoading, !isLoadingMore else { return }
        loadMoreTask?.cancel()
        isLoadingMore = true
        let page = pageIndex
        pageIndex += 1
        let existing = Set(shorts.map(\.id))

        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isLoadingMore = false } }
            let more = await GlowFeedEngine.shared.fetchPersonalizedShorts(
                store: store,
                neuro: neuro,
                pageIndex: page,
                excludeIDs: existing,
                limit: 16
            )
            guard !Task.isCancelled else { return }
            let currentIDs = Set(self.shorts.map(\.id))
            let fresh = more.filter { !currentIDs.contains($0.id) }
            self.shorts.append(contentsOf: fresh)
        }
    }

    private func recordShortOutcome(looped: Bool = false) {
        guard isVideoReady, let item = player.currentItem,
              let short = shorts.first(where: { $0.id == activeID }) else { return }
        let seconds = item.currentTime().seconds
        let length = item.duration.seconds
        guard seconds.isFinite, length.isFinite, length > 0 else { return }
        let ratio = seconds / length
        let reward: Double = looped ? 1.2 : ratio >= 0.8 ? 0.8 : seconds < 2 && ratio < 0.25 ? -0.6 : 0
        if reward != 0 { GlowNeuroEngine.shared.learnShort(short, reward: reward) }
    }

    func selectShort(id: String, mainPlayer: GlowPlayerManager, store: LocalStore, neuro: GlowNeuroEngine) {
        if activeID != id { recordShortOutcome() }
        activeShortID = id
        guard let match = shorts.first(where: { $0.id == id }) else { return }
        pauseMainPlayer(mainPlayer)
        activateShort(match)
        if let idx = shorts.firstIndex(where: { $0.id == id }), idx >= shorts.count - 3 {
            startLoadMore(store: store, neuro: neuro)
        }
    }

    func dismissAndAdvance(from shortID: String) {
        guard let idx = shorts.firstIndex(where: { $0.id == shortID }) else { return }
        let nextID: String?
        if idx + 1 < shorts.count {
            nextID = shorts[idx + 1].id
        } else if idx > 0 {
            nextID = shorts[idx - 1].id
        } else {
            nextID = nil
        }
        shorts.remove(at: idx)
        activeShortID = nextID
        if let nextID, let match = shorts.first(where: { $0.id == nextID }) {
            activateShort(match)
        } else {
            pause()
        }
    }

    // MARK: - Playback

    // Adapted from Flow Android Client, ShortsReelRetry.kt (github.com/Flow-Tube/Flow).
    private var reloadCount = 0
    private var failedClients = Set<String>()
    private var resolveTask: Task<Void, Never>?
    private var failureObserver: NSObjectProtocol?

    func activateShort(_ short: VideoItem, retry: Bool = false, automatic: Bool = false) {
        if !retry && activeID == short.id && (isVideoLoading || (player.currentItem != nil && playbackErrorMessage == nil)) {
            if !isVideoLoading {
                player.isMuted = !isVideoReady || isMuted
                player.play()
                isPlaying = true
            }
            return
        }

        let token = UUID()
        loadToken = token
        activeID = short.id
        isVideoLoading = true
        isVideoReady = false
        playbackErrorMessage = nil
        streamDebugInfo = nil
        if !automatic {
            startupDeadline?.cancel()
            startupDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                guard let self, self.activeID == short.id, self.isVideoLoading, !self.isVideoReady else { return }
                self.recoverShort(token: self.loadToken, exhausted: true)
            }
            reloadCount = 0
            failedClients.removeAll()
        }
        let exclusions = failedClients
        let alternate = reloadCount == 1
        resolveTask?.cancel()
        candidateQueue = []
        candidateIndex = 0
        videoCheckTask?.cancel()
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)

        videoCheckTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.recoverShort(token: token)
        }
        resolveTask = Task { [weak self] in
            guard let self, self.loadToken == token else { return }
            if retry { await InnerTubeService.shared.forgetShortStream(short.id) }
            guard !Task.isCancelled, self.loadToken == token else { return }
            do {
                let res = try await InnerTubeService.shared.resolveStreams(
                    videoId: short.id,
                    preferHLS: !alternate,
                    bypassCache: retry,
                    excludingClients: alternate ? exclusions : []
                )
                guard self.loadToken == token else { return }

                // Hydrate missing Short metadata (channel name, channel ID, title, views) from /player response!
                if let idx = self.shorts.firstIndex(where: { $0.id == short.id }) {
                    var updated = self.shorts[idx]
                    var changed = false
                    if !res.channelName.isEmpty && updated.channelName != res.channelName {
                        updated.channelName = res.channelName
                        changed = true
                    }
                    if !res.channelId.isEmpty && updated.channelId != res.channelId {
                        updated.channelId = res.channelId
                        changed = true
                    }
                    if (updated.title.isEmpty || updated.title == "Short") && !res.title.isEmpty {
                        updated.title = res.title
                        changed = true
                    }
                    if updated.viewCountText.isEmpty && res.viewCount > 0 {
                        updated.viewCount = res.viewCount
                        updated.viewCountText = "\(GlowFormat.compactCount(res.viewCount)) views"
                        changed = true
                    }
                    if changed {
                        self.shorts[idx] = updated
                    }
                }

                let preference = LocalStore.shared.settings.preferredQuality
                let cap: VideoQualityCap = preference == .audioOnly ? .auto : preference
                if self.activeQualityCap != cap { self.activeQualityCap = cap }
                var urls = Set<String>()
                let videoOnlyOptions = res.videoOptions.filter {
                    !$0.isAudioOnly && $0.isFreshMediaURL && urls.insert($0.url).inserted
                }
                self.candidateQueue = videoOnlyOptions
                self.candidateIndex = 0

                self.tryCandidate(at: 0, token: token)
            } catch {
                guard !Task.isCancelled else { return }
                self.recoverShort(token: token)
            }
        }
    }

    private func recoverShort(token: UUID, exhausted: Bool = false) {
        guard token == loadToken, let short = shorts.first(where: { $0.id == activeID }) else { return }
        loadToken = UUID()
        resolveTask?.cancel()
        videoCheckTask?.cancel()
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isVideoReady = false
        if !exhausted && reloadCount < 2 {
            reloadCount += 1
            activateShort(short, retry: true, automatic: true)
        } else {
            isVideoLoading = false
            playbackErrorMessage = "This Short couldn't play. Retry or swipe to the next one."
        }
    }

    private func prefetchUpcomingShorts(after shortID: String) {
        guard let idx = shorts.firstIndex(where: { $0.id == shortID }) else { return }
        let upcoming = shorts.dropFirst(idx + 1).prefix(2).map(\.id)
        guard !upcoming.isEmpty else { return }
        let ids = Array(upcoming)
        Task.detached(priority: .utility) {
            await InnerTubeService.shared.prefetchShortStreams(ids)
        }
    }


    private func tryCandidate(at index: Int, token: UUID) {
        guard loadToken == token else { return }
        guard index < candidateQueue.count else {
            recoverShort(token: token)
            return
        }
        candidateIndex = index
        let option = candidateQueue[index]
        failedClients.insert(option.clientName)
        guard let url = option.parsedURL else {
            tryCandidate(at: index + 1, token: token)
            return
        }
        start(option: option, url: url, token: token)
    }

    private func start(option: StreamOption, url: URL, token: UUID) {
        clearItemObservers()
        videoCheckTask?.cancel()
        isVideoReady = false
        activeStreamKey = "\(option.clientName)-\(option.isHLS ? "HLS" : "MP4")-\(candidateIndex)"

        let options: [String: Any] = [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": option.userAgent],
            AVURLAssetAllowsExpensiveNetworkAccessKey: true,
            AVURLAssetAllowsConstrainedNetworkAccessKey: true
        ]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        // Use system-optimal buffering (0) and uncapped peak bitrate on Auto so HLS selects
        // crisp full-resolution vertical video (1080p+) instead of locking onto a low ABR rung.
        item.preferredForwardBufferDuration = 0
        applyQualityCap(activeQualityCap, to: item)

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self, self.loadToken == token else { return }
                if p.timeControlStatus == .playing {
                    self.isPlaying = true
                }
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.loadToken == token else { return }
                guard self.player.currentItem === observed else { return }
                if observed.status == .readyToPlay {
                    self.playbackErrorMessage = nil
                    if self.displayedItem === observed { self.markVideoReady(observed) }
                    if !self.isVideoReady { self.isVideoLoading = true }
                    // Prefer creator's Original audio track over auto-dubbed/translated tracks on HLS Shorts.
                    if option.isHLS,
                       let group = try? await observed.asset.loadMediaSelectionGroup(for: .audible),
                       let originalOpt = group.options.first(where: { $0.displayName.lowercased().contains("original") }) {
                        if observed.currentMediaSelection.selectedMediaOption(in: group) != originalOpt {
                            observed.select(originalOpt, in: group)
                        }
                    }

                } else if observed.status == .failed {
                    self.tryCandidate(at: self.candidateIndex + 1, token: token)
                }
            }
        }

        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.player.currentItem === item else { return }
                self.recoverShort(token: token)
            }
        }
        player.isMuted = true
        player.replaceCurrentItem(with: item)
        player.play()
        videoCheckTask = Task { [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, let item, self.loadToken == token, self.player.currentItem === item,
                  !self.isVideoReady else { return }
            self.tryCandidate(at: self.candidateIndex + 1, token: token)
        }
    }

    func markVideoReady(_ item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        displayedItem = item
        guard item.status == .readyToPlay else { return }
        if !isVideoReady {
            videoCheckTask?.cancel()
            startupDeadline?.cancel()
            isVideoReady = true
            player.isMuted = isMuted
            if let activeID { prefetchUpcomingShorts(after: activeID) }
            isVideoLoading = false
            streamDebugInfo = nil
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func setQualityCap(_ cap: VideoQualityCap) {
        activeQualityCap = cap
        LocalStore.shared.settings.preferredQuality = cap
        LocalStore.shared.save()
        if let item = player.currentItem {
            applyQualityCap(cap, to: item)
        }
    }

    private func applyQualityCap(_ cap: VideoQualityCap, to item: AVPlayerItem) {
        if #available(iOS 15.0, *) {
            // Never start HLS Shorts on the lowest/first playlist rung (e.g. 240p/360p).
            item.startsOnFirstEligibleVariant = false
        }
        if cap == .auto || cap == .audioOnly {
            // 0 = uncapped native ABR across both Wi-Fi and 5G/cellular.
            item.preferredMaximumResolution = .zero
            item.preferredMaximumResolutionForExpensiveNetworks = .zero
            item.preferredPeakBitRate = 0
            item.preferredPeakBitRateForExpensiveNetworks = 0
        } else {
            let maxEdge = max(cap.maxResolution.width, cap.maxResolution.height)
            let squareBound = CGSize(width: maxEdge, height: maxEdge)
            item.preferredMaximumResolution = squareBound
            item.preferredMaximumResolutionForExpensiveNetworks = squareBound
            item.preferredPeakBitRate = cap.peakBitRate
            item.preferredPeakBitRateForExpensiveNetworks = cap.peakBitRate
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = !isVideoReady || isMuted
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    /// Fully stops playback and invalidates any in-flight stream resolution so closed Shorts
    /// can never start playing audio later in the background.
    func stop() {
        guard isTabActive || activeID != nil || player.currentItem != nil || isPlaying || isVideoLoading || isVideoReady || isImmersiveFullscreen else {
            return
        }
        recordShortOutcome()
        isTabActive = false
        startupDeadline?.cancel()
        feedDeadline?.cancel()
        feedTask?.cancel()
        isFeedLoading = false
        loadToken = UUID()
        resolveTask?.cancel()
        videoCheckTask?.cancel()
        videoCheckTask = nil
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeID = nil
        isPlaying = false
        isVideoLoading = false
        isVideoReady = false
        isImmersiveFullscreen = false
    }

    func resumeIfReady() {
        guard player.currentItem != nil, playbackErrorMessage == nil else { return }
        player.isMuted = !isVideoReady || isMuted
        player.play()
        isPlaying = true
    }

    private func pauseMainPlayer(_ mainPlayer: GlowPlayerManager) {
        mainPlayer.player.pause()
        mainPlayer.isPlaying = false
    }

    private func clearItemObservers() {
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        displayedItem = nil
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
    }
}

private struct ShortsOriginPreview: UIViewRepresentable {
    let snapshot: UIView

    func makeUIView(context: Context) -> SnapshotHostView {
        let container = SnapshotHostView()
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        return container
    }

    func updateUIView(_ container: SnapshotHostView, context: Context) {
        if snapshot.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            container.addSubview(snapshot)
        }
        snapshot.frame = container.bounds
    }

    final class SnapshotHostView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            for subview in subviews where subview.frame != bounds {
                subview.frame = bounds
            }
        }
    }
}

struct ShortsView: View {
    @ObservedObject var controller: ShortsFeedController
    var isTabSelected: Bool = true
    var originPreview: UIView? = nil
    var openingSourceFrame: CGRect? = nil
    var openedShortID: String? = nil
    var openingToken: UUID = UUID()
    var returnTabLabel: String = "Home"
    var isOverlayMode: Bool = false
    var onDismissOverlay: (() -> Void)? = nil

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @Environment(\.scenePhase) private var scenePhase

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isTouchDown: Bool = false

    @State private var verticalDragOffset: CGFloat = 0
    @State private var isPaging = false
    @State private var togglePiP: Bool = false

    @State private var transitionProgress: CGFloat = 1.0
    @State private var lastHandledOpeningToken: UUID? = nil
    @State private var isClosingToOrigin: Bool = false
    @State private var isSlidingOutFromDrag: Bool = false
    @State private var closeTask: Task<Void, Never>? = nil

    @State private var isBackGestureActive: Bool = false
    @State private var backDragTranslation: CGSize = .zero
    @State private var backDragProgress: CGFloat = 0
    @State private var didCrossBackThreshold: Bool = false

    var body: some View {
        GeometryReader { geo in
            // Keep the entire pager inside the actual tab viewport, including during rotation.
            let pageSize = geo.size
            let containerGlobal = geo.frame(in: .global)
            let topInset = geo.safeAreaInsets.top
            let bottomInset = geo.safeAreaInsets.bottom
            let openT = max(0, min(1, transitionProgress))

            let activeSourceFrame: CGRect? = isClosingToOrigin
                ? (controller.activeShortID == openedShortID ? openingSourceFrame : nil)
                : openingSourceFrame
            let validSource: CGRect? = {
                guard !isSlidingOutFromDrag,
                      let f = activeSourceFrame, f.width > 10, f.height > 10 else { return nil }
                return f
            }()

            let uniformOpenScale: CGFloat = {
                if let source = validSource {
                    let s = max(0.18, min(1.0, max(source.width / pageSize.width, source.height / pageSize.height)))
                    return s + (1.0 - s) * openT
                }
                return 1.0
            }()
            let openOffsetX: CGFloat = {
                if let source = validSource {
                    return (source.midX - containerGlobal.midX) * (1.0 - openT)
                }
                return isClosingToOrigin && !isSlidingOutFromDrag ? (pageSize.width * 0.42 * (1.0 - openT)) : 0
            }()
            let openOffsetY: CGFloat = {
                if let source = validSource {
                    return (source.midY - containerGlobal.midY) * (1.0 - openT)
                }
                return 0
            }()
            let openCornerRadius: CGFloat = validSource != nil ? (12.0 * (1.0 - openT)) : (isClosingToOrigin ? 24.0 * (1.0 - openT) : 0)
            let openOpacity: Double = {
                if isSlidingOutFromDrag {
                    return Double(max(0, 1.0 - backDragProgress * 0.92))
                }
                if validSource != nil {
                    return isClosingToOrigin ? Double(0.12 + 0.88 * openT) : Double(0.72 + 0.28 * openT)
                }
                return Double(openT)
            }()

            let dragScale = 1.0 - backDragProgress * 0.16
            let finalScale = uniformOpenScale * dragScale
            let finalOffsetX = openOffsetX + (isSlidingOutFromDrag ? backDragTranslation.width : backDragTranslation.width * 0.58)
            let finalOffsetY = openOffsetY + backDragTranslation.height * 0.25
            let finalCornerRadius = max(openCornerRadius, backDragProgress * 28.0)

            ZStack(alignment: .leading) {
                if let originPreview {
                    ShortsOriginPreview(snapshot: originPreview)
                        .frame(width: pageSize.width, height: pageSize.height)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                    Color.black
                        .opacity(isSlidingOutFromDrag ? Double(max(0, 1.0 - backDragProgress)) : Double(openT) * (1 - Double(backDragProgress) * 0.85))
                        .allowsHitTesting(false)
                }

                if (isBackGestureActive || backDragProgress > 0.02) && !isClosingToOrigin {
                    predictiveBackIndicator
                }

                shortsCardStage(
                    pageSize: pageSize,
                    topInset: topInset,
                    bottomInset: bottomInset
                )
                .clipShape(RoundedRectangle(cornerRadius: finalCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: finalCornerRadius, style: .continuous)
                        .stroke(Color.white.opacity(isBackGestureActive ? 0.22 : 0.0), lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .shadow(color: Color.black.opacity(isBackGestureActive ? 0.45 : 0.0), radius: 18, x: 0, y: 8)
                .scaleEffect(finalScale)
                .offset(x: finalOffsetX, y: finalOffsetY)
                .opacity(openOpacity)
            }
            .frame(width: pageSize.width, height: pageSize.height)
            .contentShape(Rectangle())
            .gesture(PlayerBackPan { dx in
                guard !isClosingToOrigin, !isPaging else { return }
                isBackGestureActive = true
                backDragTranslation = CGSize(width: dx, height: 0)
                backDragProgress = min(1, dx / max(1, pageSize.width * 0.5))
                didCrossBackThreshold = dx > pageSize.width * 0.26
            } ended: { commit in
                guard isBackGestureActive else { return }
                if !commit {
                    cancelBackGesture()
                } else if isOverlayMode {
                    resetTransitionState()
                    onDismissOverlay?()
                } else {
                    commitBackToOrigin(pageSize: pageSize, fromDrag: true)
                }
            })
            .simultaneousGesture(
                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .updating($isTouchDown) { _, state, _ in state = true }
                    .onChanged { value in
                        guard !isClosingToOrigin, !isBackGestureActive, !controller.shorts.isEmpty,
                              isPaging || abs(value.translation.height) > abs(value.translation.width) * 1.15 else { return }
                        isPaging = true
                        let current = controller.shorts.firstIndex(where: { $0.id == controller.activeShortID }) ?? 0
                        let dy = value.translation.height
                        let atBoundary = (current == 0 && dy > 0) || (current == controller.shorts.count - 1 && dy < 0)
                        verticalDragOffset = min(pageSize.height, max(-pageSize.height, dy)) * (atBoundary ? 0.18 : 1.0)
                    }
                    .onEnded { value in
                        guard isPaging else { return }
                        isPaging = false
                        guard !isClosingToOrigin else {
                            verticalDragOffset = 0
                            return
                        }
                        let current = controller.shorts.firstIndex(where: { $0.id == controller.activeShortID }) ?? 0
                        let predicted = value.predictedEndTranslation.height
                        var target = current
                        if predicted < -pageSize.height * 0.22 { target += 1 }
                        if predicted > pageSize.height * 0.22 { target -= 1 }
                        if target != current, controller.shorts.indices.contains(target) {
                            let delta = CGFloat(target - current) * pageSize.height
                            verticalDragOffset += delta
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            controller.selectShort(
                                id: controller.shorts[target].id,
                                mainPlayer: player,
                                store: store,
                                neuro: neuro
                            )
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0)) {
                                verticalDragOffset = 0
                            }
                        } else {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) {
                                verticalDragOffset = 0
                            }
                        }
                    }
            )
            .onChange(of: isTouchDown) { _, active in
                if !active && isPaging && !isClosingToOrigin {
                    isPaging = false
                    if verticalDragOffset != 0 {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) {
                            verticalDragOffset = 0
                        }
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
            .onAppear {
                if isTabSelected {
                    if isOverlayMode || !controller.isTabActive {
                        controller.activateTab(player: player, store: store, neuro: neuro)
                    }
                    triggerOpeningAnimation()
                }
            }
            .onChange(of: isTabSelected, initial: true) { _, selected in
                if selected {
                    if isOverlayMode || !controller.isTabActive {
                        controller.activateTab(player: player, store: store, neuro: neuro)
                    }
                    triggerOpeningAnimation()
                } else {
                    resetTransitionState()
                    if !controller.isPiPActive {
                        controller.stop()
                    }
                }
            }
            .onChange(of: player.cachedHomeShorts.first?.id) { _, id in
                guard id != nil, isTabSelected, controller.shorts.isEmpty else { return }
                controller.activateTab(player: player, store: store, neuro: neuro)
            }
            .onChange(of: openingToken) { _, _ in
                if isTabSelected {
                    triggerOpeningAnimation()
                }
            }
            .onChange(of: store.profileRevision) { _, _ in
                if isTabSelected {
                    controller.refresh(mainPlayer: player, store: store, neuro: neuro)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                // Keep playback alive on .inactive / .background when Auto-PiP is enabled so iOS
                // can launch the vertical 9:16 Picture-in-Picture window smoothly on app exit!
                if newPhase == .background && !store.settings.autoPiPEnabled && !controller.isPiPActive {
                    controller.pause()
                }
            }
            .onDisappear {
                resetTransitionState()
                if !isOverlayMode && !controller.isPiPActive && !isTabSelected {
                    controller.stop()
                }
            }
    }

    private var predictiveBackIndicator: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.backward")
                .font(.system(size: didCrossBackThreshold ? 16 : 14, weight: .bold))
            if backDragProgress > 0.12 {
                Text(returnTabLabel)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(didCrossBackThreshold ? Color.black : Color.white)
        .padding(.horizontal, didCrossBackThreshold ? 14 : 11)
        .padding(.vertical, 10)
        .background(
            didCrossBackThreshold ? Color.white : Color.black.opacity(0.68),
            in: Capsule()
        )
        .scaleEffect(didCrossBackThreshold ? 1.0 : (0.82 + backDragProgress * 0.18))
        .opacity(min(1.0, Double(backDragProgress) * 2.2))
        .padding(.leading, 16)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: didCrossBackThreshold)
        .allowsHitTesting(false)
    }

    private func shortsCardStage(pageSize: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Color.black

            if controller.isFeedLoading && controller.shorts.isEmpty {
                ProgressView("Loading Shorts…")
                    .tint(.white)
                    .foregroundStyle(.white)
                    .frame(width: pageSize.width, height: pageSize.height)
            } else if let errorMessage = controller.feedErrorMessage, controller.shorts.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't Load Shorts", systemImage: "play.square.stack")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") {
                        controller.startInitialLoad(mainPlayer: player, store: store, neuro: neuro)
                    }
                    .glowGlassProminentButtonStyle()
                }
                .foregroundStyle(.white)
                .frame(width: pageSize.width, height: pageSize.height)
            } else if controller.shorts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "play.square.stack")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("No Shorts loaded yet")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("Load Shorts") {
                        controller.startInitialLoad(mainPlayer: player, store: store, neuro: neuro)
                    }
                    .glowGlassProminentButtonStyle()
                }
                .frame(width: pageSize.width, height: pageSize.height)
            } else {
                pager(pageSize: pageSize, topInset: topInset, bottomInset: bottomInset)
            }

            // Pinned top header aligned safely below status bar / Dynamic Island
            if !controller.isImmersiveFullscreen {
                HStack(spacing: 10) {
                    Button {
                        if isOverlayMode {
                            onDismissOverlay?()
                        } else {
                            commitBackToOrigin(pageSize: pageSize)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .background(Color.black.opacity(0.45), in: Circle())
                    .accessibilityLabel("Back")

                    Text("Shorts")
                        .font(.title3.weight(.heavy))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if store.isIncognito {
                        HStack(spacing: 4) {
                            Image(systemName: "eyeglasses")
                                .font(.system(size: 10, weight: .bold))
                            Text("Incognito")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                    }
                    Spacer(minLength: 8)
                    Button {
                        controller.refresh(mainPlayer: player, store: store, neuro: neuro)
                    } label: {
                        Group {
                            if controller.isFeedLoading {
                                ProgressView()
                                    .tint(.white)
                                    .scaleEffect(0.8)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isFeedLoading)
                    .background(Color.black.opacity(0.45), in: Circle())
                    .accessibilityLabel("Refresh Shorts")

                    Button {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        controller.toggleMute()
                    } label: {
                        Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .background(Color.black.opacity(0.45), in: Circle())
                    .accessibilityLabel(controller.isMuted ? "Unmute Shorts" : "Mute Shorts")
                }
                .padding(.horizontal, 16)
                .padding(.top, topInset + 8)
                .frame(width: pageSize.width)
                .opacity(Double(max(0, min(1, transitionProgress * 1.4 - 0.3))))
                .transition(.opacity)
            }

            // Self-hiding diagnostic line: disappears completely once video renders!
            #if DEBUG
            if controller.shorts.isEmpty || (!controller.isVideoReady && !controller.isVideoLoading) {
                Text("n=\(controller.shorts.count) tab=\(isTabSelected ? 1 : 0) t=\(controller.lastTrace) v=\(controller.isVideoReady ? "ok" : "wait") \(controller.activeStreamKey)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .padding(.top, max(topInset, 20) + 50)
                    .allowsHitTesting(false)
            }
            #endif
        }
        .frame(width: pageSize.width, height: pageSize.height)
    }

    private func triggerOpeningAnimation() {
        guard lastHandledOpeningToken != openingToken else { return }
        lastHandledOpeningToken = openingToken
        closeTask?.cancel()
        closeTask = nil
        isClosingToOrigin = false
        isSlidingOutFromDrag = false
        isBackGestureActive = false
        isPaging = false
        verticalDragOffset = 0
        backDragTranslation = .zero
        backDragProgress = 0
        didCrossBackThreshold = false

        if reduceMotion || openingSourceFrame == nil {
            transitionProgress = 1.0
            return
        }

        transitionProgress = 0.0
        let targetToken = openingToken
        DispatchQueue.main.async {
            guard isTabSelected, !isClosingToOrigin, lastHandledOpeningToken == targetToken else { return }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                transitionProgress = 1.0
            }
        }
    }

    private func cancelBackGesture() {
        isBackGestureActive = false
        didCrossBackThreshold = false
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
            backDragTranslation = .zero
            backDragProgress = 0
        }
    }

    private func commitBackToOrigin(pageSize: CGSize, fromDrag: Bool = false) {
        guard !isClosingToOrigin else { return }
        isClosingToOrigin = true
        let slide = fromDrag && (openingSourceFrame == nil || controller.activeShortID != openedShortID)
        isSlidingOutFromDrag = slide
        isBackGestureActive = false
        didCrossBackThreshold = false
        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
        controller.pause()
        controller.isImmersiveFullscreen = false

        if reduceMotion {
            controller.stop()
            player.returnFromShortsTick += 1
            return
        }

        if slide {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.92)) {
                backDragTranslation = CGSize(width: pageSize.width * 1.04, height: backDragTranslation.height)
                backDragProgress = 1.0
            }
        } else {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                backDragTranslation = .zero
                backDragProgress = 0
                transitionProgress = 0.0
            }
        }

        closeTask?.cancel()
        closeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: slide ? 210_000_000 : 250_000_000)
            guard !Task.isCancelled, isClosingToOrigin else { return }
            controller.stop()
            player.returnFromShortsTick += 1
        }
    }

    private func resetTransitionState() {
        closeTask?.cancel()
        closeTask = nil
        isClosingToOrigin = false
        isSlidingOutFromDrag = false
        isBackGestureActive = false
        isPaging = false
        verticalDragOffset = 0
        backDragTranslation = .zero
        backDragProgress = 0
        didCrossBackThreshold = false
        transitionProgress = 1.0
    }

    /// Renders a single persistent AVPlayerLayer behind [previous, current, next] cards
    /// so swiping between Shorts never tears down or recreates CoreAnimation/PiP controllers.
    private func pager(pageSize: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> some View {
        let current = controller.shorts.firstIndex(where: { $0.id == controller.activeShortID }) ?? 0
        let lower = max(0, current - 1)
        let upper = min(controller.shorts.count, current + 2)
        let visible = lower < upper ? Array(controller.shorts[lower..<upper]) : []
        let activeShort = controller.shorts.indices.contains(current) ? controller.shorts[current] : nil
        let dragY = reduceMotion ? 0 : verticalDragOffset

        return ZStack {
            ForEach(visible) { item in
                let idx = controller.shorts.firstIndex(where: { $0.id == item.id }) ?? current
                let isCardActive = idx == current && controller.isTabActive
                ShortCardView(
                    short: item,
                    isActive: isCardActive,
                    isVideoReady: isCardActive && controller.isVideoReady,
                    isVideoLoading: isCardActive && controller.isVideoLoading,
                    isPlaying: isCardActive && controller.isPlaying,
                    isMuted: controller.isMuted,
                    isImmersiveFullscreen: isCardActive && controller.isImmersiveFullscreen,
                    activeQualityCap: controller.activeQualityCap,
                    playbackErrorMessage: isCardActive ? controller.playbackErrorMessage : nil,
                    streamDebugInfo: isCardActive ? controller.streamDebugInfo : nil,
                    openingToken: openingToken,
                    viewportSize: pageSize,
                    topInset: topInset,
                    bottomInset: bottomInset,
                    isOverlayMode: isOverlayMode,
                    chromeOpacity: Double(max(0, min(1, transitionProgress * 1.4 - 0.3))),
                    onTogglePlayPause: { controller.togglePlayPause() },
                    onToggleMute: { controller.toggleMute() },
                    onToggleFullscreen: { controller.isImmersiveFullscreen.toggle() },
                    onSetQualityCap: { cap in controller.setQualityCap(cap) },
                    onTogglePiP: { togglePiP = true },
                    onRetry: { controller.activateShort(item, retry: true) },
                    onPause: { controller.pause() },
                    onDismissShort: { controller.dismissAndAdvance(from: item.id) }
                ) {
                    if isCardActive {
                        if controller.playbackErrorMessage != nil {
                            WebFallbackPlayerView(videoId: item.id)
                                .id(item.id)
                                .frame(width: pageSize.width, height: pageSize.height)
                        } else {
                            ShortsAVPlayerLayerView(
                                player: controller.player,
                                isVideoReady: controller.isVideoReady,
                                autoPiPEnabled: controller.isTabActive && store.settings.autoPiPEnabled && controller.isPlaying,
                                togglePiPTrigger: $togglePiP,
                                onReadyForDisplay: { displayed in
                                    guard controller.activeID == item.id else { return }
                                    controller.markVideoReady(displayed)
                                },
                                onPiPStateChange: { active in
                                    controller.isPiPActive = active
                                },
                                onRestoreFromPiP: {
                                    if !isOverlayMode, let activeShort {
                                        player.openShort(activeShort, inQueue: controller.shorts)
                                    }
                                }
                            )
                            .frame(width: pageSize.width, height: pageSize.height)
                            .allowsHitTesting(false)
                        }
                    }
                }
                .offset(y: CGFloat(idx - current) * pageSize.height + dragY)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height)
        .clipped()
    }
}

private struct ShortCardView<Surface: View>: View {
    let short: VideoItem
    let isActive: Bool
    let isVideoReady: Bool
    let isVideoLoading: Bool
    let isPlaying: Bool
    let isMuted: Bool
    let isImmersiveFullscreen: Bool
    let activeQualityCap: VideoQualityCap
    let playbackErrorMessage: String?
    let streamDebugInfo: String?
    let openingToken: UUID
    let viewportSize: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    let isOverlayMode: Bool
    var chromeOpacity: Double = 1.0
    let onTogglePlayPause: () -> Void
    let onToggleMute: () -> Void
    let onToggleFullscreen: () -> Void
    let onSetQualityCap: (VideoQualityCap) -> Void
    let onTogglePiP: () -> Void
    let onRetry: () -> Void
    let onPause: () -> Void
    let onDismissShort: () -> Void

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var downloads: DownloadManager

    @ViewBuilder let surface: () -> Surface

    @State private var showLikeBurst = false
    @State private var showChannelSheet = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.frame(width: viewportSize.width, height: viewportSize.height)
            if !isVideoReady && playbackErrorMessage == nil {
                AsyncThumbView(url: short.highResThumbnailURL, contentMode: .fill, cornerRadius: 0, maxPixelSize: 1080)
                    .frame(width: viewportSize.width, height: viewportSize.height)
                    .clipped()
                    .allowsHitTesting(false)
            }
            // Keep a single surface in the active card, above its placeholder and below controls.
            surface()

            if isActive, let diag = streamDebugInfo, !isVideoReady {
                VStack(spacing: 8) {
                    Text(diag)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Button("Open in Full Player") {
                        onPause()
                        player.playVideo(short, forceVideoPlayer: true)
                    }
                    .glowGlassProminentButtonStyle()
                }
                .padding(14)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !isImmersiveFullscreen {
            // Readability scrim for white overlay labels
            LinearGradient(
                colors: [Color.black.opacity(0.28), .clear, .clear, Color.black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .transition(.opacity)
            }

            // Tap layer: single tap play/pause, double tap like burst
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    if !store.isFavorite(short.id) {
                        store.toggleFavorite(short)
                        neuro.recordLike(video: short)
                    }
                    withAnimation(.easeOut(duration: 0.18)) { showLikeBurst = true }
                    Task {
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        withAnimation(.easeOut(duration: 0.25)) { showLikeBurst = false }
                    }
                }
                .onTapGesture(count: 1) {
                    if isActive {
                        if isImmersiveFullscreen {
                            withAnimation(.easeOut(duration: 0.18)) {
                                onToggleFullscreen()
                            }
                        } else {
                            onTogglePlayPause()
                        }
                    }
                }

                .allowsHitTesting(playbackErrorMessage == nil)

            if showLikeBurst {
                Image(systemName: "heart.fill")
                    .font(.system(size: 84))
                    .foregroundStyle(.red)
                    .shadow(radius: 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if isActive && isVideoLoading && !isVideoReady {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            } else if isActive && !isPlaying && playbackErrorMessage == nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.white)
                    .padding(22)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if isActive && playbackErrorMessage != nil && !isImmersiveFullscreen {
                Button("Retry native player", systemImage: "arrow.clockwise", action: onRetry)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(.top, topInset + 58)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            let rightRailWidth: CGFloat = 52
            let horizontalPad: CGFloat = 14
            let interSpacing: CGFloat = 10
            let textColumnWidth = max(0, viewportSize.width - (horizontalPad * 2) - rightRailWidth - interSpacing)

            if !isImmersiveFullscreen {
            HStack(alignment: .bottom, spacing: interSpacing) {
                VStack(alignment: .leading, spacing: 6) {
                    if !short.channelName.isEmpty {
                        HStack(spacing: 8) {
                            Button {
                                if !short.channelId.isEmpty {
                                    showChannelSheet = true
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    ChannelAvatarView(
                                        channelId: short.channelId,
                                        channelName: short.channelName,
                                        avatarURL: short.channelAvatarURL,
                                        size: 28
                                    )
                                    Text(store.resolvedChannelName(channelId: short.channelId, current: short.channelName))
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .minimumScaleFactor(0.85)
                                }
                            }
                            .buttonStyle(.plain)

                            if !short.channelId.isEmpty && !store.isIncognito {
                                let subscribed = store.isSubscribed(short.channelId)
                                Button {
                                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                    if !subscribed { neuro.learnShort(short, reward: 2.5) }
                                    store.toggleSubscription(
                                        ChannelInfo(
                                            id: short.channelId,
                                            name: store.resolvedChannelName(channelId: short.channelId, current: short.channelName),
                                            handle: "",
                                            avatarURL: short.channelAvatarURL,
                                            bannerURL: "",
                                            subscriberCountText: "",
                                            descriptionText: ""
                                        )
                                    )
                                } label: {
                                    Text(subscribed ? "Subscribed" : "Subscribe")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(subscribed ? Color.white : Color.black)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(subscribed ? Color.white.opacity(0.22) : Color.white, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .fixedSize()
                            }
                        }
                        .frame(maxWidth: textColumnWidth, alignment: .leading)
                    }
                    Text(short.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(compactControls ? 1 : 2)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.86)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: textColumnWidth, alignment: .leading)
                    if !compactControls && !short.viewCountText.isEmpty {
                        Text(short.viewCountText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: textColumnWidth, alignment: .leading)
                    }
                }
                .frame(width: textColumnWidth, alignment: .leading)

                VStack(spacing: compactControls ? 2 : 12) {
                    shortActionButton(
                        icon: store.isFavorite(short.id) ? "heart.fill" : "heart",
                        label: "Like",
                        tint: store.isFavorite(short.id) ? .red : .white,
                        accessibility: store.isFavorite(short.id) ? "Remove like" : "Like Short"
                    ) {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        store.toggleFavorite(short)
                        neuro.recordLike(video: short)
                    }

                    shortActionButton(
                        icon: store.isShortBookmarked(short.id) ? "bookmark.fill" : "bookmark",
                        label: "Save",
                        accessibility: store.isShortBookmarked(short.id) ? "Remove bookmark" : "Bookmark Short"
                    ) {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        store.toggleShortBookmark(short)
                    }

                    if !compactControls {
                        shortActionButton(
                            icon: isImmersiveFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            label: "Full",
                            accessibility: "Toggle full screen Short"
                        ) {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            withAnimation(.easeOut(duration: 0.18)) {
                                onToggleFullscreen()
                            }
                        }
                    }
                    Menu {
                        Button {
                            neuro.recordInterested(video: short)
                            store.toggleFavorite(short)
                        } label: {
                            Label("Interested", systemImage: "sparkles")
                        }

                        Button {
                            store.toggleWatchLater(short)
                        } label: {
                            Label(
                                store.isInWatchLater(short.id) ? "Remove from Watch later" : "Save to Watch later",
                                systemImage: store.isInWatchLater(short.id) ? "clock.badge.checkmark.fill" : "clock"
                            )
                        }

                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                onToggleFullscreen()
                            }
                        } label: {
                            Label(
                                isImmersiveFullscreen ? "Exit Full Screen" : "Full Screen",
                                systemImage: isImmersiveFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                            )
                        }

                        Menu {
                            ForEach(VideoQualityCap.allCases.filter { $0 != .audioOnly }) { cap in
                                Button {
                                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                                    onSetQualityCap(cap)
                                } label: {
                                    HStack {
                                        Text(cap.displayName)
                                        if activeQualityCap == cap {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label("Quality (\(activeQualityCap.shortLabel))", systemImage: "slider.horizontal.3")
                        }

                        if AVPictureInPictureController.isPictureInPictureSupported() {
                            Button {
                                onTogglePiP()
                            } label: {
                                Label("Picture in Picture", systemImage: "pip.enter")
                            }
                        }

                        Button {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            store.toggleShortBookmark(short)
                        } label: {
                            Label(
                                store.isShortBookmarked(short.id) ? "Remove Bookmark" : "Save Short",
                                systemImage: store.isShortBookmarked(short.id) ? "bookmark.slash" : "bookmark"
                            )
                        }

                        if !store.playlists.isEmpty {
                            Menu("Add to Playlist") {
                                ForEach(store.playlists) { pl in
                                    Button(pl.name) {
                                        store.addVideo(short, toPlaylist: pl.id)
                                    }
                                }
                            }
                        }

                        if !short.channelId.isEmpty {
                            Button {
                                showChannelSheet = true
                            } label: {
                                Label("Open Channel", systemImage: "person.crop.circle")
                            }
                        }

                        Button {
                            Task { await downloads.download(video: short, audioOnly: false) }
                        } label: {
                            Label("Download Video", systemImage: "arrow.down.circle")
                        }

                        Button {
                            Task { await downloads.download(video: short, audioOnly: true) }
                        } label: {
                            Label("Download Audio", systemImage: "waveform.circle")
                        }

                        if let shareURL = URL(string: "https://youtube.com/shorts/\(short.id)") {
                            ShareLink(item: shareURL) {
                                Label("Share Short", systemImage: "square.and.arrow.up")
                            }
                        }

                        Button {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            onToggleMute()
                        } label: {
                            Label(isMuted ? "Unmute" : "Mute", systemImage: isMuted ? "speaker.wave.2" : "speaker.slash")
                        }

                        Divider()

                        Button(role: .destructive) {
                            neuro.recordNotInterested(video: short)
                            onDismissShort()
                        } label: {
                            Label("Not Interested", systemImage: "hand.thumbsdown")
                        }

                        if !short.channelId.isEmpty {
                            Button(role: .destructive) {
                                neuro.blockChannel(channelId: short.channelId, name: short.channelName)
                                onDismissShort()
                            } label: {
                                Label("Don't Recommend Channel", systemImage: "person.crop.circle.badge.xmark")
                            }
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 42, height: 42)
                                .background(Color.black.opacity(0.45), in: Circle())
                            if !compactControls {
                                Text("More")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                        }
                        .frame(width: 52, height: compactControls ? 44 : nil)
                    }
                    .accessibilityLabel("More options for Short")
                }
            }
            .padding(.horizontal, horizontalPad)
            .padding(.bottom, bottomInset + 10)
            .frame(width: viewportSize.width, alignment: .bottom)
            .opacity(chromeOpacity)
            .transition(.opacity)
            }
        }
        .frame(width: viewportSize.width, height: viewportSize.height)
        .clipped()
        .sheet(isPresented: $showChannelSheet) {
            NavigationStack {
                ChannelView(channelId: short.channelId, fallbackName: short.channelName)
                    .environmentObject(store)
                    .environmentObject(player)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showChannelSheet = false }
                        }
                    }
            }
        }
        .onChange(of: openingToken) { _, _ in
            if showChannelSheet {
                showChannelSheet = false
            }
        }
        .onChange(of: isActive) { _, active in
            if !active && showChannelSheet {
                showChannelSheet = false
            }
        }
    }

    private var compactControls: Bool {
        viewportSize.height - topInset - bottomInset < 410
    }

    private func shortActionButton(
        icon: String,
        label: String,
        tint: Color = .white,
        accessibility: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: Color.black.opacity(0.65), radius: 4, y: 1)
                    .frame(width: 40, height: 36)
                if !compactControls {
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .shadow(color: Color.black.opacity(0.75), radius: 3, y: 1)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .frame(width: 52, height: compactControls ? 44 : nil)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }
}

/// Hardware-composited AVPlayerLayer host with native vertical Picture-in-Picture support
/// (same proven architecture as `VideoSurfaceView` in the working full video player).
/// Mounted only for the active card.
private struct ShortsAVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let isVideoReady: Bool
    let autoPiPEnabled: Bool
    @Binding var togglePiPTrigger: Bool
    let onReadyForDisplay: (AVPlayerItem) -> Void
    let onPiPStateChange: (Bool) -> Void
    let onRestoreFromPiP: () -> Void

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView(
            player: player,
            autoPiPEnabled: autoPiPEnabled,
            onReadyForDisplay: onReadyForDisplay,
            onPiPStateChange: onPiPStateChange,
            onRestoreFromPiP: onRestoreFromPiP
        )
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        uiView.playerLayer.videoGravity = .resizeAspectFill
        uiView.setAutoPiPEnabled(autoPiPEnabled)
        uiView.onReadyForDisplay = onReadyForDisplay
        uiView.onPiPStateChange = onPiPStateChange
        uiView.onRestoreFromPiP = onRestoreFromPiP
        if togglePiPTrigger {
            DispatchQueue.main.async {
                uiView.togglePiP()
                togglePiPTrigger = false
            }
        }
        if !isVideoReady { uiView.reportFrameIfReady() }
    }

    static func dismantleUIView(_ uiView: PlayerLayerUIView, coordinator: ()) {
        uiView.invalidate()
        if !uiView.isPiPActive {
            uiView.playerLayer.player = nil
        }
    }

    final class PlayerLayerUIView: UIView, AVPictureInPictureControllerDelegate {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var onReadyForDisplay: (AVPlayerItem) -> Void
        var onPiPStateChange: (Bool) -> Void
        var onRestoreFromPiP: () -> Void
        private var pipController: AVPictureInPictureController?
        private var readyObservation: NSKeyValueObservation?
        private var resignObserver: NSObjectProtocol?
        private var autoPiPEnabled: Bool
        private(set) var isPiPActive: Bool = false

        init(
            player: AVPlayer,
            autoPiPEnabled: Bool,
            onReadyForDisplay: @escaping (AVPlayerItem) -> Void,
            onPiPStateChange: @escaping (Bool) -> Void,
            onRestoreFromPiP: @escaping () -> Void
        ) {
            self.autoPiPEnabled = autoPiPEnabled
            self.onReadyForDisplay = onReadyForDisplay
            self.onPiPStateChange = onPiPStateChange
            self.onRestoreFromPiP = onRestoreFromPiP
            super.init(frame: .zero)
            backgroundColor = .clear
            isOpaque = false
            clipsToBounds = true
            isUserInteractionEnabled = false
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.player = player

            if AVPictureInPictureController.isPictureInPictureSupported() {
                let source = AVPictureInPictureController.ContentSource(playerLayer: playerLayer)
                let pip = AVPictureInPictureController(contentSource: source)
                pip.delegate = self
                pip.requiresLinearPlayback = false
                pip.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
                self.pipController = pip
            }

            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self,
                      self.autoPiPEnabled,
                      let pip = self.pipController,
                      !pip.isPictureInPictureActive,
                      pip.isPictureInPicturePossible,
                      let activePlayer = self.playerLayer.player,
                      activePlayer.rate > 0,
                      self.window != nil else { return }
                pip.startPictureInPicture()
            }

            readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new, .initial]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.reportFrameIfReady() }
            }
        }

        func reportFrameIfReady() {
            guard playerLayer.isReadyForDisplay, let item = playerLayer.player?.currentItem else { return }
            DispatchQueue.main.async { [weak self, weak item] in
                guard let self, let item, self.playerLayer.player?.currentItem === item,
                      self.playerLayer.isReadyForDisplay,
                      self.window != nil, !self.bounds.isEmpty else { return }
                self.onReadyForDisplay(item)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { reportFrameIfReady() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrameIfReady()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func setAutoPiPEnabled(_ enabled: Bool) {
            autoPiPEnabled = enabled
            guard let pip = pipController else { return }
            if pip.canStartPictureInPictureAutomaticallyFromInline != enabled {
                pip.canStartPictureInPictureAutomaticallyFromInline = enabled
            }
        }

        func togglePiP() {
            guard let pip = pipController else { return }
            if pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            } else if pip.isPictureInPicturePossible {
                pip.startPictureInPicture()
            }
        }

        func invalidate() {
            readyObservation?.invalidate()
            readyObservation = nil
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
        }

        // MARK: - AVPictureInPictureControllerDelegate

        func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = true
            DispatchQueue.main.async { [weak self] in
                self?.onPiPStateChange(true)
            }
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            isPiPActive = false
            DispatchQueue.main.async { [weak self] in
                self?.onPiPStateChange(false)
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            DispatchQueue.main.async { [weak self] in
                self?.onRestoreFromPiP()
                completionHandler(true)
            }
        }
    }
}
