import SwiftUI
import AVKit
import UIKit

struct VideoPlayerView: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss

    private enum InlinePanel {
        case none, comments, description
    }

    @State private var togglePiP: Bool = false
    @State private var inlinePanel: InlinePanel = .none
    @State private var commentSortNewest: Bool = false
    @State private var showQualityPicker: Bool = false
    @State private var showSummary: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var scrubValue: Double = 0
    @State private var scrubStartBound: Double = 0
    @State private var scrubEndBound: Double = 0
    @State private var fillMode: Bool = false

    // Phase 3 overlay controls & gestures
    @State private var controlsVisible: Bool = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var seekFeedback: String?
    @State private var seekFeedbackTask: Task<Void, Never>?
    @State private var isHolding2x: Bool = false
    @State private var hold2xTask: Task<Void, Never>?
    @State private var speedBeforeHold: Double = 1.0
    @State private var isFullscreen: Bool = false
    @State private var dragOffsetY: CGFloat = 0
    @State private var inlinePanelDragOffset: CGFloat = 0
    @State private var didCrossDismissThreshold: Bool = false
    @State private var isScreenLocked: Bool = false
    @State private var showUnlockChip: Bool = false
    @State private var channelSheetInfo: ChannelInfo? = nil
    @State private var aiChapters: [ChapterItem] = []
    @State private var aiChaptersVideoID: String = ""
    @State private var isGeneratingChapters: Bool = false

    private var video: VideoItem? { player.currentVideo }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height
                let showFull = isFullscreen || isLandscape
                let clampedDrag = showFull ? 0 : max(0, dragOffsetY)
                let dismissProgress = showFull ? 0 : min(1, clampedDrag / max(1, geo.size.height * 0.45))

                VStack(spacing: 0) {
                    videoViewport(isFull: showFull, containerSize: geo.size)

                    if let resumeSecs = player.resumePromptSeconds, !showFull {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("Resume from \(GlowFormat.duration(resumeSecs))?")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Spacer()
                            Button("Resume") {
                                player.acceptResumePrompt()
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.white, in: Capsule())
                            .buttonStyle(.plain)

                            Button {
                                player.dismissResumePrompt()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss resume prompt")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.88))
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    if !showFull {
                        if inlinePanel == .comments {
                            inlineCommentsPanel
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if inlinePanel == .description {
                            inlineDescriptionPanel
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    if let video {
                                        // Exact YouTube order: title → views & date → channel row → action pills → comments preview → Up Next
                                        titleAndMeta(video)
                                        channelRow(video)
                                        actionBar(video)

                                        if let toast = player.activeSponsorToast {
                                            Text(toast)
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(Color(.secondarySystemBackground), in: Capsule())
                                        }

                                        if !activeChapters.isEmpty || player.currentVideo != nil {
                                            chaptersStrip
                                        }

                                        commentsPreviewCard

                                        if !player.relatedVideos.isEmpty {
                                            relatedSection
                                        }
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.top, 12)
                                .padding(.bottom, 32)
                            }
                            .glowProgressiveEdgeBlur(.top, enabled: store.settings.progressiveBlurEnabled)
                        }
                    }
                }
                .background(showFull ? Color.black : Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: showFull ? 0 : dismissProgress * 28, style: .continuous))
                .scaleEffect(showFull ? 1 : (1 - dismissProgress * 0.08))
                .offset(y: clampedDrag)
                .shadow(color: Color.black.opacity(dismissProgress > 0.01 ? 0.35 : 0), radius: 20, y: 8)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .local)
                        .onChanged { value in
                            guard !showFull, !isScreenLocked, !isScrubbing,
                                  value.startLocation.x < 32,
                                  value.translation.width > 8,
                                  abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                            let progressOffset = max(0, value.translation.width * 0.72)
                            dragOffsetY = progressOffset
                            let crossed = value.translation.width > 72
                            if crossed != didCrossDismissThreshold {
                                didCrossDismissThreshold = crossed
                                GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            }
                        }
                        .onEnded { value in
                            guard !showFull, !isScreenLocked, !isScrubbing,
                                  value.startLocation.x < 32,
                                  abs(value.translation.width) > abs(value.translation.height) else { return }
                            didCrossDismissThreshold = false
                            if value.translation.width > 72 || value.predictedEndTranslation.width > 140 {
                                GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                if inlinePanel != .none {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                                        inlinePanel = .none
                                        dragOffsetY = 0
                                        inlinePanelDragOffset = 0
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.22, dampingFraction: 0.92)) {
                                        dragOffsetY = geo.size.height * 0.55
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                        dismiss()
                                        dragOffsetY = 0
                                    }
                                }
                            } else if dragOffsetY > 0 {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                                    dragOffsetY = 0
                                }
                            }
                        }
                )
                .animation(.spring(response: 0.24, dampingFraction: 0.90), value: inlinePanel)
                .onChange(of: inlinePanel) { _, _ in
                    inlinePanelDragOffset = 0
                }
                .statusBarHidden(showFull)
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showQualityPicker) {
                VideoSettingsSheet(
                    fillMode: $fillMode,
                    isScreenLocked: $isScreenLocked
                )
                .environmentObject(player)
                .environmentObject(store)
                .presentationDetents([.height(352), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color(.secondarySystemBackground))
            }
            .sheet(isPresented: $showSummary) {
                if let video {
                    VideoSummarySheet(
                        video: video,
                        descriptionText: player.currentResolution?.descriptionText ?? video.descriptionSnippet,
                        chapters: activeChapters,
                        topComments: Array(player.comments.prefix(8)),
                        onChaptersGenerated: { generated in
                            if player.currentVideo?.id == video.id {
                                aiChapters = generated
                                aiChaptersVideoID = video.id
                            }
                        }
                    )
                    .id(video.id)
                    .environmentObject(player)
                    .environmentObject(store)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Color(.systemBackground))
                    .presentationCornerRadius(16)
                }
            }
            .sheet(item: $channelSheetInfo) { info in
                NavigationStack {
                    ChannelView(channelId: info.id, fallbackName: info.name)
                        .environmentObject(store)
                        .environmentObject(player)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { channelSheetInfo = nil }
                            }
                        }
                }
                .presentationDragIndicator(.visible)
                .presentationBackground(Color(.systemBackground))
            }
            .onChange(of: player.currentVideo?.id) { _, newID in
                if aiChaptersVideoID != newID {
                    aiChapters = []
                    aiChaptersVideoID = newID ?? ""
                    isGeneratingChapters = false
                    inlinePanel = .none
                }
            }
            .onAppear {
                scheduleAutoHide()
                Task { await player.loadCommentsIfNeeded() }
            }
            .screenGlow(active: isGeneratingChapters)
            .onDisappear {
                hideControlsTask?.cancel()
                seekFeedbackTask?.cancel()
                if isFullscreen {
                    setOrientation(.portrait)
                }
            }
            .onChange(of: player.isPlaying) { _, playing in
                if playing {
                    scheduleAutoHide()
                } else {
                    hideControlsTask?.cancel()
                    withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
                }
            }
        }
    }

    // MARK: - Video Viewport with Overlay Controls, Gestures & Thin Red Timeline

    private func videoViewport(isFull: Bool, containerSize: CGSize) -> some View {
        let content = ZStack {
            Color.black

            if player.isUsingWebFallback, let fallbackVideo = player.currentVideo {
                WebFallbackPlayerView(videoId: fallbackVideo.id)
                    .id(fallbackVideo.id)

                // Keep a minimal minimize button in the top-left corner for exiting the web player smoothly.
                Button {
                    if isFullscreen {
                        setOrientation(.portrait)
                        withAnimation(.easeOut(duration: 0.2)) { isFullscreen = false }
                    } else {
                        player.isVideoSheetPresented = false
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.62), in: Circle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 10)
                .padding(.leading, 10)
            } else {
                // Single kept-alive AVPlayerLayer surface
                VideoSurfaceView(
                    player: player.player,
                    togglePiPTrigger: $togglePiP,
                    videoGravity: fillMode ? .resizeAspectFill : .resizeAspect,
                    autoPiPEnabled: store.settings.autoPiPEnabled && player.isPlaying && !player.isAudioMode,
                    backgroundAudioEnabled: store.settings.backgroundAudioEnabled,
                    onRestoreFromPiP: {
                        player.isVideoSheetPresented = true
                    },
                    onPiPStateChange: { active in
                        player.setPiPActive(active)
                    }
                )
            }

            // Split gesture layer: single tap toggles controls, double tap seeks -10/+10, hold plays 2x
            if !player.isUsingWebFallback {
            HStack(spacing: 0) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if !player.isLiveStream || player.hasLiveDVR {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.skipBy(-10)
                            showSeekFeedback("-10s")
                        }
                    }
                    .onTapGesture(count: 1) {
                        toggleControls()
                    }
                    .onLongPressGesture(
                        minimumDuration: 3.0,
                        maximumDistance: 40,
                        pressing: { handleHold2x(pressing: $0) },
                        perform: {}
                    )

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if !player.isLiveStream || (player.hasLiveDVR && !player.isAtLiveEdge) {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.skipBy(10)
                            showSeekFeedback("+10s")
                        }
                    }
                    .onTapGesture(count: 1) {
                        toggleControls()
                    }
                    .onLongPressGesture(
                        minimumDuration: 3.0,
                        maximumDistance: 40,
                        pressing: { handleHold2x(pressing: $0) },
                        perform: {}
                    )
            }
            }

            // Hold-for-2x badge
            if isHolding2x {
                HStack(spacing: 5) {
                    Text("2x")
                        .font(.caption.weight(.bold))
                    Image(systemName: "forward.fill")
                        .font(.caption2)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.68), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, isFull ? 20 : 12)
                .allowsHitTesting(false)
            }

            // Double-tap seek feedback
            if let seekFeedback {
                Text(seekFeedback)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .allowsHitTesting(false)
            }

            // Loading / Error states
            if player.isLoading {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                    .allowsHitTesting(false)
            } else if let error = player.errorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundStyle(.yellow)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    if player.canUseWebFallback {
                        Button("Play in Web Player") {
                            player.openWebFallback()
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.white, in: Capsule())
                        .buttonStyle(.plain)
                    }
                }
            }

            // Auto-hiding overlay controls
            if player.isUsingWebFallback {
                EmptyView()
            } else if isScreenLocked {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showUnlockChip.toggle()
                        }
                    }
                if showUnlockChip {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            isScreenLocked = false
                            showUnlockChip = false
                            controlsVisible = true
                        }
                        scheduleAutoHide()
                    } label: {
                        Label("Tap to unlock", systemImage: "lock.open.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Color.black.opacity(0.75), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if controlsVisible {
                overlayControls(isFull: isFull)
                    .transition(.opacity)
            }

            // SponsorBlock manual skip button (when category action = Skip Button)
            if let skipSeg = player.activeSkipButtonSegment {
                Button {
                    player.seek(to: skipSeg.endSeconds + 0.1)
                    player.activeSkipButtonSegment = nil
                } label: {
                    Label("Skip \(skipSeg.label)", systemImage: "forward.end.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .glowGlassProminentButtonStyle()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 12)
                .padding(.bottom, 34)
            }

            // Thin red timeline with SponsorBlock colors & chapter breaks pinned to bottom edge
            thinRedTimeline
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .gesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    guard !isFull, !isScreenLocked, !isScrubbing else { return }
                    let isEdgeBack = value.startLocation.x < 34 && value.translation.width > 0 && abs(value.translation.width) > abs(value.translation.height)
                    let isSwipeDown = value.translation.height > 0 && abs(value.translation.height) > abs(value.translation.width)
                    if isSwipeDown || isEdgeBack {
                        let offset = max(0, isSwipeDown ? value.translation.height : value.translation.width * 0.68)
                        dragOffsetY = offset
                        let crossed = offset > 70
                        if crossed != didCrossDismissThreshold {
                            didCrossDismissThreshold = crossed
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        }
                    }
                }
                .onEnded { value in
                    guard !isFull, !isScreenLocked, !isScrubbing else { return }
                    didCrossDismissThreshold = false
                    let edgeBackDone = value.startLocation.x < 34 && (value.translation.width > 70 || value.predictedEndTranslation.width > 140)
                    let swipeDownDone = value.translation.height > 70 || value.predictedEndTranslation.height > 150
                    if swipeDownDone || edgeBackDone {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.92)) {
                            dragOffsetY = containerSize.height * 0.55
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                            dismiss()
                            dragOffsetY = 0
                        }
                    } else {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                            dragOffsetY = 0
                        }
                    }
                }
        )

        if isFull {
            return AnyView(content.frame(width: containerSize.width, height: containerSize.height))
        } else {
            return AnyView(content.aspectRatio(16.0 / 9.0, contentMode: .fit))
        }
    }

    private func minimizeToNativePiP() {
        if AVPictureInPictureController.isPictureInPictureSupported() && player.isPlaying {
            togglePiP = true
            // Give UIKit a beat to trigger AVPictureInPictureController before dismissing the fullScreenCover.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                dismiss()
            }
        } else {
            dismiss()
        }
    }

    private func overlayControls(isFull: Bool) -> some View {
        ZStack {
            Color.black.opacity(0.32)
                .allowsHitTesting(false)

            VStack {
                // Top bar: minimize, AirPlay, PiP, quality/settings
                HStack(spacing: 14) {
                    Button {
                        if isFull {
                            isFullscreen = false
                            setOrientation(.portrait)
                        } else {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("Minimize player")

                    Spacer()

                    AirPlayButton(tintColor: .white)
                        .frame(width: 28, height: 28)

                    Button {
                        togglePiP = true
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("Picture in Picture")

                    Button {
                        showQualityPicker = true
                        hideControlsTask?.cancel()
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("Quality and playback settings")
                }
                .padding(.horizontal, 12)
                .padding(.top, isFull ? 16 : 8)

                Spacer()

                // Center transport controls
                HStack(spacing: 38) {
                    let canRewind = !player.isLiveStream || player.hasLiveDVR
                    let canForward = !player.isLiveStream || (player.hasLiveDVR && !player.isAtLiveEdge)

                    Button {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        player.skipBy(-10)
                        showSeekFeedback("-10s")
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                    .disabled(!canRewind)
                    .opacity(canRewind ? 1.0 : 0.35)

                    Button {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        player.togglePlayPause()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 58, height: 58)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }

                    Button {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        player.skipBy(10)
                        showSeekFeedback("+10s")
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                    .disabled(!canForward)
                    .opacity(canForward ? 1.0 : 0.35)
                }

                Spacer()

                // Bottom row: time / LIVE badge + quality badge + fullscreen toggle
                HStack(spacing: 8) {
                    if player.isLiveStream {
                        Button {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            player.seekToLiveEdge()
                            scheduleAutoHide()
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(player.isAtLiveEdge ? Color.red : Color.secondary)
                                    .frame(width: 7, height: 7)
                                Text(player.isAtLiveEdge ? "LIVE" : "GO LIVE")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.5), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        let displayedLiveTime = isScrubbing ? scrubValue : player.currentTime
                        if isScrubbing || !player.isAtLiveEdge {
                            Text("-\(GlowFormat.duration(max(0, player.seekableEnd - displayedLiveTime)))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.9))
                        }

                        if player.hasLiveDVR && (displayedLiveTime - player.seekableStart) > 15 {
                            Button {
                                GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                                player.seekToLiveStart()
                                scheduleAutoHide()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "backward.end.fill")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("Start")
                                        .font(.caption2.weight(.bold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.5), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Jump to start of live DVR")
                        }
                    } else {
                        Text("\(GlowFormat.duration(isScrubbing ? scrubValue : player.currentTime)) / \(GlowFormat.duration(player.duration))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }

                    Spacer()

                    Button {
                        showQualityPicker = true
                        hideControlsTask?.cancel()
                    } label: {
                        Text(player.currentQualityBadge)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.5), in: Capsule())
                    }

                    Button {
                        isFullscreen.toggle()
                        setOrientation(isFullscreen ? .landscapeRight : .portrait)
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel(isFull ? "Exit fullscreen" : "Enter fullscreen")
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
    }

    private var thinRedTimeline: some View {
        let isLiveDVR = player.isLiveStream && player.hasLiveDVR
        let startBound = isScrubbing ? scrubStartBound : (isLiveDVR ? player.seekableStart : 0.0)
        let endBound = isScrubbing ? scrubEndBound : (isLiveDVR ? player.seekableEnd : player.duration)
        let total = max(1.0, endBound - startBound)
        let rawCurrent = isScrubbing ? scrubValue : player.currentTime
        let progress: Double = {
            if player.isLiveStream && !isLiveDVR {
                return 1.0
            }
            if isLiveDVR && player.isAtLiveEdge && !isScrubbing && total > 20 {
                return 1.0
            }
            return max(0.0, min(1.0, (rawCurrent - startBound) / total))
        }()
        let showThumb = (!player.isLiveStream || isLiveDVR) && (controlsVisible || isScrubbing)

        return GeometryReader { geo in
            let width = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                // Track
                Rectangle()
                    .fill(Color.white.opacity(0.32))
                    .frame(height: isScrubbing ? 5 : 3)

                // Red progress bar
                Rectangle()
                    .fill(Color.red)
                    .frame(width: width * progress, height: isScrubbing ? 5 : 3)

                // SponsorBlock segments (non-live only)
                if !player.isLiveStream && !player.sponsorSegments.isEmpty && player.duration > 0 {
                    ForEach(player.sponsorSegments) { seg in
                        let startFrac = max(0, min(1, seg.startSeconds / total))
                        let endFrac = max(startFrac, min(1, seg.endSeconds / total))
                        Rectangle()
                            .fill(GlowPalette.sponsorColor(for: seg.category))
                            .frame(width: max(3, width * (endFrac - startFrac)), height: isScrubbing ? 5 : 3)
                            .offset(x: width * startFrac)
                    }
                }

                // Chapter break ticks
                if !player.isLiveStream && !player.chapters.isEmpty && player.duration > 0 {
                    ForEach(player.chapters) { chapter in
                        if chapter.startSeconds > 1 {
                            let frac = max(0, min(1, chapter.startSeconds / total))
                            Rectangle()
                                .fill(Color.black.opacity(0.85))
                                .frame(width: 2, height: isScrubbing ? 7 : 5)
                                .offset(x: width * frac)
                        }
                    }
                }

                // Scrub thumb
                Circle()
                    .fill(Color.red)
                    .frame(width: showThumb ? 13 : 0, height: showThumb ? 13 : 0)
                    .offset(x: max(0, min(width - 13, (width * progress) - 6.5)))
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isScrubbing {
                            scrubStartBound = isLiveDVR ? player.seekableStart : 0.0
                            scrubEndBound = isLiveDVR ? player.seekableEnd : player.duration
                            isScrubbing = true
                            controlsVisible = true
                            hideControlsTask?.cancel()
                        }
                        let activeTotal = max(1.0, scrubEndBound - scrubStartBound)
                        let frac = max(0, min(1, value.location.x / width))
                        scrubValue = scrubStartBound + (frac * activeTotal)
                    }
                    .onEnded { value in
                        let activeStart = scrubStartBound
                        let activeTotal = max(1.0, scrubEndBound - scrubStartBound)
                        let frac = max(0, min(1, value.location.x / width))
                        let target = activeStart + (frac * activeTotal)
                        if isLiveDVR && frac >= 0.985 {
                            player.seekToLiveEdge()
                        } else if isLiveDVR && frac <= 0.015 {
                            player.seekToLiveStart()
                        } else {
                            player.seek(to: target)
                        }
                        isScrubbing = false
                        scheduleAutoHide()
                    }
            )
        }
        .frame(height: 28)
        .allowsHitTesting(!isScreenLocked && (!player.isLiveStream || isLiveDVR))
        .accessibilityElement()
        .accessibilityLabel(isLiveDVR ? "Live replay" : "Playback position")
        .accessibilityValue(isLiveDVR ? "\(GlowFormat.duration(max(0, player.seekableEnd - rawCurrent))) behind live" : GlowFormat.duration(rawCurrent))
        .accessibilityAdjustableAction { direction in
            guard !isScreenLocked else { return }
            player.seek(to: rawCurrent + (direction == .increment ? 10 : -10))
        }
    }

    // MARK: - Below-Video Sections (YouTube order)

    private func titleAndMeta(_ video: VideoItem) -> some View {
        Button {
            inlinePanel = .description
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(video.title)
                    .font(GlowFont.playerTitle)
                    .tracking(-0.25)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    if let votes = player.voteCounts {
                        Text("\(GlowFormat.compactCount(votes.viewCount)) views")
                    } else if !video.viewCountText.isEmpty {
                        Text(video.viewCountText)
                    }
                    if !video.publishedText.isEmpty {
                        Text("• \(video.publishedText)")
                    }
                    Text("...more")
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    if store.isIncognito {
                        HStack(spacing: 3) {
                            Image(systemName: "eyeglasses")
                                .font(.system(size: 9, weight: .bold))
                            Text("Incognito")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func channelRow(_ video: VideoItem) -> some View {
        let resolvedName = store.resolvedChannelName(channelId: video.channelId, current: video.channelName)
        let resolvedAvatar = store.resolvedChannelAvatar(channelId: video.channelId, current: video.channelAvatarURL)
        return HStack(spacing: 10) {
            Button {
                guard !video.channelId.isEmpty else { return }
                GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                channelSheetInfo = ChannelInfo(
                    id: video.channelId,
                    name: resolvedName,
                    handle: "",
                    avatarURL: resolvedAvatar,
                    bannerURL: "",
                    subscriberCountText: "",
                    descriptionText: ""
                )
            } label: {
                HStack(spacing: 10) {
                    ChannelAvatarView(
                        channelId: video.channelId,
                        channelName: resolvedName,
                        avatarURL: resolvedAvatar,
                        size: 36
                    )

                    Text(resolvedName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(video.channelId.isEmpty)

            Spacer()

            if !video.channelId.isEmpty {
                let subscribed = store.isSubscribed(video.channelId)
                Button {
                    store.toggleSubscription(
                        ChannelInfo(
                            id: video.channelId,
                            name: resolvedName,
                            handle: "",
                            avatarURL: resolvedAvatar,
                            bannerURL: "",
                            subscriberCountText: "",
                            descriptionText: ""
                        )
                    )
                } label: {
                    Text(subscribed ? "Subscribed" : "Subscribe")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(subscribed ? Color.primary : Color(.systemBackground))
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .background(subscribed ? Color(.secondarySystemBackground) : Color.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func actionBar(_ video: VideoItem) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    store.toggleFavorite(video)
                    neuro.recordLike(video: video)
                } label: {
                    Label(
                        player.voteCounts.map { GlowFormat.compactCount($0.likes) } ?? (store.isFavorite(video.id) ? "Liked" : "Like"),
                        systemImage: store.isFavorite(video.id) ? "hand.thumbsup.fill" : "hand.thumbsup"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)

                if let votes = player.voteCounts, store.settings.returnYouTubeDislikeEnabled {
                    Label(GlowFormat.compactCount(votes.dislikes), systemImage: "hand.thumbsdown")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }

                Button {
                    showSummary = true
                    Task { await player.loadCommentsIfNeeded() }
                } label: {
                    Label("Summarize", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)

                if player.availableAudioTracks.count > 1 {
                    Menu {
                        ForEach(player.availableAudioTracks) { track in
                            Button {
                                player.selectAudioTrack(id: track.id)
                            } label: {
                                HStack {
                                    Text(track.displayName)
                                    if track.isSelected {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(player.activeAudioTrackName, systemImage: "waveform")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    player.isVideoSheetPresented = false
                    player.isAudioMode = true
                    player.isMusicSheetPresented = true
                    Task { await player.fetchLyricsForCurrent() }
                } label: {
                    Label("Listen", systemImage: "headphones")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Task { await downloads.download(video: video, audioOnly: false) }
                } label: {
                    Label(
                        downloads.activeDownloads.contains(video.id) ? "Saving…" : (store.download(for: video.id) != nil ? "Saved" : "Save"),
                        systemImage: store.download(for: video.id) != nil ? "checkmark.circle.fill" : "arrow.down.circle"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var commentsPreviewCard: some View {
        Button {
            inlinePanel = .comments
            Task { await player.loadCommentsIfNeeded() }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Comments")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                    if !player.comments.isEmpty {
                        Text("\(player.comments.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if let first = player.comments.first {
                    Text("\(first.author): \(first.text)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                } else if player.isLoadingComments {
                    Text("Loading top comment…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Tap to read comments")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var activeChapters: [ChapterItem] {
        if !player.chapters.isEmpty {
            return player.chapters
        }
        if let id = player.currentVideo?.id, id == aiChaptersVideoID {
            return aiChapters
        }
        return []
    }

    private var chaptersStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(player.chapters.isEmpty && !activeChapters.isEmpty ? "AI Chapters" : "Chapters")
                    .font(.subheadline.bold())
                Spacer()
                if player.chapters.isEmpty, let video {
                    Button {
                        generateAIChapters(for: video)
                    } label: {
                        HStack(spacing: 4) {
                            if isGeneratingChapters {
                                ProgressView()
                                    .scaleEffect(0.7)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.caption2.weight(.bold))
                            }
                            Text(activeChapters.isEmpty ? "Create AI Chapters" : "Regenerate")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isGeneratingChapters)
                    .intelligenceGlow(active: isGeneratingChapters)
                }
            }

            if !activeChapters.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(activeChapters) { chapter in
                            Button {
                                player.seek(to: chapter.startSeconds)
                                if !player.isPlaying {
                                    player.player.play()
                                    player.isPlaying = true
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chapter.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(GlowFormat.duration(chapter.startSeconds))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.blue)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func generateAIChapters(for video: VideoItem) {
        guard !isGeneratingChapters else { return }
        isGeneratingChapters = true
        let targetID = video.id
        let desc = player.currentResolution?.descriptionText ?? video.descriptionSnippet
        let lang = store.settings.languageCode
        let aiEnabled = store.settings.appleAIEnabled

        Task {
            let generated = await VideoSummarizerService.shared.generateChapters(
                video: video,
                description: desc,
                appleAIEnabled: aiEnabled,
                preferredLanguage: lang
            )
            await MainActor.run {
                isGeneratingChapters = false
                if player.currentVideo?.id == targetID && !generated.isEmpty {
                    aiChapters = generated
                    aiChaptersVideoID = targetID
                }
            }
        }
    }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Up Next")
                .font(.subheadline.bold())
            ForEach(player.relatedVideos.prefix(20)) { rel in
                CompactVideoRow(video: rel)
            }
        }
    }

    // MARK: - Inline YouTube-Style Description & Comments Panels (video stays visible above!)

    private var inlineDescriptionPanel: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 38, height: 4)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                HStack(alignment: .top, spacing: 10) {
                    if let video {
                        Text(video.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("Description")
                            .font(.headline.weight(.bold))
                        Spacer()
                    }

                    Button {
                        inlinePanel = .none
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close description")
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 10)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        let dy = value.translation.height
                        inlinePanelDragOffset = dy >= 0 ? dy : dy * 0.14
                    }
                    .onEnded { value in
                        if value.translation.height > 65 || value.predictedEndTranslation.height > 140 {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                                inlinePanelDragOffset = 0
                                inlinePanel = .none
                            }
                        } else {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                inlinePanelDragOffset = 0
                            }
                        }
                    }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let video {
                        let resolvedName = store.resolvedChannelName(channelId: video.channelId, current: video.channelName)
                        let resolvedAvatar = store.resolvedChannelAvatar(channelId: video.channelId, current: video.channelAvatarURL)
                        Button {
                            guard !video.channelId.isEmpty else { return }
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            channelSheetInfo = ChannelInfo(
                                id: video.channelId,
                                name: resolvedName,
                                handle: "",
                                avatarURL: resolvedAvatar,
                                bannerURL: "",
                                subscriberCountText: "",
                                descriptionText: ""
                            )
                        } label: {
                            HStack(spacing: 10) {
                                ChannelAvatarView(
                                    channelId: video.channelId,
                                    channelName: resolvedName,
                                    avatarURL: resolvedAvatar,
                                    size: 32
                                )
                                Text(resolvedName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(video.channelId.isEmpty)

                        // 3-column YouTube stats row (Likes | Views | Age)
                        HStack(spacing: 0) {
                            statColumn(
                                value: player.voteCounts.map { GlowFormat.compactCount($0.likes) } ?? "—",
                                label: "Likes"
                            )
                            statColumn(
                                value: player.voteCounts.map { GlowFormat.compactCount($0.viewCount) } ?? {
                                    let stripped = video.viewCountText.replacingOccurrences(of: " views", with: "").trimmingCharacters(in: .whitespaces)
                                    return stripped.isEmpty ? "—" : stripped
                                }(),
                                label: "Views"
                            )
                            statColumn(
                                value: video.publishedText.isEmpty ? (video.durationSeconds > 0 ? GlowFormat.duration(video.durationSeconds) : "—") : video.publishedText.replacingOccurrences(of: " ago", with: ""),
                                label: video.publishedText.isEmpty ? "Length" : "Ago"
                            )
                        }
                        .padding(.vertical, 6)
                    }

                    // Solid rounded description card with clickable links & timestamps
                    RichVideoText(
                        text: player.currentResolution?.descriptionText ?? video?.descriptionSnippet ?? "No description available."
                    ) { seconds in
                        player.seek(to: seconds)
                        if !player.isPlaying {
                            player.player.play()
                            player.isPlaying = true
                        }
                        inlinePanel = .none
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // Solid Ask / Summarize pill matching YouTube's bottom row
                    Button {
                        showSummary = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.red)
                            Text("Summarize the video")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .offset(y: max(0, inlinePanelDragOffset))
    }

    private func statColumn(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var inlineCommentsPanel: some View {
        let displayedComments: [CommentItem] = commentSortNewest
            ? player.comments.sorted { $0.publishedText.localizedStandardCompare($1.publishedText) == .orderedAscending }
            : player.comments

        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 38, height: 4)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                HStack(spacing: 8) {
                    Text("Comments")
                        .font(.headline.weight(.bold))
                    if !player.comments.isEmpty {
                        Text("\(player.comments.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        inlinePanel = .none
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close comments")
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        let dy = value.translation.height
                        inlinePanelDragOffset = dy >= 0 ? dy : dy * 0.14
                    }
                    .onEnded { value in
                        if value.translation.height > 65 || value.predictedEndTranslation.height > 140 {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                                inlinePanelDragOffset = 0
                                inlinePanel = .none
                            }
                        } else {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                inlinePanelDragOffset = 0
                            }
                        }
                    }
            )

            // YouTube Top / Newest solid filter pills
            HStack(spacing: 8) {
                Button {
                    commentSortNewest = false
                } label: {
                    Text("Top")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(!commentSortNewest ? Color(.systemBackground) : Color.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(!commentSortNewest ? Color.primary : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    commentSortNewest = true
                } label: {
                    Text("Newest")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(commentSortNewest ? Color(.systemBackground) : Color.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(commentSortNewest ? Color.primary : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            Divider()

            Group {
                if player.isLoadingComments {
                    ProgressView("Loading comments…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if displayedComments.isEmpty {
                    ContentUnavailableView("No Comments", systemImage: "bubble.right")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(displayedComments) { comment in
                        HStack(alignment: .top, spacing: 12) {
                            ChannelAvatarView(
                                channelId: "",
                                channelName: comment.author,
                                avatarURL: comment.authorAvatarURL,
                                size: 32
                            )

                            VStack(alignment: .leading, spacing: 5) {
                                if comment.isPinned {
                                    Label("Pinned", systemImage: "pin.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 5) {
                                    Text(comment.author)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if !comment.publishedText.isEmpty {
                                        Text("• \(comment.publishedText)")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }

                                RichVideoText(text: comment.text) { seconds in
                                    player.seek(to: seconds)
                                    if !player.isPlaying {
                                        player.player.play()
                                        player.isPlaying = true
                                    }
                                    inlinePanel = .none
                                }

                                HStack(spacing: 16) {
                                    if !comment.likeCountText.isEmpty {
                                        Label(comment.likeCountText, systemImage: "hand.thumbsup")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if comment.replyCount > 0 {
                                        Label("\(comment.replyCount)", systemImage: "bubble.left")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if comment.isCreatorHearted {
                                        Image(systemName: "heart.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                    }
                                }
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 6)
                        .listRowBackground(Color(.systemBackground))
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Color(.systemBackground))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .offset(y: max(0, inlinePanelDragOffset))
    }

    // MARK: - Gesture & Control Helpers

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible {
            scheduleAutoHide()
        } else {
            hideControlsTask?.cancel()
        }
    }

    private func scheduleAutoHide() {
        hideControlsTask?.cancel()
        guard player.isPlaying else { return }
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, player.isPlaying, !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                controlsVisible = false
            }
        }
    }

    private func showSeekFeedback(_ text: String) {
        seekFeedbackTask?.cancel()
        seekFeedback = text
        seekFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 750_000_000)
            if !Task.isCancelled {
                seekFeedback = nil
            }
        }
    }

    private func handleHold2x(pressing: Bool) {
        if pressing {
            // Only enter 2x speed after a deliberate hold > 3.0 seconds; shorter presses are ignored.
            guard !isHolding2x, hold2xTask == nil else { return }
            hold2xTask = Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    speedBeforeHold = player.playbackSpeed
                    isHolding2x = true
                    player.setSpeed(2.0)
                }
            }
        } else {
            hold2xTask?.cancel()
            hold2xTask = nil
            if isHolding2x {
                isHolding2x = false
                player.setSpeed(speedBeforeHold)
            }
        }
    }

    private func setOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}

private struct VideoSummarySheet: View {
    let video: VideoItem
    let descriptionText: String
    let chapters: [ChapterItem]
    let topComments: [CommentItem]
    var onChaptersGenerated: (([ChapterItem]) -> Void)? = nil

    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore
    @Environment(\.dismiss) private var dismiss

    private static let quickActions: [(label: String, icon: String, prompt: String)] = [
        ("TL;DR", "bolt", "Give me a concise TL;DR summary of this video in 2-3 sentences."),
        ("Key moments", "clock", "List the key moments in this video with exact timestamps in [M:SS] format."),
        ("Takeaways", "checklist", "What are the main takeaways from this video? Include timestamps where relevant."),
        ("Explain simply", "lightbulb", "Explain the core topic of this video in simple, easy-to-understand terms."),
        ("Pros & cons", "arrow.left.arrow.right", "What are the pros and cons, trade-offs, or caveats discussed in this video?")
    ]

    @State private var result: VideoSummaryResult?
    @State private var messages: [SummaryChatMessage] = []
    @State private var isLoading = true
    @State private var question = ""
    @State private var isAsking = false
    @State private var isCreatingChapters = false

    var body: some View {
        VStack(spacing: 0) {
            // Solid opaque YouTube Ask-style header (no Liquid Glass)
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.14))
                        .frame(width: 30, height: 30)
                    Image(systemName: "sparkles")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.red)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("Ask")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                    Text(result.map { "\($0.engineName) • \($0.sourceNote)" } ?? "Reading full video context…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Color(.tertiarySystemBackground), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close chat")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemBackground))

            Divider()

            // One-tap AI quick-action chips
            if !isLoading && result != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                            createChaptersInChat()
                        } label: {
                            Label(isCreatingChapters ? "Creating…" : "AI Chapters", systemImage: "list.bullet.rectangle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color(.tertiarySystemBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isAsking || isCreatingChapters)

                        ForEach(Self.quickActions, id: \.label) { action in
                            Button {
                                GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                                submitQuestion(action.prompt)
                            } label: {
                                Label(action.label, systemImage: action.icon)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Color(.tertiarySystemBackground), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isAsking)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .background(Color(.secondarySystemBackground))

                Divider()
            }

            // Solid chat transcript
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if isLoading {
                            VStack(spacing: 12) {
                                ProgressView()
                                    .scaleEffect(1.1)
                                Text("Reading full transcript, chapters & description…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else {
                            // Video context card
                            HStack(spacing: 10) {
                                AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 8, maxPixelSize: 220)
                                    .frame(width: 72, height: 40)
                                    .clipped()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    if video.durationSeconds > 0 {
                                        Text(GlowFormat.duration(video.durationSeconds))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            ForEach(messages) { message in
                                chatBubble(message)
                                    .id(message.id)
                            }

                            if isAsking {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .scaleEffect(0.85)
                                    Text("Thinking…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .id("typing-indicator")
                            }
                        }
                    }
                    .padding(14)
                }
                .background(Color(.systemBackground))
                .onChange(of: messages.count) { _, _ in
                    if let last = messages.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isAsking) { _, asking in
                    if asking {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("typing-indicator", anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            // Suggested prompt chips + solid pinned chat input bar
            VStack(spacing: 8) {
                if let suggestions = result?.promptSuggestions, !suggestions.isEmpty, !isLoading {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(suggestions, id: \.self) { prompt in
                                Button {
                                    submitQuestion(prompt)
                                } label: {
                                    Text(prompt)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Color(.tertiarySystemBackground), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(isAsking)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }

                HStack(spacing: 10) {
                    TextField("Ask about this video…", text: $question, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .submitLabel(.send)
                        .onSubmit { submitQuestion() }
                        .intelligenceGlow(active: isLoading || isAsking || isCreatingChapters, radius: 20)
                        .keyboardControls()

                    Button {
                        submitQuestion()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(canSend ? Color(.systemBackground) : Color.secondary)
                            .frame(width: 36, height: 36)
                            .background(canSend ? Color.primary : Color(.tertiarySystemBackground), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel("Send message")
                }
                .padding(.horizontal, 14)
            }
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(Color(.secondarySystemBackground))
        }
        .background(Color(.systemBackground))
        .screenGlow(active: isLoading || isAsking || isCreatingChapters)
        .task(id: video.id) {
            result = nil
            messages = []
            question = ""
            isAsking = false
            isLoading = true
            let summary = await VideoSummarizerService.shared.summarize(
                video: video,
                description: descriptionText,
                chapters: chapters,
                topComments: topComments,
                appleAIEnabled: store.settings.appleAIEnabled,
                preferredLanguage: store.settings.languageCode
            )
            guard !Task.isCancelled else { return }
            result = summary

            var initialText = summary.summaryText
            if !summary.bulletPoints.isEmpty {
                initialText += "\n\n" + summary.bulletPoints.map { "• \($0)" }.joined(separator: "\n")
            }
            let chips = VideoSummarizerService.extractTimestamps(from: initialText)
            messages = [
                SummaryChatMessage(isUser: false, text: initialText, timestamps: chips)
            ]
            isLoading = false
        }
    }

    private func createChaptersInChat() {
        guard !isCreatingChapters else { return }
        isCreatingChapters = true
        messages.append(SummaryChatMessage(isUser: true, text: "Create chapters for this video", timestamps: []))

        Task {
            let generated = await VideoSummarizerService.shared.generateChapters(
                video: video,
                description: descriptionText,
                appleAIEnabled: store.settings.appleAIEnabled,
                preferredLanguage: store.settings.languageCode
            )
            isCreatingChapters = false
            guard !generated.isEmpty else {
                messages.append(SummaryChatMessage(isUser: false, text: "I couldn't generate chapters from this video's context yet.", timestamps: []))
                return
            }
            onChaptersGenerated?(generated)
            let formatted = generated.map { "• [\(GlowFormat.duration($0.startSeconds))] \($0.title)" }.joined(separator: "\n")
            let chips = generated.map { TimestampChip(label: GlowFormat.duration($0.startSeconds), seconds: $0.startSeconds) }
            messages.append(SummaryChatMessage(isUser: false, text: "Created \(generated.count) chapters:\n\n\(formatted)", timestamps: chips))
        }
    }

    private var canSend: Bool {
        !isLoading && !isAsking && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private func chatBubble(_ message: SummaryChatMessage) -> some View {
        HStack {
            if message.isUser { Spacer(minLength: 44) }

            VStack(alignment: .leading, spacing: 8) {
                if !message.isUser {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.red)
                        Text("Glow AI")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }

                TimestampedMessageText(
                    text: message.text,
                    isUser: message.isUser
                ) { seconds in
                    player.seek(to: seconds)
                    if !player.isPlaying {
                        player.player.play()
                        player.isPlaying = true
                    }
                }

                if !message.isUser && !message.timestamps.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(message.timestamps.prefix(10)) { chip in
                                Button {
                                    player.seek(to: chip.seconds)
                                    if !player.isPlaying {
                                        player.player.play()
                                        player.isPlaying = true
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 8))
                                        Text(chip.label)
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                    }
                                    .foregroundStyle(.blue)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.blue.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                message.isUser ? Color.primary : Color(.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )

            if !message.isUser { Spacer(minLength: 20) }
        }
    }

    private func submitQuestion(_ override: String? = nil) {
        let q = (override ?? question).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let ctx = result?.contextText, !isAsking else { return }
        if override == nil { question = "" }

        let historyTurns = messages.map { (isUser: $0.isUser, text: $0.text) }
        messages.append(SummaryChatMessage(isUser: true, text: q, timestamps: []))
        isAsking = true

        Task {
            let answer = await VideoSummarizerService.shared.ask(
                question: q,
                videoTitle: video.title,
                videoId: video.id,
                context: ctx,
                history: historyTurns,
                appleAIEnabled: store.settings.appleAIEnabled
            )
            let chips = VideoSummarizerService.extractTimestamps(from: answer)
            messages.append(SummaryChatMessage(isUser: false, text: answer, timestamps: chips))
            isAsking = false
        }
    }
}

/// Renders description and comment text with clickable web URLs AND clickable `[M:SS]` / `M:SS` timestamps.
private struct RichVideoText: View {
    let text: String
    let onSeek: (Double) -> Void

    var body: some View {
        Text(attributedText)
            .font(.subheadline)
            .lineSpacing(3)
            .foregroundStyle(.primary)
            .tint(.blue)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "glowseek",
                   let host = url.host,
                   let secs = Double(host) {
                    onSeek(secs)
                    return .handled
                }
                return .systemAction
            })
    }

    private var attributedText: AttributedString {
        var result = AttributedString(text)
        let nsText = text as NSString

        // 1) Detect clickable http/https/www URLs
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                guard let url = match.url,
                      let swiftRange = Range(match.range, in: text),
                      let attrRange = Range(swiftRange, in: result) else { continue }
                result[attrRange].link = url
                result[attrRange].foregroundColor = .blue
            }
        }

        // 2) Detect clickable timestamps (skip if already linked as a URL)
        let tsPattern = #"\b(\d{1,2}:\d{2}(?::\d{2})?)\b"#
        if let regex = try? NSRegularExpression(pattern: tsPattern) {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let label = nsText.substring(with: match.range(at: 1))
                let secs = GlowFormat.parseDuration(label)
                guard secs >= 0,
                      let swiftRange = Range(match.range, in: text),
                      let attrRange = Range(swiftRange, in: result),
                      result[attrRange].link == nil,
                      let url = URL(string: "glowseek://\(secs)") else { continue }
                result[attrRange].link = url
                result[attrRange].foregroundColor = .blue
                result[attrRange].font = .subheadline.weight(.semibold).monospacedDigit()
            }
        }
        return result
    }
}

/// Renders assistant text with inline clickable `[M:SS]` / `[H:MM:SS]` timestamp links
/// that seek the active AVPlayer directly.
private struct TimestampedMessageText: View {
    let text: String
    let isUser: Bool
    let onSeek: (Double) -> Void

    var body: some View {
        Text(attributedText)
            .font(.subheadline)
            .lineSpacing(3)
            .foregroundStyle(isUser ? Color(.systemBackground) : Color.primary)
            .tint(isUser ? Color(.systemBackground) : Color.blue)
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "glowseek",
                   let host = url.host,
                   let secs = Double(host) {
                    onSeek(secs)
                    return .handled
                }
                return .systemAction
            })
    }

    private var attributedText: AttributedString {
        var result = AttributedString(text)
        guard !isUser else { return result }
        let pattern = #"\[?(\d{1,2}:\d{2}(?::\d{2})?)\]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches.reversed() {
            let label = nsText.substring(with: match.range(at: 1))
            let secs = GlowFormat.parseDuration(label)
            guard secs >= 0,
                  let swiftRange = Range(match.range, in: text),
                  let attrRange = Range(swiftRange, in: result),
                  let url = URL(string: "glowseek://\(secs)") else { continue }
            result[attrRange].link = url
            result[attrRange].foregroundColor = .blue
            result[attrRange].font = .subheadline.weight(.semibold).monospacedDigit()
        }
        return result
    }
}

/// Clean YouTube-inspired in-video settings menu matching the compact 6-row design:
/// Quality • Playback speed • Captions • Audio Track • Lock screen • More
private struct VideoSettingsSheet: View {
    @Binding var fillMode: Bool
    @Binding var isScreenLocked: Bool

    @EnvironmentObject private var player: GlowPlayerManager
    @EnvironmentObject private var store: LocalStore
    @Environment(\.dismiss) private var dismiss

    private enum Subpage: String {
        case main, quality, speed, captions, audio, more
    }

    @State private var subpage: Subpage = .main

    private var qualityValueText: String {
        if player.activeQualityCap == .auto {
            if let size = player.player.currentItem?.presentationSize, size.width > 0, size.height > 0 {
                let h = Int(min(size.width, size.height))
                return "Auto (\(h)p)"
            }
            return "Auto"
        }
        return player.activeQualityCap.shortLabel
    }

    private var speedValueText: String {
        abs(player.playbackSpeed - 1.0) < 0.01 ? "Normal" : String(format: "%.2gx", player.playbackSpeed)
    }

    var body: some View {
        VStack(spacing: 0) {
            if subpage != .main {
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            subpage = .main
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")

                    Text(subpageTitle)
                        .font(.headline.weight(.bold))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }

            ScrollView {
                VStack(spacing: 2) {
                    switch subpage {
                    case .main:
                        mainRows
                    case .quality:
                        qualityRows
                    case .speed:
                        speedRows
                    case .captions:
                        captionRows
                    case .audio:
                        audioRows
                    case .more:
                        moreRows
                    }
                }
                .padding(.top, subpage == .main ? 14 : 4)
                .padding(.bottom, 20)
            }
        }
        .background(Color(.secondarySystemBackground))
        .animation(.easeOut(duration: 0.18), value: subpage)
    }

    private var subpageTitle: String {
        switch subpage {
        case .main: return ""
        case .quality: return "Quality"
        case .speed: return "Playback speed"
        case .captions: return "Captions"
        case .audio: return "Audio Track"
        case .more: return "More"
        }
    }

    // MARK: - Main 6-Row Menu

    @ViewBuilder
    private var mainRows: some View {
        menuRow(icon: "slider.horizontal.3", title: "Quality", value: qualityValueText, showChevron: true) {
            subpage = .quality
        }
        menuRow(icon: "speedometer", title: "Playback speed", value: speedValueText, showChevron: true) {
            subpage = .speed
        }
        menuRow(icon: "captions.bubble", title: "Captions", value: player.activeCaptionName, showChevron: true) {
            subpage = .captions
        }
        menuRow(icon: "person.wave.2", title: "Audio Track", value: player.activeAudioTrackName, showChevron: true) {
            subpage = .audio
        }
        menuRow(
            icon: isScreenLocked ? "lock.open" : "lock",
            title: isScreenLocked ? "Unlock screen" : "Lock screen",
            value: nil,
            showChevron: false
        ) {
            isScreenLocked.toggle()
            dismiss()
        }
        menuRow(icon: "gearshape", title: "More", value: nil, showChevron: true) {
            subpage = .more
        }
    }

    private func menuRow(
        icon: String,
        title: String,
        value: String?,
        showChevron: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 26, alignment: .center)

                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 10)

                if let value {
                    Text(value)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Subpages

    @ViewBuilder
    private var qualityRows: some View {
        ForEach(VideoQualityCap.allCases) { cap in
            checkRow(title: cap.displayName, selected: player.activeQualityCap == cap) {
                player.setQualityCap(cap)
                dismiss()
            }
        }
    }

    @ViewBuilder
    private var speedRows: some View {
        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { speed in
            let label = abs(speed - 1.0) < 0.01 ? "Normal" : String(format: "%.2gx", speed)
            checkRow(title: label, selected: abs(player.playbackSpeed - speed) < 0.01) {
                player.setSpeed(speed)
                dismiss()
            }
        }
    }

    @ViewBuilder
    private var captionRows: some View {
        checkRow(title: "Off", selected: player.activeCaptionName == "Off") {
            player.selectCaptionTrack(id: nil)
            dismiss()
        }
        if player.availableCaptionTracks.isEmpty {
            Text("No captions available for this stream.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 8)
        } else {
            ForEach(player.availableCaptionTracks) { track in
                checkRow(title: track.displayName, selected: track.isSelected) {
                    player.selectCaptionTrack(id: track.id)
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder
    private var audioRows: some View {
        if player.availableAudioTracks.isEmpty {
            checkRow(title: "Original (Default)", selected: true) {
                dismiss()
            }
        } else {
            ForEach(player.availableAudioTracks) { track in
                checkRow(
                    title: track.displayName,
                    subtitle: track.isOriginal ? "Original audio" : nil,
                    selected: track.isSelected
                ) {
                    player.selectAudioTrack(id: track.id)
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder
    private var moreRows: some View {
        Toggle(isOn: $fillMode) {
            Label("Fill Screen (Zoom Crop)", systemImage: "arrow.up.left.and.arrow.down.right")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)

        Toggle(isOn: $store.settings.autoPiPEnabled) {
            Label("Auto PiP on Exit", systemImage: "pip.enter")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .onChange(of: store.settings.autoPiPEnabled) { _, _ in
            store.save()
        }

        if let options = player.currentResolution?.videoOptions, !options.isEmpty {
            Divider().padding(.vertical, 6)
            Text("Direct Stream Sources")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 4)

            ForEach(options) { opt in
                checkRow(
                    title: opt.label,
                    subtitle: opt.clientName,
                    selected: player.selectedQuality?.id == opt.id
                ) {
                    player.switchQuality(opt, cap: .auto)
                    dismiss()
                }
            }
        }
    }

    private func checkRow(
        title: String,
        subtitle: String? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark" : "")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.red)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(selected ? .bold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
