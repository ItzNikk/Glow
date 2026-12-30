import SwiftUI

struct MusicPlayerSheet: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine

    @State private var selectedPanel: MusicPanel = .player
    @State private var isScrubbing: Bool = false
    @State private var scrubValue: Double = 0

    enum MusicPanel: String, CaseIterable {
        case player = "Now Playing"
        case lyrics = "Lyrics"
        case queue = "Queue"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("View", selection: $selectedPanel) {
                    ForEach(MusicPanel.allCases, id: \.self) { panel in
                        Text(panel.rawValue).tag(panel)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                switch selectedPanel {
                case .player:
                    nowPlayingPanel
                case .lyrics:
                    LyricsView()
                case .queue:
                    PlaybackQueue()
                }
            }
            .padding(.top, 12)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Toggle("Infinite play", isOn: $player.infiniteMusic)
                        Picker("Crossfade", selection: $player.crossfadeSeconds) {
                            Text("Off").tag(0)
                            ForEach([2, 4, 6, 8, 10], id: \.self) { seconds in
                                Text("\(seconds) seconds").tag(seconds)
                            }
                        }
                    } label: {
                        Label(player.crossfadeSeconds == 0 ? "Crossfade" : "Crossfade \(player.crossfadeSeconds)s",
                              systemImage: "waveform.path")
                            .labelStyle(.titleAndIcon)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    AirPlayButton(tintColor: .label)
                        .frame(width: 28, height: 28)
                }
            }
        }
    }

    private var nowPlayingPanel: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 4)
            AsyncThumbView(url: player.currentVideo?.highResThumbnailURL, cornerRadius: 24)
                .frame(width: 290, height: 290)
                .clipped()
                .shadow(color: .black.opacity(0.25), radius: 22, y: 12)

            VStack(spacing: 6) {
                Text(player.currentVideo?.title ?? "Nothing Playing")
                    .font(.title2.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let track = player.currentVideo,
                   !track.channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    NavigationLink {
                        MusicArtistView(
                            artistId: track.channelId,
                            fallbackName: track.channelName,
                            fallbackAvatarURL: track.channelAvatarURL,
                            returnToPlayer: true
                        )
                    } label: {
                        Label(track.channelName, systemImage: "person.crop.circle")
                            .font(.subheadline).lineLimit(1)
                    }
                } else {
                    Text(player.currentVideo?.channelName ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 24)

            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { min(max(1, player.duration), max(0, isScrubbing ? scrubValue : player.currentTime)) },
                        set: { scrubValue = $0 }
                    ),
                    in: 0...max(1, player.duration),
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if !editing { player.seek(to: scrubValue) }
                    }
                )
                .disabled(player.duration <= 0)
                .onChange(of: player.currentVideo?.id) { _, _ in
                    isScrubbing = false
                    scrubValue = 0
                }
                HStack {
                    Text(GlowFormat.duration(isScrubbing ? scrubValue : player.currentTime))
                    Spacer()
                    Text(player.duration > 0 ? GlowFormat.duration(player.duration.rounded()) : "--:--")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)

            HStack(spacing: 34) {
                Button { player.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(player.shuffleEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                Button { player.playPrevious() } label: {
                    Image(systemName: "backward.fill").font(.title2)
                }
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                }
                Button { player.playNext() } label: {
                    Image(systemName: "forward.fill").font(.title2)
                }
                Button { player.cycleRepeatMode() } label: {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                        .foregroundStyle(player.repeatMode != .off ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
            .buttonStyle(.plain)

            HStack(spacing: 24) {
                if let video = player.currentVideo {
                    Button {
                        store.toggleFavorite(video)
                        neuro.recordLike(video: video)
                    } label: {
                        Image(systemName: store.isFavorite(video.id) ? "heart.fill" : "heart")
                            .foregroundStyle(store.isFavorite(video.id) ? .red : .primary)
                    }
                    .glowGlassButtonStyle()
                }
                Menu {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                        Button(String(format: "%.2gx", speed)) {
                            player.setSpeed(speed)
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", player.playbackSpeed))
                        .font(.caption.weight(.semibold))
                }
                .glowGlassButtonStyle()

                Menu {
                    Button("Off") { player.startSleepTimer(minutes: 0) }
                    Button("15 min") { player.startSleepTimer(minutes: 15) }
                    Button("30 min") { player.startSleepTimer(minutes: 30) }
                    Button("60 min") { player.startSleepTimer(minutes: 60) }
                } label: {
                    Label(
                        player.sleepTimerRemaining.map { GlowFormat.duration($0) } ?? "Timer",
                        systemImage: "moon.zzz"
                    )
                    .font(.caption.weight(.semibold))
                }
                .glowGlassButtonStyle()
            }

            Spacer(minLength: 16)
        }
    }
}
