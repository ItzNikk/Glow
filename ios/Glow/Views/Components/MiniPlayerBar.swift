import SwiftUI
import UIKit
import AVFoundation

/// Compact floating draggable YouTube-style mini player card.
/// - Drag to snap to any of the 4 corners.
/// - Swipe into the LEFT or RIGHT edge to tuck/stash WITHOUT ending playback; tap or drag back out to reopen!
/// - Tap the close "✕" button or swipe far down to stop playback.
struct FloatingMiniPlayer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore

    private enum Corner {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private enum StashEdge {
        case left, right
    }

    private static let motionSpring = Animation.spring(response: 0.26, dampingFraction: 0.92)

    @State private var corner: Corner = .bottomRight
    @State private var stashedEdge: StashEdge? = nil
    @State private var dragOffset: CGSize = .zero
    @State private var isDragging: Bool = false
    @State private var isAppeared: Bool = false
    @State private var isDismissing: Bool = false
    @State private var dismissTask: Task<Void, Never>? = nil

    private var cardWidth: CGFloat {
        player.isAudioMode ? 172 : 194
    }

    private var cardHeight: CGFloat {
        player.isAudioMode ? 100 : 109
    }

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return max(0, min(1, player.currentTime / player.duration))
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom
            let anchor = anchorPoint(in: geo.size, safeTop: safeTop, safeBottom: safeBottom)

            if let edge = stashedEdge {
                stashedTab(edge: edge)
                    .position(
                        x: edge == .left ? 16 : (geo.size.width - 16),
                        y: anchor.y
                    )
                    .opacity(isAppeared ? 1 : 0)
                    .scaleEffect(isAppeared ? 1 : 0.86)
                    .transition(.move(edge: edge == .left ? .leading : .trailing).combined(with: .opacity))
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onEnded { value in
                                let pulledInward = (edge == .left && value.translation.width > 24)
                                    || (edge == .right && value.translation.width < -24)
                                if pulledInward {
                                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                    withAnimation(reduceMotion ? nil : Self.motionSpring) {
                                        stashedEdge = nil
                                    }
                                }
                            }
                    )
            } else {
                miniCard
                    .frame(width: cardWidth, height: cardHeight)
                    .position(x: anchor.x + dragOffset.width, y: anchor.y + dragOffset.height)
                    .scaleEffect(isDismissing ? 0.72 : (isAppeared ? (isDragging ? 1.03 : 1.0) : 0.86))
                    .opacity(isDismissing ? 0 : (isAppeared ? 1 : 0))
                    .animation(reduceMotion ? nil : Self.motionSpring, value: player.isAudioMode)
                    .animation(reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.82), value: isDragging)
                    .transition(.scale(scale: 0.86).combined(with: .opacity))
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { value in
                                guard !isDismissing else { return }
                                isDragging = true
                                dragOffset = value.translation
                            }
                            .onEnded { value in
                                guard !isDismissing else { return }
                                let endX = anchor.x + value.translation.width
                                let endY = anchor.y + value.translation.height
                                let predictedX = anchor.x + value.predictedEndTranslation.width
                                let predictedY = anchor.y + value.predictedEndTranslation.height

                                let stashLeft = endX < 54 || (predictedX < -30 && value.velocity.width < -280)
                                let stashRight = endX > geo.size.width - 54 || (predictedX > geo.size.width + 30 && value.velocity.width > 280)
                                let swipedDownPastBar = (corner == .bottomLeft || corner == .bottomRight)
                                    && (value.translation.height > 105 || predictedY > geo.size.height - safeBottom + 60)

                                isDragging = false

                                if stashLeft || stashRight {
                                    // Tuck safely into the screen edge WITHOUT ending playback!
                                    let targetEdge: StashEdge = stashLeft ? .left : .right
                                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                    withAnimation(reduceMotion ? nil : Self.motionSpring) {
                                        corner = targetEdge == .left
                                            ? (endY < geo.size.height / 2 ? .topLeft : .bottomLeft)
                                            : (endY < geo.size.height / 2 ? .topRight : .bottomRight)
                                        stashedEdge = targetEdge
                                        dragOffset = .zero
                                    }
                                } else if swipedDownPastBar {
                                    dismissMiniPlayer(slideOffset: CGSize(width: value.translation.width, height: 150))
                                } else {
                                    let midX = geo.size.width / 2
                                    let midY = geo.size.height / 2
                                    let target: Corner
                                    if endY < midY {
                                        target = endX < midX ? .topLeft : .topRight
                                    } else {
                                        target = endX < midX ? .bottomLeft : .bottomRight
                                    }
                                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                    withAnimation(reduceMotion ? nil : Self.motionSpring) {
                                        corner = target
                                        dragOffset = .zero
                                    }
                                }
                            }
                    )
            }
        }
        .ignoresSafeArea(.keyboard)
        .onAppear {
            isDismissing = false
            withAnimation(reduceMotion ? nil : Self.motionSpring) {
                isAppeared = true
            }
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
        }
        .onChange(of: player.currentVideo?.id) { _, _ in
            dismissTask?.cancel()
            dismissTask = nil
            isDismissing = false
            dragOffset = .zero
            withAnimation(reduceMotion ? nil : Self.motionSpring) {
                isAppeared = true
            }
        }
    }

    private func dismissMiniPlayer(slideOffset: CGSize? = nil) {
        guard !isDismissing else { return }
        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
        withAnimation(reduceMotion ? nil : Self.motionSpring) {
            isDismissing = true
            if let slideOffset {
                dragOffset = slideOffset
            }
        }
        dismissTask?.cancel()
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            player.stop()
            dragOffset = .zero
            isDismissing = false
        }
    }

    private func stashedTab(edge: StashEdge) -> some View {
        Button {
            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
            withAnimation(reduceMotion ? nil : Self.motionSpring) {
                stashedEdge = nil
            }
        } label: {
            VStack(spacing: 5) {
                Circle()
                    .fill(player.isPlaying ? Color.red : Color.secondary)
                    .frame(width: 6, height: 6)
                Image(systemName: edge == .left ? "chevron.right" : "chevron.left")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 30, height: 62)
            .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.20), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: 4)
        }
        .buttonStyle(MiniPlayerPressStyle())
        .accessibilityLabel("Reopen mini player")
    }

    private func anchorPoint(in size: CGSize, safeTop: CGFloat, safeBottom: CGFloat) -> CGPoint {
        let edgePadding: CGFloat = 12
        let topOffset: CGFloat = max(safeTop, 12) + 56
        // Clear the pinned floating tab bar cleanly without overlapping it.
        let bottomOffset: CGFloat = max(safeBottom, 16) + 78

        let leftX = edgePadding + cardWidth / 2
        let rightX = size.width - edgePadding - cardWidth / 2
        let topY = topOffset + cardHeight / 2
        let bottomY = size.height - bottomOffset - cardHeight / 2

        switch corner {
        case .topLeft: return CGPoint(x: leftX, y: topY)
        case .topRight: return CGPoint(x: rightX, y: topY)
        case .bottomLeft: return CGPoint(x: leftX, y: bottomY)
        case .bottomRight: return CGPoint(x: rightX, y: bottomY)
        }
    }

    private var miniCard: some View {
        ZStack {
            // Live video layer for video playback; album art backdrop for audio mode.
            if player.isAudioMode {
                ZStack {
                    AsyncThumbView(
                        url: player.currentVideo?.highResThumbnailURL,
                        contentMode: .fill,
                        cornerRadius: 0,
                        maxPixelSize: 480
                    )
                    .frame(width: cardWidth, height: cardHeight)
                    .clipped()

                    Color.black.opacity(0.32)

                    if let title = player.currentVideo?.title, !title.isEmpty {
                        VStack {
                            Spacer()
                            Text(title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.black.opacity(0.45))
                        }
                    }
                }
                .transition(.opacity)
            } else {
                VideoSurfaceView(
                    player: player.player,
                    togglePiPTrigger: .constant(false),
                    videoGravity: .resizeAspectFill,
                    autoPiPEnabled: store.settings.autoPiPEnabled && player.isPlaying,
                    onRestoreFromPiP: {
                        player.isVideoSheetPresented = true
                    }
                )
                .frame(width: cardWidth, height: cardHeight)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Center circular translucent play/pause button
            Button {
                GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.48), in: Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.22), lineWidth: 0.75)
                    )
            }
            .buttonStyle(MiniPlayerPressStyle())
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            // Top-right circular close button
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismissMiniPlayer()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.black.opacity(0.62), in: Circle())
                    }
                    .buttonStyle(MiniPlayerPressStyle())
                    .padding(6)
                    .accessibilityLabel("Close mini player")
                }
                Spacer()
            }

            // Thin red progress bar flush at the bottom edge
            VStack {
                Spacer()
                GeometryReader { pGeo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.28))
                        Rectangle()
                            .fill(Color.red)
                            .frame(width: max(0, pGeo.size.width * progress))
                    }
                }
                .frame(height: 2.5)
            }
            .allowsHitTesting(false)
        }
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            guard !isDismissing else { return }
            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
            if player.isAudioMode {
                player.isMusicSheetPresented = true
            } else {
                player.isVideoSheetPresented = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mini player: \(player.currentVideo?.title ?? "")")
    }
}

private struct MiniPlayerPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.90 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}
