import SwiftUI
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
    @State private var lastHomeTapAt: Date = .distantPast
    @State private var isUnlocked: Bool = true
    @State private var authError: String?

    var body: some View {
        ZStack {
            tabContent
                .opacity(store.settings.faceIDLockEnabled && !isUnlocked ? 0 : 1)

            if store.settings.faceIDLockEnabled && !isUnlocked {
                lockOverlay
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
            if store.settings.faceIDLockEnabled {
                isUnlocked = false
                authenticate()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                player.saveProgressNow()
                shortsController.pause()
                if store.settings.faceIDLockEnabled { isUnlocked = false }
                notifier.scheduleBackgroundRefresh()
            } else if newPhase == .active && store.settings.faceIDLockEnabled && !isUnlocked {
                authenticate()
            } else if newPhase != .active {
                shortsController.pause()
            }
        }
        .onChange(of: player.shouldOpenShortsTab) { _, shouldOpen in
            if shouldOpen {
                if selectedTab != .shorts {
                    previousTab = selectedTab
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    selectedTab = .shorts
                }
                player.shouldOpenShortsTab = false
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            }
        }
        .onChange(of: player.pendingShortID) { _, newID in
            if newID != nil && selectedTab == .shorts {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .shorts {
                shortsController.activateTab(player: player, store: store, neuro: GlowNeuroEngine.shared)
            } else {
                shortsController.pause()
            }
        }
        .onChange(of: player.returnFromShortsTick) { _, _ in
            shortsController.pause()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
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
                selectedTab != .shorts &&
                !player.isVideoSheetPresented &&
                !player.isMusicSheetPresented {
                FloatingMiniPlayer()
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.85), value: player.currentVideo?.id)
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
                ShortsView(controller: shortsController, isTabSelected: selectedTab == .shorts)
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
