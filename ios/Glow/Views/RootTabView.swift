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
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var shortsController = ShortsFeedController()
    @State private var selectedTab: GlowTab = .home
    @State private var previousTab: GlowTab = .home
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
                .scaleEffect(showShortOverlay && shortOverlayExpanded ? 0.985 : 1.0)
                .opacity(store.settings.faceIDLockEnabled && !isUnlocked ? 0 : 1)
                .animation(.easeOut(duration: 0.22), value: shortOverlayExpanded)

            if showShortOverlay {
                shortsHeroOverlay
                    .ignoresSafeArea()
                    .zIndex(10)
            }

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
                // Only pause Shorts on background if Auto-PiP is disabled (otherwise iOS kills PiP!).
                if !store.settings.autoPiPEnabled && !shortsController.isPiPActive {
                    shortsController.pause()
                }
                if store.settings.faceIDLockEnabled { isUnlocked = false }
                notifier.scheduleBackgroundRefresh()
            } else if newPhase == .active && store.settings.faceIDLockEnabled && !isUnlocked {
                authenticate()
            }
        }
        .onChange(of: player.shouldOpenShortsTab) { _, shouldOpen in
            if shouldOpen {
                let frame = player.pendingShortSourceFrame
                player.pendingShortSourceFrame = nil
                player.shouldOpenShortsTab = false
                openShortsHeroOverlay(sourceFrame: frame)
            }
        }
        .onChange(of: player.pendingShortID) { _, newID in
            if newID != nil && (showShortOverlay || selectedTab == .shorts) {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            }
        }
        .onChange(of: player.isVideoSheetPresented) { _, presented in
            if presented && showShortOverlay {
                dismissShortsHeroOverlay(pausePlayback: true)
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            guard !showShortOverlay else { return }
            if newTab == .shorts {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            } else if !shortsController.isPiPActive {
                shortsController.pause()
            }
        }
        .onChange(of: player.returnFromShortsTick) { _, _ in
            if showShortOverlay {
                dismissShortsHeroOverlay(pausePlayback: !shortsController.isPiPActive)
            } else {
                if !shortsController.isPiPActive {
                    shortsController.pause()
                }
                withAnimation(.easeOut(duration: 0.20)) {
                    selectedTab = previousTab == .shorts ? .home : previousTab
                }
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
                        shortsController.pause()
                        selectedTab = newTab
                    }
                }
            }
        )
    }

    @ViewBuilder
    private var tabContent: some View {
        ZStack {
            baseTabView
                .glowTabBarMinimize()

            if player.currentVideo != nil &&
                player.isAudioMode &&
                selectedTab != .shorts &&
                !showShortOverlay &&
                !player.isVideoSheetPresented &&
                !player.isMusicSheetPresented {
                FloatingMiniPlayer()
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.94).combined(with: .opacity),
                        removal: .scale(scale: 0.96).combined(with: .opacity)
                    ))
            } else if player.currentVideo != nil &&
                        !AVPictureInPictureController.isPictureInPictureSupported() &&
                        selectedTab != .shorts &&
                        !showShortOverlay &&
                        !player.isVideoSheetPresented &&
                        !player.isMusicSheetPresented {
                FloatingMiniPlayer()
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.94).combined(with: .opacity),
                        removal: .scale(scale: 0.96).combined(with: .opacity)
                    ))
            }
        }
        .animation(.easeOut(duration: 0.20), value: player.currentVideo?.id)
        .animation(.easeOut(duration: 0.20), value: player.isVideoSheetPresented)
        .animation(.easeOut(duration: 0.20), value: player.isMusicSheetPresented)
        .animation(.easeOut(duration: 0.18), value: selectedTab)
    }

    /// Clean 4-tab YouTube-inspired Liquid Glass navigation (no "+" button, no ads).
    private var baseTabView: some View {
        TabView(selection: tabSelectionBinding) {
            Tab("Home", systemImage: "house.fill", value: GlowTab.home) {
                NavigationStack {
                    HomeView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
            }
            Tab("Shorts", systemImage: "play.square.stack.fill", value: GlowTab.shorts) {
                ShortsView(controller: shortsController, isTabSelected: !showShortOverlay && selectedTab == .shorts)
                    .toolbar(shortsController.isImmersiveFullscreen ? .hidden : .visible, for: .tabBar)
            }
            Tab("Music", systemImage: "music.note", value: GlowTab.music) {
                NavigationStack {
                    MusicView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
            }
            Tab(store.isIncognito ? "Incognito" : "You", systemImage: store.isIncognito ? "eyeglasses" : "person.crop.circle.fill", value: GlowTab.you) {
                NavigationStack {
                    LibraryView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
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
