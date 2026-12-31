import SwiftUI

struct VideoCardView: View {
    let video: VideoItem
    var edgeToEdge: Bool = false
    var onNotInterested: (() -> Void)? = nil

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var downloads: DownloadManager

    @State private var branding: DeArrowBranding?
    @State private var showWhySheet: Bool = false

    private var displayTitle: String {
        if store.settings.deArrowEnabled, let t = branding?.title, !t.isEmpty {
            return t
        }
        return video.title
    }

    private var displayThumbURL: URL? {
        if store.settings.deArrowEnabled, let u = branding?.thumbnailURL, let url = URL(string: u) {
            return url
        }
        return video.highResThumbnailURL
    }

    private var watchProgress: Double {
        guard store.settings.showWatchProgressBars, !store.isIncognito else { return 0 }
        return store.watchProgress(for: video.id)
    }

    var body: some View {
        Group {
            if store.settings.feedDensity == .compact {
                compactCard
            } else {
                comfortableCard
            }
        }
        .accessibilityElement(children: .contain)
        .sheet(isPresented: $showWhySheet) {
            WhyThisVideoSheet(
                video: video,
                explanation: GlowFeedEngine.shared.explanation(for: video.id)
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task(id: video.id) {
            guard store.settings.deArrowEnabled else {
                branding = nil
                return
            }
            if let cached = await DeArrowService.shared.cachedBranding(for: video.id) {
                guard !Task.isCancelled else { return }
                branding = cached
            } else {
                branding = nil
                let fetched = await DeArrowService.shared.fetchBranding(for: video.id)
                guard !Task.isCancelled else { return }
                branding = fetched
            }
        }
    }

    private var comfortableCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                player.playVideo(video)
            } label: {
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay(
                        ZStack(alignment: .bottomTrailing) {
                            AsyncThumbView(url: displayThumbURL, cornerRadius: edgeToEdge ? 0 : 12)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipped()

                            if !video.durationText.isEmpty {
                                Text(video.durationText)
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        video.isLive ? Color.red : Color.black.opacity(0.80),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                                    .padding(8)
                            }

                            if watchProgress > 0 {
                                GeometryReader { geo in
                                    Rectangle()
                                        .fill(Color.red)
                                        .frame(width: geo.size.width * watchProgress, height: 3)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                }
                                .allowsHitTesting(false)
                            }
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: edgeToEdge ? 0 : 12, style: .continuous))
            }
            .buttonStyle(.glowScrollSafe)

            HStack(alignment: .top, spacing: 11) {
                tappableChannelAvatar(size: 36)

                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        player.playVideo(video)
                    } label: {
                        Text(displayTitle)
                            .font(GlowFont.videoTitle)
                            .tracking(-0.15)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.glowScrollSafe)

                    channelAndStatsLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 2)

                actionMenu
            }
            .padding(.horizontal, edgeToEdge ? 14 : 0)
        }
    }

    private var compactCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                player.playVideo(video)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    AsyncThumbView(url: displayThumbURL, cornerRadius: 0, maxPixelSize: 380)
                        .frame(width: 144, height: 81)
                        .clipped()

                    if !video.durationText.isEmpty {
                        Text(video.durationText)
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                video.isLive ? Color.red : Color.black.opacity(0.80),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .padding(5)
                    }

                    if watchProgress > 0 {
                        GeometryReader { geo in
                            Rectangle()
                                .fill(Color.red)
                                .frame(width: geo.size.width * watchProgress, height: 3)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: 144, height: 81)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.glowScrollSafe)

            VStack(alignment: .leading, spacing: 4) {
                Button {
                    player.playVideo(video)
                } label: {
                    Text(displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.glowScrollSafe)

                if !video.channelId.isEmpty {
                    NavigationLink(value: AppRoute.channel(video.channelId, video.channelName)) {
                        HStack(spacing: 5) {
                            channelAvatarView(size: 16)
                            Text(store.resolvedChannelName(channelId: video.channelId, current: video.channelName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(store.resolvedChannelName(channelId: video.channelId, current: video.channelName)) channel")
                } else {
                    HStack(spacing: 5) {
                        channelAvatarView(size: 16)
                        Text(store.resolvedChannelName(channelId: video.channelId, current: video.channelName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                let statsLine = [video.viewCountText, video.publishedText]
                    .filter { !$0.isEmpty }
                    .joined(separator: " • ")
                if !statsLine.isEmpty {
                    Text(statsLine)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actionMenu
        }
        .padding(.horizontal, edgeToEdge ? 14 : 0)
    }

    @ViewBuilder
    private func tappableChannelAvatar(size: CGFloat) -> some View {
        if !video.channelId.isEmpty {
            NavigationLink(value: AppRoute.channel(video.channelId, video.channelName)) {
                channelAvatarView(size: size)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(store.resolvedChannelName(channelId: video.channelId, current: video.channelName)) channel")
        } else {
            channelAvatarView(size: size)
        }
    }

    private var actionMenu: some View {
        Menu {
            if !store.isIncognito {
                Button {
                    store.toggleWatchLater(video)
                } label: {
                    Label(
                        store.isInWatchLater(video.id) ? "Remove from Watch later" : "Save to Watch later",
                        systemImage: store.isInWatchLater(video.id) ? "clock.badge.checkmark.fill" : "clock"
                    )
                }
            }

            Button {
                player.addToQueue(video)
            } label: {
                Label("Add to Queue", systemImage: "text.badge.plus")
            }

            if !store.isIncognito {
                Button {
                    store.toggleFavorite(video)
                } label: {
                    Label(
                        store.isFavorite(video.id) ? "Remove Favorite" : "Save to Favorites",
                        systemImage: store.isFavorite(video.id) ? "heart.slash" : "heart"
                    )
                }
                if !store.playlists.isEmpty {
                    Menu("Add to Playlist") {
                        ForEach(store.playlists) { pl in
                            Button(pl.name) {
                                store.addVideo(video, toPlaylist: pl.id)
                            }
                        }
                    }
                }
            }

            Button {
                Task { await downloads.download(video: video, audioOnly: false) }
            } label: {
                Label("Download Video", systemImage: "arrow.down.circle")
            }
            Button {
                Task { await downloads.download(video: video, audioOnly: true) }
            } label: {
                Label("Download Audio", systemImage: "waveform.circle")
            }
            if !video.channelId.isEmpty {
                NavigationLink(value: AppRoute.channel(video.channelId, video.channelName)) {
                    Label("Open Channel", systemImage: "person.crop.circle")
                }
            }
            Button {
                showWhySheet = true
            } label: {
                Label("Why this video?", systemImage: "info.circle")
            }
            if !store.isIncognito {
                Button {
                    GlowNeuroEngine.shared.recordInterested(video: video)
                } label: {
                    Label("Interested", systemImage: "sparkles")
                }
            }
            if let onNotInterested {
                Divider()
                Button(role: .destructive) {
                    onNotInterested()
                } label: {
                    Label("Not Interested", systemImage: "hand.thumbsdown")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
        }
        .accessibilityLabel("More actions for \(displayTitle)")
    }

    @ViewBuilder
    private func channelAvatarView(size: CGFloat) -> some View {
        ChannelAvatarView(
            channelId: video.channelId,
            channelName: video.channelName,
            avatarURL: video.channelAvatarURL,
            size: size
        )
    }

    private var resolvedChannelName: String {
        store.resolvedChannelName(channelId: video.channelId, current: video.channelName)
    }

    private var statsLine: String {
        [video.viewCountText, video.publishedText]
            .filter { !$0.isEmpty }
            .joined(separator: " • ")
    }

    private var channelAndStatsLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if !video.channelId.isEmpty && !resolvedChannelName.isEmpty {
                NavigationLink(value: AppRoute.channel(video.channelId, resolvedChannelName)) {
                    Text(resolvedChannelName)
                        .font(GlowFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(resolvedChannelName) channel")
            } else if !resolvedChannelName.isEmpty {
                Text(resolvedChannelName)
                    .font(GlowFont.meta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if !statsLine.isEmpty {
                Button {
                    player.playVideo(video)
                } label: {
                    Text(resolvedChannelName.isEmpty ? statsLine : " • \(statsLine)")
                        .font(GlowFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.glowScrollSafe)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactVideoRow: View {
    let video: VideoItem

    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore

    private var watchProgress: Double {
        guard !video.isMusic, store.settings.showWatchProgressBars, !store.isIncognito else { return 0 }
        return store.watchProgress(for: video.id)
    }

    private var resolvedChannelName: String {
        store.resolvedChannelName(channelId: video.channelId, current: video.channelName)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.playVideo(video)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 0)
                        .frame(width: video.isMusic ? 56 : 132, height: video.isMusic ? 56 : 74)
                        .clipped()
                    if !video.isMusic && !video.durationText.isEmpty {
                        Text(video.durationText)
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.78), in: Capsule())
                            .padding(4)
                    }
                    if watchProgress > 0 {
                        GeometryReader { geo in
                            Rectangle()
                                .fill(Color.red)
                                .frame(width: geo.size.width * watchProgress, height: 3)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: video.isMusic ? 56 : 132, height: video.isMusic ? 56 : 74)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.glowScrollSafe)

            VStack(alignment: .leading, spacing: 4) {
                Button {
                    player.playVideo(video)
                } label: {
                    Text(video.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.glowScrollSafe)

                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if !video.channelId.isEmpty && !resolvedChannelName.isEmpty {
                        NavigationLink(value: AppRoute.channel(video.channelId, resolvedChannelName)) {
                            Text(resolvedChannelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(resolvedChannelName) channel")
                    } else if !resolvedChannelName.isEmpty {
                        Text(resolvedChannelName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if !video.viewCountText.isEmpty {
                        Button {
                            player.playVideo(video)
                        } label: {
                            Text(resolvedChannelName.isEmpty ? video.viewCountText : " • \(video.viewCountText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(-1)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.glowScrollSafe)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
    }
}
