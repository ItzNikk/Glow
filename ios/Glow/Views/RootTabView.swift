import SwiftUI
import AVKit
import LocalAuthentication

enum GlowTab: Hashable {
    case home
    case shorts
    case music
    case you
}

struct RootTabView: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var notifier: SubscriptionNotificationManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var shortsController = ShortsFeedController()
    @State private var selectedTab: GlowTab = .home
    @State private var previousTab: GlowTab = .home
    @State private var homePath: [AppRoute] = []
    @State private var didApplyDefaultTab: Bool = false
    @State private var lastHomeTapAt: Date = .distantPast
    @State private var isUnlocked: Bool = true
    @State private var authError: String?

    // YouTube-style hero card-to-fullscreen Shorts overlay state
    @State private var showShortOverlay: Bool = false
    @State private var shortOverlayExpanded: Bool = false
    @State private var shortOverlaySourceFrame: CGRect? = nil
    @State private var shortOverlayDragOffset: CGSize = .zero

    var body: some View {
        ZStack {
            tabContent
                .opacity(store.settings.faceIDLockEnabled && !isUnlocked ? 0 : 1)

            if store.settings.faceIDLockEnabled && !isUnlocked {
                lockOverlay
                    .zIndex(20)
            }
        }
        .fullScreenCover(isPresented: $player.isVideoSheetPresented) {
            VideoPlayerView()
                .environmentObject(store)
                .environmentObject(player)
                .environmentObject(GlowNeuroEngine.shared)
                .environmentObject(DownloadManager.shared)
        }
        .sheet(isPresented: $player.isMusicSheetPresented) {
            MusicPlayerSheet()
                .environmentObject(store)
                .environmentObject(player)
                .environmentObject(GlowNeuroEngine.shared)
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            if !didApplyDefaultTab {
                didApplyDefaultTab = true
                let target: GlowTab
                switch store.settings.defaultTab {
                case .home: target = .home
                case .shorts: target = .shorts
                case .music: target = .music
                case .you: target = .you
                }
                selectedTab = target
                previousTab = target == .shorts ? .home : target
                if target == .shorts {
                    shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
                }
            }
            if store.settings.faceIDLockEnabled {
                isUnlocked = false
                authenticate()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                player.saveProgressNow()
                if !store.settings.autoPiPEnabled && !shortsController.isPiPActive {
                    shortsController.stop()
                }
                if store.settings.faceIDLockEnabled { isUnlocked = false }
                notifier.scheduleBackgroundRefresh()
            } else if newPhase == .active && store.settings.faceIDLockEnabled && !isUnlocked {
                authenticate()
            }
        }
        .onChange(of: player.isAudioMode) { _, audioOnly in
            if audioOnly {
                VideoSurfaceView.PlayerContainerUIView.stopForMusic(player.player)
            }
        }
        .onChange(of: player.shouldOpenShortsTab) { _, shouldOpen in
            if shouldOpen {
                if selectedTab != .shorts {
                    previousTab = selectedTab
                }
                player.pendingShortSourceFrame = nil
                player.shouldOpenShortsTab = false
                // Switch directly into the Shorts tab so the bottom navigation bar stays visible (just like YouTube).
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
                selectedTab = .shorts
            }
        }
        .onChange(of: player.pendingShortID) { _, newID in
            if newID != nil && selectedTab == .shorts {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            }
        }
        .onChange(of: player.pendingDeepLinkRoute) { _, route in
            guard let route else { return }
            player.pendingDeepLinkRoute = nil
            selectedTab = .home
            previousTab = .home
            if homePath.last != route {
                homePath.append(route)
            }
        }
        .onChange(of: player.isVideoSheetPresented) { _, presented in
            if presented && !shortsController.isPiPActive {
                shortsController.stop()
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .shorts {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            } else if !shortsController.isPiPActive {
                shortsController.stop()
            }
        }
        .onChange(of: player.returnFromShortsTick) { _, _ in
            if !shortsController.isPiPActive {
                shortsController.stop()
            }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                selectedTab = previousTab == .shorts ? .home : previousTab
            }
        }
    }

    private var tabSelectionBinding: Binding<GlowTab> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if newTab == .home && selectedTab == .home {
                    let now = Date()
                    if now.timeIntervalSince(lastHomeTapAt) < 0.45 {
                        // Double tap on Home tab: scroll to top AND refresh feed!
                        player.homeScrollTopTick += 1
                        player.homeRefreshTick += 1
                        lastHomeTapAt = .distantPast
                    } else {
                        // Single tap on Home tab: scroll smoothly to top.
                        player.homeScrollTopTick += 1
                        lastHomeTapAt = now
                    }
                    return
                }
                if newTab != selectedTab {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    if newTab == .shorts {
                        previousTab = selectedTab
                        selectedTab = newTab
                        shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
                    } else {
                        if !shortsController.isPiPActive {
                            shortsController.stop()
                        }
                        selectedTab = newTab
                    }
                }
            }
        )
    }

    private var showsMiniPlayer: Bool {
        player.currentVideo != nil && selectedTab != .shorts &&
            !player.isVideoSheetPresented && !player.isMusicSheetPresented
    }

    private var tabContent: some View {
        ZStack {
            baseTabView
                .glowTabBarMinimize()

            Group {
                if showsMiniPlayer && !player.isAudioMode {
                    FloatingMiniPlayer()
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.26), value: showsMiniPlayer)
        }
    }

    private var musicPill: some View {
        Group { musicPillContent }
            .animation(reduceMotion ? nil : .snappy(duration: 0.23), value: showsMiniPlayer && player.isAudioMode)
    }

    @ViewBuilder
    private var musicPillContent: some View {
        if showsMiniPlayer, player.isAudioMode, let track = player.currentVideo {
            HStack(spacing: 4) {
                Button {
                    player.isMusicSheetPresented = true
                } label: {
                    HStack(spacing: 10) {
                        AsyncThumbView(url: track.highResThumbnailURL, cornerRadius: 18, maxPixelSize: 120)
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title).font(.subheadline.weight(.semibold))
                            Text(track.channelName).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: track.id)
                .accessibilityHint("Opens Now Playing")
                Button(action: player.togglePlayPause) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: player.isPlaying)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button(action: player.playNext) {
                    Image(systemName: "forward.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Next song")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .glowGlassCapsule()
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
            .contextMenu { Button("Stop playback", action: player.stop) }
            .transition(reduceMotion ? .opacity : .offset(y: 12).combined(with: .opacity))
        }
    }

    private var baseTabView: some View {
        TabView(selection: tabSelectionBinding) {
            Tab("Home", systemImage: "house.fill", value: GlowTab.home) {
                NavigationStack(path: $homePath) {
                    HomeView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
                .safeAreaInset(edge: .bottom) { musicPill }
            }
            Tab("Shorts", systemImage: "play.square.stack.fill", value: GlowTab.shorts) {
                ShortsView(controller: shortsController, isTabSelected: selectedTab == .shorts)
                    .toolbar(shortsController.isImmersiveFullscreen ? .hidden : .visible, for: .tabBar)
            }
            Tab("Music", systemImage: "music.note", value: GlowTab.music) {
                NavigationStack {
                    MusicView()
                        .id(store.profileRevision)
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
                .safeAreaInset(edge: .bottom) { musicPill }
            }
            Tab(store.isIncognito ? "Incognito" : "You", systemImage: store.isIncognito ? "eyeglasses" : "person.crop.circle.fill", value: GlowTab.you) {
                NavigationStack {
                    LibraryView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
                .safeAreaInset(edge: .bottom) { musicPill }
            }
        }
    }

    // MARK: - YouTube-Style Card-to-Fullscreen Shorts Hero Overlay

    private var shortsHeroOverlay: some View {
        GeometryReader { geo in
            let fullW = max(1, geo.size.width)
            let fullH = max(1, geo.size.height)
            let source = shortOverlaySourceFrame ?? CGRect(
                x: fullW * 0.20,
                y: fullH * 0.22,
                width: fullW * 0.60,
                height: fullH * 0.56
            )
            let dragMag = min(1.0, hypot(shortOverlayDragOffset.width, max(0, shortOverlayDragOffset.height)) / (fullW * 0.85))
            let scaleX = shortOverlayExpanded ? max(0.38, 1.0 - dragMag * 0.42) : max(0.15, source.width / fullW)
            let scaleY = shortOverlayExpanded ? max(0.38, 1.0 - dragMag * 0.42) : max(0.15, source.height / fullH)
            let targetCenter = shortOverlayExpanded
                ? CGPoint(x: fullW / 2 + shortOverlayDragOffset.width, y: fullH / 2 + max(-20, shortOverlayDragOffset.height))
                : CGPoint(x: source.midX, y: source.midY)
            let cornerR: CGFloat = shortOverlayExpanded ? (dragMag * 22.0) : 12.0
            let backdropAlpha: Double = shortOverlayExpanded ? max(0.0, 0.60 * (1.0 - Double(dragMag) * 0.9)) : 0.0

            ZStack {
                Color.black
                    .opacity(backdropAlpha)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                ShortsView(
                    controller: shortsController,
                    isTabSelected: showShortOverlay,
                    isOverlayMode: true,
                    onDismissOverlay: {
                        dismissShortsHeroOverlay(pausePlayback: !shortsController.isPiPActive)
                    }
                )
                .frame(width: fullW, height: fullH)
                .clipShape(RoundedRectangle(cornerRadius: cornerR, style: .continuous))
                .scaleEffect(x: scaleX, y: scaleY)
                .position(targetCenter)
                .opacity(shortOverlayExpanded ? 1.0 : 0.92)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 14)
                        .onChanged { value in
                            let fromLeftEdge = value.startLocation.x < 52 && value.translation.width > 0
                            let isHorizontalRight = fromLeftEdge && abs(value.translation.width) > abs(value.translation.height) * 0.9
                            if isHorizontalRight || shortOverlayDragOffset != .zero {
                                shortOverlayDragOffset = CGSize(
                                    width: max(0, value.translation.width),
                                    height: value.translation.height * 0.35
                                )
                            }
                        }
                        .onEnded { value in
                            guard shortOverlayDragOffset != .zero else { return }
                            if value.translation.width > fullW * 0.24 || value.predictedEndTranslation.width > fullW * 0.42 {
                                dismissShortsHeroOverlay(pausePlayback: !shortsController.isPiPActive)
                            } else {
                                withAnimation(.easeOut(duration: 0.20)) {
                                    shortOverlayDragOffset = .zero
                                }
                            }
                        }
                )
            }
        }
    }

    private func openShortsHeroOverlay(sourceFrame: CGRect?) {
        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
        shortOverlaySourceFrame = sourceFrame
        shortOverlayDragOffset = .zero
        shortOverlayExpanded = false
        shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
        showShortOverlay = true
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.22)) {
                shortOverlayExpanded = true
            }
        }
    }

    private func dismissShortsHeroOverlay(pausePlayback: Bool) {
        if pausePlayback {
            shortsController.pause()
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            shortOverlayExpanded = false
            shortOverlayDragOffset = .zero
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            if !shortOverlayExpanded {
                showShortOverlay = false
                shortOverlaySourceFrame = nil
            }
        }
    }

    private var lockOverlay: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 54))
                .foregroundStyle(.tint)
            Text("Glow is Locked")
                .font(.title2.bold())
            if let authError {
                Text(authError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Button {
                authenticate()
            } label: {
                Label("Unlock with Face ID", systemImage: "faceid")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .glowGlassProminentButtonStyle()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private func authenticate() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            isUnlocked = true
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Glow") { success, evalError in
            Task { @MainActor in
                if success {
                    isUnlocked = true
                    authError = nil
                } else {
                    authError = evalError?.localizedDescription
                }
            }
        }
    }
}

struct RouteDestinationView: View {
    let route: AppRoute

    var body: some View {
        switch route {
        case .channel(let id, let name):
            ChannelView(channelId: id, fallbackName: name)
        case .playlist(let id, let title):
            PlaylistView(playlistId: id, fallbackTitle: title, localPlaylistId: nil)
        case .localPlaylist(let id):
            PlaylistView(playlistId: nil, fallbackTitle: "Playlist", localPlaylistId: id)
        case .subscriptions:
            SubscriptionsView()
        case .tasteDashboard:
            TasteDashboardView()
        case .settings:
            SettingsView()
        case .downloads:
            LibraryCollectionView(kind: .downloads)
        case .history:
            LibraryCollectionView(kind: .history)
        case .favorites:
            LibraryCollectionView(kind: .favorites)
        case .bookmarkedShorts:
            LibraryCollectionView(kind: .shorts)
        case .notifications:
            NotificationsView()
        case .search:
            SearchView()
        }
    }
}
