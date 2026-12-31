import SwiftUI
import AVFoundation

@main
struct GlowApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = LocalStore.shared
    @StateObject private var player = GlowPlayerManager.shared
    @StateObject private var neuro = GlowNeuroEngine.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var notifier = SubscriptionNotificationManager.shared

    init() {
        configureAudioSession()
        SubscriptionNotificationManager.shared.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            let palette = GlowPalette.forTheme(store.settings.theme, accentChoice: store.settings.accentChoice)
            RootTabView()
                .environmentObject(store)
                .environmentObject(player)
                .environmentObject(neuro)
                .environmentObject(downloads)
                .environmentObject(notifier)
                .tint(palette.accent)
                .preferredColorScheme(palette.colorScheme)
                .task {
                    await InnerTubeService.shared.updateLocale(
                        gl: store.settings.regionCode,
                        hl: store.settings.languageCode
                    )
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await notifier.refreshAuthorizationStatus()
                    if store.settings.subscriptionNotificationsEnabled {
                        notifier.scheduleBackgroundRefresh()
                    }
                    // Give the initial feed and any deep-linked playback first use of the network.
                    do { try await Task.sleep(for: .seconds(5)) }
                    catch { return }
                    while !Task.isCancelled {
                        if store.settings.subscriptionNotificationsEnabled,
                           Date().timeIntervalSince(notifier.lastCheckedAt ?? .distantPast) >= 300 {
                            await notifier.checkForNewUploads()
                        }
                        do { try await Task.sleep(for: .seconds(300)) }
                        catch { return }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .inactive || phase == .background {
                        player.saveProgressNow()
                        store.saveNow()
                    }
                }
                .onOpenURL { url in
                    player.handleIncomingURL(url)
                }
        }
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            // Audio session failure is non-fatal at launch; playback retries if needed.
        }
    }
}
