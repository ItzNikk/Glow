import SwiftUI

struct MusicPlayerSheet: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine

    @State private var selectedPanel: MusicPanel = .player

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
                        Picker(
                            "Audio quality",
                            selection: Binding(
                                get: { player.musicAudioQuality },
                                set: { player.setMusicAudioQuality($0) }
                            )
                        ) {
                            ForEach(MusicAudioQuality.allCases) { quality in
                                Text(quality.displayName).tag(quality)
                            }
                        }
                    } label: {
                        Label(
                            player.crossfadeSeconds == 0 ? "Audio" : "Crossfade \(player.crossfadeSeconds)s",
                            systemImage: "waveform.path"
                        )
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
            AsyncThumbView(url: player.currentVideo?.highResThumbnailURL, cornerRadius: 24, maxPixelSize: 720)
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
                Text(player.currentAudioQualityBadge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color(.secondarySystemBackground), in: Capsule())
            }
            .padding(.horizontal, 24)

            MusicProgressScrubber()

            HStack(spacing: 34) {
                Button { player.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(player.shuffleEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                Button { player.playPrevious() } label: {
                    Image(systemName: "backward.fill").font(.title2)
                }
                Button { player.togglePlayPause() } label: {
                    if player.isLoading {
                        ProgressView()
                            .frame(width: 64, height: 64)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 64))
                    }
                }
                .disabled(player.isLoading)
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

private struct MusicProgressScrubber: View {
    @EnvironmentObject private var player: GlowPlayerManager

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showRemainingTime = false

    var body: some View {
        let total = player.duration
        let displayed = min(max(1, total), max(0, isScrubbing ? scrubValue : player.currentTime))
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { displayed },
                    set: { scrubValue = $0 }
                ),
                in: 0...max(1, total),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing { player.seek(to: scrubValue) }
                }
            )
            .disabled(total <= 0)
            .onChange(of: player.currentVideo?.id) { _, _ in
                isScrubbing = false
                scrubValue = 0
            }
            HStack {
                Text(GlowFormat.duration(isScrubbing ? scrubValue : player.currentTime))
                Spacer()
                Button {
                    showRemainingTime.toggle()
                } label: {
                    if total > 0 {
                        if showRemainingTime {
                            let remaining = max(0, total - (isScrubbing ? scrubValue : player.currentTime))
                            Text("-\(GlowFormat.duration(remaining.rounded()))")
                        } else {
                            Text(GlowFormat.duration(total.rounded()))
                        }
                    } else {
                        Text("--:--")
                    }
                }
                .buttonStyle(.plain)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
    }
}
