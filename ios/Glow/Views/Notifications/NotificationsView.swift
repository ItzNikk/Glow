import SwiftUI

struct NotificationsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var notifier: SubscriptionNotificationManager

    private enum Filter: String, CaseIterable {
        case all = "All"
        case unread = "Unread"
    }

    @State private var selectedFilter: Filter = .all
    @State private var snapshotUnreadIDs: Set<String> = []

    private var filteredItems: [NotificationItem] {
        switch selectedFilter {
        case .all:
            return store.notifications
        case .unread:
            return store.notifications.filter { snapshotUnreadIDs.contains($0.id) || !$0.isRead }
        }
    }

    private var todayItems: [NotificationItem] {
        filteredItems.filter { Calendar.current.isDateInToday($0.receivedAt) }
    }

    private var earlierItems: [NotificationItem] {
        filteredItems.filter { !Calendar.current.isDateInToday($0.receivedAt) }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            // Solid YouTube-style filter pills (All / Unread)
            HStack(spacing: 8) {
                ForEach(Filter.allCases, id: \.self) { f in
                    let active = (selectedFilter == f)
                    Button {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        selectedFilter = f
                    } label: {
                        Text(f.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(active ? Color(.systemBackground) : Color.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(active ? Color.primary : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let error = notifier.deliveryError {
                        Text(error).font(.caption).foregroundStyle(.secondary).padding()
                    }
                    if !notifier.isAuthorized || !store.settings.subscriptionNotificationsEnabled {
                        HStack(spacing: 12) {
                            Image(systemName: "bell.badge.fill")
                                .font(.title3)
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Enable Upload Alerts")
                                    .font(.subheadline.weight(.semibold))
                                Text("Get notified locally when subscribed channels upload.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(notifier.denied ? "Settings" : "Allow") {
                                if notifier.denied {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                    return
                                }
                                Task {
                                    let ok = await notifier.requestPermissionAndEnable()
                                    if ok {
                                        await notifier.checkForNewUploads(sendLocalAlerts: false)
                                    }
                                }
                            }
                            .glowGlassProminentButtonStyle()
                        }
                        .padding(14)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }

                    if notifier.isAuthorized && store.settings.subscriptionNotificationsEnabled {
                        Button("Send test alert", systemImage: "bell.badge") {
                            Task { await notifier.sendTestAlert() }
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }

                    if filteredItems.isEmpty {
                        ContentUnavailableView(
                            selectedFilter == .unread ? "All Caught Up" : "No New Uploads",
                            systemImage: "bell.slash",
                            description: Text(
                                store.subscriptions.isEmpty
                                    ? "Subscribe to channels or import your YouTube Takeout to get upload alerts."
                                    : "Pull down or tap refresh to fetch the latest uploads."
                            )
                        )
                        .padding(.top, 56)
                    } else {
                        if !todayItems.isEmpty {
                            sectionHeader("Today")
                            ForEach(todayItems) { item in
                                notificationRow(item)
                            }
                        }
                        if !earlierItems.isEmpty {
                            sectionHeader("Earlier")
                            ForEach(earlierItems) { item in
                                notificationRow(item)
                            }
                        }
                    }
                }
                .padding(.bottom, 100)
            }
            .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
            .refreshable {
                await notifier.checkForNewUploads(sendLocalAlerts: true)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableInteractivePopGesture()
        .onAppear {
            snapshotUnreadIDs = Set(store.notifications.filter { !$0.isRead }.map(\.id))
            store.markAllNotificationsRead()
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            Text("Notifications")
                .font(GlowFont.sectionTitle)
                .tracking(-0.3)

            Spacer()

            NavigationLink(value: AppRoute.search) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")

            Button {
                Task { await notifier.checkForNewUploads(sendLocalAlerts: true) }
            } label: {
                if notifier.isChecking {
                    ProgressView()
                        .frame(width: 36, height: 36)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Check for new uploads")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }

    private func notificationRow(_ item: NotificationItem) -> some View {
        let isUnread = snapshotUnreadIDs.contains(item.id)
        return Button {
            player.playVideo(item.video)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(isUnread ? Color.blue : Color.clear)
                    .frame(width: 6, height: 6)
                    .padding(.top, 17)

                ChannelAvatarView(
                    channelId: item.video.channelId,
                    channelName: item.channelName,
                    avatarURL: item.video.channelAvatarURL,
                    size: 40
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.channelName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(item.video.title)
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    Text(item.receivedAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                AsyncThumbView(url: item.video.highResThumbnailURL, cornerRadius: 8, maxPixelSize: 320)
                    .frame(width: 96, height: 54)
                    .clipped()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
