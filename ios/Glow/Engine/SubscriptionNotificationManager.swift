import Foundation
import UserNotifications
import BackgroundTasks
import Combine

@MainActor
final class SubscriptionNotificationManager: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = SubscriptionNotificationManager()
    static let backgroundTaskID = "io.github.glow.ios.refresh"

    @Published var isAuthorized = false
    @Published var isChecking = false
    @Published var lastCheckedAt: Date?

    @Published private(set) var denied = false
    @Published private(set) var deliveryError: String?

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        Task { await refreshAuthorizationStatus() }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        denied = settings.authorizationStatus == .denied
        isAuthorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    func requestPermissionAndEnable() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            LocalStore.shared.settings.subscriptionNotificationsEnabled = granted
            LocalStore.shared.save()
            if granted {
                scheduleBackgroundRefresh()
            }
            return granted
        } catch {
            return false
        }
    }

    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundTaskID, using: .main) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handleBackgroundRefresh(task: refreshTask)
        }
    }

    func scheduleBackgroundRefresh() {
        guard LocalStore.shared.settings.subscriptionNotificationsEnabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60) // ~1 hour
        do {
            try BGTaskScheduler.shared.submit(request)
            deliveryError = nil
        } catch {
            deliveryError = "Background refresh unavailable. Glow will check while open."
        }
    }

    private func handleBackgroundRefresh(task: BGAppRefreshTask) {
        scheduleBackgroundRefresh()
        let work = Task { @MainActor in
            let count = await self.checkForNewUploads(sendLocalAlerts: true)
            task.setTaskCompleted(success: count >= 0)
        }
        task.expirationHandler = {
            work.cancel()
        }
    }

    @discardableResult
    func checkForNewUploads(sendLocalAlerts: Bool = true) async -> Int {
        let store = LocalStore.shared
        guard !store.subscriptions.isEmpty, !isChecking else { return 0 }
        isChecking = true
        defer {
            isChecking = false
            lastCheckedAt = Date()
        }

        await refreshAuthorizationStatus()
        guard !Task.isCancelled else { return -1 }
        let channels = Array(store.subscriptions)
        guard !channels.isEmpty else { return 0 }
        let key = "uploadCheckOffset"
        let offset = max(0, UserDefaults.standard.integer(forKey: key)) % channels.count
        let targets = (0..<min(15, channels.count)).map { channels[(offset + $0) % channels.count] }
        var foundCount = 0

        var hydratedInfos: [ChannelInfo] = []

        var completed = 0
        await withTaskGroup(of: (ChannelInfo, ChannelInfo?, [VideoItem]).self) { group in
            var pending = targets.makeIterator()
            @Sendable func fetch(_ channel: ChannelInfo) async -> (ChannelInfo, ChannelInfo?, [VideoItem]) {
                let page = try? await InnerTubeService.shared.fetchChannel(channelId: channel.id, fallbackName: channel.name)
                return (channel, page?.info, Array((page?.videos ?? []).prefix(3)))
            }
            for _ in 0..<3 {
                guard let channel = pending.next() else { break }
                group.addTask { await fetch(channel) }
            }

            for await (channel, info, latestVideos) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if let next = pending.next() {
                    group.addTask { await fetch(next) }
                }
                if let info { hydratedInfos.append(info); completed += 1 }
                let resolvedName = info?.name.isEmpty == false ? info!.name : channel.name
                guard !latestVideos.isEmpty else { continue }
                let previousSeen = Set(store.seenUploadIDs[channel.id] ?? [])
                let isFirstSeed = previousSeen.isEmpty

                for video in latestVideos {
                    if !previousSeen.contains(video.id) {
                        if !isFirstSeed {
                            store.addNotification(video: video, channelName: resolvedName)
                            foundCount += 1
                            if sendLocalAlerts && store.settings.subscriptionNotificationsEnabled && isAuthorized {
                                await postLocalNotification(video: video, channelName: resolvedName)
                            }
                        } else if store.notifications.count < 12 {
                            // Seed initial inbox gently so the bell isn't blank on first setup.
                            store.addNotification(video: video, channelName: resolvedName)
                        }
                    }
                }

                var updatedSeen = store.seenUploadIDs[channel.id] ?? []
                for video in latestVideos where !updatedSeen.contains(video.id) {
                    updatedSeen.insert(video.id, at: 0)
                }
                if updatedSeen.count > 40 {
                    updatedSeen = Array(updatedSeen.prefix(40))
                }
                store.seenUploadIDs[channel.id] = updatedSeen
            }
        }

        if !Task.isCancelled {
            UserDefaults.standard.set((offset + targets.count) % channels.count, forKey: key)
        }
        store.updateChannelInfoBatch(hydratedInfos)
        store.save()
        return Task.isCancelled || completed == 0 ? -1 : foundCount
    }

    func sendTestAlert() async {
        let content = UNMutableNotificationContent()
        content.title = "Glow"
        content.body = "Upload alerts are working."
        content.sound = .default
        do {
            try await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "glow-test", content: content, trigger: nil)
            )
        } catch {
            deliveryError = "Test alert failed. Check notification settings."
        }
    }

    private func postLocalNotification(video: VideoItem, channelName: String) async {
        let content = UNMutableNotificationContent()
        content.title = channelName.isEmpty ? "New Upload" : channelName
        content.body = video.title
        content.sound = .default
        content.userInfo = ["videoID": video.id]

        let req = UNNotificationRequest(
            identifier: "glow-upload-\(video.id)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        do {
            try await UNUserNotificationCenter.current().add(req)
        } catch {
            deliveryError = "Could not deliver upload alert. Check notification settings."
        }
    }
}
