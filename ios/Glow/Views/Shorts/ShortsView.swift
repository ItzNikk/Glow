import SwiftUI
import AVFoundation
import AVKit
import Combine

@MainActor
private final class ShortsPlaybackController: ObservableObject {
    let player = AVPlayer()

    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var isVideoReady = false
    @Published var isMuted = false
    @Published var activeID: String?
    @Published var activeStreamKey: String = ""
    @Published var streamDebugInfo: String?
    @Published var errorMessage: String?

    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var loadToken = UUID()
    private var candidateQueue: [StreamOption] = []
    private var candidateIndex: Int = 0
    private var videoCheckTask: Task<Void, Never>?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let endedItem = notification.object as? AVPlayerItem,
                  endedItem === self.player.currentItem else { return }
            self.player.seek(to: .zero)
            self.player.play()
        }
    }

    func activate(short: VideoItem) {
        if activeID == short.id && player.currentItem != nil && errorMessage == nil {
            player.isMuted = isMuted
            player.play()
            isPlaying = true
            return
        }

        let token = UUID()
        loadToken = token
        activeID = short.id
        isLoading = true
        isVideoReady = false
        errorMessage = nil
        candidateQueue = []
        candidateIndex = 0
        videoCheckTask?.cancel()
        statusObservation?.invalidate()
        sizeObservation?.invalidate()
        player.pause()
        player.replaceCurrentItem(with: nil)

        Task {
            do {
                let res = try await InnerTubeService.shared.resolveStreams(videoId: short.id, preferHLS: false, isShort: true)
                guard self.loadToken == token else { return }

                // Ordered cross-client H.264 candidates: muxed MP4 first (hardware-decoded on every iPhone),
                // then HLS from iOS/iPadOS/VisionOS as fallbacks. Never include audio-only streams.
                let mp4Opts = res.videoOptions.filter { !$0.isHLS && !$0.isAudioOnly }
                let hlsOpts = res.videoOptions.filter { $0.isHLS && !$0.isAudioOnly }
                let ordered = mp4Opts + hlsOpts
                self.candidateQueue = ordered
                self.candidateIndex = 0
                self.streamDebugInfo = nil

                guard !ordered.isEmpty else {
                    self.errorMessage = "No video stream available"
                    self.isLoading = false
                    return
                }
                self.tryCandidate(at: 0, token: token)
            } catch {
                guard self.loadToken == token else { return }
                self.isLoading = false
                self.errorMessage = "Couldn't load this Short."
            }
        }
    }

    private func tryCandidate(at index: Int, token: UUID) {
        guard loadToken == token else { return }
        guard index < candidateQueue.count else {
            isLoading = false
            isPlaying = false
            errorMessage = "No playable video track found."
            return
        }
        candidateIndex = index
        let option = candidateQueue[index]
        guard let url = option.parsedURL else {
            tryCandidate(at: index + 1, token: token)
            return
        }
        start(option: option, url: url, token: token)
    }

    private func start(option: StreamOption, url: URL, token: UUID) {
        statusObservation?.invalidate()
        sizeObservation?.invalidate()
        videoCheckTask?.cancel()
        isVideoReady = false
        activeStreamKey = "\(option.id)-\(candidateIndex)"

        let options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": option.userAgent]]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)

        sizeObservation = item.observe(\.presentationSize, options: [.new, .initial]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.loadToken == token else { return }
                if observed.presentationSize.width > 1 && observed.presentationSize.height > 1 {
                    self.isVideoReady = true
                    self.streamDebugInfo = nil
                }
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.loadToken == token else { return }
                if observed.status == .readyToPlay {
                    // Explicitly confirm the stream actually contains a video track (not audio-only!).
                    let videoTracks = (try? await observed.asset.loadTracks(withMediaType: .video)) ?? []
                    guard self.loadToken == token else { return }
                    if videoTracks.isEmpty && !option.isHLS {
                        self.tryCandidate(at: self.candidateIndex + 1, token: token)
                        return
                    }

                    self.isLoading = false
                    self.errorMessage = nil
                    if observed.presentationSize.width > 1 && observed.presentationSize.height > 1 {
                        self.isVideoReady = true
                        self.streamDebugInfo = nil
                    }
                    self.player.isMuted = self.isMuted
                    self.player.play()
                    self.isPlaying = true

                    // Safety net: if video still has zero displayed dimensions after 2.4s, try the next client/format!
                    self.videoCheckTask?.cancel()
                    self.videoCheckTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 2_400_000_000)
                        guard let self, !Task.isCancelled, self.loadToken == token else { return }
                        if !self.isVideoReady {
                            if self.candidateIndex + 1 < self.candidateQueue.count {
                                self.tryCandidate(at: self.candidateIndex + 1, token: token)
                            } else {
                                self.streamDebugInfo = "No video frame (\(option.clientName) • \(option.isHLS ? "HLS" : "MP4"))"
                            }
                        }
                    }
                } else if observed.status == .failed {
                    self.tryCandidate(at: self.candidateIndex + 1, token: token)
                }
            }
        }

        player.replaceCurrentItem(with: item)
        player.isMuted = isMuted
        player.play()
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

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func resumeIfReady() {
        guard player.currentItem != nil, errorMessage == nil else { return }
        player.isMuted = isMuted
        player.play()
        isPlaying = true
    }

    func stop() {
        loadToken = UUID()
        statusObservation?.invalidate()
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeID = nil
        isPlaying = false
    }
}

struct ShortsView: View {
    var isTabSelected: Bool = true

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var shortsPlayer = ShortsPlaybackController()
    @State private var shorts: [VideoItem] = []
    @State private var activeShortID: String?
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?
    @State private var pageIndex: Int = 0
    @State private var lastTrace: String = "init"
    @GestureState private var dragOffset: CGFloat = 0

    private let extraQueries = [
        "trending shorts",
        "#shorts funny",
        "#shorts technology",
        "#shorts music",
        "#shorts science",
        "#shorts gaming",
        "#shorts cooking",
        "#shorts sports",
        "#shorts travel",
        "#shorts movies",
        "#shorts facts",
        "#shorts diy",
        "#shorts design",
        "#shorts history",
        "#shorts viral"
    ]

    private var windowSafeInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        return window?.safeAreaInsets ?? .zero
    }

    private var windowBounds: CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        return window?.bounds.size ?? UIScreen.main.bounds.size
    }

    var body: some View {
        GeometryReader { geo in
            let fallback = windowBounds
            let pageSize = CGSize(
                width: geo.size.width > 100 ? geo.size.width : fallback.width,
                height: geo.size.height > 100 ? geo.size.height : fallback.height
            )
            // Read real window safe area because `.ignoresSafeArea()` zeros `geo.safeAreaInsets`!
            let realInsets = windowSafeInsets
            let topInset = max(geo.safeAreaInsets.top, realInsets.top)
            let bottomInset = max(geo.safeAreaInsets.bottom, realInsets.bottom)

            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()

                if isLoading && shorts.isEmpty {
                    ProgressView("Loading Shorts…")
                        .tint(.white)
                        .foregroundStyle(.white)
                        .frame(width: pageSize.width, height: pageSize.height)
                } else if let errorMessage, shorts.isEmpty {
                    ContentUnavailableView {
                        Label("Couldn't Load Shorts", systemImage: "play.square.stack")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") {
                            Task { await loadInitialShorts() }
                        }
                        .glowGlassProminentButtonStyle()
                    }
                    .foregroundStyle(.white)
                    .frame(width: pageSize.width, height: pageSize.height)
                } else if shorts.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "play.square.stack")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.7))
                        Text("No Shorts loaded yet")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Button("Load Shorts") {
                            Task { await loadInitialShorts() }
                        }
                        .glowGlassProminentButtonStyle()
                    }
                    .frame(width: pageSize.width, height: pageSize.height)
                } else {
                    pager(pageSize: pageSize, topInset: topInset, bottomInset: bottomInset)
                }

                // Clean pinned top header aligned below Dynamic Island / status bar
                HStack(spacing: 10) {
                    Button {
                        shortsPlayer.pause()
                        player.returnFromShortsTick += 1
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
                    Spacer(minLength: 8)
                    Button {
                        Task { await refreshShorts() }
                    } label: {
                        Group {
                            if isLoading {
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
                    .disabled(isLoading)
                    .background(Color.black.opacity(0.45), in: Circle())
                    .accessibilityLabel("Refresh Shorts")

                    Button {
                        shortsPlayer.toggleMute()
                    } label: {
                        Image(systemName: shortsPlayer.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .background(Color.black.opacity(0.45), in: Circle())
                    .accessibilityLabel(shortsPlayer.isMuted ? "Unmute Shorts" : "Mute Shorts")
                }
                .padding(.horizontal, 16)
                .padding(.top, max(topInset, 20) + 6)
                .frame(width: pageSize.width)

                // Self-hiding diagnostic line: disappears completely once video renders!
                if shorts.isEmpty || geo.size.height < 100 || (!shortsPlayer.isVideoReady && !shortsPlayer.isLoading) {
                    Text("n=\(shorts.count) tab=\(isTabSelected ? 1 : 0) t=\(lastTrace) v=\(shortsPlayer.isVideoReady ? "ok" : "wait") \(shortsPlayer.activeStreamKey)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .padding(.top, max(topInset, 20) + 50)
                        .allowsHitTesting(false)
                }
            }
            .task(id: isTabSelected) {
                guard isTabSelected else {
                    shortsPlayer.pause()
                    return
                }
                await activateShortsTab()
            }
            .onChange(of: player.pendingShortID) { _, _ in
                if isTabSelected {
                    _ = consumePendingShort()
                }
            }
            .onChange(of: activeShortID) { _, newID in
                guard isTabSelected, let newID, let match = shorts.first(where: { $0.id == newID }) else { return }
                player.player.pause()
                player.isPlaying = false
                shortsPlayer.activate(short: match)
                if let idx = shorts.firstIndex(where: { $0.id == newID }), idx >= shorts.count - 3 {
                    Task { await loadMoreShorts() }
                }
            }
            .onChange(of: store.profileRevision) { _, _ in
                if isTabSelected {
                    Task { await refreshShorts() }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active {
                    shortsPlayer.pause()
                }
            }
            .onDisappear {
                shortsPlayer.pause()
            }
        }
        .ignoresSafeArea()
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onEnded { value in
                    if value.startLocation.x < 36 && value.translation.width > 75 && abs(value.translation.width) > abs(value.translation.height) * 1.3 {
                        shortsPlayer.pause()
                        player.returnFromShortsTick += 1
                    }
                }
        )
    }

    /// Draws only the previous, current and next Short at explicit offsets, so the
    /// active card is always on screen (no lazy stack or scroll position to get out of sync).
    private func pager(pageSize: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> some View {
        let current = shorts.firstIndex(where: { $0.id == activeShortID }) ?? 0
        let lower = max(0, current - 1)
        let upper = min(shorts.count, current + 2)
        let visible = lower < upper ? Array(shorts[lower..<upper]) : []

        return ZStack {
            ForEach(visible) { item in
                let idx = shorts.firstIndex(where: { $0.id == item.id }) ?? current
                ShortCardView(
                    short: item,
                    isActive: idx == current,
                    shortsPlayer: shortsPlayer,
                    viewportSize: pageSize,
                    topInset: topInset,
                    bottomInset: bottomInset,
                    onDismissShort: { dismissAndAdvance(from: item.id) }
                )
                .offset(y: CGFloat(idx - current) * pageSize.height + dragOffset)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 16)
                .updating($dragOffset) { value, state, _ in
                    state = value.translation.height
                }
                .onEnded { value in
                    let distance = value.predictedEndTranslation.height
                    var target = current
                    if distance < -pageSize.height * 0.25 { target += 1 }
                    if distance > pageSize.height * 0.25 { target -= 1 }
                    guard target != current, shorts.indices.contains(target) else { return }
                    withAnimation(.easeOut(duration: 0.25)) {
                        activeShortID = shorts[target].id
                    }
                }
        )
    }

    private func activateShortsTab() async {
        if consumePendingShort() {
            lastTrace = "pending"
            return
        }
        if shorts.isEmpty {
            // Instant seed from Home Shorts shelf so there is zero blank state!
            if !player.cachedHomeShorts.isEmpty {
                shorts = player.cachedHomeShorts
                activeShortID = shorts.first?.id
                errorMessage = nil
                lastTrace = "seed"
                if let first = shorts.first {
                    player.player.pause()
                    player.isPlaying = false
                    shortsPlayer.activate(short: first)
                }
                if shorts.count < 8 {
                    await loadMoreShorts()
                }
                return
            }
            lastTrace = "loadInit"
            await loadInitialShorts()
        } else {
            lastTrace = "resume"
            player.player.pause()
            player.isPlaying = false
            if let active = shorts.first(where: { $0.id == activeShortID }) ?? shorts.first {
                activeShortID = active.id
                if shortsPlayer.activeID == active.id {
                    shortsPlayer.resumeIfReady()
                } else {
                    shortsPlayer.activate(short: active)
                }
            }
        }
    }

    @discardableResult
    private func consumePendingShort() -> Bool {
        guard let targetID = player.pendingShortID else { return false }
        let incoming = player.pendingShortQueue
        player.pendingShortID = nil
        player.pendingShortQueue = []

        var seen = Set<String>()
        var merged: [VideoItem] = []
        for item in incoming where seen.insert(item.id).inserted {
            merged.append(item)
        }
        for existing in shorts where seen.insert(existing.id).inserted {
            merged.append(existing)
        }
        shorts = merged
        activeShortID = targetID
        errorMessage = nil
        isLoading = false

        if let match = shorts.first(where: { $0.id == targetID }) {
            player.player.pause()
            player.isPlaying = false
            shortsPlayer.activate(short: match)
        }
        // Top up feed in the background if opened from a single Short or small shelf.
        if shorts.count < 8 {
            Task { await loadMoreShorts() }
        }
        return true
    }

    private func refreshShorts() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        let previousIDs = Set(shorts.map(\.id))
        let page = pageIndex
        pageIndex += 1
        defer { isLoading = false }

        let ordered = await GlowFeedEngine.shared.fetchPersonalizedShorts(
            store: store,
            neuro: neuro,
            pageIndex: page,
            excludeIDs: previousIDs,
            limit: 20
        )
        guard !ordered.isEmpty else {
            if shorts.isEmpty {
                errorMessage = "No Shorts returned right now."
            }
            return
        }
        shorts = ordered
        if let first = ordered.first {
            activeShortID = first.id
            player.player.pause()
            player.isPlaying = false
            shortsPlayer.activate(short: first)
        }
    }

    private func loadInitialShorts() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let fetched = await GlowFeedEngine.shared.fetchPersonalizedShorts(
            store: store,
            neuro: neuro,
            pageIndex: 0,
            excludeIDs: [],
            limit: 20
        )
        guard !fetched.isEmpty else {
            errorMessage = "No Shorts returned right now."
            return
        }
        shorts = fetched
        pageIndex = 1
        if let first = fetched.first {
            activeShortID = first.id
            player.player.pause()
            player.isPlaying = false
            shortsPlayer.activate(short: first)
        }
    }

    private func dismissAndAdvance(from shortID: String) {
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
            shortsPlayer.activate(short: match)
        } else {
            shortsPlayer.pause()
        }
    }

    private func loadMoreShorts() async {
        guard !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let page = pageIndex
        pageIndex += 1
        let existing = Set(shorts.map(\.id))
        let more = await GlowFeedEngine.shared.fetchPersonalizedShorts(
            store: store,
            neuro: neuro,
            pageIndex: page,
            excludeIDs: existing,
            limit: 16
        )
        let fresh = more.filter { !existing.contains($0.id) }
        shorts.append(contentsOf: fresh)
    }
}

private struct ShortCardView: View {
    let short: VideoItem
    let isActive: Bool
    @ObservedObject var shortsPlayer: ShortsPlaybackController
    let viewportSize: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    let onDismissShort: () -> Void

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var downloads: DownloadManager

    @State private var togglePiP = false
    @State private var showLikeBurst = false
    @State private var showChannelSheet = false

    var body: some View {
        ZStack(alignment: .bottom) {
            AsyncThumbView(url: short.highResThumbnailURL, contentMode: .fill, cornerRadius: 0, maxPixelSize: 720)
                .frame(width: viewportSize.width, height: viewportSize.height)
                .background(Color.black)
                .clipped()
                .opacity(isActive && shortsPlayer.isVideoReady ? 0 : 1)
                .animation(.easeOut(duration: 0.18), value: shortsPlayer.isVideoReady)

            if isActive {
                ShortsPlayerControllerView(
                    player: shortsPlayer.player,
                    onReadyForDisplay: {
                        // Only reveal the player view when the video item actually reports video dimensions.
                        if let size = shortsPlayer.player.currentItem?.presentationSize,
                           size.width > 1 && size.height > 1 {
                            shortsPlayer.isVideoReady = true
                            shortsPlayer.streamDebugInfo = nil
                        }
                    }
                )
                .id("\(short.id)-\(shortsPlayer.activeStreamKey)")
                .frame(width: viewportSize.width, height: viewportSize.height)
                .opacity(shortsPlayer.isVideoReady ? 1 : 0)
                .animation(.easeOut(duration: 0.16), value: shortsPlayer.isVideoReady)
                .allowsHitTesting(false)
            }

            if isActive, let diag = shortsPlayer.streamDebugInfo, !shortsPlayer.isVideoReady {
                VStack(spacing: 8) {
                    Text(diag)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Button("Open in Full Player") {
                        shortsPlayer.pause()
                        player.playVideo(short, forceVideoPlayer: true)
                    }
                    .glowGlassProminentButtonStyle()
                }
                .padding(14)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Readability scrim for white text over video
            LinearGradient(
                colors: [Color.black.opacity(0.28), .clear, .clear, Color.black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            // Tap layer: single tap play/pause, double tap like burst
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !store.isFavorite(short.id) {
                        store.toggleFavorite(short)
                        neuro.recordLike(video: short)
                    }
                    withAnimation(.spring(duration: 0.3)) { showLikeBurst = true }
                    Task {
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        withAnimation(.easeOut(duration: 0.25)) { showLikeBurst = false }
                    }
                }
                .onTapGesture(count: 1) {
                    if isActive {
                        shortsPlayer.togglePlayPause()
                    }
                }

            if showLikeBurst {
                Image(systemName: "heart.fill")
                    .font(.system(size: 84))
                    .foregroundStyle(.red)
                    .shadow(radius: 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if isActive && shortsPlayer.isLoading {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            } else if isActive && !shortsPlayer.isPlaying && shortsPlayer.errorMessage == nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.white)
                    .padding(22)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if isActive, let err = shortsPlayer.errorMessage {
                VStack(spacing: 10) {
                    Text(err)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    HStack(spacing: 10) {
                        Button("Retry") {
                            shortsPlayer.activate(short: short)
                        }
                        .glowGlassButtonStyle()

                        Button("Full Player") {
                            shortsPlayer.pause()
                            player.playVideo(short, forceVideoPlayer: true)
                        }
                        .glowGlassProminentButtonStyle()
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            let rightRailWidth: CGFloat = 52
            let horizontalPad: CGFloat = 14
            let interSpacing: CGFloat = 10
            let textColumnWidth = max(120, viewportSize.width - (horizontalPad * 2) - rightRailWidth - interSpacing)

            HStack(alignment: .bottom, spacing: interSpacing) {
                VStack(alignment: .leading, spacing: 6) {
                    if !short.channelName.isEmpty {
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
                                    .minimumScaleFactor(0.88)
                            }
                            .frame(maxWidth: textColumnWidth, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                    Text(short.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.86)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: textColumnWidth, alignment: .leading)
                    if !short.viewCountText.isEmpty {
                        Text(short.viewCountText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: textColumnWidth, alignment: .leading)
                    }
                }
                .frame(width: textColumnWidth, alignment: .leading)

                VStack(spacing: 12) {
                    shortActionButton(
                        icon: store.isFavorite(short.id) ? "heart.fill" : "heart",
                        label: "Like",
                        tint: store.isFavorite(short.id) ? .red : .white,
                        accessibility: store.isFavorite(short.id) ? "Remove like" : "Like Short"
                    ) {
                        store.toggleFavorite(short)
                        neuro.recordLike(video: short)
                    }

                    shortActionButton(
                        icon: store.isShortBookmarked(short.id) ? "bookmark.fill" : "bookmark",
                        label: "Save",
                        accessibility: store.isShortBookmarked(short.id) ? "Remove bookmark" : "Bookmark Short"
                    ) {
                        store.toggleShortBookmark(short)
                    }

                    shortActionButton(
                        icon: "arrow.up.left.and.arrow.down.right",
                        label: "Full",
                        accessibility: "Open Short in full video player"
                    ) {
                        shortsPlayer.pause()
                        player.playVideo(short, forceVideoPlayer: true)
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
                            shortsPlayer.pause()
                            player.playVideo(short, forceVideoPlayer: true)
                        } label: {
                            Label("Open in Full Player", systemImage: "play.rectangle.fill")
                        }

                        Button {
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
                            shortsPlayer.toggleMute()
                        } label: {
                            Label(shortsPlayer.isMuted ? "Unmute" : "Mute", systemImage: shortsPlayer.isMuted ? "speaker.wave.2" : "speaker.slash")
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
                            Text("More")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(width: 52)
                    }
                    .accessibilityLabel("More options for Short")
                }
            }
            .padding(.horizontal, horizontalPad)
            .padding(.bottom, max(bottomInset, 20) + 74)
            .frame(width: viewportSize.width, alignment: .bottom)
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
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 42, height: 42)
                    .background(Color.black.opacity(0.45), in: Circle())
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(width: 52)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }
}

/// Uses Apple's native AVPlayerViewController (without controls or PiP) so vertical Shorts
/// always render hardware-composited video frames reliably inside SwiftUI paging ScrollViews,
/// including HDR/HLG streams and recycled LazyVStack cells.
private struct ShortsPlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let onReadyForDisplay: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onReadyForDisplay: onReadyForDisplay)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = false
        vc.allowsPictureInPicturePlayback = false
        vc.videoGravity = .resizeAspectFill
        vc.view.backgroundColor = .clear
        vc.view.clipsToBounds = true
        vc.view.isUserInteractionEnabled = false
        vc.contentOverlayView?.backgroundColor = .clear
        context.coordinator.observe(vc)
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
        uiViewController.videoGravity = .resizeAspectFill
        context.coordinator.onReadyForDisplay = onReadyForDisplay
        if uiViewController.isReadyForDisplay {
            DispatchQueue.main.async {
                context.coordinator.onReadyForDisplay()
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.invalidate()
        uiViewController.player = nil
    }

    final class Coordinator {
        var onReadyForDisplay: () -> Void
        private var readyObservation: NSKeyValueObservation?

        init(onReadyForDisplay: @escaping () -> Void) {
            self.onReadyForDisplay = onReadyForDisplay
        }

        func observe(_ vc: AVPlayerViewController) {
            readyObservation?.invalidate()
            readyObservation = vc.observe(\.isReadyForDisplay, options: [.new, .initial]) { [weak self] controller, _ in
                if controller.isReadyForDisplay {
                    DispatchQueue.main.async {
                        self?.onReadyForDisplay()
                    }
                }
            }
        }

        func invalidate() {
            readyObservation?.invalidate()
            readyObservation = nil
        }
    }
}
