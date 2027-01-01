import SwiftUI

struct MusicView: View {
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore
    @ObservedObject private var tasteStore = MusicTasteStore.shared

    @State private var shelves: [(title: String, items: [VideoItem])] = []
    @State private var selectedMood: String = "All"
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var showPlaylistNameSheet = false
    @State private var showMixBuilder = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigateToMusicSearchQuery: String? = nil
    @State private var selectedArtist: MusicArtistBubble?
    @State private var loadedTasteRevision: Int = -1
    @State private var sessionLanguageHints: [String: String] = [:]

    private let moods: [String] = ["All", "Chill", "Workout", "Focus", "Party", "Sad", "Acoustic"]

    private struct MusicArtistBubble: Identifiable, Hashable {
        let id: String
        let artistId: String
        let name: String
        let avatarURL: String
        let isPreferred: Bool
    }

    // MARK: - On-Device Personalized State

    private var currentTaste: MusicTaste {
        MusicTaste(store: store, extraLanguageHints: sessionLanguageHints)
    }

    private var savedMusicSearches: [String] {
        store.isIncognito ? store.musicIncognitoSearches : store.musicRecentSearches
    }

    private var likedSongs: [VideoItem] {
        guard !store.isIncognito else { return [] }
        return store.favorites.filter(\.isMusic)
    }

    private var recentMusic: [VideoItem] {
        guard !store.isIncognito else { return [] }
        var seen = Set<String>()
        var out: [VideoItem] = []
        for entry in store.history where entry.video.isMusic {
            if seen.insert(entry.video.id).inserted {
                out.append(entry.video)
                if out.count >= 16 { break }
            }
        }
        return out
    }

    private var offlineSongs: [VideoItem] {
        guard !store.isIncognito else { return [] }
        return store.downloads.filter { $0.isAudioOnly || $0.video.isMusic }.map(\.video)
    }

    private var musicPlaylists: [UserPlaylist] {
        guard !store.isIncognito else { return [] }
        return store.playlists.filter { pl in
            pl.items.contains(where: \.isMusic) || pl.name.localizedCaseInsensitiveContains("music") || pl.name.localizedCaseInsensitiveContains("mix")
        }
    }

    private var filteredShelves: [(title: String, items: [VideoItem])] {
        guard !store.isIncognito else { return shelves }
        let taste = currentTaste
        return shelves.compactMap { shelf in
            let visible = shelf.items.filter { !taste.isMutedTrack($0) }
            return visible.isEmpty ? nil : (shelf.title, visible)
        }
    }

    private var artistBubbles: [MusicArtistBubble] {
        var seenNames = Set<String>()
        var artists: [MusicArtistBubble] = []
        let allKnownTracks = recentMusic + likedSongs + filteredShelves.flatMap(\.items)

        if !store.isIncognito {
            for pref in tasteStore.preferredArtists {
                let key = pref.id
                guard seenNames.insert(key).inserted else { continue }
                let matchedTrack = allKnownTracks.first {
                    (!pref.channelId.isEmpty && $0.channelId == pref.channelId) ||
                    MusicTaste.normalizedArtist($0.channelName) == key
                }
                let artistId = !pref.channelId.isEmpty ? pref.channelId : (matchedTrack?.channelId ?? "")
                let avatar = !pref.avatarURL.isEmpty
                    ? pref.avatarURL
                    : (matchedTrack?.channelAvatarURL ?? matchedTrack?.highResThumbnailURL?.absoluteString ?? "")
                artists.append(
                    MusicArtistBubble(
                        id: "pref-\(key)",
                        artistId: artistId,
                        name: pref.name,
                        avatarURL: avatar,
                        isPreferred: true
                    )
                )
                if artists.count == 16 { return artists }
            }
        }

        for track in allKnownTracks {
            let rawName = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(rawName)
            guard !key.isEmpty,
                  store.isIncognito || !tasteStore.isMuted(name: rawName, channelId: track.channelId),
                  seenNames.insert(key).inserted else { continue }
            let avatar = !track.channelAvatarURL.isEmpty
                ? track.channelAvatarURL
                : (track.highResThumbnailURL?.absoluteString ?? "")
            artists.append(
                MusicArtistBubble(
                    id: "track-\(key)",
                    artistId: track.channelId,
                    name: rawName,
                    avatarURL: avatar,
                    isPreferred: false
                )
            )
            if artists.count == 16 { break }
        }
        return artists
    }

    private var topArtistSeeds: [String] {
        guard !store.isIncognito else { return [] }
        var seeds: [String] = []
        var seen = Set<String>()
        for pref in tasteStore.preferredArtists {
            if seen.insert(pref.id).inserted {
                seeds.append(pref.name)
            }
        }

        var displayNames: [String: String] = [:]
        var scores: [String: Double] = [:]
        for track in likedSongs {
            let raw = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(raw)
            guard !key.isEmpty, !tasteStore.isMuted(name: raw, channelId: track.channelId) else { continue }
            displayNames[key] = displayNames[key] ?? raw
            scores[key, default: 0] += 3.5
        }
        for entry in store.history.lazy.filter({ $0.video.isMusic }).prefix(60) {
            let raw = entry.video.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(raw)
            guard !key.isEmpty, !tasteStore.isMuted(name: raw, channelId: entry.video.channelId) else { continue }
            displayNames[key] = displayNames[key] ?? raw
            if entry.completionRatio >= 0.6 {
                scores[key, default: 0] += 2.0
            } else if entry.completionRatio < 0.12 && entry.video.durationSeconds > 20 {
                scores[key, default: 0] -= 1.0
            } else {
                scores[key, default: 0] += 0.6
            }
        }
        for item in scores.filter({ $0.value > 0 }).sorted(by: { $0.value > $1.value }) {
            guard seen.insert(item.key).inserted, let name = displayNames[item.key] else { continue }
            seeds.append(name)
            if seeds.count >= 4 { break }
        }
        return Array(seeds.prefix(4))
    }

    private var personalSeeds: [String] {
        guard !store.isIncognito else { return [] }
        var seeds: [String] = []
        var seen = Set<String>()
        for artist in topArtistSeeds {
            let key = MusicTaste.normalizedArtist(artist)
            if seen.insert(key).inserted { seeds.append(artist) }
            if seeds.count >= 2 { return seeds }
        }
        for q in store.musicRecentSearches.prefix(1) {
            let key = q.lowercased()
            if seen.insert(key).inserted { seeds.append(q) }
        }
        return Array(seeds.prefix(2))
    }

    private var smartMixTracks: [VideoItem] {
        let taste = currentTaste
        var seen = Set<String>()
        var pool: [VideoItem] = []
        for list in [likedSongs, recentMusic, offlineSongs] {
            for item in list where (store.isIncognito || !taste.isMutedTrack(item)) && seen.insert(item.id).inserted {
                pool.append(item)
            }
        }
        for shelf in filteredShelves {
            for item in shelf.items.prefix(10) where seen.insert(item.id).inserted {
                pool.append(item)
            }
        }
        return pool
    }

    private var discoveryRadioTracks: [VideoItem] {
        let watchedIDs = Set(recentMusic.map(\.id))
        var seen = Set<String>()
        var fresh: [VideoItem] = []
        for shelf in filteredShelves {
            for item in shelf.items where !watchedIDs.contains(item.id) && seen.insert(item.id).inserted {
                fresh.append(item)
                if fresh.count >= 48 { break }
            }
            if fresh.count >= 48 { break }
        }
        return currentTaste.rank(fresh, limit: 24)
    }

    private func autoMixes(smart: [VideoItem]) -> [(id: String, title: String, subtitle: String, icon: String, color: Color, items: [VideoItem])] {
        var list: [(String, String, String, String, Color, [VideoItem])] = []
        if !smart.isEmpty {
            list.append(("smart", "Smart Mix", "Your taste + discovery", "sparkles", .red, smart))
        }
        if !store.isIncognito {
            let taste = currentTaste
            let day = Int(Date().timeIntervalSince1970 / 86400)
            let pool = Array(smart.prefix(48))
            if pool.count >= 5 {
                let offset = day % pool.count
                let daily = Array(pool.dropFirst(offset)) + Array(pool.prefix(offset))
                list.append(("daily", "Daily Mix", "A new rotation each day", "sun.max.fill", .orange, Array(daily.prefix(20))))
            }
            let old = store.history.filter { $0.video.isMusic && $0.completionRatio >= 0.65 &&
                Date().timeIntervalSince($0.lastWatchedAt) > 14 * 86400 }.prefix(80).map(\.video)
            let rediscover = taste.rank(old, limit: 24)
            if !rediscover.isEmpty {
                list.append(("rediscover", "Rediscover", "Favorites from weeks ago", "clock.arrow.circlepath", .purple, rediscover))
            }
            if let seed = recentMusic.first {
                let session = taste.continuationTracks(smart, after: seed)
                if !session.isEmpty {
                    list.append(("session", "Keep the vibe", seed.channelName, "waveform", .indigo, session))
                }
            }
        }
        if !likedSongs.isEmpty {
            list.append(("liked", "Liked Songs", "\(likedSongs.count) tracks", "heart.fill", .pink, likedSongs))
        }
        if !recentMusic.isEmpty {
            list.append(("recent", "Listen Again", "\(recentMusic.count) played", "clock.arrow.circlepath", .orange, recentMusic))
        }
        if !offlineSongs.isEmpty {
            list.append(("offline", "Offline Mix", "\(offlineSongs.count) downloaded", "arrow.down.circle.fill", .green, offlineSongs))
        }
        let discovery = discoveryRadioTracks
        if !discovery.isEmpty {
            list.append(("radio", "Discovery Radio", "Fresh tracks for you", "radio.fill", .blue, discovery))
        }
        return list
    }

    private func sections(from currentShelves: [(title: String, items: [VideoItem])]) -> [(title: String, items: [VideoItem])] {
        var local: [(title: String, items: [VideoItem])] = []
        if selectedMood == "All" && !store.isIncognito {
            if !recentMusic.isEmpty { local.append(("Listen again", recentMusic)) }
            if !likedSongs.isEmpty { local.append(("Liked songs", likedSongs)) }
            if !offlineSongs.isEmpty { local.append(("Downloads", offlineSongs)) }
        }
        return local + currentShelves
    }

    // MARK: - Body

    var body: some View {
        let currentSmartMix = smartMixTracks
        let currentArtists = artistBubbles
        let currentMixes = selectedMood == "All" ? autoMixes(smart: currentSmartMix) : []
        let currentShelves = filteredShelves
        let currentSections = sections(from: currentShelves)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                smartPlayBanner(hasTracks: !currentSmartMix.isEmpty)

                quickActionsRow

                moodChipBar

                if !currentArtists.isEmpty {
                    artistsSection(currentArtists)
                }

                if !savedMusicSearches.isEmpty && selectedMood == "All" {
                    musicSearchHistoryChips
                }

                if !currentMixes.isEmpty {
                    autoMixesSection(currentMixes)
                }

                if selectedMood == "All" && !store.isIncognito {
                    playlistsSection
                }

                if isLoading && currentShelves.isEmpty {
                    ProgressView("Loading Music…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if let errorMessage, currentShelves.isEmpty {
                    VStack(spacing: 10) {
                        Text(errorMessage).font(.callout).foregroundStyle(.secondary)
                        Button("Retry") { Task { await loadMusic(force: true) } }
                            .glowGlassProminentButtonStyle()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }

                ForEach(Array(currentSections.enumerated()), id: \.offset) { _, shelf in
                    musicShelfView(title: shelf.title, items: shelf.items)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 108)
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: selectedMood)
        }
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .navigationTitle("Music")
        .navigationDestination(item: $selectedArtist) { artist in
            MusicArtistView(
                artistId: artist.artistId,
                fallbackName: artist.name,
                fallbackAvatarURL: artist.avatarURL,
                knownSongs: currentShelves.flatMap(\.items)
            )
        }
        .sheet(isPresented: $showMixBuilder) {
            MusicMixBuilder()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    MusicTasteView {
                        Task { await loadMusic(force: true) }
                    }
                } label: {
                    Label("Music Taste", systemImage: "slider.horizontal.3")
                }
                .accessibilityLabel("Customize Music taste")
                .accessibilityValue(store.isIncognito ? "Paused in Incognito" : tasteStore.summaryLabel)
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    PlaybackQueue().navigationTitle("Queue")
                } label: {
                    Label("Queue", systemImage: "list.bullet")
                }
                .disabled(player.queue.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SearchView(initialFilter: .music)
                } label: {
                    Label("Search music", systemImage: "magnifyingglass")
                }
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { navigateToMusicSearchQuery != nil },
            set: { if !$0 { navigateToMusicSearchQuery = nil } }
        )) {
            SearchView(initialFilter: .music, initialQuery: navigateToMusicSearchQuery ?? "")
        }
        .sheet(isPresented: $showPlaylistNameSheet) {
            PlaylistNameSheet(title: "New Music Playlist")
        }
        .enableInteractivePopGesture()
        .refreshable {
            await loadMusic(force: true)
        }
        .onAppear {
            tasteStore.syncProfileIfNeeded(store.activeProfileId)
            if loadedTasteRevision != -1 && loadedTasteRevision != tasteStore.revision && !isLoading {
                Task { await loadMusic(force: true) }
            }
        }
        .task(id: selectedMood) {
            await loadMusic(force: true)
        }
    }

    // MARK: - Sections

    private func smartPlayBanner(hasTracks: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                startSmartPlay()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.bold))
                    Text("Smart Play")
                        .font(.subheadline.weight(.bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.red, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!hasTracks && isLoading)
            .accessibilityHint("Plays songs ranked by your artists, languages, and listening history")

            Button {
                startShufflePlay()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "shuffle")
                        .font(.subheadline.weight(.semibold))
                    Text("Shuffle")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemBackground), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!hasTracks)
            .accessibilityHint("Shuffles tracks from your Music library and shelves")
        }
        .padding(.horizontal)
    }

    private var quickActionsRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Button {
                        showMixBuilder = true
                    } label: {
                        Label("Create a playlist with AI", systemImage: "sparkles")
                    }
                    .buttonStyle(.bordered)

                    NavigationLink {
                        MusicTasteView {
                            Task { await loadMusic(force: true) }
                        }
                    } label: {
                        Label("Customize Taste", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.bordered)
                    .tint(tasteStore.hasCustomTaste && !store.isIncognito ? .red : nil)
                    .accessibilityLabel("Customize Music taste")
                    .accessibilityValue(store.isIncognito ? "Paused in Incognito" : tasteStore.summaryLabel)
                    .accessibilityHint("Edit preferred artists, muted artists, and song languages")
                }
                .padding(.horizontal)
            }

            if tasteStore.hasCustomTaste && !store.isIncognito {
                NavigationLink {
                    MusicTasteView {
                        Task { await loadMusic(force: true) }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "music.note.list")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        Text("Taste: \(tasteStore.summaryLabel)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                .accessibilityLabel("Active Music taste: \(tasteStore.summaryLabel)")
                .accessibilityHint("Opens Music Taste editor")
            }
        }
    }

    private func artistsSection(_ currentArtists: [MusicArtistBubble]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Artists").font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(currentArtists) { artist in
                        Button {
                            selectedArtist = artist
                        } label: {
                            VStack(spacing: 8) {
                                ChannelAvatarView(
                                    channelId: artist.artistId,
                                    channelName: artist.name,
                                    avatarURL: artist.avatarURL,
                                    size: 72
                                )
                                .overlay {
                                    if artist.isPreferred {
                                        Circle()
                                            .strokeBorder(Color.red.opacity(0.8), lineWidth: 2)
                                    }
                                }
                                Text(artist.name)
                                    .font(.caption.weight(artist.isPreferred ? .semibold : .medium))
                                    .lineLimit(2)
                                    .frame(width: 92)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(artist.isPreferred ? "\(artist.name), preferred artist" : artist.name)
                        .accessibilityHint("Opens artist songs and taste options")
                        .contextMenu {
                            if !store.isIncognito {
                                if artist.isPreferred {
                                    Button("Remove from preferred", systemImage: "star.slash") {
                                        tasteStore.removeArtist(id: MusicTaste.normalizedArtist(artist.name))
                                    }
                                } else {
                                    Button("Boost artist", systemImage: "sparkles") {
                                        tasteStore.addOrBoostArtist(
                                            name: artist.name,
                                            channelId: artist.artistId,
                                            avatarURL: artist.avatarURL
                                        )
                                    }
                                }
                                Button("Mute artist", systemImage: "hand.raised.slash") {
                                    tasteStore.muteArtist(
                                        name: artist.name,
                                        channelId: artist.artistId,
                                        avatarURL: artist.avatarURL
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private var moodChipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(moods, id: \.self) { mood in
                    let isSelected = selectedMood == mood
                    Button {
                        guard selectedMood != mood else { return }
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        selectedMood = mood
                    } label: {
                        Text(mood)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? Color.primary : Color(.secondarySystemBackground),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal)
        }
    }

    private var musicSearchHistoryChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(store.isIncognito ? "Session music searches" : "Recent music searches")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    if store.isIncognito {
                        store.clearMusicIncognitoSearches()
                    } else {
                        store.clearMusicRecentSearches()
                    }
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(savedMusicSearches.prefix(12), id: \.self) { term in
                        Button {
                            navigateToMusicSearchQuery = term
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: store.isIncognito ? "eyeglasses" : "clock")
                                    .font(.caption2)
                                Text(term)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func autoMixesSection(_ mixes: [(id: String, title: String, subtitle: String, icon: String, color: Color, items: [VideoItem])]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Made for You")
                .font(.title3.bold())
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(mixes, id: \.id) { mix in
                        Button {
                            if mix.id == "smart" { startSmartPlay(); return }
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            let shuffled = mix.id == "radio" ? mix.items.shuffled() : mix.items
                            if let first = shuffled.first {
                                player.playMusic(first, inQueue: shuffled)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(mix.color.opacity(0.16))
                                        .frame(width: 148, height: 92)
                                    Image(systemName: mix.icon)
                                        .font(.title.weight(.semibold))
                                        .foregroundStyle(mix.color)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mix.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(mix.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 148, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(mix.title), \(mix.subtitle)")
                        .contextMenu {
                            Button("Play next", systemImage: "text.insert") {
                                player.enqueue(queueTracks(mix.items, smart: mix.id == "smart"), playNext: true)
                            }
                            Button("Add to queue", systemImage: "text.append") {
                                player.enqueue(queueTracks(mix.items, smart: mix.id == "smart"))
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Music Playlists")
                    .font(.title3.bold())
                Spacer()
                Button {
                    showPlaylistNameSheet = true
                } label: {
                    Label("New", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .glowGlassButtonStyle()
            }
            .padding(.horizontal)

            if musicPlaylists.isEmpty {
                Text("Create a playlist or like songs to build your music library.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(musicPlaylists) { pl in
                            NavigationLink(value: AppRoute.playlist(pl.id, pl.name)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    if let cover = pl.items.first?.highResThumbnailURL {
                                        AsyncThumbView(url: cover, cornerRadius: 12, maxPixelSize: 320)
                                            .frame(width: 132, height: 132)
                                            .clipped()
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(Color(.secondarySystemBackground))
                                                .frame(width: 132, height: 132)
                                            Image(systemName: "music.note.list")
                                                .font(.title2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(pl.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .frame(width: 132, alignment: .leading)
                                    Text("\(pl.items.count) tracks")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 132, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    private func musicShelfView(title: String, items: [VideoItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.title3.bold())
                    .lineLimit(1)
                Spacer()
                Button {
                    if let first = items.first {
                        player.playMusic(first, inQueue: items)
                    }
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .glowGlassButtonStyle()
                .accessibilityLabel("Play \(title)")
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(items) { track in
                        VStack(alignment: .leading, spacing: 2) {
                            Button {
                                player.playMusic(track, inQueue: items)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    AsyncThumbView(url: track.highResThumbnailURL, cornerRadius: 12, maxPixelSize: 320)
                                        .frame(width: 148, height: 148)
                                        .clipped()
                                    Text(track.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                        .frame(width: 148, alignment: .leading)
                                }
                            }
                            .accessibilityLabel("\(track.title)\(track.channelName.isEmpty ? "" : ", by \(track.channelName)")")
                            .accessibilityHint("Plays song")

                            if !track.channelName.isEmpty {
                                Button {
                                    selectedArtist = artistBubble(for: track)
                                } label: {
                                    Text(track.channelName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(width: 148, height: 30, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Artist \(track.channelName)")
                                .accessibilityHint("Opens artist songs")
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Play next", systemImage: "text.insert") { player.enqueue(queueTracks([track]), playNext: true) }
                            Button("Add to queue", systemImage: "text.append") { player.enqueue(queueTracks([track])) }
                            Button(
                                store.isFavorite(track.id) ? "Unlike" : "Like",
                                systemImage: store.isFavorite(track.id) ? "heart.slash" : "heart"
                            ) {
                                var song = track
                                song.isMusic = true
                                store.toggleFavorite(song)
                            }
                            if !track.channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("View artist", systemImage: "music.mic") {
                                    selectedArtist = artistBubble(for: track)
                                }
                                if !store.isIncognito {
                                    let isPreferred = tasteStore.artistPreference(
                                        forName: track.channelName,
                                        channelId: track.channelId
                                    ).map { !$0.isMuted } ?? false
                                    Button(
                                        isPreferred ? "Remove artist from taste" : "Boost artist in taste",
                                        systemImage: isPreferred ? "star.slash" : "sparkles"
                                    ) {
                                        if isPreferred {
                                            tasteStore.removeArtist(id: MusicTaste.normalizedArtist(track.channelName))
                                        } else {
                                            tasteStore.addOrBoostArtist(
                                                name: track.channelName,
                                                channelId: track.channelId,
                                                avatarURL: track.channelAvatarURL
                                            )
                                        }
                                    }
                                    Button("Mute artist", systemImage: "hand.raised.slash") {
                                        tasteStore.muteArtist(
                                            name: track.channelName,
                                            channelId: track.channelId,
                                            avatarURL: track.channelAvatarURL
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    // MARK: - Actions

    private func artistBubble(for track: VideoItem) -> MusicArtistBubble {
        let cleanName = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = MusicTaste.normalizedArtist(cleanName)
        let isPref = !store.isIncognito && tasteStore.preferredArtists.contains(where: { $0.id == key })
        return MusicArtistBubble(
            id: "selected-\(track.id)",
            artistId: track.channelId,
            name: cleanName,
            avatarURL: track.channelAvatarURL,
            isPreferred: isPref
        )
    }

    private func queueTracks(_ items: [VideoItem], smart: Bool = false) -> [VideoItem] {
        let ordered = smart ? currentTaste.rank(items, limit: 40) : items
        return ordered.map { item in
            var song = item
            song.isMusic = true
            return song
        }
    }

    private func startSmartPlay() {
        let mix = currentTaste.rank(smartMixTracks, limit: 40)
        guard let first = mix.first else { return }
        if player.shuffleEnabled { player.toggleShuffle() }
        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        player.playMusic(first, inQueue: mix)
    }

    private func startShufflePlay() {
        let mix = smartMixTracks.shuffled()
        guard let first = mix.first else { return }
        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        player.playMusic(first, inQueue: mix)
        if !player.shuffleEnabled {
            player.toggleShuffle()
        }
    }

    private func loadMusic(force: Bool = false) async {
        if isLoading && !force { return }
        isLoading = true
        errorMessage = nil
        tasteStore.syncProfileIfNeeded(store.activeProfileId)
        let targetRevision = tasteStore.revision
        let moodArg = selectedMood == "All" ? nil : selectedMood
        let seedsArg = store.isIncognito ? [] : personalSeeds
        let preferredArtists = store.isIncognito ? [] : tasteStore.preferredArtists
        let prioritizedLanguages = store.isIncognito
            ? []
            : tasteStore.preferredLanguages.enumerated()
                .sorted { lhs, rhs in
                    let lScore = lhs.element.weight + max(0.0, 0.8 - Double(lhs.offset) * 0.2)
                    let rScore = rhs.element.weight + max(0.0, 0.8 - Double(rhs.offset) * 0.2)
                    return lScore > rScore
                }
                .map(\.element)

        defer { isLoading = false }
        do {
            async let baseTask = InnerTubeService.shared.fetchMusicHome(seeds: seedsArg, mood: moodArg)

            // Fetch dedicated shelves for persisted preferred languages and additional artists.
            let languageTargets = Array(prioritizedLanguages.prefix(3))
            let seedSet = Set(seedsArg.map(MusicTaste.normalizedArtist))
            let artistTargets: [MusicArtistPreference] = {
                if moodArg == nil {
                    return Array(preferredArtists.filter { !seedSet.contains($0.id) }.prefix(2))
                }
                return Array(preferredArtists.prefix(2))
            }()

            async let customShelvesTask = fetchCustomTasteShelves(
                languages: languageTargets,
                artists: artistTargets,
                mood: moodArg
            )

            let baseShelves = try await baseTask
            let customShelves = await customShelvesTask
            try Task.checkCancellation()

            var updatedHints = sessionLanguageHints
            for (langName, items) in customShelves.languageHints {
                tasteStore.recordTrackLanguageHints(items, language: langName)
                let normalizedLang = MusicTasteStore.normalizedLanguage(langName)
                for item in items {
                    updatedHints[item.id] = normalizedLang
                }
            }
            sessionLanguageHints = updatedHints

            let merged = mergeMusicShelves(
                baseShelves: baseShelves,
                languageShelves: customShelves.languageShelves,
                artistShelves: customShelves.artistShelves,
                hasCustomTaste: !store.isIncognito && (!preferredArtists.isEmpty || !prioritizedLanguages.isEmpty),
                hints: updatedHints
            )

            if !merged.isEmpty {
                shelves = merged
                loadedTasteRevision = targetRevision
            } else if shelves.isEmpty {
                errorMessage = "No music results returned right now."
            }
        } catch is CancellationError {
            return
        } catch {
            if (error as NSError).code == NSURLErrorCancelled { return }
            if shelves.isEmpty {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func fetchCustomTasteShelves(
        languages: [MusicLanguagePreference],
        artists: [MusicArtistPreference],
        mood: String?
    ) async -> (
        languageShelves: [(title: String, items: [VideoItem])],
        artistShelves: [(title: String, items: [VideoItem])],
        languageHints: [(String, [VideoItem])]
    ) {
        guard !languages.isEmpty || !artists.isEmpty else {
            return ([], [], [])
        }

        enum Kind: Sendable { case language(String), artist(String) }
        var tasks: [(index: Int, kind: Kind, title: String, query: String)] = []
        for lang in languages {
            let query = mood.map { "\(lang.name) \($0) songs" } ?? "\(lang.name) top songs"
            let title = mood.map { "\(lang.name) \($0) Picks" } ?? "\(lang.name) Picks"
            tasks.append((tasks.count, .language(lang.name), title, query))
        }
        for artist in artists {
            let query = mood.map { "\(artist.name) \($0) songs" } ?? "\(artist.name) songs"
            let title = mood.map { "\(artist.name) · \($0)" } ?? "Because you like \(artist.name)"
            tasks.append((tasks.count, .artist(artist.name), title, query))
        }

        var rawResults: [(index: Int, kind: Kind, title: String, items: [VideoItem])] = []
        await withTaskGroup(of: (Int, Kind, String, [VideoItem]).self) { group in
            for task in tasks {
                group.addTask {
                    let bundle = try? await InnerTubeService.shared.search(query: task.query, filter: .music)
                    let items = Array((bundle?.videos ?? []).filter { !$0.isLive && !$0.isShort }.prefix(16))
                    return (task.index, task.kind, task.title, items)
                }
            }
            for await result in group where !result.3.isEmpty {
                rawResults.append(result)
            }
        }

        rawResults.sort { $0.index < $1.index }
        var langShelves: [(title: String, items: [VideoItem])] = []
        var artShelves: [(title: String, items: [VideoItem])] = []
        var langHints: [(String, [VideoItem])] = []

        for result in rawResults {
            switch result.kind {
            case .language(let langName):
                langShelves.append((result.title, result.items))
                langHints.append((langName, result.items))
            case .artist:
                artShelves.append((result.title, result.items))
            }
        }
        return (langShelves, artShelves, langHints)
    }

    private func mergeMusicShelves(
        baseShelves: [(title: String, items: [VideoItem])],
        languageShelves: [(title: String, items: [VideoItem])],
        artistShelves: [(title: String, items: [VideoItem])],
        hasCustomTaste: Bool,
        hints: [String: String]
    ) -> [(title: String, items: [VideoItem])] {
        let taste = MusicTaste(store: store, extraLanguageHints: hints)
        var ordered: [(title: String, items: [VideoItem])] = []
        var seenTitles = Set<String>()

        func appendShelf(_ title: String, _ items: [VideoItem], rankShelf: Bool) {
            let filtered = store.isIncognito ? items : items.filter { !taste.isMutedTrack($0) }
            let finalItems = rankShelf ? taste.rankForShelf(filtered, limit: 16) : filtered
            guard !finalItems.isEmpty else { return }
            let titleKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard seenTitles.insert(titleKey).inserted else { return }
            ordered.append((title, finalItems))
        }

        if hasCustomTaste {
            let pool = (artistShelves + languageShelves + baseShelves).flatMap(\.items)
            let rankedForYou = taste.rankForShelf(pool, limit: 18)
            if !rankedForYou.isEmpty {
                appendShelf("Picked for Your Taste", rankedForYou, rankShelf: false)
            }
        }

        for shelf in artistShelves {
            appendShelf(shelf.title, shelf.items, rankShelf: hasCustomTaste)
        }
        for shelf in languageShelves {
            appendShelf(shelf.title, shelf.items, rankShelf: hasCustomTaste)
        }
        for shelf in baseShelves {
            let isSeedShelf = shelf.title.lowercased().hasPrefix("because you like ")
            appendShelf(shelf.title, shelf.items, rankShelf: hasCustomTaste || isSeedShelf)
        }
        return ordered
    }
}
