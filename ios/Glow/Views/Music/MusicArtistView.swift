import SwiftUI

struct MusicArtistView: View {
    let artistId: String
    let fallbackName: String
    var fallbackAvatarURL: String = ""
    var knownSongs: [VideoItem] = []
    var returnToPlayer = false

    @Environment(\.dismiss) private var dismiss

    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore
    @ObservedObject private var tasteStore = MusicTasteStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var page: InnerTubeService.MusicArtistPage?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var expandDescription = false
    @State private var showTasteEditor = false

    private var resolvedInfo: ChannelInfo {
        page?.info ?? ChannelInfo(
            id: artistId,
            name: fallbackName.isEmpty ? "Artist" : fallbackName,
            handle: "",
            avatarURL: fallbackAvatarURL,
            bannerURL: "",
            subscriberCountText: "",
            descriptionText: ""
        )
    }

    private var songs: [VideoItem] {
        if let tracks = page?.songs, !tracks.isEmpty { return tracks }
        let artist = resolvedInfo
        var candidates = knownSongs + player.queue
        if !store.isIncognito {
            candidates += store.favorites
            candidates += store.history.prefix(100).map(\.video)
            candidates += store.downloads.map(\.video)
        }
        var seen = Set<String>()
        return candidates.filter { song in
            guard song.isMusic, !song.isShort, !song.isLive else { return false }
            let matchesID = !artist.id.isEmpty && song.channelId == artist.id
            let matchesName = !song.channelName.isEmpty &&
                song.channelName.localizedCaseInsensitiveCompare(artist.name) == .orderedSame
            return (matchesID || matchesName) && seen.insert(song.id).inserted
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                header(resolvedInfo)

                if isLoading && page == nil && songs.isEmpty {
                    ProgressView("Loading songs…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if let errorMessage, songs.isEmpty {
                    ContentUnavailableView {
                        Label("Couldn't Load Artist", systemImage: "music.mic")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") {
                            Task { await loadArtist(force: true) }
                        }
                        .glowGlassProminentButtonStyle()
                    }
                    .padding(.vertical, 24)
                } else if songs.isEmpty {
                    ContentUnavailableView(
                        "No Songs Found",
                        systemImage: "music.note",
                        description: Text("No playable songs were returned for this artist.")
                    )
                    .padding(.vertical, 32)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Songs")
                                .font(.title3.bold())
                            Spacer()
                            Text("\(songs.count)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 4)

                        ForEach(songs) { song in
                            songRow(song)
                        }
                    }
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 110)
        }
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .navigationTitle(resolvedInfo.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showTasteEditor) {
            MusicTasteView()
        }
        .enableInteractivePopGesture()
        .refreshable {
            await loadArtist(force: true)
        }
        .task(id: "\(artistId)|\(fallbackName)") {
            await loadArtist(force: false)
        }
    }

    // MARK: - Header

    private func header(_ info: ChannelInfo) -> some View {
        VStack(spacing: 14) {
            ChannelAvatarView(
                channelId: info.id,
                channelName: info.name,
                avatarURL: info.avatarURL.isEmpty ? fallbackAvatarURL : info.avatarURL,
                size: 112
            )
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)

            VStack(spacing: 4) {
                Text(info.name)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if !info.subscriberCountText.isEmpty {
                    Text(info.subscriberCountText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 24)

            if !info.descriptionText.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        expandDescription.toggle()
                    }
                } label: {
                    Text(info.descriptionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandDescription ? nil : 2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Button {
                    playAll(shuffled: false)
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.red, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)

                Button {
                    playAll(shuffled: true)
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(songs.isEmpty)

                if !info.id.isEmpty {
                    let subscribed = store.isSubscribed(info.id)
                    Button {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        store.toggleSubscription(info)
                    } label: {
                        Image(systemName: subscribed ? "checkmark" : "plus")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(subscribed ? Color.primary : Color(.systemBackground))
                            .frame(width: 42, height: 42)
                            .background(
                                subscribed ? Color(.secondarySystemBackground) : Color.primary,
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(subscribed ? "Subscribed" : "Subscribe")
                }
            }
            .padding(.horizontal)

            if !store.isIncognito {
                artistTasteControls(info)
                    .padding(.horizontal)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func artistTasteControls(_ info: ChannelInfo) -> some View {
        let pref = tasteStore.artistPreference(forName: info.name, channelId: info.id)
        HStack(spacing: 8) {
            if let pref, pref.isMuted {
                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.unmuteArtist(id: pref.id)
                } label: {
                    Label("Muted in Taste · Unmute", systemImage: "hand.raised.slash.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .accessibilityHint("Restores \(info.name) to Music recommendations")
            } else if let pref {
                Menu {
                    ForEach([3.0, 6.0, 8.0, 10.0], id: \.self) { level in
                        Button {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            tasteStore.setArtistWeight(id: pref.id, weight: level)
                        } label: {
                            HStack {
                                Text("Weight \(Int(level))/10")
                                if Int(pref.weight.rounded()) == Int(level) {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Mute artist", systemImage: "hand.raised.slash") {
                        tasteStore.muteArtist(
                            name: info.name,
                            channelId: info.id,
                            avatarURL: info.avatarURL
                        )
                    }
                    Button("Remove from taste", systemImage: "trash", role: .destructive) {
                        tasteStore.removeArtist(id: pref.id)
                    }
                    Divider()
                    Button("All Music Taste", systemImage: "slider.horizontal.3") {
                        showTasteEditor = true
                    }
                } label: {
                    Label("In Taste · \(Int(pref.weight.rounded()))/10", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .accessibilityLabel("Music taste weight for \(info.name): \(Int(pref.weight.rounded())) out of 10")
                .accessibilityHint("Adjust boost, mute, or remove \(info.name) from your Music taste")
            } else {
                Button {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    tasteStore.addOrBoostArtist(
                        name: info.name,
                        channelId: info.id,
                        avatarURL: info.avatarURL
                    )
                } label: {
                    Label("Boost in Taste", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Boosts \(info.name) in Music shelves and Smart Play")

                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.muteArtist(
                        name: info.name,
                        channelId: info.id,
                        avatarURL: info.avatarURL
                    )
                } label: {
                    Label("Mute", systemImage: "hand.raised.slash")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Hides \(info.name) from Music recommendations")
            }
        }
    }

    // MARK: - Song Row

    private func songRow(_ song: VideoItem) -> some View {
        let isCurrent = player.currentVideo?.id == song.id
        return Button {
            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
            player.playMusic(song, inQueue: songs)
            if returnToPlayer { dismiss() }
        } label: {
            HStack(spacing: 12) {
                AsyncThumbView(url: song.highResThumbnailURL, cornerRadius: 8, maxPixelSize: 220)
                    .frame(width: 52, height: 52)
                    .clipped()

                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(.subheadline.weight(isCurrent ? .bold : .semibold))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                        .lineLimit(1)

                    Text(song.channelName.isEmpty ? resolvedInfo.name : song.channelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if song.durationSeconds > 0 {
                    Text(GlowFormat.duration(song.durationSeconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tint)
                        .frame(width: 24)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isCurrent ? "Currently playing" : "Plays song")
        .contextMenu {
            Button("Play next", systemImage: "text.insert") {
                player.enqueue([song], playNext: true)
            }
            Button("Add to queue", systemImage: "text.append") {
                player.enqueue([song])
            }
            Button(
                store.isFavorite(song.id) ? "Unlike" : "Like",
                systemImage: store.isFavorite(song.id) ? "heart.slash" : "heart"
            ) {
                store.toggleFavorite(song)
            }
        }
    }

    // MARK: - Actions

    private func playAll(shuffled: Bool) {
        guard !songs.isEmpty else { return }
        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        let queue = shuffled ? songs.shuffled() : songs
        guard let first = queue.first else { return }
        player.playMusic(first, inQueue: queue)
        if returnToPlayer { dismiss() }
        if shuffled && !player.shuffleEnabled {
            player.toggleShuffle()
        } else if !shuffled && player.shuffleEnabled {
            player.toggleShuffle()
        }
    }

    private func loadArtist(force: Bool) async {
        if isLoading && !force { return }
        if page != nil && !force { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let result = try await InnerTubeService.shared.fetchMusicArtist(
                artistId: artistId,
                fallbackName: fallbackName,
                fallbackAvatarURL: fallbackAvatarURL
            )
            try Task.checkCancellation()
            page = result
            if !store.isIncognito && !result.info.name.isEmpty {
                tasteStore.updateArtistMetadata(
                    forName: result.info.name,
                    channelId: result.info.id,
                    avatarURL: result.info.avatarURL
                )
            }
            if !result.info.id.isEmpty && store.isSubscribed(result.info.id) {
                store.updateChannelInfo(result.info)
            }
        } catch is CancellationError {
            return
        } catch {
            if (error as NSError).code == NSURLErrorCancelled { return }
            if page == nil {
                errorMessage = error.localizedDescription
            }
        }
    }
}
