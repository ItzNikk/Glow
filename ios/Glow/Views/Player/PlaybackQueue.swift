import SwiftUI

struct PlaybackQueue: View {
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore

    @State private var selectedArtist: VideoItem?

    private var hasUpcoming: Bool {
        player.queueIndex + 1 < player.queue.count
    }

    var body: some View {
        List {
            ForEach(player.queue) { item in
                let isCurrent = player.currentVideo?.id == item.id
                let isFav = store.isFavorite(item.id)
                Button {
                    if item.isMusic || !isCurrent {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        player.playVideo(item, openPlayer: false)
                    }
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            AsyncThumbView(url: item.highResThumbnailURL, cornerRadius: 8, maxPixelSize: 160)
                                .frame(width: 44, height: 44)
                                .clipped()
                            if isCurrent {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.black.opacity(0.45))
                                    .frame(width: 44, height: 44)
                                Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                .lineLimit(1)
                            Text(item.channelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if item.durationSeconds > 0 {
                            Text(GlowFormat.duration(item.durationSeconds))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .deleteDisabled(isCurrent)
                .contextMenu {
                    if !isCurrent {
                        Button("Play now", systemImage: "play.fill") {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            player.playVideo(item, openPlayer: false)
                        }
                        Button("Play next", systemImage: "text.insert") {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.moveToPlayNext(item)
                        }
                        Button("Move to end", systemImage: "text.append") {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.moveToEndOfQueue(item)
                        }
                    }
                    Button(
                        isFav ? "Unlike" : "Like",
                        systemImage: isFav ? "heart.slash" : "heart"
                    ) {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        store.toggleFavorite(item)
                    }
                    if !item.channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("View artist", systemImage: "music.mic") {
                            selectedArtist = item
                        }
                    }
                    if !isCurrent {
                        Divider()
                        Button("Remove from queue", systemImage: "trash", role: .destructive) {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.removeFromQueue(id: item.id)
                        }
                    }
                }
            }
            .onDelete { offsets in
                player.removeFromQueue(at: offsets)
            }
            .onMove { source, destination in
                player.moveInQueue(from: source, to: destination)
            }
            if player.currentVideo?.isMusic == true && player.infiniteMusic &&
                !player.shuffleEnabled && player.repeatMode == .off && !player.radioSuggestions.isEmpty {
                Section {
                    if !hasUpcoming && player.stationFilters.count > 1 {
                        Menu {
                            ForEach(player.stationFilters) { filter in
                                Button {
                                    player.tuneStation(filter)
                                } label: {
                                    if filter.id == player.stationFilter?.id {
                                        Label(filter.label, systemImage: "checkmark")
                                    } else {
                                        Text(filter.label)
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Label(player.stationFilter?.label ?? "Tune station", systemImage: "slider.horizontal.3")
                                Spacer()
                                if player.tuningStation { ProgressView() }
                            }
                        }
                        .disabled(player.tuningStation)
                    }
                    ForEach(player.radioSuggestions) { song in
                        HStack {
                            AsyncThumbView(url: song.highResThumbnailURL, cornerRadius: 8, maxPixelSize: 160)
                                .frame(width: 40, height: 40).clipped()
                            VStack(alignment: .leading) {
                                Text(song.title).font(.subheadline).lineLimit(1)
                                Text(song.channelName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Menu {
                                Button("Play next", systemImage: "text.insert") { player.enqueue([song], playNext: true) }
                                Button("Add to queue", systemImage: "text.append") { player.enqueue([song]) }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Queue options for " + song.title)
                        }
                    }
                } header: {
                    Label("Radio ? after your queue", systemImage: "radio")
                }
            }
        }
        .listStyle(.plain)
        .navigationDestination(item: $selectedArtist) { track in
            MusicArtistView(
                artistId: track.channelId,
                fallbackName: track.channelName,
                fallbackAvatarURL: track.channelAvatarURL,
                knownSongs: player.queue,
                returnToPlayer: true
            )
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                EditButton()
            }
            if hasUpcoming {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear") {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        player.clearUpcomingQueue()
                    }
                }
            }
        }
    }
}
