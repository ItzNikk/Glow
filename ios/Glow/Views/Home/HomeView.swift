import SwiftUI

struct HomeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var player: GlowPlayerManager
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var isRegularWidth: Bool { sizeClass == .regular }

    @Namespace private var tabUnderlineNS
    @State private var selectedCategory: HomeCategoryTab = .home
    @State private var videos: [VideoItem] = []
    @State private var shorts: [VideoItem] = []
    @State private var subShelf: [VideoItem] = []
    @State private var topicLabel: String?
    @State private var engineLabel: String = "GlowNeuro"
    @State private var continuationToken: String?
    @State private var pagedCount: Int = 0
    @State private var consecutiveEmptyPages: Int = 0
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?
    @State private var offlineBannerMessage: String?

    @State private var feedTask: Task<Void, Never>?
    @State private var loadMoreTask: Task<Void, Never>?
    @State private var activeLoadID = UUID()
    @State private var didInitialLoad = false
    @State private var isRestoredCacheStale = false
    @State private var hasScrolledDown = false

    var body: some View {
        VStack(spacing: 0) {
            youtubeTopBar
            categoryTabBar
            Divider().opacity(0.25)

            if store.isIncognito {
                GlowIncognitoBar {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    store.setIncognito(false)
                }
            }

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: store.settings.feedDensity == .compact ? 12 : 20) {
                        Color.clear
                            .frame(height: 0)
                            .id("home-top")

                        if !store.isIncognito, let offlineBannerMessage {
                            offlineBanner(offlineBannerMessage)
                                .padding(.top, 8)
                        }

                    if selectedCategory == .trending {
                        HStack(spacing: 10) {
                            Image(systemName: "flame.fill")
                                .foregroundStyle(.red)
                            Text("Trending in \(GlowRegions.displayName(for: store.settings.regionCode))")
                                .font(.subheadline.weight(.bold))
                                .lineLimit(1)
                            Spacer()
                            Menu {
                                ForEach(GlowRegions.all, id: \.code) { region in
                                    Button {
                                        store.settings.regionCode = region.code
                                        store.save()
                                        Task {
                                            await InnerTubeService.shared.updateLocale(
                                                gl: region.code,
                                                hl: store.settings.languageCode
                                            )
                                        }
                                        startFeedLoad(resetExisting: true)
                                    } label: {
                                        HStack {
                                            Text(region.name)
                                            if store.settings.regionCode.caseInsensitiveCompare(region.code) == .orderedSame {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "mappin.and.ellipse")
                                        .font(.caption2)
                                    Text(store.settings.regionCode.uppercased())
                                        .font(.caption.weight(.bold))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                    }

                    if !store.isIncognito && store.subscriptions.isEmpty && neuro.state.totalInteractions < 5 && selectedCategory == .home {
                        onboardingBanner
                            .padding(.top, 8)
                    }

                    if !store.isIncognito && store.settings.showContinueWatchingOnHome && !store.continueWatching.isEmpty && selectedCategory == .home {
                        continueWatchingShelf
                    }

                    if !store.isIncognito && !subShelf.isEmpty && selectedCategory == .home {
                        subscriptionsShelf
                    }

                    if !store.isIncognito, let topicLabel, selectedCategory == .home {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(.red)
                            Text("For your taste: \(topicLabel)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(engineLabel)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                    }

                    if selectedCategory == .subs && store.isIncognito {
                        ContentUnavailableView {
                            Label("Subscriptions Hidden", systemImage: "eyeglasses")
                        } description: {
                            Text("Turn off Incognito to browse uploads from your subscribed channels.")
                        } actions: {
                            Button("Turn off Incognito") {
                                GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                                store.setIncognito(false)
                            }
                            .glowGlassProminentButtonStyle()
                        }
                        .padding(.vertical, 52)
                    } else if videos.isEmpty && isLoading {
                        ForEach(0..<4, id: \.self) { _ in
                            SkeletonCardView(edgeToEdge: true)
                        }
                    } else if let errorMessage, videos.isEmpty {
                        ContentUnavailableView {
                            Label("Couldn't Load Feed", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            Button("Retry") {
                                startFeedLoad(resetExisting: true)
                            }
                            .glowGlassProminentButtonStyle()
                        }
                        .padding(.vertical, 40)
                    } else if selectedCategory == .subs && store.subscriptions.isEmpty {
                        ContentUnavailableView(
                            "No Subscriptions Yet",
                            systemImage: "person.2.slash",
                            description: Text("Import your Google Takeout ZIP in Settings or subscribe to channels locally.")
                        )
                        .padding(.vertical, 52)
                    } else {
                        if isRegularWidth {
                            LazyVGrid(
                                columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)],
                                spacing: store.settings.feedDensity == .compact ? 12 : 20
                            ) {
                                ForEach(Array(videos.enumerated()), id: \.element.id) { idx, video in
                                    VideoCardView(video: video, edgeToEdge: false) {
                                        neuro.recordNotInterested(video: video)
                                        if !store.isIncognito {
                                            HomeFeedCache.shared.removeVideoEverywhere(videoID: video.id)
                                        }
                                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                            videos.removeAll(where: { $0.id == video.id })
                                            subShelf.removeAll(where: { $0.id == video.id })
                                        }
                                    }
                                    .modifier(VisibleFeedCard(id: video.id))
                                    .onAppear {
                                        if idx >= 2 { hasScrolledDown = true }
                                        prefetchUpcoming(from: idx)
                                        if idx >= max(0, videos.count - 4) {
                                            triggerLoadMoreIfNeeded()
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)

                            if store.settings.showShortsShelfOnHome && !shorts.isEmpty && selectedCategory == .home {
                                shortsGridShelf
                            }
                        } else {
                            ForEach(Array(videos.enumerated()), id: \.element.id) { idx, video in
                                VideoCardView(video: video, edgeToEdge: true) {
                                    neuro.recordNotInterested(video: video)
                                    if !store.isIncognito {
                                        HomeFeedCache.shared.removeVideoEverywhere(videoID: video.id)
                                    }
                                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                        videos.removeAll(where: { $0.id == video.id })
                                        subShelf.removeAll(where: { $0.id == video.id })
                                    }
                                }
                                .modifier(VisibleFeedCard(id: video.id))
                                .onAppear {
                                    if idx >= 2 { hasScrolledDown = true }
                                    prefetchUpcoming(from: idx)
                                    if idx >= max(0, videos.count - 4) {
                                        triggerLoadMoreIfNeeded()
                                    }
                                }

                                if store.settings.showShortsShelfOnHome && idx == 1 && (!shorts.isEmpty || isLoading) && selectedCategory == .home {
                                    shortsGridShelf
                                }
                            }

                            if store.settings.showShortsShelfOnHome && videos.count <= 1 && (!shorts.isEmpty || isLoading) && selectedCategory == .home {
                                shortsGridShelf
                            }
                        }

                        if isLoadingMore {
                            SkeletonCardView(edgeToEdge: !isRegularWidth)
                                .padding(.horizontal, isRegularWidth ? 16 : 0)
                        }

                        // Reliable infinite-scroll bottom sentinel (fires even on fast flings)
                        Color.clear
                            .frame(height: 24)
                            .onAppear {
                                triggerLoadMoreIfNeeded()
                            }

                        if !isLoading && !isLoadingMore && !videos.isEmpty && consecutiveEmptyPages >= 2 {
                            Button {
                                consecutiveEmptyPages = 0
                                triggerLoadMoreIfNeeded()
                            } label: {
                                Label("Load more videos", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .background(Color(.secondarySystemBackground), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 4)
                        }
                    }
                }
                .padding(.bottom, 110)
                }
                .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
                .refreshable {
                    await refreshAsync()
                }
                .onChange(of: player.homeScrollTopTick) { _, _ in
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                        scrollProxy.scrollTo("home-top", anchor: .top)
                    }
                }
                .onChange(of: player.homeRefreshTick) { _, _ in
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                        scrollProxy.scrollTo("home-top", anchor: .top)
                    }
                    Task { await refreshAsync() }
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableInteractivePopGesture()
        .onAppear {
            if !didInitialLoad {
                didInitialLoad = true
                restoreFromCache(for: selectedCategory)
                // Append fresh results progressively without reordering cards already on screen!
                startFeedLoad(resetExisting: false)
            }
        }
        .onChange(of: store.profileRevision) { _, _ in
            if store.isIncognito {
                videos = []
                shorts = []
                subShelf = []
                topicLabel = nil
                continuationToken = nil
                startFeedLoad(resetExisting: true)
            } else {
                restoreFromCache(for: selectedCategory)
                startFeedLoad(resetExisting: videos.isEmpty)
            }
        }
        .onDisappear {
            // Keep cache persisted; do not leak active paging requests.
            loadMoreTask?.cancel()
        }
    }

    // MARK: - YouTube-Style Top Bar

    private var youtubeTopBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.red)
                        .frame(width: 30, height: 21)
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                }
                Text("Glow")
                    .font(GlowFont.wordmark)
                    .tracking(-0.6)
            }

            Spacer()

            NavigationLink(value: AppRoute.notifications) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "bell")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(6)

                    if store.unreadNotificationCount > 0 {
                        Text(store.unreadNotificationCount > 9 ? "9+" : "\(store.unreadNotificationCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red, in: Capsule())
                            .offset(x: 2, y: 1)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Notifications")

            NavigationLink(value: AppRoute.search) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Underline Category Strip

    private var categoryTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 22) {
                ForEach(HomeCategoryTab.allCases) { tab in
                    let isSelected = (selectedCategory == tab)
                    Button {
                        if selectedCategory != tab {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            withAnimation(.easeOut(duration: 0.18)) {
                                selectedCategory = tab
                            }
                            restoreFromCache(for: tab)
                            startFeedLoad(resetExisting: videos.isEmpty)
                        }
                    } label: {
                        VStack(spacing: 8) {
                            Text(tab.rawValue)
                                .font(GlowFont.tab)
                                .fontWeight(isSelected ? .bold : .medium)
                                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            if isSelected {
                                Rectangle()
                                    .fill(Color.red)
                                    .frame(height: 2.5)
                                    .matchedGeometryEffect(id: "cat-underline", in: tabUnderlineNS)
                            } else {
                                Color.clear
                                    .frame(height: 2.5)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
        }
    }

    private func offlineBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button("Retry") {
                startFeedLoad(resetExisting: false)
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(.red)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.10))
    }

    // MARK: - 2-Column Shorts Shelf inside Home

    private var shortsGridShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "play.square.stack.fill")
                    .foregroundStyle(.red)
                Text("Shorts")
                    .font(.headline.bold())
                Spacer()
                Button {
                    refreshShortsShelfOnly()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh Shorts shelf")

                Text(engineLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: isRegularWidth ? 4 : 2),
                spacing: 10
            ) {
                if shorts.isEmpty {
                    ForEach(0..<(isRegularWidth ? 4 : 2), id: \.self) { _ in
                        Color.clear
                            .aspectRatio(9.0 / 14.0, contentMode: .fit)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.secondary.opacity(0.18))
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                } else {
                    ForEach(shorts.prefix(isRegularWidth ? 8 : 4)) { short in
                        GeometryReader { cardGeo in
                            Button {
                                player.openShort(
                                    short,
                                    inQueue: shorts,
                                    sourceFrame: cardGeo.frame(in: .global)
                                )
                            } label: {
                                ZStack(alignment: .bottomLeading) {
                                    AsyncThumbView(url: short.highResThumbnailURL, cornerRadius: 0, maxPixelSize: 900)
                                        .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                                        .clipped()

                                    LinearGradient(
                                        colors: [.clear, .clear, Color.black.opacity(0.80)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )

                                    VStack(alignment: .leading) {
                                        Text("New")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Color.black.opacity(0.55), in: Capsule())

                                        Spacer()

                                        Text(short.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)
                                            .truncationMode(.tail)
                                            .minimumScaleFactor(0.9)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .padding(9)
                                    .frame(width: cardGeo.size.width, height: cardGeo.size.height, alignment: .bottomLeading)
                                }
                                .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                                .clipped()
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .aspectRatio(9.0 / 14.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var onboardingBanner: some View {
        NavigationLink(value: AppRoute.settings) {
            HStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import Your YouTube Takeout ZIP")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Bring your whole watch history, subs & playlists in one go — seeds your feed privately.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 14)
        }
        .buttonStyle(.plain)
    }

    private var continueWatchingShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Continue Watching")
                .font(.headline.bold())
                .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(store.continueWatching.prefix(10)) { entry in
                        Button {
                            player.playVideo(entry.video)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack(alignment: .bottom) {
                                    AsyncThumbView(url: entry.video.highResThumbnailURL, cornerRadius: 12, maxPixelSize: 640)
                                        .frame(width: 210, height: 118)
                                        .clipped()
                                    if store.settings.showWatchProgressBars {
                                        GeometryReader { geo in
                                            Rectangle()
                                                .fill(Color.red)
                                                .frame(width: geo.size.width * max(0.05, min(1, entry.completionRatio)), height: 3)
                                                .frame(maxHeight: .infinity, alignment: .bottom)
                                        }
                                        .frame(width: 210, height: 118)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                }
                                Text(entry.video.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .frame(width: 210, alignment: .leading)
                                Text("Resume at \(GlowFormat.duration(entry.positionSeconds))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 210, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                player.playVideo(entry.video)
                            } label: {
                                Label("Resume from \(GlowFormat.duration(entry.positionSeconds))", systemImage: "play.fill")
                            }
                            Button {
                                player.playVideo(entry.video, startFromBeginning: true)
                            } label: {
                                Label("Start from Beginning", systemImage: "arrow.counterclockwise")
                            }
                            Divider()
                            Button(role: .destructive) {
                                store.clearResumePosition(for: entry.video.id)
                            } label: {
                                Label("Remove from Continue Watching", systemImage: "xmark.circle")
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private var subscriptionsShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Latest from Subscriptions")
                    .font(.headline.bold())
                Spacer()
                NavigationLink(value: AppRoute.subscriptions) {
                    Text("View all")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(subShelf.prefix(10)) { video in
                        let resolvedName = store.resolvedChannelName(channelId: video.channelId, current: video.channelName)
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                player.playVideo(video)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 12, maxPixelSize: 640)
                                        .frame(width: 210, height: 118)
                                        .clipped()
                                    Text(video.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .frame(width: 210, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)

                            if !video.channelId.isEmpty && !resolvedName.isEmpty {
                                NavigationLink(value: AppRoute.channel(video.channelId, resolvedName)) {
                                    Text(resolvedName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(width: 210, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open \(resolvedName) channel")
                            } else {
                                Text(resolvedName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .frame(width: 210, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    // MARK: - Progressive Cache-First Feed Loading (cancel-safe, append-only)

    private func restoreFromCache(for category: HomeCategoryTab) {
        hasScrolledDown = false
        if store.isIncognito {
            videos = []
            shorts = []
            subShelf = []
            topicLabel = nil
            engineLabel = "Incognito"
            continuationToken = nil
            errorMessage = nil
            isRestoredCacheStale = false
            return
        }
        if let cached = HomeFeedCache.shared.feed(for: category) {
            videos = cached.videos.filter { !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId) }
            shorts = cached.shorts.filter { !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId) }
            if !shorts.isEmpty { player.cachedHomeShorts = shorts }
            subShelf = cached.subscriptionShelf.filter { !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId) }
            topicLabel = cached.topicLabel ?? neuro.topTopicDisplayQueries.first?.capitalized
            engineLabel = cached.engineLabel
            continuationToken = cached.continuationToken
            errorMessage = nil
            isRestoredCacheStale = Date().timeIntervalSince(cached.cachedAt) > 30 * 60
        } else {
            videos = []
            shorts = []
            subShelf = []
            topicLabel = neuro.topTopicDisplayQueries.first?.capitalized
            continuationToken = nil
            isRestoredCacheStale = false
        }
    }

    private func startFeedLoad(resetExisting: Bool) {
        feedTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false

        let category = selectedCategory
        let loadID = UUID()
        activeLoadID = loadID
        errorMessage = nil
        offlineBannerMessage = nil
        isLoading = true

        if resetExisting {
            videos = []
            shorts = []
            subShelf = []
            continuationToken = nil
            pagedCount = 0
            isRestoredCacheStale = false
            hasScrolledDown = false
        }

        let plan = GlowFeedEngine.shared.immediateQueries(for: category, store: store, neuro: neuro)
        engineLabel = plan.label
        topicLabel = category == .home ? neuro.topTopicDisplayQueries.first?.capitalized : nil

        let stream = GlowFeedEngine.shared.streamFeed(for: category, store: store, neuro: neuro)
        feedTask = Task {
            await consume(stream: stream, category: category, loadID: loadID)
        }
    }

    private func refreshAsync() async {
        feedTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false
        consecutiveEmptyPages = 0
        isRestoredCacheStale = false
        hasScrolledDown = false

        let category = selectedCategory
        let loadID = UUID()
        activeLoadID = loadID
        errorMessage = nil
        offlineBannerMessage = nil
        isLoading = true

        let plan = GlowFeedEngine.shared.immediateQueries(for: category, store: store, neuro: neuro)
        engineLabel = plan.label
        topicLabel = category == .home ? neuro.topTopicDisplayQueries.first?.capitalized : nil

        let stream = GlowFeedEngine.shared.streamFeed(
            for: category,
            store: store,
            neuro: neuro,
            isManualRefresh: true
        )

        // Detach the stream consumption from SwiftUI's volatile .refreshable Task
        // so layout updates when swapping cards never cancel or freeze the spinner!
        let task = Task { @MainActor in
            var clearedVideos = false
            var clearedShorts = false
            var clearedSubs = false
            defer {
                if activeLoadID == loadID {
                    isLoading = false
                }
            }
            for await update in stream {
                guard !Task.isCancelled, activeLoadID == loadID, selectedCategory == category else { return }
                switch update {
                case .videosBatch:
                    if !clearedVideos {
                        clearedVideos = true
                        videos = []
                        continuationToken = nil
                        pagedCount = 0
                    }
                case .shortsBatch:
                    if !clearedShorts {
                        clearedShorts = true
                        shorts = []
                    }
                case .subscriptionShelfBatch:
                    if !clearedSubs {
                        clearedSubs = true
                        subShelf = []
                    }
                case .finished:
                    break
                }
                apply(update, category: category)
            }
        }
        feedTask = task
        // Wait until the detached refresh task finishes without propagating cancellation crashes.
        await task.value
    }

    private func consume(stream: AsyncStream<HomeFeedUpdate>, category: HomeCategoryTab, loadID: UUID) async {
        defer {
            if activeLoadID == loadID {
                isLoading = false
            }
        }
        for await update in stream {
            guard !Task.isCancelled, activeLoadID == loadID, selectedCategory == category else { return }
            apply(update, category: category)
        }
    }

    private func apply(_ update: HomeFeedUpdate, category: HomeCategoryTab) {
        switch update {
        case .videosBatch(let batch, let token, _):
            if isRestoredCacheStale && !hasScrolledDown && !videos.isEmpty {
                let fresh = batch.filter { !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId) }
                if !fresh.isEmpty {
                    isRestoredCacheStale = false
                    videos = fresh
                    continuationToken = token
                    pagedCount = 0
                    prefetchUpcoming(from: -1)
                    return
                }
            }
            let existingIDs = Set(videos.map(\.id))
            let fresh = batch.filter {
                !existingIDs.contains($0.id) && !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            if !fresh.isEmpty {
                let wasEmpty = videos.isEmpty
                // Append-only: never reorder cards already on screen!
                videos.append(contentsOf: fresh)
                if wasEmpty {
                    prefetchUpcoming(from: -1)
                }
            }
            if continuationToken == nil, let token, !token.isEmpty {
                continuationToken = token
            }

        case .shortsBatch(let batch):
            let existingIDs = Set(shorts.map(\.id))
            let fresh = batch.filter {
                !existingIDs.contains($0.id) && !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            if !fresh.isEmpty {
                shorts.append(contentsOf: fresh)
                player.cachedHomeShorts = shorts
                let thumbURLs = fresh.prefix(4).compactMap(\.highResThumbnailURL)
                if !thumbURLs.isEmpty {
                    Task.detached(priority: .utility) {
                        await GlowImageLoader.shared.prefetch(urls: thumbURLs, maxPixelSize: 900)
                    }
                }
                if store.settings.showShortsShelfOnHome {
                    let topIDs = Array(shorts.prefix(3).map(\.id))
                    Task.detached(priority: .utility) {
                        await InnerTubeService.shared.prefetchShortStreams(topIDs)
                    }
                }
            }

        case .subscriptionShelfBatch(let batch):
            let existingIDs = Set(subShelf.map(\.id))
            let fresh = batch.filter {
                !existingIDs.contains($0.id) && !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            if !fresh.isEmpty {
                subShelf.append(contentsOf: fresh)
            }

        case .finished(let hadAnySuccess, let err):
            isLoading = false
            if !hadAnySuccess {
                if videos.isEmpty {
                    errorMessage = err ?? "Offline or unable to reach YouTube."
                } else {
                    offlineBannerMessage = "Showing saved feed — couldn't refresh."
                }
            } else {
                offlineBannerMessage = nil
                persistCache(for: category)
            }
        }
    }

    private func triggerLoadMoreIfNeeded() {
        guard !isLoading, !isLoadingMore, !videos.isEmpty else { return }
        let category = selectedCategory
        let loadID = activeLoadID
        let token = continuationToken
        let nextPage = pagedCount
        pagedCount += 1
        isLoadingMore = true

        loadMoreTask?.cancel()
        loadMoreTask = Task {
            let result = await GlowFeedEngine.shared.loadMore(
                category: category,
                token: token,
                pageNumber: nextPage,
                store: store,
                neuro: neuro
            )
            guard !Task.isCancelled, activeLoadID == loadID, selectedCategory == category else {
                isLoadingMore = false
                return
            }
            let existingIDs = Set(videos.map(\.id))
            let unique = result.videos.filter {
                !existingIDs.contains($0.id) && !neuro.isSuppressed(videoId: $0.id, channelId: $0.channelId)
            }
            if unique.isEmpty {
                consecutiveEmptyPages += 1
                continuationToken = nil
                isLoadingMore = false
                persistCache(for: category)
                if consecutiveEmptyPages < 2 {
                    // Auto-retry next fallback query once if YouTube returned only duplicates.
                    triggerLoadMoreIfNeeded()
                }
            } else {
                consecutiveEmptyPages = 0
                videos.append(contentsOf: unique)
                continuationToken = result.nextToken
                isLoadingMore = false
                persistCache(for: category)
            }
        }
    }

    private func refreshShortsShelfOnly() {
        let oldIDs = Set(shorts.map(\.id))
        let category = selectedCategory
        Task {
            let next = await GlowFeedEngine.shared.fetchPersonalizedShorts(
                store: store,
                neuro: neuro,
                pageIndex: Int.random(in: 1...12),
                excludeIDs: oldIDs,
                limit: 10
            )
            guard !next.isEmpty else { return }
            await MainActor.run {
                guard selectedCategory == category else { return }
                shorts = next
                player.cachedHomeShorts = next
                persistCache(for: category)
                if store.settings.showShortsShelfOnHome {
                    let topIDs = Array(next.prefix(3).map(\.id))
                    Task.detached(priority: .utility) {
                        await InnerTubeService.shared.prefetchShortStreams(topIDs)
                    }
                }
            }
        }
    }

    private func prefetchUpcoming(from index: Int) {
        let start = max(0, index + 1)
        guard start < videos.count else { return }
        let end = min(videos.count, start + 6)
        let slice = videos[start..<end]
        if start == 0, !ProcessInfo.processInfo.isLowPowerModeEnabled,
           let first = slice.first(where: { !$0.isShort && !$0.isMusic }) {
            let preferHLS = store.settings.preferHLS
            Task(priority: .utility) {
                await InnerTubeService.shared.prefetchStreams([first.id], preferHLS: preferHLS)
            }
        }
        let thumbURLs = slice.compactMap(\.highResThumbnailURL)
        let avatarURLs = slice.compactMap { video -> URL? in
            let raw = store.resolvedChannelAvatar(channelId: video.channelId, current: video.channelAvatarURL)
            return GlowThumbnailURL.upgradeAvatarURL(raw, targetSize: 240)
        }
        let thumbMaxPixels = store.settings.feedDensity == .compact ? 380 : 1280
        guard !thumbURLs.isEmpty || !avatarURLs.isEmpty else { return }
        Task.detached(priority: .utility) {
            if !thumbURLs.isEmpty {
                await GlowImageLoader.shared.prefetch(urls: thumbURLs, maxPixelSize: thumbMaxPixels)
            }
            if !avatarURLs.isEmpty {
                await GlowImageLoader.shared.prefetch(urls: avatarURLs, maxPixelSize: 240)
            }
        }
    }

    private func persistCache(for category: HomeCategoryTab) {
        guard !store.isIncognito else { return }
        HomeFeedCache.shared.saveFeed(
            HomeFeedCache.CachedCategoryFeed(
                videos: videos,
                shorts: shorts,
                subscriptionShelf: subShelf,
                topicLabel: topicLabel,
                engineLabel: engineLabel,
                continuationToken: continuationToken,
                cachedAt: Date()
            ),
            for: category
        )
    }
}

private struct VisibleFeedCard: ViewModifier {
    let id: String
    @Environment(\.scenePhase) private var scene
    @State private var visible = false

    func body(content: Content) -> some View {
        content.onScrollVisibilityChange(threshold: 0.55) { visible = $0 }
            .task(id: visible && scene == .active) {
                guard visible, scene == .active else { return }
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                GlowNeuroEngine.shared.recordImpressions([id])
            }
    }
}
