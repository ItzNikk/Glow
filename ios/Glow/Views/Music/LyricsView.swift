import SwiftUI

struct LyricsView: View {
    @EnvironmentObject private var player: GlowPlayerManager

    private var activeIndex: Int? {
        guard let lyrics = player.lyrics, lyrics.isSynced else { return nil }
        let t = player.currentTime
        return lyrics.lines.lastIndex(where: { $0.timeSeconds <= t + 0.12 })
    }

    var body: some View {
        Group {
            if player.isLoadingLyrics {
                ProgressView("Finding lyrics…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let lyrics = player.lyrics, !lyrics.lines.isEmpty {
                let currentIndex = activeIndex
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { index, line in
                                let isCurrent = (currentIndex == index)
                                Button {
                                    if lyrics.isSynced {
                                        player.seek(to: line.timeSeconds)
                                    }
                                } label: {
                                    Text(line.text)
                                        .font(isCurrent ? .title2.bold() : .title3.weight(.medium))
                                        .foregroundStyle(isCurrent ? Color.primary : Color.secondary.opacity(0.6))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .scaleEffect(isCurrent ? 1.02 : 1.0, anchor: .leading)
                                }
                                .buttonStyle(.plain)
                                .id(index)
                            }
                            Text("Source: \(lyrics.source)")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 16)
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 32)
                        .animation(.easeOut(duration: 0.2), value: currentIndex)
                    }
                    .onChange(of: currentIndex) { _, newIdx in
                        if let newIdx {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(newIdx, anchor: .center)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Lyrics Found",
                    systemImage: "quote.bubble",
                    description: Text("Try searching another version of this track.")
                )
            }
        }
        .task(id: player.currentVideo?.id) {
            if player.lyrics == nil {
                await player.fetchLyricsForCurrent()
            }
        }
    }
}
