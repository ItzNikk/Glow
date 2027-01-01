import SwiftUI

struct SearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var player: GlowPlayerManager

    @FocusState private var isFieldFocused: Bool

    @State private var query: String = ""
    @State private var submittedQuery: String = ""
    @State private var didAutoFocus: Bool = false
    @State private var filter: SearchFilter = .all
    @State private var suggestions: [String] = []
    @State private var results = SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: [])
    @State private var continuationToken: String?
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?
    @State private var selectedMusicArtist: ChannelInfo?

    @State private var activeSearchID = UUID()
    @State private var autoFocusTask: Task<Void, Never>?
    @State private var suggestionTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @State private var loadMoreTask: Task<Void, Never>?

    private let musicOnly: Bool
    private let initialQuery: String

    init(initialFilter: SearchFilter = .all, initialQuery: String = "") {
        musicOnly = initialFilter == .music
        _filter = State(initialValue: initialFilter)
        self.initialQuery = initialQuery
    }

    private var isMusicSearch: Bool {
        filter == .music
    }

    private var savedSearches: [String] {
        if isMusicSearch {
            return store.isIncognito ? store.musicIncognitoSearches : store.musicRecentSearches
        }
        return store.isIncognito ? store.incognitoSearches : store.recentSearches
    }

    private var isResultsEmptyForFilter: Bool {
        switch filter {
        case .all:
            return results.videos.isEmpty && results.shorts.isEmpty && results.channels.isEmpty && results.playlists.isEmpty
        case .music:
            return results.videos.isEmpty && results.channels.isEmpty
        case .videos:
            return results.videos.isEmpty
        case .shorts:
            return results.shorts.isEmpty
        case .channels:
            return results.channels.isEmpty
        case .playlists:
            return results.playlists.isEmpty
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    let parsedLink = YouTubeLinkParser.parse(trimmedQuery)
                    let showSuggestions = !suggestions.isEmpty && !trimmedQuery.isEmpty && (submittedQuery.isEmpty || (isFieldFocused && trimmedQuery != submittedQuery))

                    if parsedLink != nil {
                        Button {
                            openParsedLink(trimmedQuery)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "link.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Open YouTube link in Glow")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(trimmedQuery)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(.horizontal)
                        }
                        .buttonStyle(.plain)
                    } else if showSuggestions {
                        suggestionsList
                    } else if isLoading {
                        ProgressView("Searching…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else if let errorMessage {
                        ContentUnavailableView {
                            Label("Search Failed", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(errorMessage)
                        } actions: {
                            Button("Retry") {
                                runSearch(submittedQuery.isEmpty ? query : submittedQuery)
                            }
                            .glowGlassProminentButtonStyle()
                        }
                        .padding(.top, 24)
                    } else if trimmedQuery.isEmpty || (submittedQuery.isEmpty && results.videos.isEmpty && results.shorts.isEmpty && results.channels.isEmpty && results.playlists.isEmpty) {
                        recentSearchesSection
                    } else {
                        resultsList
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 110)
            }
            .scrollDismissesKeyboard(.interactively)
            .glowProgressiveEdgeBlur(.bottom, enabled: store.settings.progressiveBlurEnabled)
        }
        .toolbar(.hidden, for: .navigationBar)
        .keyboardControls()
        .navigationDestination(item: $selectedMusicArtist) { artist in
            MusicArtistView(
                artistId: artist.id,
                fallbackName: artist.name,
                fallbackAvatarURL: artist.avatarURL,
                knownSongs: results.videos
            )
        }
        .enableInteractivePopGesture()
        .onAppear {
            if !didAutoFocus {
                didAutoFocus = true
                let seed = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if !seed.isEmpty {
                    query = seed
                    runSearch(seed)
                } else {
                    autoFocusTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled else { return }
                        isFieldFocused = true
                    }
                }
            }
        }
        .onDisappear {
            autoFocusTask?.cancel()
            suggestionTask?.cancel()
            searchTask?.cancel()
            loadMoreTask?.cancel()
        }
        .onChange(of: query) { _, newValue in
            handleQueryChange(newValue)
        }
        .onChange(of: store.isIncognito) { _, _ in
            suggestionTask?.cancel()
            loadMoreTask?.cancel()
            isLoadingMore = false
            suggestions = []
            if submittedQuery.isEmpty {
                searchTask?.cancel()
                activeSearchID = UUID()
                isLoading = false
                errorMessage = nil
            }
        }
    }

    // MARK: - Inline Search Header & Filter Bar

    private var searchHeader: some View {
        VStack(spacing: 0) {
            if store.isIncognito {
                GlowIncognitoBar(compact: true) {
                    store.setIncognito(false)
                }
            }

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        isFieldFocused = false
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")

                    HStack(spacing: 6) {
                        TextField(isMusicSearch ? "Search songs and artists" : "Search Glow", text: $query)
                            .focused($isFieldFocused)
                            .font(.subheadline)
                            .submitLabel(.search)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .onSubmit {
                                runSearch(query)
                            }

                        if !query.isEmpty {
                            Button {
                                clearSearch()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 26, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .padding(.horizontal, 10)

                if !musicOnly && !submittedQuery.isEmpty {
                    filterBar
                }
            }
            .padding(.vertical, 8)
            .background(Color(.systemBackground))
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchFilter.allCases) { item in
                    Button {
                        switchFilter(to: item)
                    } label: {
                        Text(item.rawValue)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .foregroundStyle(
                                filter == item
                                    ? (store.settings.accentChoice == .monochrome ? Color(.systemBackground) : Color.white)
                                    : Color.primary
                            )
                            .background(
                                filter == item
                                    ? AnyShapeStyle(.tint)
                                    : AnyShapeStyle(Color(.secondarySystemBackground)),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: filter)
    }

    // MARK: - Suggestions & Recent Searches

    private var suggestionsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions, id: \.self) { text in
                HStack(spacing: 0) {
                    Button {
                        runSearch(text)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            Text(text)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                        }
                        .padding(.leading)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        fillQueryForEditing(text)
                    } label: {
                        Image(systemName: "arrow.up.left")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit \(text)")
                }
                Divider().padding(.leading, 44)
            }
        }
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if savedSearches.isEmpty {
                ContentUnavailableView(
                    store.isIncognito
                        ? (isMusicSearch ? "Incognito Music Search" : "Incognito Search")
                        : (isMusicSearch ? "Search Music" : "Search YouTube & Music"),
                    systemImage: store.isIncognito ? "eyeglasses" : (isMusicSearch ? "music.note" : "magnifyingglass"),
                    description: Text(
                        store.isIncognito
                            ? "Searches stay in this session only and clear when Incognito turns off."
                            : (isMusicSearch
                               ? "Music searches stay separate from your video search history."
                               : "Ad-free, private, zero Google account required.")
                    )
                )
                .padding(.top, 48)
            } else {
                HStack {
                    Text(
                        store.isIncognito
                            ? (isMusicSearch ? "Session music searches" : "Session searches")
                            : (isMusicSearch ? "Recent music" : "Recent")
                    )
                        .font(.headline)
                    Spacer()
                    Button("Clear") {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        if isMusicSearch {
                            if store.isIncognito {
                                store.clearMusicIncognitoSearches()
                            } else {
                                store.clearMusicRecentSearches()
                            }
                        } else {
                            if store.isIncognito {
                                store.clearIncognitoSearches()
                            } else {
                                store.clearRecentSearches()
                            }
                        }
                    }
                    .font(.subheadline)
                }
                .padding(.horizontal)

                ForEach(savedSearches, id: \.self) { item in
                    HStack(spacing: 0) {
                        Button {
                            runSearch(item)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: store.isIncognito ? "eyeglasses" : "clock.arrow.circlepath")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22)
                                Text(item)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .padding(.leading)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            fillQueryForEditing(item)
                        } label: {
                            Image(systemName: "arrow.up.left")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 38, height: 42)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit \(item)")

                        Button {
                            deleteSavedSearch(item)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 38, height: 42)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(item)")
                    }
                }
            }
        }
    }

    // MARK: - Results (rendered directly inside the outer LazyVStack for true virtualization!)

    @ViewBuilder
    private var resultsList: some View {
        if isResultsEmptyForFilter {
            ContentUnavailableView.search(text: submittedQuery)
                .padding(.top, 24)
        } else {
            switch filter {
            case .all:
                allResultsContent
            case .shorts:
                shortsGridSection(items: results.shorts)
            case .videos:
                videosSection(isMusic: false)
            case .music:
                if !results.channels.isEmpty {
                    Text("Artists").font(.headline).padding(.horizontal)
                    ForEach(results.channels) { artist in
                        artistRow(artist)
                    }
                }
                if !results.videos.isEmpty {
                    Text("Songs").font(.headline).padding(.horizontal)
                    videosSection(isMusic: true)
                }
            case .channels:
                channelsSection(items: results.channels, enablePagination: true)
            case .playlists:
                playlistsSection(items: results.playlists, enablePagination: true)
            }

            if isLoadingMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
    }

    @ViewBuilder
    private var allResultsContent: some View {
        if results.videos.isEmpty && results.shorts.isEmpty {
            if !results.channels.isEmpty {
                channelsSection(items: results.channels, enablePagination: true)
            }
            if !results.playlists.isEmpty {
                playlistsSection(items: results.playlists, enablePagination: results.channels.isEmpty)
            }
        } else {
            if let topChannel = results.channels.first {
                VStack(alignment: .leading, spacing: 8) {
                    channelRow(topChannel)
                    if results.channels.count > 1 {
                        seeAllPill("See all channels") {
                            switchFilter(to: .channels)
                        }
                        .padding(.horizontal)
                    }
                }
            }

            if results.videos.count < 2 && !results.shorts.isEmpty {
                shortsHorizontalShelf
            }

            ForEach(Array(results.videos.enumerated()), id: \.element.id) { idx, video in
                VideoCardView(video: video, edgeToEdge: false)
                    .padding(.horizontal)
                    .onAppear {
                        prefetchUpcoming(from: idx)
                        if idx >= max(0, results.videos.count - 3) {
                            loadMoreIfNeeded()
                        }
                    }

                if idx == 1 && !results.shorts.isEmpty {
                    shortsHorizontalShelf
                }

                if idx == 3 && !results.playlists.isEmpty {
                    interleavedPlaylistsSection
                }
            }

            if results.videos.count < 4 && !results.playlists.isEmpty {
                interleavedPlaylistsSection
            }
        }
    }

    private var shortsHorizontalShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Shorts", systemImage: "play.square.stack.fill")
                    .font(.headline.bold())
                Spacer()
                Button {
                    switchFilter(to: .shorts)
                } label: {
                    Text("See all")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(results.shorts) { short in
                        SearchShortTile(short: short, queue: results.shorts)
                            .frame(width: 144, height: 224)
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.vertical, 4)
    }

    private func shortsGridSection(items: [VideoItem]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
            spacing: 12
        ) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, short in
                SearchShortTile(short: short, queue: items)
                    .aspectRatio(9.0 / 14.0, contentMode: .fit)
                    .onAppear {
                        if idx >= max(0, items.count - 4) {
                            loadMoreIfNeeded()
                        }
                    }
            }
        }
        .padding(.horizontal)
    }

    private var interleavedPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Playlists")
                    .font(.headline.bold())
                Spacer()
                if results.playlists.count > 2 {
                    seeAllPill("See all playlists") {
                        switchFilter(to: .playlists)
                    }
                }
            }
            .padding(.horizontal)

            ForEach(results.playlists.prefix(2)) { pl in
                playlistRow(pl)
            }
        }
        .padding(.vertical, 4)
    }

    private func videosSection(isMusic: Bool) -> some View {
        ForEach(Array(results.videos.enumerated()), id: \.element.id) { idx, video in
            Group {
                if isMusic {
                    musicRow(video)
                } else {
                    VideoCardView(video: video, edgeToEdge: false)
                        .padding(.horizontal)
                }
            }
            .onAppear {
                prefetchUpcoming(from: idx)
                if idx >= max(0, results.videos.count - 3) {
                    loadMoreIfNeeded()
                }
            }
        }
    }

    private func prefetchUpcoming(from index: Int) {
        let start = index + 1
        guard start < results.videos.count else { return }
        let end = min(results.videos.count, start + 3)
        let urls = results.videos[start..<end].compactMap(\.highResThumbnailURL)
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
            await GlowImageLoader.shared.prefetch(urls: urls, maxPixelSize: 640)
        }
    }

    private func channelsSection(items: [ChannelInfo], enablePagination: Bool) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { idx, ch in
            channelRow(ch)
                .onAppear {
                    if enablePagination && idx >= max(0, items.count - 3) {
                        loadMoreIfNeeded()
                    }
                }
        }
    }

    private func playlistsSection(items: [PlaylistSummary], enablePagination: Bool) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { idx, pl in
            playlistRow(pl)
                .onAppear {
                    if enablePagination && idx >= max(0, items.count - 3) {
                        loadMoreIfNeeded()
                    }
                }
        }
    }

    private func artistRow(_ artist: ChannelInfo) -> some View {
        NavigationLink {
            MusicArtistView(
                artistId: artist.id,
                fallbackName: artist.name,
                fallbackAvatarURL: artist.avatarURL,
                knownSongs: results.videos
            )
        } label: {
            HStack(spacing: 12) {
                ChannelAvatarView(
                    channelId: artist.id,
                    channelName: artist.name,
                    avatarURL: artist.avatarURL,
                    size: 52
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(artist.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !artist.subscriberCountText.isEmpty {
                        Text(artist.subscriberCountText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("Artist")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func channelRow(_ ch: ChannelInfo) -> some View {
        NavigationLink(value: AppRoute.channel(ch.id, ch.name)) {
            HStack(spacing: 12) {
                ChannelAvatarView(
                    channelId: ch.id,
                    channelName: ch.name,
                    avatarURL: ch.avatarURL,
                    size: 52
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(ch.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !ch.subscriberCountText.isEmpty {
                        Text(ch.subscriberCountText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !ch.handle.isEmpty && ch.handle != ch.subscriberCountText {
                        Text(ch.handle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func playlistRow(_ pl: PlaylistSummary) -> some View {
        NavigationLink(value: AppRoute.playlist(pl.id, pl.title)) {
            HStack(spacing: 12) {
                AsyncThumbView(url: URL(string: pl.thumbnailURL), cornerRadius: 10, maxPixelSize: 480)
                    .frame(width: 96, height: 54)
                    .clipped()
                VStack(alignment: .leading, spacing: 3) {
                    Text(pl.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text([pl.author, pl.videoCountText].filter { !$0.isEmpty }.joined(separator: " • "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func musicRow(_ video: VideoItem) -> some View {
        let isCurrent = player.currentVideo?.id == video.id
        let isFav = store.isFavorite(video.id)
        return Button {
            player.playSearchSong(video)
        } label: {
            HStack(spacing: 12) {
                AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 10, maxPixelSize: 240)
                    .frame(width: 56, height: 56)
                    .clipped()
                VStack(alignment: .leading, spacing: 3) {
                    Text(video.title)
                        .font(.subheadline.weight(isCurrent ? .bold : .semibold))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                        .lineLimit(1)
                    Text(video.channelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tint)
                } else {
                    Text(video.durationText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Start radio", systemImage: "radio") {
                player.playSearchSong(video, startRadio: true)
            }
            Button("Play next", systemImage: "text.insert") {
                var song = video
                song.isMusic = true
                player.enqueue([song], playNext: true)
            }
            Button("Add to queue", systemImage: "text.append") {
                var song = video
                song.isMusic = true
                player.enqueue([song])
            }
            Button(
                isFav ? "Unlike" : "Like",
                systemImage: isFav ? "heart.slash" : "heart"
            ) {
                var song = video
                song.isMusic = true
                store.toggleFavorite(song)
            }
            if !video.channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("View artist", systemImage: "music.mic") {
                    selectedMusicArtist = ChannelInfo(
                        id: video.channelId,
                        name: video.channelName,
                        handle: "",
                        avatarURL: video.channelAvatarURL,
                        bannerURL: "",
                        subscriberCountText: "",
                        descriptionText: ""
                    )
                }
            }
        }
    }

    private func seeAllPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemBackground), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions & Search Lifecycle

    private func fillQueryForEditing(_ text: String) {
        suggestionTask?.cancel()
        query = text
        isFieldFocused = true
    }

    private func handleQueryChange(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        suggestionTask?.cancel()

        if trimmed.isEmpty {
            searchTask?.cancel()
            loadMoreTask?.cancel()
            activeSearchID = UUID()
            submittedQuery = ""
            suggestions = []
            results = SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: [])
            continuationToken = nil
            errorMessage = nil
            isLoading = false
            isLoadingMore = false
            return
        }

        // Ignore programmatic updates caused by tapping a suggestion/recent row or trailing whitespace.
        if trimmed == submittedQuery {
            suggestions = []
            return
        }

        // Keep existing results & filter bar mounted while editing so the header never jumps
        // or interrupts the TextField editing session mid-keystroke.
        if isLoading {
            searchTask?.cancel()
            activeSearchID = UUID()
            isLoading = false
        }
        errorMessage = nil
        suggestions = []

        let requested = trimmed
        suggestionTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled,
                  query.trimmingCharacters(in: .whitespacesAndNewlines) == requested else { return }
            let fetched = await InnerTubeService.shared.searchSuggestions(query: requested)
            guard !Task.isCancelled,
                  query.trimmingCharacters(in: .whitespacesAndNewlines) == requested else { return }
            if suggestions != fetched {
                suggestions = fetched
            }
        }
    }

    private func switchFilter(to next: SearchFilter) {
        if filter != next {
            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
            filter = next
        }
        let active = submittedQuery.isEmpty ? query : submittedQuery
        if !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            runSearch(active)
        }
    }

    private func clearSearch() {
        autoFocusTask?.cancel()
        suggestionTask?.cancel()
        searchTask?.cancel()
        loadMoreTask?.cancel()
        activeSearchID = UUID()
        query = ""
        submittedQuery = ""
        suggestions = []
        results = SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: [])
        continuationToken = nil
        errorMessage = nil
        isLoading = false
        isLoadingMore = false
        isFieldFocused = true
    }

    private func deleteSavedSearch(_ item: String) {
        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
        if isMusicSearch {
            if store.isIncognito {
                store.removeMusicIncognitoSearch(item)
            } else {
                store.removeMusicRecentSearch(item)
            }
        } else {
            if store.isIncognito {
                store.removeIncognitoSearch(item)
            } else {
                store.removeRecentSearch(item)
            }
        }
    }

    private func openParsedLink(_ raw: String) {
        isFieldFocused = false
        suggestions = []
        if player.openYouTubeLink(raw) {
            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        }
    }

    private func runSearch(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // If the user pasted a YouTube video, Short, channel, or playlist URL, open it natively inside Glow
        // (keeping playback in-app so SponsorBlock works automatically).
        if YouTubeLinkParser.parse(trimmed) != nil {
            openParsedLink(trimmed)
            return
        }

        autoFocusTask?.cancel()
        suggestionTask?.cancel()
        searchTask?.cancel()
        loadMoreTask?.cancel()
        isFieldFocused = false

        let searchID = UUID()
        activeSearchID = searchID
        submittedQuery = trimmed
        if query != trimmed {
            query = trimmed
        }
        suggestions = []
        errorMessage = nil
        isLoading = true
        isLoadingMore = false
        continuationToken = nil

        let activeFilter = filter
        let recordForNormalMode = !store.isIncognito
        let isMusic = activeFilter == .music
        searchTask = Task {
            defer {
                if activeSearchID == searchID {
                    isLoading = false
                }
            }
            // Keep Music search history strictly separate from video search history & video taste weights.
            if isMusic {
                store.addMusicRecentSearch(trimmed)
            } else {
                store.addRecentSearch(trimmed)
                if recordForNormalMode {
                    neuro.recordSearch(query: trimmed)
                }
            }

            do {
                async let artists: [ChannelInfo] = activeFilter == .music
                    ? InnerTubeService.shared.searchMusicArtists(query: trimmed) : []
                let page: (bundle: SearchResultsBundle, continuation: String?)
                do {
                    page = try await InnerTubeService.shared.fetchSearchPage(
                        query: trimmed,
                        filter: activeFilter,
                        continuation: nil
                    )
                } catch let netErr as URLError where !Task.isCancelled && (
                    netErr.code == .timedOut ||
                    netErr.code == .networkConnectionLost ||
                    netErr.code == .cancelled
                ) {
                    // Single silent retry for transient cellular / view-transition interruptions.
                    try await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled, activeSearchID == searchID else { return }
                    page = try await InnerTubeService.shared.fetchSearchPage(
                        query: trimmed,
                        filter: activeFilter,
                        continuation: nil
                    )
                }

                guard !Task.isCancelled,
                      activeSearchID == searchID,
                      submittedQuery == trimmed,
                      filter == activeFilter else { return }
                var bundle = page.bundle
                if activeFilter == .music {
                    let matches = await artists
                    guard !Task.isCancelled, activeSearchID == searchID else { return }
                    var seen = Set<String>()
                    bundle.channels = (matches + bundle.channels).filter { seen.insert($0.id).inserted }
                    if bundle.channels.isEmpty {
                        for song in bundle.videos where song.channelId.hasPrefix("UC") && !song.channelName.isEmpty {
                            guard seen.insert(song.channelId).inserted else { continue }
                            bundle.channels.append(ChannelInfo(id: song.channelId, name: song.channelName,
                                handle: "", avatarURL: song.channelAvatarURL, bannerURL: "",
                                subscriberCountText: "", descriptionText: ""))
                            if bundle.channels.count == 3 { break }
                        }
                    }
                }
                results = bundle
                continuationToken = page.continuation
            } catch is CancellationError {
                return
            } catch {
                guard activeSearchID == searchID else { return }
                if (error as NSError).code == NSURLErrorCancelled && Task.isCancelled { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadMoreIfNeeded() {
        guard !isLoading,
              !isLoadingMore,
              let token = continuationToken,
              !token.isEmpty else { return }

        let searchID = activeSearchID
        let activeQuery = submittedQuery
        let activeFilter = filter
        isLoadingMore = true

        loadMoreTask?.cancel()
        loadMoreTask = Task {
            defer {
                if activeSearchID == searchID {
                    isLoadingMore = false
                }
            }
            guard let page = try? await InnerTubeService.shared.fetchSearchPage(
                query: activeQuery,
                filter: activeFilter,
                continuation: token
            ),
                  !Task.isCancelled,
                  activeSearchID == searchID,
                  submittedQuery == activeQuery,
                  filter == activeFilter else { return }

            var addedCount = 0

            var existingVideoIDs = Set(results.videos.map(\.id))
            let newVideos = page.bundle.videos.filter { existingVideoIDs.insert($0.id).inserted }
            if !newVideos.isEmpty {
                results.videos.append(contentsOf: newVideos)
                addedCount += newVideos.count
            }

            var existingShortIDs = Set(results.shorts.map(\.id))
            let newShorts = page.bundle.shorts.filter { existingShortIDs.insert($0.id).inserted }
            if !newShorts.isEmpty {
                results.shorts.append(contentsOf: newShorts)
                addedCount += newShorts.count
            }

            var existingChannelIDs = Set(results.channels.map(\.id))
            let newChannels = page.bundle.channels.filter { existingChannelIDs.insert($0.id).inserted }
            if !newChannels.isEmpty {
                results.channels.append(contentsOf: newChannels)
                addedCount += newChannels.count
            }

            var existingPlaylistIDs = Set(results.playlists.map(\.id))
            let newPlaylists = page.bundle.playlists.filter { existingPlaylistIDs.insert($0.id).inserted }
            if !newPlaylists.isEmpty {
                results.playlists.append(contentsOf: newPlaylists)
                addedCount += newPlaylists.count
            }

            continuationToken = addedCount > 0 ? page.continuation : nil
        }
    }
}

private struct SearchShortTile: View {
    let short: VideoItem
    let queue: [VideoItem]

    @EnvironmentObject private var player: GlowPlayerManager

    var body: some View {
        GeometryReader { cardGeo in
            Button {
                player.openShort(
                    short,
                    inQueue: queue.isEmpty ? [short] : queue,
                    sourceFrame: cardGeo.frame(in: .global)
                )
            } label: {
                ZStack(alignment: .bottomLeading) {
                    AsyncThumbView(url: short.highResThumbnailURL, cornerRadius: 0, maxPixelSize: 360)
                        .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                        .clipped()

                    Color.black.opacity(0.45)
                        .frame(height: 68)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(short.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !short.viewCountText.isEmpty {
                            Text(short.viewCountText)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(1)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .bottomLeading)
                }
                .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityLabel("\(short.title), Short")
    }
}
