import SwiftUI

struct ChannelView: View {
    let channelId: String
    let fallbackName: String

    @EnvironmentObject private var store: LocalStore

    @State private var data: ChannelPageData?
    @State private var shortsItems: [VideoItem] = []
    @State private var playlistItems: [PlaylistSummary] = []
    @State private var tab: ChannelTab = .videos
    @State private var isLoading = false
    @State private var isLoadingShorts = false
    @State private var loadedShorts = false
    @State private var isLoadingPlaylists = false
    @State private var loadedPlaylists = false
    @State private var errorMessage: String?

    enum ChannelTab: String, CaseIterable {
        case videos = "Videos"
        case shorts = "Shorts"
        case playlists = "Playlists"
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let info = data?.info {
                    header(info)
                }

                Picker("Tab", selection: $tab) {
                    ForEach(ChannelTab.allCases, id: \.self) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if isLoading && data == nil {
                    ProgressView("Loading channel…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if let errorMessage, data == nil {
                    ContentUnavailableView("Couldn't Load Channel", systemImage: "person.crop.circle.badge.exclamationmark", description: Text(errorMessage))
                } else if let data {
                    switch tab {
                    case .videos:
                        ForEach(data.videos) { v in
                            VideoCardView(video: v).padding(.horizontal)
                        }
                    case .shorts:
                        if isLoadingShorts {
                            ProgressView("Loading Shorts…")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        } else if shortsItems.isEmpty {
                            ContentUnavailableView(
                                "No Shorts",
                                systemImage: "play.square.stack",
                                description: Text("This channel doesn't have any Shorts right now.")
                            )
                            .padding(.vertical, 36)
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                ForEach(shortsItems) { s in
                                    CompactShortTile(video: s, queue: shortsItems)
                                }
                            }
                            .padding(.horizontal)
                        }
                    case .playlists:
                        if isLoadingPlaylists {
                            ProgressView("Loading Playlists…")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        } else if playlistItems.isEmpty {
                            ContentUnavailableView(
                                "No Playlists",
                                systemImage: "list.bullet.rectangle",
                                description: Text("This channel doesn't have any public playlists.")
                            )
                            .padding(.vertical, 36)
                        } else {
                            ForEach(playlistItems) { pl in
                                NavigationLink(value: AppRoute.playlist(pl.id, pl.title)) {
                                    HStack(spacing: 12) {
                                        AsyncThumbView(url: URL(string: pl.thumbnailURL), cornerRadius: 10)
                                            .frame(width: 96, height: 54)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(pl.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(pl.videoCountText)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 100)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: tab)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isLoading)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isLoadingShorts)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isLoadingPlaylists)
        }
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .navigationTitle(data?.info.name ?? fallbackName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if data == nil {
                await load()
            }
        }
        .onChange(of: tab) { _, newTab in
            if newTab == .shorts && shortsItems.isEmpty && !loadedShorts {
                Task { await loadShorts() }
            } else if newTab == .playlists && playlistItems.isEmpty && !loadedPlaylists {
                Task { await loadPlaylists() }
            }
        }
    }

    private func header(_ info: ChannelInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !info.bannerURL.isEmpty {
                AsyncThumbView(url: URL(string: info.bannerURL), cornerRadius: 0)
                    .frame(height: 120)
                    .frame(maxWidth: .infinity)
                    .clipped()
            }
            HStack(spacing: 14) {
                ChannelAvatarView(
                    channelId: info.id,
                    channelName: info.name,
                    avatarURL: info.avatarURL,
                    size: 64
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(info.name).font(.title3.bold())
                    if !info.handle.isEmpty {
                        Text(info.handle).font(.caption).foregroundStyle(.secondary)
                    }
                    if !info.subscriberCountText.isEmpty {
                        Text(info.subscriberCountText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                let subscribed = store.isSubscribed(info.id)
                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    store.toggleSubscription(info)
                } label: {
                    Text(subscribed ? "Subscribed" : "Subscribe")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(subscribed ? Color.primary : Color(.systemBackground))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(subscribed ? Color(.secondarySystemBackground) : Color.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)

            if !info.descriptionText.isEmpty {
                Text(info.descriptionText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.horizontal)
            }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await InnerTubeService.shared.fetchChannel(channelId: channelId, fallbackName: fallbackName)
            data = page
            shortsItems = page.shorts
            playlistItems = page.playlists
            if store.isSubscribed(page.info.id) {
                store.updateChannelInfo(page.info)
            }
            if tab == .shorts && shortsItems.isEmpty && !loadedShorts {
                await loadShorts()
            } else if tab == .playlists && playlistItems.isEmpty && !loadedPlaylists {
                await loadPlaylists()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadShorts() async {
        guard !isLoadingShorts else { return }
        isLoadingShorts = true
        defer {
            isLoadingShorts = false
            loadedShorts = true
        }
        let name = data?.info.name ?? fallbackName
        let avatar = data?.info.avatarURL ?? ""
        if let fetched = try? await InnerTubeService.shared.fetchChannelShorts(
            channelId: channelId,
            fallbackName: name,
            fallbackAvatarURL: avatar
        ) {
            shortsItems = fetched
        }
    }

    private func loadPlaylists() async {
        guard !isLoadingPlaylists else { return }
        isLoadingPlaylists = true
        defer {
            isLoadingPlaylists = false
            loadedPlaylists = true
        }
        if let fetched = try? await InnerTubeService.shared.fetchChannelPlaylists(channelId: channelId) {
            playlistItems = fetched
        }
    }
}

private struct CompactShortTile: View {
    let video: VideoItem
    var queue: [VideoItem] = []
    @EnvironmentObject private var player: GlowPlayerManager

    var body: some View {
        Button {
            player.openShort(video, inQueue: queue.isEmpty ? [video] : queue)
        } label: {
            Color.clear
                .aspectRatio(9.0 / 14.0, contentMode: .fit)
                .overlay(
                    ZStack(alignment: .bottomLeading) {
                        AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 0, maxPixelSize: 480)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                        LinearGradient(
                            colors: [.clear, .clear, Color.black.opacity(0.75)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        Text(video.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
