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
    @ObservedObject private var feedAI = FeedAIActivity.shared
    @State private var homePath: [AppRoute] = []
    @State private var musicPath: [AppRoute] = []
    @State private var youPath: [AppRoute] = []
    @State private var didApplyDefaultTab: Bool = false
    @State private var lastHomeTapAt: Date = .distantPast
    @State private var isUnlocked: Bool = true
    @State private var authError: String?

    // Shorts tab transition & return-to-origin tracking
    @State private var shortsOriginPreview: UIView?
    @State private var shortsOpeningSourceFrame: CGRect? = nil
    @State private var shortsOpenedShortID: String? = nil
    @State private var shortsOpeningToken: UUID = UUID()

    var body: some View {
        ZStack {
            tabContent
                .opacity(store.settings.faceIDLockEnabled && !isUnlocked ? 0 : 1)

            if store.settings.faceIDLockEnabled && !isUnlocked {
                lockOverlay
                    .zIndex(20)
            }
        }
        .screenGlow(active: feedAI.count > 0)
        .fullScreenCover(isPresented: $player.isVideoSheetPresented, onDismiss: {
            if selectedTab == .shorts && !shortsController.isTabActive {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            }
        }) {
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
                    shortsOpeningToken = UUID()
                    shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
                }
            }
            if player.pendingShortID != nil {
                handlePendingShortOpen()
            }
            if store.settings.faceIDLockEnabled {
                isUnlocked = false
                authenticate()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                shortsOriginPreview = nil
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
        .onChange(of: player.shortOpenRequest) { _, _ in
            handlePendingShortOpen()
        }
        .onChange(of: player.pendingDeepLinkRoute, initial: true) { _, route in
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
        .onChange(of: selectedTab) { oldTab, newTab in
            if newTab == .shorts {
                if oldTab != .shorts {
                    previousTab = oldTab
                }
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            } else {
                shortsOriginPreview = nil
                shortsOpeningSourceFrame = nil
                shortsOpenedShortID = nil
                if !shortsController.isPiPActive {
                    shortsController.stop()
                }
            }
        }
        .onChange(of: player.returnFromShortsTick) { _, _ in
            if !shortsController.isPiPActive {
                shortsController.stop()
            }
            shortsOriginPreview = nil
            shortsOpeningSourceFrame = nil
            shortsOpenedShortID = nil
            let target = previousTab == .shorts ? .home : previousTab
            selectedTab = target
        }
    }

    private func captureOriginPreview() -> UIView? {
        guard !reduceMotion else { return nil }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        return window?.snapshotView(afterScreenUpdates: false)
    }

    private func handlePendingShortOpen() {
        guard player.pendingShortID != nil else { return }
        let sourceFrame = player.pendingShortSourceFrame
        let targetShortID = player.pendingShortID
        player.pendingShortSourceFrame = nil

        if selectedTab != .shorts {
            previousTab = selectedTab
            shortsOriginPreview = captureOriginPreview()
        }
        shortsOpeningSourceFrame = sourceFrame
        shortsOpenedShortID = targetShortID
        shortsOpeningToken = UUID()

        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if selectedTab == .shorts {
            shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
        } else {
            // Let the selected tab consume the pending item after the switch.
            selectedTab = .shorts
        }
    }

    private var returnTabLabel: String {
        switch previousTab {
        case .home, .shorts:
            return "Home"
        case .music:
            return "Music"
        case .you:
            return store.isIncognito ? "Incognito" : "You"
        }
    }

    private var tabSelectionBinding: Binding<GlowTab> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if newTab == .home && selectedTab == .home {
                    if !homePath.isEmpty {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                            homePath.removeAll()
                        }
                        lastHomeTapAt = .distantPast
                        return
                    }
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
                if newTab == .music && selectedTab == .music {
                    if !musicPath.isEmpty {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                            musicPath.removeAll()
                        }
                    }
                    return
                }
                if newTab == .you && selectedTab == .you {
                    if !youPath.isEmpty {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                            youPath.removeAll()
                        }
                    }
                    return
                }
                if newTab != selectedTab {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    if newTab == .shorts {
                        previousTab = selectedTab
                        shortsOriginPreview = captureOriginPreview()
                        shortsOpeningSourceFrame = nil
                        shortsOpenedShortID = nil
                        shortsOpeningToken = UUID()
                        selectedTab = newTab
                    } else {
                        shortsOpeningSourceFrame = nil
                        shortsOpenedShortID = nil
                        selectedTab = newTab
                    }
                }
            }
        )
    }

    private var isMusicPlayback: Bool {
        player.isAudioMode || (player.currentVideo?.isMusic == true)
    }

    private var showsMiniPlayer: Bool {
        player.currentVideo != nil && selectedTab != .shorts &&
            !player.isVideoSheetPresented && !player.isMusicSheetPresented
    }

    private var showsFloatingVideoMiniPlayer: Bool {
        showsMiniPlayer && !isMusicPlayback
    }

    private var showsMusicPill: Bool {
        showsMiniPlayer && selectedTab == .music && isMusicPlayback
    }

    private var tabContent: some View {
        ZStack {
            baseTabView
                .glowTabBarMinimize()

            Group {
                if showsFloatingVideoMiniPlayer {
                    FloatingMiniPlayer()
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.26), value: showsFloatingVideoMiniPlayer)
        }
    }

    private var musicPill: some View {
        Group { musicPillContent }
            .animation(reduceMotion ? nil : .snappy(duration: 0.23), value: showsMusicPill)
    }

    @ViewBuilder
    private var musicPillContent: some View {
        if showsMusicPill, let track = player.currentVideo {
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
            .intelligenceGlow(active: player.isPlaying)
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
            }
            Tab("Shorts", systemImage: "play.square.stack.fill", value: GlowTab.shorts) {
                ShortsView(
                    controller: shortsController,
                    isTabSelected: selectedTab == .shorts,
                    originPreview: shortsOriginPreview,
                    openingSourceFrame: shortsOpeningSourceFrame,
                    openedShortID: shortsOpenedShortID,
                    openingToken: shortsOpeningToken,
                    returnTabLabel: returnTabLabel
                )
                .toolbar(shortsController.isImmersiveFullscreen ? .hidden : .visible, for: .tabBar)
            }
            Tab("Music", systemImage: "music.note", value: GlowTab.music) {
                NavigationStack(path: $musicPath) {
                    MusicView()
                        .id(store.profileRevision)
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
                .safeAreaInset(edge: .bottom) { musicPill }
            }
            Tab(store.isIncognito ? "Incognito" : "You", systemImage: store.isIncognito ? "eyeglasses" : "person.crop.circle.fill", value: GlowTab.you) {
                NavigationStack(path: $youPath) {
                    LibraryView()
                        .navigationDestination(for: AppRoute.self) { route in
                            RouteDestinationView(route: route)
                        }
                }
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
        Group {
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
        .enableInteractivePopGesture()
    }
}
