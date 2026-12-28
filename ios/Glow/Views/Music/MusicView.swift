import SwiftUI

struct MusicView: View {
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore

    @State private var shelves: [(title: String, items: [VideoItem])] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    private var sections: [(title: String, items: [VideoItem])] {
        var local: [(title: String, items: [VideoItem])] = []
        if !store.isIncognito {
            let recent = store.history.lazy.map(\.video).filter(\.isMusic).prefix(16)
            if !recent.isEmpty { local.append(("Listen again", Array(recent))) }
            let liked = store.favorites.filter(\.isMusic)
            if !liked.isEmpty { local.append(("Liked songs", liked)) }
            let offline = store.downloads.filter { $0.isAudioOnly || $0.video.isMusic }.map(\.video)
            if !offline.isEmpty { local.append(("Downloads", offline)) }
        }
        return local + shelves
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if isLoading && shelves.isEmpty {
                    ProgressView("Loading YouTube Music…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 60)
                } else if let errorMessage, shelves.isEmpty {
                    VStack {
                        Text(errorMessage).font(.callout).foregroundStyle(.secondary)
                        Button("Retry") { Task { await loadMusic() } }
                    }
                    .frame(maxWidth: .infinity)
                }
                Group {
                    ForEach(Array(sections.enumerated()), id: \.offset) { _, shelf in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(shelf.title)
                                    .font(.title3.bold())
                                Spacer()
                                Button {
                                    if let first = shelf.items.first {
                                        player.playMusic(first, inQueue: shelf.items)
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
                                    ForEach(shelf.items) { track in
                                        Button {
                                            player.playMusic(track, inQueue: shelf.items)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                AsyncThumbView(url: track.highResThumbnailURL, cornerRadius: 12)
                                                    .frame(width: 148, height: 148)
                                                    .clipped()
                                                Text(track.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                    .frame(width: 148, alignment: .leading)
                                                Text(track.channelName)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .frame(width: 148, alignment: .leading)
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
            }
            .padding(.top, 8)
            .padding(.bottom, 100)
            .animation(.easeOut(duration: 0.18), value: isLoading)
            .animation(.easeOut(duration: 0.18), value: shelves.isEmpty)
        }
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .navigationTitle("Music")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SearchView(initialFilter: .music)
                } label: {
                    Label("Search music", systemImage: "magnifyingglass")
                }
            }
        }
        .enableInteractivePopGesture()
        .refreshable {
            await loadMusic()
        }
        .task {
            if shelves.isEmpty {
                await loadMusic()
            }
        }
    }

    private func loadMusic() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let fetched = try await InnerTubeService.shared.fetchMusicHome()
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
