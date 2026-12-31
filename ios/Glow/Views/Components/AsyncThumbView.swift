import SwiftUI
import UIKit

struct AsyncThumbView: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    var cornerRadius: CGFloat = 12
    var maxPixelSize: Int = 1280

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var loadedURL: URL?

    private var immediateImage: UIImage? {
        guard let url else { return nil }
        if let image, loadedURL == url { return image }
        if let mem = GlowImageLoader.cachedMemoryImage(for: url, maxPixelSize: maxPixelSize) {
            return mem
        }
        // Keep the previous image visible only when upgrading URLs for the same video (e.g. DeArrow).
        if let image, let loadedURL,
           let prevID = GlowThumbnailURL.videoId(from: loadedURL),
           let nextID = GlowThumbnailURL.videoId(from: url),
           prevID == nextID {
            return image
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.14)
            if let shown = immediateImage {
                Image(uiImage: shown)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: "play.rectangle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary.opacity(0.35))
            }
        }
        .modifier(OptionalRoundedClipModifier(cornerRadius: cornerRadius))
        .task(id: url) {
            await load()
        }
    }

    private func load() async {
        guard let url else {
            image = nil
            loadedURL = nil
            return
        }
        if loadedURL == url && image != nil { return }
        if let mem = GlowImageLoader.cachedMemoryImage(for: url, maxPixelSize: maxPixelSize) {
            image = mem
            loadedURL = url
            return
        }
        if let fetched = await GlowImageLoader.shared.image(for: url, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled else { return }
            if image != nil || reduceMotion {
                image = fetched
                loadedURL = url
            } else {
                withAnimation(.easeOut(duration: 0.14)) {
                    image = fetched
                    loadedURL = url
                }
            }
        }
    }
}

private struct OptionalRoundedClipModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if cornerRadius > 0 {
            content.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content.clipped()
        }
    }
}

/// Shared circular channel avatar with automatic LocalStore hydration fallback and initial letter badge.
struct ChannelAvatarView: View {
    let channelId: String
    let channelName: String
    let avatarURL: String
    var size: CGFloat = 36

    @EnvironmentObject private var store: LocalStore

    private var resolvedURL: URL? {
        let raw = store.resolvedChannelAvatar(channelId: channelId, current: avatarURL)
        return GlowThumbnailURL.upgradeAvatarURL(raw, targetSize: max(240, Int(size * 3)))
    }

    private var resolvedName: String {
        store.resolvedChannelName(channelId: channelId, current: channelName)
    }

    var body: some View {
        if let url = resolvedURL {
            AsyncThumbView(url: url, contentMode: .fill, cornerRadius: size / 2, maxPixelSize: 240)
                .frame(width: size, height: size)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(Color.secondary.opacity(0.24))
                .frame(width: size, height: size)
                .overlay(
                    Text(String(resolvedName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased().ifEmpty("G"))
                        .font(.system(size: max(11, size * 0.40), weight: .bold))
                        .foregroundStyle(.primary)
                )
                .accessibilityHidden(true)
        }
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
