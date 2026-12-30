import SwiftUI

struct ChannelView: View {
    let channelId: String
    let fallbackName: String

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: LocalStore

    @Namespace private var tabUnderlineNS

    @State private var data: ChannelPageData?
    @State private var shortsItems: [VideoItem] = []
    @State private var featured: [VideoItem]?
    @State private var liveItems: [VideoItem] = []
    @State private var playlistItems: [PlaylistSummary] = []
    @State private var tab: ChannelTab = .videos
    @State private var sortOrder: SortOrder = .latest
    @State private var expandDescription = false
    @State private var isLoading = false
    @State private var isLoadingShorts = false
    @State private var loadedShorts = false
    @State private var isLoadingLive = false
    @State private var loadedLive = false
    @State private var isLoadingPlaylists = false
    @State private var loadedPlaylists = false
    @State private var errorMessage: String?

    enum ChannelTab: String, CaseIterable {
        case home = "Home"
        case videos = "Videos"
        case shorts = "Shorts"
        case live = "Live"
        case playlists = "Playlists"
    }

    enum SortOrder: String, CaseIterable {
        case latest = "Latest"
        case popular = "Popular"
        case oldest = "Oldest"
    }

    private var displayedVideos: [VideoItem] {
        guard let list = data?.videos else { return [] }
        switch sortOrder {
        case .latest: return list
        case .popular: return list.sorted { $0.viewCount > $1.viewCount }
        case .oldest: return list.reversed()
        }
    }

    private var displayedShorts: [VideoItem] {
        switch sortOrder {
        case .latest: return shortsItems
        case .popular: return shortsItems.sorted { $0.viewCount > $1.viewCount }
        case .oldest: return shortsItems.reversed()
        }
    }

    private var displayedLive: [VideoItem] {
        switch sortOrder {
        case .latest: return liveItems
        case .popular: return liveItems.sorted { $0.viewCount > $1.viewCount }
        case .oldest: return liveItems.reversed()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let info = data?.info {
                        header(info)
                    }

                    underlineTabBar

                    if tab == .videos || tab == .shorts || tab == .live {
                        sortPillsBar
                    }

                    if isLoading && data == nil {
                        ProgressView("Loading channel…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else if let errorMessage, data == nil {
                        ContentUnavailableView(
                            "Couldn't Load Channel",
                            systemImage: "person.crop.circle.badge.exclamationmark",
                            description: Text(errorMessage)
                        )
                    } else if data != nil {
                        switch tab {
                        case .home:
                            if let featured {
                                if featured.isEmpty {
                                    ContentUnavailableView("No featured videos", systemImage: "play.rectangle")
                                } else {
                                    ForEach(featured) { video in
                                        VideoCardView(video: video, edgeToEdge: true)
                                    }
                                }
                            } else {
                                ProgressView("Loading featured videos?")
                                    .frame(maxWidth: .infinity)
                                    .task {
                                        let page = try? await InnerTubeService.shared.fetchChannel(
                                            channelId: channelId, fallbackName: fallbackName, home: true
                                        )
                                        if !Task.isCancelled { featured = page?.videos ?? [] }
                                    }
                            }
                        case .videos:
                            if displayedVideos.isEmpty {
                                ContentUnavailableView(
                                    "No Videos",
                                    systemImage: "play.rectangle",
                                    description: Text("This channel hasn't posted videos yet.")
                                )
                                .padding(.vertical, 36)
                            } else {
                                ForEach(displayedVideos) { v in
                                    VideoCardView(video: v, edgeToEdge: true)
                                }
                            }
                        case .shorts:
                            if isLoadingShorts {
                                ProgressView("Loading Shorts…")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                            } else if displayedShorts.isEmpty {
                                ContentUnavailableView(
                                    "No Shorts",
                                    systemImage: "play.square.stack",
                                    description: Text("This channel doesn't have any Shorts right now.")
                                )
                                .padding(.vertical, 36)
                            } else {
                                LazyVGrid(
                                    columns: [
                                        GridItem(.flexible(), spacing: 2),
                                        GridItem(.flexible(), spacing: 2),
                                        GridItem(.flexible(), spacing: 2)
                                    ],
                                    spacing: 2
                                ) {
                                    ForEach(displayedShorts) { s in
                                        CompactShortTile(video: s, queue: displayedShorts)
                                    }
                                }
                            }
                        case .live:
                            if isLoadingLive {
                                ProgressView("Loading Live streams…")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                            } else if displayedLive.isEmpty {
                                ContentUnavailableView(
                                    "No Live Streams",
                                    systemImage: "dot.radiowaves.left.and.right",
                                    description: Text("This channel doesn't have any live or past streams.")
                                )
                                .padding(.vertical, 36)
                            } else {
                                ForEach(displayedLive) { v in
                                    VideoCardView(video: v, edgeToEdge: true)
                                }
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
                                                .frame(width: 112, height: 63)
                                                .clipped()
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(pl.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(2)
                                                Text(pl.videoCountText)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.horizontal, 14)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 100)
                .animation(.easeOut(duration: 0.18), value: tab)
                .animation(.easeOut(duration: 0.18), value: sortOrder)
            }
            .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
            .simultaneousGesture(tabSwipeGesture)
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableInteractivePopGesture()
        .task {
            if data == nil {
                await load()
            }
        }
        .onChange(of: tab) { _, newTab in
            if newTab == .shorts && shortsItems.isEmpty && !loadedShorts {
                Task { await loadShorts() }
            } else if newTab == .live && liveItems.isEmpty && !loadedLive {
                Task { await loadLive() }
            } else if newTab == .playlists && playlistItems.isEmpty && !loadedPlaylists {
                Task { await loadPlaylists() }
            }
        }
    }

    private var tabSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard value.startLocation.x > 24, abs(dx) > 56, abs(dx) > abs(dy) * 1.35 else { return }
                let allTabs = ChannelTab.allCases
                guard let idx = allTabs.firstIndex(of: tab) else { return }
                let nextIdx = dx < 0 ? idx + 1 : idx - 1
                guard allTabs.indices.contains(nextIdx) else { return }
                GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                withAnimation(.easeOut(duration: 0.18)) {
                    tab = allTabs[nextIdx]
                }
            }
    }

    // MARK: - Top Navigation Bar (matches YouTube channel screens)

    private var topBar: some View {
        HStack(spacing: 8) {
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

            Spacer()

            NavigationLink(value: AppRoute.search) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")

            if let shareURL = URL(string: "https://youtube.com/channel/\(channelId)") {
                Menu {
                    ShareLink(item: shareURL) {
                        Label("Share Channel", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary)
                        .rotationEffect(.degrees(90))
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Channel options")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    // MARK: - Header (Banner + Centered/Left-Aligned YouTube Style)

    @ViewBuilder
    private func header(_ info: ChannelInfo) -> some View {
        if !info.bannerURL.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                AsyncThumbView(url: URL(string: info.bannerURL), cornerRadius: 12, maxPixelSize: 1080)
                    .frame(height: 104)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .padding(.horizontal, 14)

                HStack(alignment: .center, spacing: 14) {
                    ChannelAvatarView(
                        channelId: info.id,
                        channelName: info.name,
                        avatarURL: info.avatarURL,
                        size: 72
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info.name)
                            .font(GlowFont.channelTitle)
                            .tracking(-0.45)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            if !info.handle.isEmpty {
                                Text(info.handle)
                            }
                            if !info.subscriberCountText.isEmpty {
                                Text(info.subscriberCountText)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)

                if !info.descriptionText.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            expandDescription.toggle()
                        }
                    } label: {
                        Text(info.descriptionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(expandDescription ? nil : 2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 14)
                }

                subscribeButton(info)
                    .padding(.horizontal, 14)
            }
        } else {
            VStack(spacing: 10) {
                ChannelAvatarView(
                    channelId: info.id,
                    channelName: info.name,
                    avatarURL: info.avatarURL,
                    size: 76
                )

                Text(info.name)
                    .font(GlowFont.channelTitle)
                    .tracking(-0.45)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                let meta = [info.handle, info.subscriberCountText]
                    .filter { !$0.isEmpty }
                    .joined(separator: "  ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !info.descriptionText.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            expandDescription.toggle()
                        }
                    } label: {
                        Text(info.descriptionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(expandDescription ? nil : 2)
                            .multilineTextAlignment(.center)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 24)
                }

                subscribeButton(info)
                    .padding(.top, 4)
                    .padding(.horizontal, 14)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func subscribeButton(_ info: ChannelInfo) -> some View {
        let subscribed = store.isSubscribed(info.id)
        return Button {
            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
            store.toggleSubscription(info)
        } label: {
            Text(subscribed ? "Subscribed" : "Subscribe")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(subscribed ? Color.primary : Color(.systemBackground))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(subscribed ? Color(.secondarySystemBackground) : Color.primary, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Underline Tab Bar & Sort Pills

    private var underlineTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) {
                ForEach(ChannelTab.allCases, id: \.self) { t in
                    let active = (tab == t)
                    Button {
                        if tab != t {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            withAnimation(.easeOut(duration: 0.18)) {
                                tab = t
                            }
                        }
                    } label: {
                        VStack(spacing: 8) {
                            Text(t.rawValue)
                                .font(.subheadline.weight(active ? .bold : .medium))
                                .foregroundStyle(active ? Color.primary : Color.secondary)
                                .fixedSize()
                            ZStack {
                                Color.clear.frame(height: 2)
                                if active {
                                    Rectangle()
                                        .fill(Color.primary)
                                        .frame(height: 2)
                                        .matchedGeometryEffect(id: "channel-tab-underline", in: tabUnderlineNS)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var sortPillsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SortOrder.allCases, id: \.self) { order in
                    let active = (sortOrder == order)
                    Button {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        sortOrder = order
                    } label: {
                        Text(order.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(active ? Color(.systemBackground) : Color.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(active ? Color.primary : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    // MARK: - Loading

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
            } else if tab == .live && liveItems.isEmpty && !loadedLive {
                await loadLive()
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

    private func loadLive() async {
        guard !isLoadingLive else { return }
        isLoadingLive = true
        defer {
            isLoadingLive = false
            loadedLive = true
        }
        let name = data?.info.name ?? fallbackName
        let avatar = data?.info.avatarURL ?? ""
        if let fetched = try? await InnerTubeService.shared.fetchChannelLive(
            channelId: channelId,
            fallbackName: name,
            fallbackAvatarURL: avatar
        ) {
            liveItems = fetched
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
        Color.clear
            .aspectRatio(9.0 / 16.0, contentMode: .fit)
            .overlay {
                GeometryReader { cardGeo in
                    Button {
                        player.openShort(
                            video,
                            inQueue: queue.isEmpty ? [video] : queue,
                            sourceFrame: cardGeo.frame(in: .global)
                        )
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 0, maxPixelSize: 380)
                                .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                                .clipped()
                            Color.black.opacity(0.32)
                                .frame(height: 36)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            Text(video.viewCountText.isEmpty ? video.title : video.viewCountText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.bottom, 6)
                        }
                        .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                        .clipped()
                    }
                    .buttonStyle(.plain)
                }
            }
            .clipped()
    }
}
