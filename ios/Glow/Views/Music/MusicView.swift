import SwiftUI

struct MusicView: View {
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore

    @State private var shelves: [(title: String, items: [VideoItem])] = []
    @State private var selectedMood: String = "All"
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var showPlaylistNameSheet = false
    @State private var showMixBuilder = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigateToMusicSearchQuery: String? = nil

    private let moods: [String] = ["All", "Chill", "Workout", "Focus", "Party", "Sad", "Acoustic"]

    // MARK: - On-Device Personalized State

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

    @State private var selectedArtist: VideoItem?

    private var artistTracks: [VideoItem] {
        var seenNames = Set<String>()
        var seenTracks = Set<String>()
        var artists: [VideoItem] = []
        for track in recentMusic + likedSongs + shelves.flatMap(\.items) {
            let name = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty, !seenTracks.contains(track.id), seenNames.insert(name).inserted else { continue }
            seenTracks.insert(track.id)
            artists.append(track)
            if artists.count == 16 { break }
        }
        return artists
    }

    private var topArtistSeeds: [String] {
        guard !store.isIncognito else { return [] }
        var displayNames: [String: String] = [:]
        var scores: [String: Double] = [:]
        for track in likedSongs {
            let raw = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(raw)
            guard !key.isEmpty else { continue }
            displayNames[key] = displayNames[key] ?? raw
            scores[key, default: 0] += 3.5
        }
        for entry in store.history.lazy.filter({ $0.video.isMusic }).prefix(60) {
            let raw = entry.video.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(raw)
            guard !key.isEmpty else { continue }
            displayNames[key] = displayNames[key] ?? raw
            if entry.completionRatio >= 0.6 {
                scores[key, default: 0] += 2.0
            } else if entry.completionRatio < 0.12 && entry.video.durationSeconds > 20 {
                scores[key, default: 0] -= 1.0
            } else {
                scores[key, default: 0] += 0.6
            }
        }
        return scores
            .filter { $0.value > 0 }
            .sorted { $0.value > $1.value }
            .prefix(2)
            .compactMap { displayNames[$0.key] }
    }

    private var personalSeeds: [String] {
        guard !store.isIncognito else { return [] }
        var seeds: [String] = []
        var seen = Set<String>()
        for q in store.musicRecentSearches.prefix(1) {
            let key = q.lowercased()
            if seen.insert(key).inserted { seeds.append(q) }
        }
        for artist in topArtistSeeds {
            let key = artist.lowercased()
            if seen.insert(key).inserted { seeds.append(artist) }
        }
        return Array(seeds.prefix(2))
    }

    private var smartMixTracks: [VideoItem] {
        var seen = Set<String>()
        var pool: [VideoItem] = []
        for list in [likedSongs, recentMusic, offlineSongs] {
            for item in list where seen.insert(item.id).inserted {
                pool.append(item)
            }
        }
        for shelf in shelves {
            for item in shelf.items.prefix(8) where seen.insert(item.id).inserted {
                pool.append(item)
            }
        }
        return pool
    }

    private var discoveryRadioTracks: [VideoItem] {
        let watchedIDs = Set(recentMusic.map(\.id))
        var seen = Set<String>()
        var fresh: [VideoItem] = []
        for shelf in shelves {
            for item in shelf.items where !watchedIDs.contains(item.id) && seen.insert(item.id).inserted {
                fresh.append(item)
                if fresh.count >= 40 { break }
            }
            if fresh.count >= 40 { break }
        }
        return MusicTaste(store: store).rank(fresh, limit: 24)
    }

    private func autoMixes(smart: [VideoItem]) -> [(id: String, title: String, subtitle: String, icon: String, color: Color, items: [VideoItem])] {
        var list: [(String, String, String, String, Color, [VideoItem])] = []
        if !smart.isEmpty {
            list.append(("smart", "Smart Mix", "Your taste + discovery", "sparkles", .red, smart))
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

    private var sections: [(title: String, items: [VideoItem])] {
        var local: [(title: String, items: [VideoItem])] = []
        if selectedMood == "All" && !store.isIncognito {
            if !recentMusic.isEmpty { local.append(("Listen again", recentMusic)) }
            if !likedSongs.isEmpty { local.append(("Liked songs", likedSongs)) }
            if !offlineSongs.isEmpty { local.append(("Downloads", offlineSongs)) }
        }
        return local + shelves
    }

    // MARK: - Body

    var body: some View {
        let currentSmartMix = smartMixTracks
        let currentArtists = artistTracks
        let currentMixes = selectedMood == "All" ? autoMixes(smart: currentSmartMix) : []
        let currentSections = sections
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                smartPlayBanner(hasTracks: !currentSmartMix.isEmpty)

                Button {
                    showMixBuilder = true
                } label: {
                    Label("Create a playlist with AI", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .padding(.horizontal)

                moodChipBar

                if !currentArtists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Artists").font(.title3.bold()).padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(currentArtists) { track in
                                    Button {
                                        selectedArtist = track
                                    } label: {
                                        VStack(spacing: 8) {
                                            AsyncThumbView(
                                                url: URL(string: track.channelAvatarURL) ?? track.highResThumbnailURL,
                                                cornerRadius: 36,
                                                maxPixelSize: 180
                                            )
                                            .frame(width: 72, height: 72)
                                            .clipShape(Circle())
                                            Text(track.channelName).font(.caption.weight(.medium))
                                                .lineLimit(2).frame(width: 92)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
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

                if isLoading && shelves.isEmpty {
                    ProgressView("Loading Music…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if let errorMessage, shelves.isEmpty {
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
        .navigationDestination(item: $selectedArtist) { track in
            MusicArtistView(
                artistId: track.channelId,
                fallbackName: track.channelName,
                fallbackAvatarURL: track.channelAvatarURL,
                knownSongs: shelves.flatMap(\.items)
            )
        }
        .sheet(isPresented: $showMixBuilder) {
            MusicMixBuilder()
        }
        .toolbar {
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
        }
        .padding(.horizontal)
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
                            if !track.channelName.isEmpty {
                                Button {
                                    selectedArtist = track
                                } label: {
                                    Text(track.channelName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(width: 148, height: 30, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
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
                                    selectedArtist = track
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

    private func queueTracks(_ items: [VideoItem], smart: Bool = false) -> [VideoItem] {
        let ordered = smart ? MusicTaste(store: store).rank(items, limit: 40) : items
        return ordered.map { item in
            var song = item
            song.isMusic = true
            return song
        }
    }

    private func startSmartPlay() {
        let mix = MusicTaste(store: store).rank(smartMixTracks, limit: 40)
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
        let moodArg = selectedMood == "All" ? nil : selectedMood
        let seedsArg = store.isIncognito ? [] : personalSeeds
        defer { isLoading = false }
        do {
            let fetched = try await InnerTubeService.shared.fetchMusicHome(seeds: seedsArg, mood: moodArg)
            try Task.checkCancellation()
            if !fetched.isEmpty {
                shelves = fetched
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
}
