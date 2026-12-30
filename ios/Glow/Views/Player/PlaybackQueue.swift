import SwiftUI

struct PlaybackQueue: View {
    @EnvironmentObject private var player: GlowPlayerManager

    var body: some View {
        List {
            ForEach(player.queue) { item in
                Button {
                    if item.isMusic || player.currentVideo?.id != item.id {
                        player.playVideo(item, openPlayer: false)
                    }
                } label: {
                    HStack(spacing: 12) {
                        AsyncThumbView(url: item.highResThumbnailURL, cornerRadius: 8)
                            .frame(width: 44, height: 44)
                            .clipped()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(player.currentVideo?.id == item.id ? .bold : .regular))
                                .foregroundStyle(player.currentVideo?.id == item.id ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                .lineLimit(1)
                            Text(item.channelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
                .deleteDisabled(player.currentVideo?.id == item.id)
            }
            .onDelete { offsets in
                player.removeFromQueue(at: offsets)
            }
            .onMove { source, destination in
                player.moveInQueue(from: source, to: destination)
            }
        }
        .listStyle(.plain)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                EditButton()
            }
        }
    }
}
