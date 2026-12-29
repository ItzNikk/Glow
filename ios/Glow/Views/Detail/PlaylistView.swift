import SwiftUI

struct PlaylistView: View {
    let playlistId: String?
    let fallbackTitle: String
    let localPlaylistId: String?

    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager

    @State private var remoteDetail: PlaylistDetail?
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var localPlaylist: UserPlaylist? {
        guard let localPlaylistId else { return nil }
        return store.playlists.first(where: { $0.id == localPlaylistId })
    }

    private var items: [VideoItem] {
        localPlaylist?.items ?? remoteDetail?.items ?? []
    }

    private var titleText: String {
        localPlaylist?.name ?? remoteDetail?.title ?? fallbackTitle
    }

    var body: some View {
        List {
            if !items.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        Button {
                            if let first = items.first {
                                player.playVideo(first, queue: items)
                            }
                        } label: {
                            Label("Play All", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .glowGlassProminentButtonStyle()

                        Button {
                            let shuffled = items.shuffled()
                            if let first = shuffled.first {
                                player.shuffleEnabled = true
                                player.playVideo(first, queue: shuffled)
                            }
                        } label: {
                            Label("Shuffle", systemImage: "shuffle")
                                .frame(maxWidth: .infinity)
                        }
                        .glowGlassButtonStyle()
                        Menu {
                            Button("Play next", systemImage: "text.insert") { player.enqueue(items, playNext: true) }
                            Button("Add to queue", systemImage: "text.append") { player.enqueue(items) }
                        } label: {
                            Label("Queue", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            }

            if isLoading && items.isEmpty {
                ProgressView("Loading playlist…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .listRowBackground(Color.clear)
            } else if let errorMessage, items.isEmpty {
                ContentUnavailableView(
                    "Couldn't Load Playlist",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
                .listRowBackground(Color.clear)
            } else if items.isEmpty {
                ContentUnavailableView(
                    "Empty Playlist",
                    systemImage: "music.note.list",
                    description: Text("Add videos to this playlist to watch them here.")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(items) { item in
                    CompactVideoRow(video: item)
                }
                .onDelete { offsets in
                    if let localPlaylistId {
                        store.removeVideo(at: offsets, fromPlaylist: localPlaylistId)
                    }
                }
                .onMove { source, destination in
                    if let localPlaylistId {
                        store.moveVideo(from: source, to: destination, inPlaylist: localPlaylistId)
                    }
                }
            }
        }
        .listStyle(.plain)
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .animation(.easeOut(duration: 0.18), value: isLoading)
        .animation(.easeOut(duration: 0.18), value: items.isEmpty)
        .enableInteractivePopGesture()
        .navigationTitle(titleText)
        .toolbar {
            if localPlaylistId != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
            }
        }
        .task {
            if let playlistId, remoteDetail == nil {
                isLoading = true
                errorMessage = nil
                do {
                    remoteDetail = try await InnerTubeService.shared.fetchPlaylist(playlistId: playlistId, fallbackTitle: fallbackTitle)
                } catch {
                    errorMessage = error.localizedDescription
                }
                isLoading = false
            }
        }
    }
}
