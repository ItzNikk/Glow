import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import Combine
import SwiftUI
import Observation

@Observable
private final class PlaybackClock {
    var seconds: Double = 0
}

enum MusicAudioQuality: String, CaseIterable, Identifiable {
    case auto
    case high
    case standard
    case dataSaver

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .high: return "High"
        case .standard: return "Standard"
        case .dataSaver: return "Data Saver"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .high: return "High"
        case .standard: return "Std"
        case .dataSaver: return "Low"
        }
    }
}

struct AudioTrackChoice: Identifiable, Equatable {
    let id: String
    let displayName: String
    let isOriginal: Bool
    let isSelected: Bool
    let isHLS: Bool
}

struct CaptionTrackChoice: Identifiable, Equatable {
    let id: String
    let displayName: String
    let isSelected: Bool
}

@MainActor
final class GlowPlayerManager: ObservableObject {
    static let shared = GlowPlayerManager()

    @Published private(set) var player = AVPlayer()
    private let crossfade = MusicCrossfade()
    @Published private(set) var radioSuggestions: [VideoItem] = []
    @Published private(set) var stationFilters: [StationFilter] = []
    @Published private(set) var stationFilter: StationFilter?
    @Published private(set) var tuningStation = false
    private var radioTask: Task<Void, Never>?
    @Published var infiniteMusic = UserDefaults.standard.object(forKey: "music.infinite") as? Bool ?? LocalStore.shared.settings.autoplayEnabled {
        didSet {
            UserDefaults.standard.set(infiniteMusic, forKey: "music.infinite")
            radioAttempted = false
            if !infiniteMusic {
                if waitingForRadio && player.timeControlStatus == .paused { isPlaying = false }
                radioTask?.cancel()
                radioTask = nil
                waitingForRadio = false
                resetStation()
                crossfade.cancel()
            }
        }
    }
    @Published var crossfadeSeconds = (UserDefaults.standard.object(forKey: "music.crossfadeSeconds") as? Int) ?? 6 {
        didSet {
            crossfade.cancel()
            UserDefaults.standard.set(crossfadeSeconds, forKey: "music.crossfadeSeconds")
        }
    }
    @Published var musicAudioQuality: MusicAudioQuality = {
        if let raw = UserDefaults.standard.string(forKey: "music.audioQuality"),
           let parsed = MusicAudioQuality(rawValue: raw) {
            return parsed
        }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(musicAudioQuality.rawValue, forKey: "music.audioQuality")
        }
    }

    // MARK: - Published State

    @Published var currentVideo: VideoItem?
    @Published var currentResolution: StreamResolution?
    @Published var selectedQuality: StreamOption?
    @Published var activeQualityCap: VideoQualityCap = .auto
    @Published var isAudioMode: Bool = false
    @Published var isPlaying: Bool = false { didSet { if !isPlaying { crossfade.cancel() } } }
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var isUsingWebFallback: Bool = false
    @Published var canUseWebFallback: Bool = false

    private let clock = PlaybackClock()
    var currentTime: Double {
        get { clock.seconds }
        set { clock.seconds = newValue }
    }
    @Published var duration: Double = 0
    @Published var isLiveStream: Bool = false
    @Published var seekableStart: Double = 0
    @Published var seekableEnd: Double = 0
    @Published var isAtLiveEdge: Bool = true
    @Published var playbackSpeed: Double = 1.0 { didSet { crossfade.cancel() } }
    @Published var isMutedBySponsorBlock: Bool = false

    @Published var queue: [VideoItem] = [] { didSet { crossfade.cancelIfTargetDiffers(from: nextForCrossfade?.id) } }
    @Published var queueIndex: Int = -1 { didSet { crossfade.cancelIfTargetDiffers(from: nextForCrossfade?.id) } }
    @Published var shuffleEnabled: Bool = false { didSet { crossfade.cancel() } }
    @Published var repeatMode: RepeatMode = .off { didSet { crossfade.cancel() } }

    @Published var relatedVideos: [VideoItem] = []
    @Published var chapters: [ChapterItem] = []
    @Published var comments: [CommentItem] = []
    @Published var isLoadingComments: Bool = false
    @Published var sponsorSegments: [SponsorBlockSegment] = []
    @Published var activeSponsorToast: String?
    @Published var activeSkipButtonSegment: SponsorBlockSegment?
    @Published var voteCounts: VoteCounts?
    @Published var lyrics: LyricsResult?
    @Published var isLoadingLyrics: Bool = false
    @Published var availableAudioTracks: [AudioTrackChoice] = []
    @Published var activeAudioTrackName: String = "Original"
    @Published var availableCaptionTracks: [CaptionTrackChoice] = []
    @Published var activeCaptionName: String = "Off"

    // Navigation & gesture signals
    @Published var homeScrollTopTick: Int = 0
    @Published var homeRefreshTick: Int = 0
    @Published var returnFromShortsTick: Int = 0
    @Published var pendingDeepLinkRoute: AppRoute? = nil

    @Published var isVideoSheetPresented: Bool = false
    @Published var isMusicSheetPresented: Bool = false
    @Published var resumePromptSeconds: Double? = nil
    @Published var pendingShortID: String?
    @Published var pendingShortQueue: [VideoItem] = []
    @Published var pendingShortSourceFrame: CGRect? = nil
    @Published private(set) var shortOpenRequest = UUID()
    @Published var cachedHomeShorts: [VideoItem] = []

    @Published var sleepTimerRemaining: Int? = nil

    private var timeObserver: Any?
    private weak var completedItem: AVPlayerItem?
    private var endObserver: NSObjectProtocol?
    private var windowObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var resignActiveObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var wasPlayingBeforeBackground = false
    private var wasPlayingBeforeInterruption = false
    private(set) var isPiPActive = false
    private var activeSeekToken: UUID?
    private var activeSeekTarget: Double?
    private var hasUserSeekedInCurrentLive = false
    private var shouldSampleLiveEdgeOffset = true
    private var observedLiveEdgeOffset: Double = 6.0
    private var pendingJumpToLatestLiveAfterPlay = false
    private var pausedLiveJumpReferenceEnd: Double = 0
    private var pendingLiveJumpExpiryTask: Task<Void, Never>?
    private var skippedSegmentIDs: Set<String> = []
    private var commentsToken: String?
    private var lastSavedHistoryAt: Date = .distantPast
    private var sleepTimerTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var resumePromptTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var auxiliaryTask: Task<Void, Never>?
    private var currentLoadToken = UUID()
    private var startupWatch: Task<Void, Never>?
    private var streamRetryCount = 0
    private var triedStreamOptionIDs: Set<String> = []
    private var failedClientNames: Set<String> = []
    private var lastAudioSessionMode: AVAudioSession.Mode?
    private var neuroWatchVideoID: String?
    private var neuroWatchHighestTier: Int = 0
    private var hlsAudioOptionMap: [String: AVMediaSelectionOption] = [:]
    private var m4aAudioOptionMap: [String: StreamOption] = [:]
    private var audibleGroup: AVMediaSelectionGroup?
    private var hlsCaptionOptionMap: [String: AVMediaSelectionOption] = [:]
    private var legibleGroup: AVMediaSelectionGroup?

    private init() {
        player.automaticallyWaitsToMinimizeStalling = true
        configureBackgroundPlaybackPolicy(on: player)
        playbackSpeed = LocalStore.shared.settings.defaultPlaybackSpeed
        configureTimeObserver()
        observePlayerState(player)
        configureRemoteCommands()
        configureEndObserver()
        configureLifecycleAndAudioObservers()
    }

    // MARK: - Playback Entry Points

    func handleIncomingURL(_ url: URL) {
        guard let dest = YouTubeLinkParser.parse(url: url) else { return }
        openLinkDestination(dest)
    }

    @discardableResult
    func openYouTubeLink(_ raw: String) -> Bool {
        guard let dest = YouTubeLinkParser.parse(raw) else { return false }
        openLinkDestination(dest)
        return true
    }

    func openLinkDestination(_ destination: YouTubeLinkDestination) {
        switch destination {
        case .video(let id, let startSeconds, let isMusic):
            let stub = VideoItem(
                id: id,
                title: "Loading video…",
                channelName: "",
                channelId: "",
                channelAvatarURL: "",
                thumbnailURL: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg",
                durationSeconds: 0,
                durationText: "",
                viewCountText: "",
                viewCount: 0,
                publishedText: "",
                isShort: false,
                isLive: false,
                isMusic: isMusic
            )
            playVideo(stub, openPlayer: true, startFromBeginning: startSeconds != nil)
            if !isMusic, let startSeconds, startSeconds > 0 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if self.currentVideo?.id == id {
                        self.seek(to: startSeconds)
                    }
                }
            }
        case .short(let id):
            let stub = VideoItem(
                id: id,
                title: "Short",
                channelName: "",
                channelId: "",
                channelAvatarURL: "",
                thumbnailURL: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg",
                durationSeconds: 0,
                durationText: "",
                viewCountText: "",
                viewCount: 0,
                publishedText: "",
                isShort: true,
                isLive: false,
                isMusic: false
            )
            openShort(stub, inQueue: [stub])
        case .playlist(let id):
            pendingDeepLinkRoute = .playlist(id, "Playlist")
        case .channelId(let id):
            pendingDeepLinkRoute = .channel(id, "Channel")
        case .channelURL(let urlString, let displayName):
            Task { @MainActor in
                if let resolved = await InnerTubeService.shared.resolveChannelId(fromURL: urlString), !resolved.isEmpty {
                    self.pendingDeepLinkRoute = .channel(resolved, displayName)
                }
            }
        }
    }

    func playVideo(_ video: VideoItem, openPlayer: Bool = true, queue newQueue: [VideoItem]? = nil, startFromBeginning: Bool = false, forceVideoPlayer: Bool = false) {
        if video.isShort && !video.isMusic && openPlayer && !forceVideoPlayer {
            openShort(video, inQueue: newQueue ?? [video])
            return
        }
        if newQueue != nil || !video.isMusic || !queue.contains(where: { $0.id == video.id }) { resetStation() }
        if let newQueue {
            queue = newQueue
            queueIndex = newQueue.firstIndex(where: { $0.id == video.id }) ?? 0
        } else if !queue.contains(where: { $0.id == video.id }) {
            queue.append(video)
            queueIndex = queue.count - 1
        } else if let idx = queue.firstIndex(where: { $0.id == video.id }) {
            queueIndex = idx
        }

        isAudioMode = video.isMusic
        if openPlayer {
            if video.isMusic {
                isMusicSheetPresented = true
                isVideoSheetPresented = false
            } else {
                isVideoSheetPresented = true
                isMusicSheetPresented = false
            }
        }

        loadTask?.cancel()
        auxiliaryTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.loadAndStart(video: video, audioOnly: video.isMusic, startFromBeginning: startFromBeginning)
        }
    }

    func acceptResumePrompt() {
        guard let target = resumePromptSeconds else { return }
        dismissResumePrompt()
        seek(to: target)
        if !isPlaying {
            player.play()
            player.rate = Float(playbackSpeed)
            isPlaying = true
        }
        updateNowPlayingPlaybackState()
    }

    func dismissResumePrompt() {
        resumePromptTask?.cancel()
        resumePromptSeconds = nil
    }

    func saveProgressNow() {
        saveCurrentProgress()
    }

    private func resolveResumeBehavior(for videoId: String, isLive: Bool, startFromBeginning: Bool) -> Double {
        dismissResumePrompt()
        guard currentVideo?.isMusic != true, !isLive, !startFromBeginning else { return 0 }
        let saved = LocalStore.shared.resumePosition(for: videoId)
        guard saved >= 10 else { return 0 }

        switch LocalStore.shared.settings.resumePlaybackMode {
        case .auto:
            return saved
        case .ask:
            resumePromptSeconds = saved
            resumePromptTask = Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if !Task.isCancelled {
                    resumePromptSeconds = nil
                }
            }
            return 0
        case .off:
            return 0
        }
    }

    /// Opens a Short directly inside the vertical full-screen Shorts player (never the 16:9 video player).
    func openShort(_ short: VideoItem, inQueue list: [VideoItem] = [], sourceFrame: CGRect? = nil) {
        var copy = short
        copy.isShort = true
        var ordered = list.filter { $0.id != copy.id }.map { item -> VideoItem in
            var s = item
            s.isShort = true
            return s
        }
        ordered.insert(copy, at: 0)
        // Pause main video/music playback cleanly while watching Shorts.
        loadTask?.cancel()
        loadTask = nil
        auxiliaryTask?.cancel()
        auxiliaryTask = nil
        currentLoadToken = UUID()
        player.pause()
        isPlaying = false
        isUsingWebFallback = false
        canUseWebFallback = false
        isVideoSheetPresented = false
        isMusicSheetPresented = false
        pendingShortQueue = ordered
        pendingShortID = copy.id
        pendingShortSourceFrame = sourceFrame
        shortOpenRequest = UUID()
    }

    // Search is a single-song selection. Only explicit collections provide a queue.
    func playSearchSong(_ song: VideoItem, startRadio: Bool = false) {
        if startRadio { infiniteMusic = true }
        shuffleEnabled = false
        repeatMode = .off
        crossfade.cancel()
        playMusic(song, inQueue: [song])
    }

    func playMusic(_ track: VideoItem, inQueue tracks: [VideoItem]) {
        var copy = track
        copy.isMusic = true
        var seen = Set<String>()
        let source = tracks.contains(where: { $0.id == track.id }) ? tracks : [track] + tracks
        let musicQueue = source.filter { seen.insert($0.id).inserted }.map { t -> VideoItem in
            var c = t
            c.isMusic = true
            return c
        }
        playVideo(copy, openPlayer: true, queue: musicQueue)
    }

    func addToQueue(_ video: VideoItem) {
        enqueue([video])
    }

    func enqueue(_ items: [VideoItem], playNext: Bool = false) {
        var seen = Set<String>()
        let incoming = items.filter { $0.id != currentVideo?.id && seen.insert($0.id).inserted }
        guard !incoming.isEmpty else { return }
        radioSuggestions.removeAll { seen.contains($0.id) }
        var updated = queue
        if playNext {
            updated.removeAll { seen.contains($0.id) }
            let index = updated.firstIndex { $0.id == currentVideo?.id }
            updated.insert(contentsOf: incoming, at: index.map { $0 + 1 } ?? 0)
            if shuffleEnabled { toggleShuffle() }
            if repeatMode == .one { repeatMode = .off }
        } else {
            let existing = Set(queue.map(\.id))
            updated.append(contentsOf: incoming.filter { !existing.contains($0.id) })
        }
        guard updated != queue else { showToast("Already in queue"); return }
        if tuningStation {
            radioTask?.cancel()
            radioTask = nil
            tuningStation = false
        }
        if waitingForRadio {
            waitingForRadio = false
            radioTask?.cancel()
            radioTask = nil
            resetStation()
            queue = updated
            queueIndex = updated.firstIndex { $0.id == currentVideo?.id } ?? -1
            self.playNext()
            return
        }
        queue = updated
        queueIndex = updated.firstIndex { $0.id == currentVideo?.id } ?? -1
        showToast(playNext ? "Playing next" : "Added to queue")
    }

    func removeFromQueue(at offsets: IndexSet) {
        let removable = offsets.filter { queue.indices.contains($0) && queue[$0].id != currentVideo?.id }
        queue.remove(atOffsets: IndexSet(removable))
        if let cur = currentVideo, let idx = queue.firstIndex(where: { $0.id == cur.id }) {
            queueIndex = idx
        }
    }

    func removeFromQueue(id: String) {
        guard id != currentVideo?.id, let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: idx)
        if let cur = currentVideo, let newIdx = queue.firstIndex(where: { $0.id == cur.id }) {
            queueIndex = newIdx
        }
        showToast("Removed from queue")
    }

    func moveToPlayNext(_ item: VideoItem) {
        enqueue([item], playNext: true)
    }

    func moveToEndOfQueue(_ item: VideoItem) {
        guard item.id != currentVideo?.id else { return }
        var updated = queue
        updated.removeAll { $0.id == item.id }
        updated.append(item)
        queue = updated
        queueIndex = updated.firstIndex { $0.id == currentVideo?.id } ?? -1
        showToast("Moved to end")
    }

    func clearUpcomingQueue() {
        guard let cur = currentVideo else {
            queue = []
            queueIndex = -1
            return
        }
        if let current = queue.firstIndex(where: { $0.id == cur.id }) {
            queue = Array(queue.prefix(current + 1))
            queueIndex = current
        } else {
            queue = [cur]
            queueIndex = 0
        }
        radioTask?.cancel()
        radioTask = nil
        waitingForRadio = false
        crossfade.cancel()
        resetStation()
        showToast("Cleared upcoming queue")
    }

    func moveInQueue(from source: IndexSet, to destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        if let cur = currentVideo, let idx = queue.firstIndex(where: { $0.id == cur.id }) {
            queueIndex = idx
        }
    }

    private func loadAndStart(video: VideoItem, audioOnly: Bool, startFromBeginning: Bool = false,
                              prepared: MusicCrossfade.Prepared? = nil) async {
        crossfade.cancel()
        radioTask?.cancel()
        radioTask = nil
        auxiliaryTask?.cancel()
        auxiliaryTask = nil
        waitingForRadio = false
        radioAttempted = false
        tuningStation = false
        let explicitIDs = Set(queue.map(\.id))
        radioSuggestions.removeAll { explicitIDs.contains($0.id) }
        let token = UUID()
        currentLoadToken = token
        streamRetryCount = 0
        triedStreamOptionIDs = []
        failedClientNames = []

        evaluateSwitchOutcome()
        saveCurrentProgress()
        // Detach the old timeline before resolving the next video or song so it stops buffering immediately.
        if prepared == nil {
            statusObservation?.invalidate()
            windowObservation?.invalidate()
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        dismissResumePrompt()
        neuroWatchVideoID = video.id
        neuroWatchHighestTier = 0
        activeSkipButtonSegment = nil
        activeSponsorToast = nil
        currentVideo = video
        currentResolution = nil
        selectedQuality = nil
        errorMessage = nil
        isUsingWebFallback = false
        canUseWebFallback = !video.isMusic
        isLoading = true
        currentTime = 0
        duration = Double(video.durationSeconds)
        isLiveStream = video.isLive
        seekableStart = 0
        seekableEnd = 0
        isAtLiveEdge = true
        activeSeekToken = nil
        activeSeekTarget = nil
        hasUserSeekedInCurrentLive = false
        shouldSampleLiveEdgeOffset = true
        observedLiveEdgeOffset = 6.0
        pendingJumpToLatestLiveAfterPlay = false
        pendingLiveJumpExpiryTask?.cancel()
        relatedVideos = []
        chapters = []
        comments = []
        commentsToken = nil
        isLoadingComments = false
        sponsorSegments = []
        skippedSegmentIDs = []
        voteCounts = nil
        lyrics = nil
        isLoadingLyrics = false
        availableAudioTracks = []
        activeAudioTrackName = "Original"
        hlsAudioOptionMap = [:]
        m4aAudioOptionMap = [:]
        audibleGroup = nil
        availableCaptionTracks = []
        activeCaptionName = "Off"
        hlsCaptionOptionMap = [:]
        legibleGroup = nil
        isMutedBySponsorBlock = false
        player.isMuted = false

        if let prepared {
            let oldPlayer = player
            statusObservation?.invalidate()
            windowObservation?.invalidate()
            timeControlObservation?.invalidate()
            if let timeObserver { oldPlayer.removeTimeObserver(timeObserver) }
            player = prepared.player
            player.isMuted = false
            oldPlayer.pause()
            oldPlayer.replaceCurrentItem(with: nil)
            configureTimeObserver()
            observePlayerState(player)
            configureBackgroundPlaybackPolicy(on: player)
            currentResolution = prepared.resolution
            if let seconds = prepared.resolution?.durationSeconds, seconds > 0 {
                duration = Double(seconds)
            }
            selectedQuality = prepared.selectedOption
                ?? Self.pickAudioOption(from: prepared.resolution?.audioOptions ?? [], quality: musicAudioQuality)
            if let selectedQuality {
                triedStreamOptionIDs.insert(selectedQuality.id)
            }
            sponsorSegments = prepared.segments
            let elapsed = player.currentTime().seconds
            currentTime = elapsed.isFinite ? elapsed : 0
            if let item = player.currentItem { refreshDuration(item) }
            isPlaying = true
            isLoading = false
            updateNowPlaying(video: video)
            if let item = player.currentItem {
                statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
                    Task { @MainActor in
                        guard let self, self.currentLoadToken == token,
                              observed === self.player.currentItem, observed.status == .failed else { return }
                        await self.retryCurrentStream(video: video, resumeSeconds: self.currentTime, token: token)
                    }
                }
            }
            auxiliaryTask = Task { [weak self] in
                guard let self else { return }
                if prepared.resolution != nil {
                    let enabled = LocalStore.shared.settings.sponsorBlockEnabled
                    async let segments = self.fetchSponsorSegmentsIfEnabled(videoId: video.id, enabled: enabled)
                    async let next = InnerTubeService.shared.fetchWatchNext(videoId: video.id)
                    let metadata = try? await next
                    let fetched = await segments
                    guard self.currentLoadToken == token, !Task.isCancelled else { return }
                    self.sponsorSegments = fetched
                    self.relatedVideos = metadata?.related ?? []
                    self.chapters = metadata?.chapters ?? []
                    self.commentsToken = metadata?.commentsToken
                }
                await self.fetchLyricsForCurrent()
                self.prefetchNextMusicTrackIfNeeded(token: token)
            }
            return
        }

        // 1) Check offline download first (100% instant, zero network).
        if let offline = LocalStore.shared.download(for: video.id) {
            let localURL = LocalStore.shared.localURL(for: offline)
            sponsorSegments = offline.sponsorSegments
            let resume = resolveResumeBehavior(for: video.id, isLive: false, startFromBeginning: startFromBeginning)
            startAsset(url: localURL, userAgent: nil, resumeSeconds: resume, token: token)
            isLoading = false
            updateNowPlaying(video: video)
            if audioOnly || video.isMusic {
                auxiliaryTask = Task { [weak self] in
                    guard let self, self.currentLoadToken == token, !Task.isCancelled else { return }
                    await self.fetchLyricsForCurrent()
                    self.prefetchNextMusicTrackIfNeeded(token: token)
                }
            }
            return
        }

        // 2) Prioritize InnerTube stream resolution so AVPlayer begins buffering immediately
        // without competing with WatchNext / RYD / Lyrics requests during startup.
        let settings = LocalStore.shared.settings
        let wantsAudioOnly = audioOnly || settings.preferredQuality == .audioOnly

        do {
            let resolution = try await InnerTubeService.shared.resolveStreams(
                videoId: video.id,
                preferHLS: settings.preferHLS,
                audioOnly: wantsAudioOnly
            )
            guard currentLoadToken == token, !Task.isCancelled else { return }

            currentResolution = resolution
            var updatedVideo = video
            if updatedVideo.title.isEmpty || updatedVideo.title == "Short" {
                updatedVideo.title = resolution.title
            }
            if updatedVideo.channelName.isEmpty {
                updatedVideo.channelName = resolution.channelName
            }
            if updatedVideo.channelId.isEmpty {
                updatedVideo.channelId = resolution.channelId
            }
            if resolution.durationSeconds > 0 {
                updatedVideo.durationText = GlowFormat.duration(resolution.durationSeconds)
                updatedVideo.durationSeconds = resolution.durationSeconds
            }
            currentVideo = updatedVideo
            isLiveStream = resolution.isLive || (video.isLive && !video.isMusic)
            duration = Double(updatedVideo.durationSeconds)

            let preferredCap = settings.preferredQuality
            activeQualityCap = preferredCap
            let picked = pickStreamOption(
                from: resolution,
                audioOnly: audioOnly,
                cap: preferredCap,
                preferHLS: settings.preferHLS,
                isLive: isLiveStream
            )

            guard let option = picked, let streamURL = option.parsedURL else {
                errorMessage = "No AVPlayer-compatible stream found for this item."
                isLoading = false
                return
            }

            triedStreamOptionIDs.insert(option.id)
            selectedQuality = option
            let resume = resolveResumeBehavior(for: video.id, isLive: isLiveStream, startFromBeginning: startFromBeginning)
            startAsset(url: streamURL, userAgent: option.userAgent, resumeSeconds: resume, qualityCap: preferredCap, token: token)
            isLoading = false
            updateNowPlaying(video: updatedVideo)
            if resume > 0 || startFromBeginning {
                LocalStore.shared.recordHistory(video: updatedVideo, positionSeconds: resume, durationSeconds: duration)
            }

            // Load auxiliary metadata, SponsorBlock, RYD, and lyrics after AVPlayer starts.
            auxiliaryTask = Task { [weak self] in
                guard let self else { return }
                async let nextTask: (related: [VideoItem], chapters: [ChapterItem], commentsToken: String?)? = try? InnerTubeService.shared.fetchWatchNext(videoId: video.id)
                async let sbTask = self.fetchSponsorSegmentsIfEnabled(videoId: video.id, enabled: settings.sponsorBlockEnabled)
                async let rydTask = self.fetchVotesIfEnabled(videoId: video.id, enabled: settings.returnYouTubeDislikeEnabled && !wantsAudioOnly)
                if audioOnly || video.isMusic {
                    async let lyricsLoad: Void = self.fetchLyricsForCurrent()
                    _ = await lyricsLoad
                }

                let sb = await sbTask
                if self.currentLoadToken == token, !Task.isCancelled {
                    self.sponsorSegments = sb
                    if self.isPlaying && !self.isLoading {
                        self.evaluateSponsorBlock(at: self.currentTime)
                    }
                }
                if let next = await nextTask, self.currentLoadToken == token, !Task.isCancelled {
                    self.relatedVideos = next.related
                    self.chapters = next.chapters
                    self.commentsToken = next.commentsToken
                }
                let votes = await rydTask
                if self.currentLoadToken == token, !Task.isCancelled {
                    self.voteCounts = votes
                }
                self.prefetchNextMusicTrackIfNeeded(token: token)
            }
        } catch {
            guard currentLoadToken == token, !Task.isCancelled else { return }
            let nsErr = error as NSError
            let lower = error.localizedDescription.lowercased()
            let isAgeOrBlocked = nsErr.code == -4
                || lower.contains("age-restricted")
                || lower.contains("inappropriate")
                || lower.contains("blocked direct playback")
            if isAgeOrBlocked {
                canUseWebFallback = true
                // Automatically use the ephemeral in-app web player if the active profile is signed in.
                if YouTubeAuthManager.authHeaders(forOrigin: YouTubeClientConfig.originYouTube) != nil {
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    isUsingWebFallback = true
                    errorMessage = nil
                    isLoading = false
                    isPlaying = true
                    auxiliaryTask = Task { [weak self] in
                        guard let self else { return }
                        async let nextTask: (related: [VideoItem], chapters: [ChapterItem], commentsToken: String?)? = try? InnerTubeService.shared.fetchWatchNext(videoId: video.id)
                        async let sbTask = self.fetchSponsorSegmentsIfEnabled(videoId: video.id, enabled: settings.sponsorBlockEnabled)
                        if let next = await nextTask, self.currentLoadToken == token, !Task.isCancelled {
                            self.relatedVideos = next.related
                            self.chapters = next.chapters
                            self.commentsToken = next.commentsToken
                        }
                        let sb = await sbTask
                        if self.currentLoadToken == token, !Task.isCancelled {
                            self.sponsorSegments = sb
                        }
                    }
                    return
                }
            }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    func openWebFallback() {
        guard currentVideo != nil else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        errorMessage = nil
        isLoading = false
        isUsingWebFallback = true
        isPlaying = true
    }

    private func fetchSponsorSegmentsIfEnabled(videoId: String, enabled: Bool) async -> [SponsorBlockSegment] {
        guard enabled else { return [] }
        return await SponsorBlockService.shared.fetchSegments(videoId: videoId)
    }

    private func fetchVotesIfEnabled(videoId: String, enabled: Bool) async -> VoteCounts? {
        guard enabled else { return nil }
        return await ReturnYouTubeDislikeService.shared.fetchVotes(videoId: videoId)
    }

    private func pickStreamOption(
        from resolution: StreamResolution,
        audioOnly: Bool,
        cap: VideoQualityCap,
        preferHLS: Bool,
        isLive: Bool,
        excluding optionIDs: Set<String> = []
    ) -> StreamOption? {
        let availableVideo = resolution.videoOptions.filter { !optionIDs.contains($0.id) }
        let availableAudio = resolution.audioOptions.filter { !optionIDs.contains($0.id) }
        if audioOnly || cap == .audioOnly {
            return Self.pickAudioOption(from: availableAudio, quality: musicAudioQuality)
                ?? availableVideo.first
        }
        if let hls = availableVideo.first(where: { $0.isHLS }), preferHLS || isLive {
            return hls
        }
        if cap != .auto,
           let matchedMP4 = availableVideo.first(where: { !$0.isHLS && $0.height <= cap.maxHeight }) {
            return matchedMP4
        }
        return availableVideo.first
    }

    private func prefetchNextMusicTrackIfNeeded(token: UUID) {
        guard isAudioMode,
              currentLoadToken == token,
              queue.indices.contains(queueIndex + 1) else { return }
        let nextTrack = queue[queueIndex + 1]
        guard nextTrack.isMusic, !nextTrack.isLive, !nextTrack.isShort,
              LocalStore.shared.download(for: nextTrack.id) == nil else { return }
        let preferHLS = LocalStore.shared.settings.preferHLS
        Task.detached(priority: .utility) {
            await InnerTubeService.shared.prefetchStreams([nextTrack.id], preferHLS: preferHLS, audioOnly: true)
        }
    }

    private func startAsset(
        url: URL,
        userAgent: String?,
        resumeSeconds: Double,
        qualityCap: VideoQualityCap = .auto,
        token: UUID? = nil,
        autoplay: Bool = true
    ) {
        crossfade.cancel()
        statusObservation?.invalidate()
        windowObservation?.invalidate()
        activeSeekToken = nil
        activeSeekTarget = nil
        let loadToken = token ?? currentLoadToken
        startupWatch?.cancel()
        var options: [String: Any] = [:]
        if !url.isFileURL {
            options[AVURLAssetAllowsExpensiveNetworkAccessKey] = true
            options[AVURLAssetAllowsConstrainedNetworkAccessKey] = true
            if let userAgent, !userAgent.isEmpty {
                options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": userAgent]
            }
        }
        let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)
        let item = AVPlayerItem(asset: asset)
        if url.isFileURL || isLiveStream {
            item.preferredForwardBufferDuration = 0
        } else if isAudioMode || qualityCap == .audioOnly {
            item.preferredForwardBufferDuration = 12
        } else {
            item.preferredForwardBufferDuration = 10
        }
        applyQualityCap(qualityCap, to: item)

        let knownDuration = duration
        let didPreSeek = !isLiveStream && ((token == nil && resumeSeconds > 0) || (resumeSeconds > 5 && (knownDuration <= 0 || resumeSeconds < knownDuration - 5)))
        if didPreSeek {
            let target = CMTime(seconds: resumeSeconds, preferredTimescale: 600)
            let seekToken = UUID()
            activeSeekToken = seekToken
            activeSeekTarget = resumeSeconds
            currentTime = resumeSeconds
            item.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in
                    guard let self, self.activeSeekToken == seekToken else { return }
                    self.activeSeekTarget = nil
                    if finished, let currentItem = self.player.currentItem {
                        let actual = currentItem.currentTime().seconds
                        if actual.isFinite && actual >= 0 {
                            self.currentTime = actual
                        }
                        self.updateNowPlayingPlaybackState()
                    }
                }
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === observedItem else { return }
                if observedItem.status == .readyToPlay {
                    if self.currentVideo?.isMusic != true && !self.isLiveStream && observedItem.duration.isIndefinite {
                        self.isLiveStream = true
                    }
                    if self.isLiveStream {
                        let cur = observedItem.currentTime().seconds
                        if cur.isFinite && cur > max(0, self.seekableStart) && self.activeSeekTarget == nil {
                            self.currentTime = cur
                        }
                        self.updateLiveWindow(observedItem)
                    } else {
                        self.refreshDuration(observedItem)
                        let shouldResumeSeek = (token == nil && resumeSeconds > 0)
                            || (resumeSeconds > 5 && (self.duration <= 0 || resumeSeconds < self.duration - 5))
                        if shouldResumeSeek {
                            let curPos = observedItem.currentTime().seconds
                            let needsFallbackSeek = !didPreSeek
                                || (self.activeSeekTarget == nil && (!curPos.isFinite || abs(curPos - resumeSeconds) > 2.0))
                            if needsFallbackSeek {
                                self.seek(to: resumeSeconds)
                            }
                        }
                    }
                    if self.isPlaying {
                        self.player.play()
                        if self.playbackSpeed != 1.0 {
                            self.player.rate = Float(self.playbackSpeed)
                        }
                    }
                    self.updateNowPlayingPlaybackState()
                    let shouldCheckAudioTracks = !self.isAudioMode || (self.selectedQuality?.isHLS == true)
                    let shouldCheckCaptions = !self.isAudioMode && (self.selectedQuality?.isHLS == true)
                    if shouldCheckAudioTracks || shouldCheckCaptions {
                        Task { @MainActor in
                            if shouldCheckAudioTracks {
                                await self.refreshAvailableAudioTracks(for: observedItem)
                            }
                            if shouldCheckCaptions {
                                await self.refreshAvailableCaptionTracks(for: observedItem)
                            }
                        }
                    }
                } else if observedItem.status == .failed {
                    guard self.currentLoadToken == loadToken else { return }
                    if !url.isFileURL,
                       self.streamRetryCount < 2,
                       let video = self.currentVideo {
                        self.streamRetryCount += 1
                        let resumeAt = max(resumeSeconds, self.currentTime)
                        self.showToast("Reconnecting stream…")
                        Task { @MainActor in
                            await self.retryCurrentStream(video: video, resumeSeconds: resumeAt, token: loadToken)
                        }
                        return
                    }
                    self.errorMessage = observedItem.error?.localizedDescription ?? "Playback failed."
                    self.isPlaying = false
                }
            }
        }

        configureAudioSessionForPlayback(audioOnly: isAudioMode)
        configureBackgroundPlaybackPolicy(on: player)

        player.replaceCurrentItem(with: item)
        windowObservation = item.observe(\.seekableTimeRanges, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if self.currentVideo?.isMusic != true && !self.isLiveStream && item.status == .readyToPlay && item.duration.isIndefinite {
                    self.isLiveStream = true
                }
                if self.isLiveStream {
                    self.updateLiveWindow(item)
                }
            }
        }
        isPlaying = autoplay
        if autoplay {
            player.play()
            if playbackSpeed != 1 { player.rate = Float(playbackSpeed) }
            if !url.isFileURL && !isAudioMode {
                startupWatch = Task { [weak self, weak item] in
                    do { try await Task.sleep(for: .seconds(9)) } catch { return }
                    guard let self, let item, self.currentLoadToken == loadToken,
                          self.player.currentItem === item, item.status != .failed,
                          self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                          let video = self.currentVideo else { return }
                    self.statusObservation?.invalidate()
                    self.player.pause()
                    if self.streamRetryCount < 2 {
                        self.streamRetryCount += 1
                        await self.retryCurrentStream(video: video, resumeSeconds: resumeSeconds, token: loadToken)
                    } else {
                        self.errorMessage = "Video stalled. Try the web player."
                    }
                }
            }
        } else {
            player.pause()
        }
    }

    private func retryCurrentStream(video: VideoItem, resumeSeconds: Double, token: UUID) async {
        guard currentLoadToken == token else { return }
        if let failedOption = selectedQuality {
            triedStreamOptionIDs.insert(failedOption.id)
            failedClientNames.insert(failedOption.clientName)
        }
        let settings = LocalStore.shared.settings

        // Try an untried fallback option from the already-resolved response first (0 network round-trips).
        if let existingResolution = currentResolution,
           let localFallback = pickStreamOption(
               from: existingResolution,
               audioOnly: isAudioMode,
               cap: activeQualityCap,
               preferHLS: settings.preferHLS,
               isLive: isLiveStream,
               excluding: triedStreamOptionIDs
           ),
           let fallbackURL = localFallback.parsedURL {
            triedStreamOptionIDs.insert(localFallback.id)
            selectedQuality = localFallback
            startAsset(url: fallbackURL, userAgent: localFallback.userAgent, resumeSeconds: resumeSeconds, qualityCap: activeQualityCap, token: token)
            return
        }

        do {
            let wantsAudioOnly = isAudioMode || activeQualityCap == .audioOnly
            let resolution = try await InnerTubeService.shared.resolveStreams(
                videoId: video.id,
                preferHLS: settings.preferHLS,
                audioOnly: wantsAudioOnly,
                bypassCache: true,
                excludingClients: failedClientNames
            )
            guard currentLoadToken == token, !Task.isCancelled else { return }
            currentResolution = resolution
            let picked = pickStreamOption(
                from: resolution,
                audioOnly: isAudioMode,
                cap: activeQualityCap,
                preferHLS: settings.preferHLS,
                isLive: isLiveStream,
                excluding: triedStreamOptionIDs
            ) ?? pickStreamOption(
                from: resolution,
                audioOnly: isAudioMode,
                cap: activeQualityCap,
                preferHLS: settings.preferHLS,
                isLive: isLiveStream
            )
            guard let option = picked, let streamURL = option.parsedURL else {
                errorMessage = "Playback failed after retry."
                isPlaying = false
                return
            }
            triedStreamOptionIDs.insert(option.id)
            selectedQuality = option
            startAsset(url: streamURL, userAgent: option.userAgent, resumeSeconds: resumeSeconds, qualityCap: activeQualityCap, token: token)
        } catch {
            guard currentLoadToken == token, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            isPlaying = false
        }
    }

    private func applyQualityCap(_ cap: VideoQualityCap, to item: AVPlayerItem) {
        if #available(iOS 15.0, *) {
            // Start HLS immediately on the first eligible variant and let ABR ramp up smoothly.
            item.startsOnFirstEligibleVariant = true
        }
        if cap == .auto {
            // 0 = uncapped native ABR across both Wi-Fi and 5G/cellular.
            item.preferredMaximumResolution = .zero
            item.preferredMaximumResolutionForExpensiveNetworks = .zero
            item.preferredPeakBitRate = 0
            item.preferredPeakBitRateForExpensiveNetworks = 0
        } else {
            item.preferredMaximumResolution = cap.maxResolution
            item.preferredMaximumResolutionForExpensiveNetworks = cap.maxResolution
            item.preferredPeakBitRate = cap.peakBitRate
            item.preferredPeakBitRateForExpensiveNetworks = cap.peakBitRate
        }
    }

    static func pickAudioOption(from options: [StreamOption], quality: MusicAudioQuality) -> StreamOption? {
        guard !options.isEmpty else { return nil }
        let audioPool = options.filter(\.isAudioOnly)
        let pool = audioPool.isEmpty ? options : audioPool
        let originals = pool.filter {
            $0.isDefaultAudioTrack || ($0.audioTrackName?.localizedCaseInsensitiveContains("original") == true)
        }
        let candidates = (originals.isEmpty ? pool : originals).sorted { lhs, rhs in
            if lhs.bitrate != rhs.bitrate { return lhs.bitrate > rhs.bitrate }
            return !lhs.isHLS && rhs.isHLS
        }
        guard let highest = candidates.first, let lowest = candidates.last else { return nil }
        switch quality {
        case .high:
            return highest
        case .auto:
            if ProcessInfo.processInfo.isLowPowerModeEnabled {
                return candidates.min(by: { abs($0.bitrate - 128_000) < abs($1.bitrate - 128_000) }) ?? highest
            }
            return highest
        case .standard:
            return candidates.min(by: { abs($0.bitrate - 128_000) < abs($1.bitrate - 128_000) }) ?? highest
        case .dataSaver:
            let usable = candidates.filter { $0.bitrate >= 48_000 }
            return usable.last ?? lowest
        }
    }

    var currentAudioQualityBadge: String {
        if let opt = selectedQuality, opt.bitrate > 0 {
            let kbps = Int((Double(opt.bitrate) / 1000.0).rounded())
            if kbps > 0 {
                return "\(musicAudioQuality.shortLabel) • \(kbps) kbps"
            }
        }
        return musicAudioQuality.displayName
    }

    func setMusicAudioQuality(_ quality: MusicAudioQuality) {
        musicAudioQuality = quality
        crossfade.cancel()
        guard isAudioMode, let resolution = currentResolution,
              let next = Self.pickAudioOption(from: resolution.audioOptions, quality: quality) else {
            showToast("Audio quality: \(quality.displayName)")
            return
        }
        if next.id == selectedQuality?.id {
            showToast("Audio quality: \(quality.displayName)")
            return
        }
        let wasPlaying = isPlaying
        let position = currentTime
        selectedQuality = next
        if let url = next.parsedURL {
            startAsset(url: url, userAgent: next.userAgent, resumeSeconds: position, qualityCap: .audioOnly, autoplay: wasPlaying)
        }
        let kbps = next.bitrate > 0 ? " (\(Int((Double(next.bitrate) / 1000.0).rounded())) kbps)" : ""
        showToast("Audio: \(quality.displayName)\(kbps)")
    }

    func setQualityCap(_ cap: VideoQualityCap) {
        activeQualityCap = cap
        LocalStore.shared.settings.preferredQuality = cap
        LocalStore.shared.save()

        guard let resolution = currentResolution else { return }
        if cap == .audioOnly, let audioOpt = resolution.audioOptions.first {
            switchQuality(audioOpt, cap: cap)
            showToast("Quality: Audio Only")
            return
        }
        if let selected = selectedQuality, selected.isHLS, let item = player.currentItem {
            applyQualityCap(cap, to: item)
            showToast("HLS capped to \(cap.shortLabel)")
            return
        }
        if let hls = resolution.videoOptions.first(where: { $0.isHLS }), LocalStore.shared.settings.preferHLS {
            switchQuality(hls, cap: cap)
            showToast("Quality: \(cap.shortLabel)")
        } else if cap != .auto, let mp4 = resolution.videoOptions.first(where: { !$0.isHLS && $0.height <= cap.maxHeight }) {
            switchQuality(mp4, cap: cap)
            showToast("Quality: \(mp4.label)")
        } else if let first = resolution.videoOptions.first {
            switchQuality(first, cap: cap)
            showToast("Quality: \(first.label)")
        }
    }

    func switchQuality(_ option: StreamOption, cap: VideoQualityCap = .auto) {
        guard let url = option.parsedURL else { return }
        let position = currentTime
        selectedQuality = option
        activeQualityCap = cap
        startAsset(url: url, userAgent: option.userAgent, resumeSeconds: position, qualityCap: cap, autoplay: isPlaying)
        showToast("Switched to \(option.label)")
    }

    /// Discovers multi-language / dubbed / Original audio tracks from HLS (`AVMediaSelectionGroup`)
    /// and falls back to distinct `audioTrack` adaptive M4A streams from InnerTube.
    private func refreshAvailableAudioTracks(for item: AVPlayerItem) async {
        guard item === player.currentItem else { return }

        // 1) Native HLS audio track group (zero-reload instant switching!)
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
           !group.options.isEmpty {
            let selectedOpt = item.currentMediaSelection.selectedMediaOption(in: group)
            var map: [String: AVMediaSelectionOption] = [:]
            var choices: [AudioTrackChoice] = []

            for (idx, opt) in group.options.enumerated() {
                let rawName = opt.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = rawName.isEmpty ? "Track \(idx + 1)" : rawName
                let lower = label.lowercased()
                let isOrig = lower.contains("original") || opt.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) == false && group.defaultOption == opt && !lower.contains("dub")
                let key = "hls_\(idx)_\(opt.extendedLanguageTag ?? label)"
                map[key] = opt
                choices.append(
                    AudioTrackChoice(
                        id: key,
                        displayName: label,
                        isOriginal: lower.contains("original") || isOrig,
                        isSelected: (selectedOpt == opt) || (selectedOpt == nil && group.defaultOption == opt),
                        isHLS: true
                    )
                )
            }

            // Auto-select the creator's Original audio track rather than auto-dubbed/translated tracks.
            let preferredOriginalEntry: (key: String, value: AVMediaSelectionOption)? = {
                if let explicit = map.first(where: { $0.value.displayName.lowercased().contains("original") }) {
                    return explicit
                }
                if let def = group.defaultOption,
                   let match = map.first(where: { $0.value == def && !$0.value.displayName.lowercased().contains("dub") && !$0.value.displayName.lowercased().contains("translated") }) {
                    return match
                }
                return nil
            }()

            if let target = preferredOriginalEntry, selectedOpt != target.value {
                item.select(target.value, in: group)
                for idx in choices.indices {
                    choices[idx] = AudioTrackChoice(
                        id: choices[idx].id,
                        displayName: choices[idx].displayName,
                        isOriginal: choices[idx].isOriginal,
                        isSelected: choices[idx].id == target.key,
                        isHLS: choices[idx].isHLS
                    )
                }
            }

            // Sort explicit "Original" first, then selected, then alphabetical.
            choices.sort { a, b in
                let aOrig = a.displayName.lowercased().contains("original")
                let bOrig = b.displayName.lowercased().contains("original")
                if aOrig != bOrig { return aOrig }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }

            audibleGroup = group
            hlsAudioOptionMap = map
            m4aAudioOptionMap = [:]
            availableAudioTracks = choices
            activeAudioTrackName = choices.first(where: { $0.isSelected })?.displayName ?? choices.first?.displayName ?? "Original"
            return
        }

        // 2) Fallback: distinct audioTrack languages on progressive M4A streams
        if let audioOpts = currentResolution?.audioOptions {
            var bestByTrack: [String: StreamOption] = [:]
            for opt in audioOpts {
                let key = (opt.audioTrackId ?? opt.audioTrackName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                if let existing = bestByTrack[key] {
                    if opt.bitrate > existing.bitrate { bestByTrack[key] = opt }
                } else {
                    bestByTrack[key] = opt
                }
            }
            if bestByTrack.count > 1 {
                var map: [String: StreamOption] = [:]
                var choices: [AudioTrackChoice] = []
                for (key, opt) in bestByTrack {
                    let id = "m4a_\(key)"
                    let label = opt.audioTrackName ?? opt.label
                    map[id] = opt
                    choices.append(
                        AudioTrackChoice(
                            id: id,
                            displayName: label,
                            isOriginal: label.lowercased().contains("original") || opt.isDefaultAudioTrack,
                            isSelected: selectedQuality?.id == opt.id || (selectedQuality?.audioTrackId == opt.audioTrackId && opt.audioTrackId != nil),
                            isHLS: false
                        )
                    )
                }
                choices.sort { a, b in
                    if a.isOriginal != b.isOriginal { return a.isOriginal }
                    return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
                }
                audibleGroup = nil
                hlsAudioOptionMap = [:]
                m4aAudioOptionMap = map
                availableAudioTracks = choices
                activeAudioTrackName = choices.first(where: { $0.isSelected })?.displayName ?? choices.first?.displayName ?? "Original"
                return
            }
        }

        audibleGroup = nil
        hlsAudioOptionMap = [:]
        m4aAudioOptionMap = [:]
        availableAudioTracks = []
        activeAudioTrackName = "Original"
    }

    func selectAudioTrack(id: String) {
        if let hlsOpt = hlsAudioOptionMap[id], let group = audibleGroup, let item = player.currentItem {
            item.select(hlsOpt, in: group)
            availableAudioTracks = availableAudioTracks.map { ch in
                AudioTrackChoice(
                    id: ch.id,
                    displayName: ch.displayName,
                    isOriginal: ch.isOriginal,
                    isSelected: ch.id == id,
                    isHLS: ch.isHLS
                )
            }
            if let picked = availableAudioTracks.first(where: { $0.id == id }) {
                activeAudioTrackName = picked.displayName
                showToast("Audio: \(picked.displayName)")
            }
            return
        }

        if let m4aOpt = m4aAudioOptionMap[id] {
            switchQuality(m4aOpt, cap: .audioOnly)
            availableAudioTracks = availableAudioTracks.map { ch in
                AudioTrackChoice(
                    id: ch.id,
                    displayName: ch.displayName,
                    isOriginal: ch.isOriginal,
                    isSelected: ch.id == id,
                    isHLS: ch.isHLS
                )
            }
            if let picked = availableAudioTracks.first(where: { $0.id == id }) {
                activeAudioTrackName = picked.displayName
                showToast("Audio: \(picked.displayName)")
            }
        }
    }

    private func refreshAvailableCaptionTracks(for item: AVPlayerItem) async {
        guard item === player.currentItem else { return }
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              !group.options.isEmpty else {
            legibleGroup = nil
            hlsCaptionOptionMap = [:]
            availableCaptionTracks = []
            activeCaptionName = "Off"
            return
        }
        let selectedOpt = item.currentMediaSelection.selectedMediaOption(in: group)
        var map: [String: AVMediaSelectionOption] = [:]
        var choices: [CaptionTrackChoice] = []
        for (idx, opt) in group.options.enumerated() {
            let label = opt.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = label.isEmpty ? "Captions \(idx + 1)" : label
            let key = "cc_\(idx)_\(opt.extendedLanguageTag ?? name)"
            map[key] = opt
            choices.append(CaptionTrackChoice(id: key, displayName: name, isSelected: selectedOpt == opt))
        }
        legibleGroup = group
        hlsCaptionOptionMap = map
        availableCaptionTracks = choices
        activeCaptionName = choices.first(where: { $0.isSelected })?.displayName ?? "Off"
    }

    func selectCaptionTrack(id: String?) {
        guard let group = legibleGroup, let item = player.currentItem else {
            activeCaptionName = "Off"
            return
        }
        if let id, let opt = hlsCaptionOptionMap[id] {
            item.select(opt, in: group)
            availableCaptionTracks = availableCaptionTracks.map {
                CaptionTrackChoice(id: $0.id, displayName: $0.displayName, isSelected: $0.id == id)
            }
            activeCaptionName = availableCaptionTracks.first(where: { $0.id == id })?.displayName ?? "On"
            showToast("Captions: \(activeCaptionName)")
        } else {
            item.select(nil, in: group)
            availableCaptionTracks = availableCaptionTracks.map {
                CaptionTrackChoice(id: $0.id, displayName: $0.displayName, isSelected: false)
            }
            activeCaptionName = "Off"
            showToast("Captions off")
        }
    }

    var currentQualityBadge: String {
        if let opt = selectedQuality {
            if opt.isAudioOnly { return "Audio" }
            if opt.isHLS {
                return activeQualityCap == .auto ? "HLS Auto" : activeQualityCap.shortLabel
            }
            if opt.height > 0 { return "\(opt.height)p" }
        }
        return activeQualityCap.shortLabel
    }

    func togglePlayPause() {
        waitingForRadio = false
        if isPlaying {
            player.pause()
            isPlaying = false
            saveCurrentProgress()
        } else {
            player.play()
            player.rate = Float(playbackSpeed)
            isPlaying = true
        }
        updateNowPlayingPlaybackState()
    }

    var hasLiveDVR: Bool {
        isLiveStream && (seekableEnd - seekableStart) > 5
    }

    func setPiPActive(_ active: Bool) {
        if isPiPActive != active {
            isPiPActive = active
        }
    }

    private func liveTargetOffset(for item: AVPlayerItem?) -> Double {
        if let rec = item?.recommendedTimeOffsetFromLive, rec.isNumeric, rec.seconds > 1 {
            return min(rec.seconds, 30.0)
        }
        return min(max(observedLiveEdgeOffset, 3.0), 20.0)
    }

    private func liveEdgeLagThreshold(for item: AVPlayerItem?) -> Double {
        max(8.0, liveTargetOffset(for: item) + 6.0)
    }

    private func updateLiveWindow(_ item: AVPlayerItem) {
        guard let range = item.seekableTimeRanges.last?.timeRangeValue,
              range.start.seconds.isFinite, range.end.seconds.isFinite, range.duration.seconds > 1 else {
            if seekableStart != 0 { seekableStart = 0 }
            if seekableEnd != 0 { seekableEnd = 0 }
            if !isAtLiveEdge { isAtLiveEdge = true }
            return
        }
        let newStart = range.start.seconds
        let newEnd = range.end.seconds
        if seekableStart != newStart { seekableStart = newStart }
        if seekableEnd != newEnd { seekableEnd = newEnd }
        if duration != range.duration.seconds { duration = range.duration.seconds }

        if pendingJumpToLatestLiveAfterPlay, newEnd > pausedLiveJumpReferenceEnd + 4.0 {
            pendingJumpToLatestLiveAfterPlay = false
            pendingLiveJumpExpiryTask?.cancel()
            let livePoint = max(newStart, newEnd - liveTargetOffset(for: item))
            seekInternal(to: livePoint, isLiveEdgeJump: true)
            return
        }

        let playerTime = item.currentTime().seconds
        if shouldSampleLiveEdgeOffset,
           player.timeControlStatus == .playing,
           item.status == .readyToPlay,
           playerTime.isFinite,
           playerTime >= newStart {
            let lag = newEnd - playerTime
            if lag >= 0.5 && lag <= 35.0 {
                observedLiveEdgeOffset = lag
            }
            shouldSampleLiveEdgeOffset = false
        }

        if !hasUserSeekedInCurrentLive && activeSeekTarget == nil &&
           (item.status != .readyToPlay || player.timeControlStatus != .playing || currentTime < newStart) {
            let estimatedLive = max(newStart, newEnd - liveTargetOffset(for: item))
            if currentTime != estimatedLive { currentTime = estimatedLive }
            if !isAtLiveEdge { isAtLiveEdge = true }
            return
        }

        let referenceTime = activeSeekTarget ?? currentTime
        let atEdge = (newEnd - referenceTime) <= liveEdgeLagThreshold(for: item)
        if isAtLiveEdge != atEdge { isAtLiveEdge = atEdge }
    }

    func seek(to seconds: Double) {
        waitingForRadio = false
        guard seconds.isFinite else { return }
        seekInternal(to: seconds, isLiveEdgeJump: false)
    }

    private func seekInternal(to seconds: Double, isLiveEdgeJump: Bool) {
        crossfade.cancel()
        let clamped: Double
        var tolerance = CMTime.zero
        if isLiveStream {
            guard let item = player.currentItem else { return }
            updateLiveWindow(item)
            guard seekableEnd > seekableStart + 1 else { return }
            let windowSpan = seekableEnd - seekableStart
            let minSafe = min(seekableEnd - 1.0, seekableStart + (windowSpan > 10 ? 0.5 : 0))
            let maxSafe = max(minSafe, seekableEnd - 1.5)
            clamped = max(minSafe, min(maxSafe, seconds))

            if isLiveEdgeJump {
                hasUserSeekedInCurrentLive = false
                shouldSampleLiveEdgeOffset = true
                isAtLiveEdge = true
                tolerance = CMTime(seconds: 2.0, preferredTimescale: 600)
            } else {
                hasUserSeekedInCurrentLive = true
                shouldSampleLiveEdgeOffset = false
                pendingJumpToLatestLiveAfterPlay = false
                pendingLiveJumpExpiryTask?.cancel()
                isAtLiveEdge = (seekableEnd - clamped) <= liveEdgeLagThreshold(for: item)
                tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
            }
        } else {
            clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        }

        let token = UUID()
        activeSeekToken = token
        activeSeekTarget = clamped
        currentTime = clamped
        updateNowPlayingPlaybackState()

        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.activeSeekToken == token else { return }
                self.activeSeekTarget = nil
                if finished, let item = self.player.currentItem {
                    let actual = item.currentTime().seconds
                    if actual.isFinite && actual >= 0 {
                        self.currentTime = actual
                    }
                    if self.isLiveStream {
                        self.updateLiveWindow(item)
                    }
                }
                self.updateNowPlayingPlaybackState()
            }
        }
    }

    func seekToLiveStart() {
        waitingForRadio = false
        guard isLiveStream, let item = player.currentItem else { return }
        updateLiveWindow(item)
        guard seekableEnd > seekableStart + 1 else { return }
        let windowSpan = seekableEnd - seekableStart
        let startPoint = min(seekableEnd - 1.5, seekableStart + (windowSpan > 10 ? 1.0 : 0))
        seekInternal(to: startPoint, isLiveEdgeJump: false)
        if !isPlaying {
            player.play()
            player.rate = Float(playbackSpeed)
            isPlaying = true
        }
        updateNowPlayingPlaybackState()
    }

    func seekToLiveEdge() {
        waitingForRadio = false
        guard isLiveStream, let item = player.currentItem else { return }
        updateLiveWindow(item)

        if !isPlaying {
            pausedLiveJumpReferenceEnd = seekableEnd
            pendingJumpToLatestLiveAfterPlay = true
            pendingLiveJumpExpiryTask?.cancel()
            pendingLiveJumpExpiryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                self?.pendingJumpToLatestLiveAfterPlay = false
            }
        }

        if seekableEnd > seekableStart + 1 {
            let livePoint = max(seekableStart, seekableEnd - liveTargetOffset(for: item))
            seekInternal(to: livePoint, isLiveEdgeJump: true)
        } else {
            isAtLiveEdge = true
        }

        if !isPlaying {
            player.play()
            player.rate = Float(playbackSpeed)
            isPlaying = true
        }
        updateNowPlayingPlaybackState()
    }

    func skipBy(_ delta: Double) {
        if isLiveStream {
            guard hasLiveDVR else { return }
            let base = activeSeekTarget ?? currentTime
            let target = base + delta
            if delta > 0, target >= seekableEnd - liveTargetOffset(for: player.currentItem) {
                seekToLiveEdge()
                return
            }
            seek(to: target)
            return
        }
        seek(to: (activeSeekTarget ?? currentTime) + delta)
    }

    func setSpeed(_ speed: Double) {
        playbackSpeed = speed
        if isPlaying {
            player.rate = Float(speed)
        }
        updateNowPlayingPlaybackState()
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        showToast(shuffleEnabled ? "Shuffle on" : "Shuffle off")
    }

    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    private func playQueuedVideo(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let item = queue[index]
        if item.isMusic != currentVideo?.isMusic { isAudioMode = item.isMusic }
        let audioOnly = isAudioMode
        loadTask?.cancel()
        auxiliaryTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.loadAndStart(video: item, audioOnly: audioOnly)
        }
    }

    private func extendMusicQueue(tuning: StationFilter? = nil) {
        guard infiniteMusic, radioTask == nil, (radioNext == nil || tuning != nil), repeatMode == .off, !shuffleEnabled,
              let seed = currentVideo, seed.isMusic, !seed.isLive,
              queueIndex == queue.count - 1, queue.last?.id == seed.id else { return }
        let token = currentLoadToken
        let excluded = Set(queue.map(\.id))
        let filter = tuning ?? stationFilter
        tuningStation = tuning != nil
        radioTask = Task { [weak self] in
            var activeFilter = filter
            var response = await InnerTubeService.shared.songRadio(seed: seed, excluding: excluded, filter: filter)
            if response.songs.isEmpty, tuning == nil, filter != nil, !Task.isCancelled {
                activeFilter = nil
                response = await InnerTubeService.shared.songRadio(seed: seed, excluding: excluded)
            }
            guard let self, !Task.isCancelled, token == self.currentLoadToken else { return }
            self.radioTask = nil
            self.tuningStation = false
            guard self.infiniteMusic, self.repeatMode == .off, !self.shuffleEnabled,
                  self.queue.last?.id == seed.id, self.queueIndex == self.queue.count - 1 else { return }
            let taste = MusicTaste(store: LocalStore.shared)
            let title = seed.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let fresh = response.songs.filter { candidate in
                !candidate.isLive && !candidate.isShort && !excluded.contains(candidate.id) &&
                candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != title
            }
            let ranked = taste.continuationTracks(fresh, after: seed)
            if ranked.isEmpty && tuning != nil {
                self.showToast("No tracks found. Keeping your current mix.")
                return
            }
            if !response.filters.isEmpty || activeFilter == nil { self.stationFilters = response.filters }
            self.stationFilter = tuning ?? response.filters.first(where: \.selected) ?? activeFilter
            self.radioSuggestions = Array(ranked.prefix(5))
            self.crossfade.cancelIfTargetDiffers(from: self.nextForCrossfade?.id)
            if self.waitingForRadio {
                self.waitingForRadio = false
                if self.radioNext == nil {
                    self.isPlaying = false
                    self.showToast("No more songs available")
                } else {
                    self.playNext()
                }
            }
        }
    }

    private var radioNext: VideoItem? { radioSuggestions.first }

    private func resetStation() {
        radioTask?.cancel()
        radioTask = nil
        radioSuggestions = []
        stationFilters = []
        stationFilter = nil
        tuningStation = false
        waitingForRadio = false
        radioAttempted = false
    }

    func tuneStation(_ filter: StationFilter) {
        guard !tuningStation, filter.id != stationFilter?.id, radioTask == nil,
              queueIndex == queue.count - 1, infiniteMusic, repeatMode == .off, !shuffleEnabled else { return }
        extendMusicQueue(tuning: filter)
    }

    private var radioAttempted = false
    private var waitingForRadio = false

    func playNext() {
        if repeatMode == .one, let current = currentVideo {
            seek(to: 0)
            player.play()
            isPlaying = true
            updateNowPlaying(video: current)
            return
        }
        if shuffleEnabled && queue.count > 1 {
            let next = queue.indices.filter { $0 != queueIndex }.randomElement() ?? 0
            queueIndex = next
            playQueuedVideo(at: next)
            return
        }
        if queueIndex + 1 < queue.count {
            queueIndex += 1
            playQueuedVideo(at: queueIndex)
        } else if repeatMode == .all, !queue.isEmpty {
            queueIndex = 0
            playQueuedVideo(at: 0)
        } else if currentVideo?.isMusic == true {
            if infiniteMusic, let song = radioNext {
                radioSuggestions.removeFirst()
                queue.append(song)
                queueIndex = queue.count - 1
                playQueuedVideo(at: queueIndex)
            } else if infiniteMusic {
                extendMusicQueue()
                waitingForRadio = radioTask != nil
            } else if player.timeControlStatus == .paused || currentTime >= duration - 0.5 {
                isPlaying = false
            }
        } else if LocalStore.shared.settings.autoplayEnabled, let nextRelated = relatedVideos.first {
            playVideo(nextRelated, openPlayer: false)
        }
    }

    func playPrevious() {
        if currentTime > 4 {
            seek(to: 0)
            return
        }
        if queueIndex > 0 && queueIndex - 1 < queue.count {
            queueIndex -= 1
            playQueuedVideo(at: queueIndex)
        } else {
            seek(to: 0)
        }
    }

    func stop() {
        resetStation()
        loadTask?.cancel()
        loadTask = nil
        auxiliaryTask?.cancel()
        auxiliaryTask = nil
        radioTask?.cancel()
        waitingForRadio = false
        crossfade.cancel()
        currentLoadToken = UUID()
        saveCurrentProgress()
        activeSeekToken = nil
        activeSeekTarget = nil
        pendingJumpToLatestLiveAfterPlay = false
        pendingLiveJumpExpiryTask?.cancel()
        wasPlayingBeforeBackground = false
        wasPlayingBeforeInterruption = false
        isPiPActive = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideo = nil
        isPlaying = false
        isUsingWebFallback = false
        canUseWebFallback = false
        isVideoSheetPresented = false
        isMusicSheetPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func startSleepTimer(minutes: Int) {
        sleepTimerTask?.cancel()
        guard minutes > 0 else {
            sleepTimerRemaining = nil
            return
        }
        sleepTimerRemaining = minutes * 60
        sleepTimerTask = Task {
            while let remaining = sleepTimerRemaining, remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                sleepTimerRemaining = remaining - 1
            }
            if !Task.isCancelled {
                player.pause()
                waitingForRadio = false
                isPlaying = false
                sleepTimerRemaining = nil
                showToast("Sleep timer paused playback")
            }
        }
    }

    // MARK: - Auxiliary Loads

    func loadCommentsIfNeeded() async {
        guard comments.isEmpty, let token = commentsToken, !isLoadingComments else { return }
        let loadToken = currentLoadToken
        isLoadingComments = true
        defer { if currentLoadToken == loadToken { isLoadingComments = false } }
        if let fetched = try? await InnerTubeService.shared.fetchComments(token: token),
           currentLoadToken == loadToken {
            comments = fetched
        }
    }

    func fetchLyricsForCurrent() async {
        guard let video = currentVideo, !isLoadingLyrics else { return }
        let token = currentLoadToken
        isLoadingLyrics = true
        defer { if token == currentLoadToken { isLoadingLyrics = false } }
        let result = await LyricsService.shared.fetchLyrics(
            title: video.title,
            artist: video.channelName,
            durationSeconds: Int(duration > 0 ? duration : Double(video.durationSeconds))
        )
        if token == currentLoadToken { lyrics = result }
    }

    // MARK: - SponsorBlock Observer

    private func evaluateSponsorBlock(at time: Double) {
        guard LocalStore.shared.settings.sponsorBlockEnabled, !sponsorSegments.isEmpty else {
            if isMutedBySponsorBlock {
                player.isMuted = false
                isMutedBySponsorBlock = false
            }
            activeSkipButtonSegment = nil
            return
        }

        var shouldMute = false
        var buttonSeg: SponsorBlockSegment?
        for seg in sponsorSegments {
            let action = LocalStore.shared.settings.action(for: seg.category)
            guard action != .disabled, action != .ignore else { continue }
            guard time >= seg.startSeconds && time < seg.endSeconds else { continue }

            if currentVideo?.isMusic == true && seg.startSeconds <= 0.5 && action == .skip { continue }
            if action == .skip && !skippedSegmentIDs.contains(seg.id) {
                skippedSegmentIDs.insert(seg.id)
                seek(to: seg.endSeconds + 0.1)
                showToast("Skipped \(seg.label)")
                activeSkipButtonSegment = nil
                return
            } else if action == .mute {
                shouldMute = true
            } else if action == .skipButton {
                buttonSeg = seg
            }
        }

        activeSkipButtonSegment = buttonSeg
        if shouldMute != isMutedBySponsorBlock {
            player.isMuted = shouldMute
            isMutedBySponsorBlock = shouldMute
            if shouldMute {
                showToast("Muted sponsor segment")
            }
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        activeSponsorToast = message
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled {
                activeSponsorToast = nil
            }
        }
    }

    // MARK: - Observers & Lock Screen

    private var nextForCrossfade: VideoItem? {
        guard crossfadeSeconds > 0, isPlaying, isAudioMode, currentVideo?.isMusic == true,
              !isLoading, !isLiveStream, !isUsingWebFallback, !shuffleEnabled, repeatMode != .one,
              playbackSpeed == 1, !player.isExternalPlaybackActive,
              queue.indices.contains(queueIndex), queue[queueIndex].id == currentVideo?.id else { return nil }
        guard queue.indices.contains(queueIndex + 1) else {
            return repeatMode == .off && infiniteMusic ? radioNext : nil
        }
        let next = queue[queueIndex + 1]
        return next.isMusic && !next.isLive && !next.isShort ? next : nil
    }

    private func configureTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak observed = player] time in
            MainActor.assumeIsolated {
                guard let self, self.player === observed, !self.isLoading else { return }
                let secs = self.player.currentItem?.currentTime().seconds ?? time.seconds
                guard secs.isFinite else { return }
                let skipStartupZeroTick = self.isLiveStream
                    && !self.hasUserSeekedInCurrentLive
                    && self.player.timeControlStatus != .playing
                    && secs < 1
                    && self.seekableEnd > 10
                if let item = observed?.currentItem, self.completedItem === item,
                   self.activeSeekTarget == nil, secs < self.duration - 0.2, observed?.rate != 0 {
                    self.completedItem = nil
                }
                if self.activeSeekTarget == nil && !skipStartupZeroTick && self.currentTime != secs {
                    self.currentTime = secs
                }
                if let item = self.player.currentItem {
                    if self.currentVideo?.isMusic != true && !self.isLiveStream && item.status == .readyToPlay && item.duration.isIndefinite {
                        self.isLiveStream = true
                    }
                    if self.isLiveStream {
                        self.updateLiveWindow(item)
                    } else if item.status == .readyToPlay {
                        self.refreshDuration(item)
                    }
                }

                if self.isPlaying, self.currentVideo?.isMusic == true, !self.isLiveStream,
                   self.activeSeekTarget == nil, let item = self.player.currentItem,
                   let seconds = self.currentResolution?.durationSeconds, seconds > 0,
                   !item.duration.isNumeric, secs >= Double(seconds) {
                    self.player.pause()
                    Task { @MainActor in
                        await self.finishPlayback(of: item)
                    }
                    return
                }
                if self.isPlaying, self.currentVideo?.isMusic == true, !self.isLoading, !self.isLiveStream,
                   self.queueIndex == self.queue.count - 1,
                   (secs >= 3 || (self.duration > 0 && self.duration - secs <= 30)), !self.radioAttempted {
                    self.extendMusicQueue()
                    self.radioAttempted = self.radioTask != nil
                }
                let length = self.duration
                if let next = self.nextForCrossfade, length > Double(self.crossfadeSeconds * 2) {
                    self.crossfade.update(source: self.player, next: next, remaining: length - secs,
                                          seconds: Double(self.crossfadeSeconds),
                                          quality: self.musicAudioQuality)
                }
                self.evaluateSponsorBlock(at: secs)
                if Date().timeIntervalSince(self.lastSavedHistoryAt) > 10 {
                    self.saveCurrentProgress()
                }
            }
        }
    }

    private func configureEndObserver() {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let endedItem = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                await self.finishPlayback(of: endedItem)
            }
        }
    }

    private func refreshDuration(_ item: AVPlayerItem) {
        let measured = item.duration.seconds
        guard measured.isFinite, measured > 0 else { return }
        if currentVideo?.isMusic == true, let seconds = currentResolution?.durationSeconds,
           seconds > 0, abs(measured - Double(seconds)) > 2 {
            // A partial or unbounded media timeline must not replace the song runtime.
            if measured > Double(seconds) + 2 && !item.forwardPlaybackEndTime.isNumeric {
                item.forwardPlaybackEndTime = CMTime(seconds: Double(seconds), preferredTimescale: 600)
            }
            return
        }
        guard abs(measured - duration) > 0.01 else { return }
        duration = measured
        updateNowPlayingPlaybackState()
    }

    private func finishPlayback(of item: AVPlayerItem) async {
        guard item === player.currentItem, completedItem !== item, !isLoading else { return }
        completedItem = item
        if let video = currentVideo {
            GlowNeuroEngine.shared.recordWatch(video: video, completionRatio: 1.0)
            LocalStore.shared.recordHistory(video: video, positionSeconds: duration, durationSeconds: duration)
        }
        if let next = nextForCrossfade, let ready = crossfade.take(id: next.id) {
            if queueIndex + 1 == queue.count { queue.append(next) }
            queueIndex += 1
            await loadAndStart(video: next, audioOnly: true, prepared: ready)
            return
        }
        crossfade.cancel()
        playNext()
    }

    private func evaluateSwitchOutcome() {
        guard let previous = currentVideo else { return }
        let ratio = duration > 0 ? min(1.0, currentTime / duration) : 0
        if currentTime >= 2 && currentTime < 20 && ratio < 0.15 {
            GlowNeuroEngine.shared.recordEarlySkip(video: previous, watchedSeconds: currentTime)
        } else if currentTime >= 60 || ratio >= 0.5 {
            GlowNeuroEngine.shared.recordWatch(video: previous, completionRatio: max(ratio, 0.5))
        }
    }

    private func saveCurrentProgress() {
        guard let video = currentVideo, currentTime > 3 else { return }
        lastSavedHistoryAt = Date()
        let ratio = duration > 0 ? min(1.0, currentTime / duration) : 0
        LocalStore.shared.recordHistory(video: video, positionSeconds: currentTime, durationSeconds: duration)
        // Record meaningful milestones only once per video instead of every 10s
        // so long videos do not disproportionately skew taste weights.
        if neuroWatchVideoID != video.id {
            neuroWatchVideoID = video.id
            neuroWatchHighestTier = 0
        }
        let tier: Int
        if ratio >= 0.95 {
            tier = 3
        } else if ratio >= 0.60 {
            tier = 2
        } else if ratio >= 0.20 {
            tier = 1
        } else {
            tier = 0
        }
        if tier > neuroWatchHighestTier {
            neuroWatchHighestTier = tier
            GlowNeuroEngine.shared.recordWatch(video: video, completionRatio: ratio)
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                guard let self else { return }
                if self.isLiveStream, self.seekableEnd > self.seekableStart {
                    self.seek(to: self.seekableStart + posEvent.positionTime)
                } else {
                    self.seek(to: posEvent.positionTime)
                }
            }
            return .success
        }
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.skipBy(interval) }
            return .success
        }
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.skipBy(-interval) }
            return .success
        }
    }

    private func configureAudioSessionForPlayback(audioOnly: Bool, force: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = audioOnly ? .default : .moviePlayback
        if !force && lastAudioSessionMode == mode && session.category == .playback && session.mode == mode {
            return
        }
        try? session.setCategory(.playback, mode: mode, options: [])
        try? session.setActive(true)
        lastAudioSessionMode = mode
    }

    private func configureBackgroundPlaybackPolicy(on targetPlayer: AVPlayer) {
        let allowBackground = isAudioMode || LocalStore.shared.settings.backgroundAudioEnabled
        targetPlayer.audiovisualBackgroundPlaybackPolicy = allowBackground ? .continuesIfPossible : .pauses
    }

    private func observePlayerState(_ targetPlayer: AVPlayer) {
        timeControlObservation?.invalidate()
        timeControlObservation = targetPlayer.observe(\.timeControlStatus, options: [.old, .new]) { [weak self, weak observed = targetPlayer] _, change in
            Task { @MainActor in
                guard let self, self.player === observed, let newStatus = change.newValue,
                      observed?.timeControlStatus == newStatus else { return }
                switch newStatus {
                case .playing:
                    self.startupWatch?.cancel()
                    if !self.isPlaying {
                        self.isPlaying = true
                        self.updateNowPlayingPlaybackState()
                    }
                    if self.isLiveStream, let item = observed?.currentItem {
                        self.updateLiveWindow(item)
                    }
                case .paused:
                    // A paused item at its actual endpoint can precede the end notification.
                    if self.isAudioMode, let item = observed?.currentItem,
                       item.duration.seconds.isFinite,
                       item.duration.seconds > 0, self.activeSeekTarget == nil,
                       item.currentTime().seconds >= item.duration.seconds - 0.2 {
                        if self.isPlaying && item.currentTime().seconds >= item.duration.seconds - 0.03 {
                            await self.finishPlayback(of: item)
                        }
                        return
                    }
                    let oldStatus = change.oldValue
                    if (oldStatus == .playing || oldStatus == .waitingToPlayAtSpecifiedRate),
                       !self.isLoading,
                       self.activeSeekTarget == nil {
                        if self.isPlaying {
                            self.isPlaying = false
                            self.updateNowPlayingPlaybackState()
                        }
                    }
                case .waitingToPlayAtSpecifiedRate:
                    break
                @unknown default:
                    break
                }
            }
        }
    }

    private func configureLifecycleAndAudioObservers() {
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.wasPlayingBeforeBackground = self.isPlaying || self.player.timeControlStatus != .paused
                self.configureBackgroundPlaybackPolicy(on: self.player)
            }
        }

        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isUsingWebFallback, self.player.currentItem != nil else { return }
                let allowBackground = self.isAudioMode || LocalStore.shared.settings.backgroundAudioEnabled
                self.configureBackgroundPlaybackPolicy(on: self.player)
                guard !self.isPiPActive else { return }

                if allowBackground && self.wasPlayingBeforeBackground {
                    self.configureAudioSessionForPlayback(audioOnly: self.isAudioMode, force: true)
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              UIApplication.shared.applicationState == .background,
                              !self.isPiPActive,
                              !self.isUsingWebFallback,
                              self.player.currentItem != nil else { return }
                        if self.player.timeControlStatus == .paused {
                            self.player.play()
                            self.player.rate = Float(self.playbackSpeed)
                        }
                        self.isPlaying = true
                        self.updateNowPlayingPlaybackState()
                    }
                } else if !allowBackground {
                    self.player.pause()
                    self.isPlaying = false
                    self.saveCurrentProgress()
                    self.updateNowPlayingPlaybackState()
                }
            }
        }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.wasPlayingBeforeBackground = false
                self.configureBackgroundPlaybackPolicy(on: self.player)
            }
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying || self.player.timeControlStatus != .paused
                    self.isPlaying = false
                    self.updateNowPlayingPlaybackState()
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    let canResume = UIApplication.shared.applicationState == .active
                        || self.isAudioMode
                        || LocalStore.shared.settings.backgroundAudioEnabled
                    if options.contains(.shouldResume),
                       self.wasPlayingBeforeInterruption,
                       canResume,
                       self.player.currentItem != nil {
                        self.configureAudioSessionForPlayback(audioOnly: self.isAudioMode, force: true)
                        self.player.play()
                        self.player.rate = Float(self.playbackSpeed)
                        self.isPlaying = true
                        self.updateNowPlayingPlaybackState()
                    }
                    self.wasPlayingBeforeInterruption = false
                @unknown default:
                    break
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                  reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                self.player.pause()
                self.isPlaying = false
                self.updateNowPlayingPlaybackState()
            }
        }
    }

    private func nowPlayingTimingInfo() -> (elapsed: Double, duration: Double) {
        if isLiveStream {
            if seekableEnd > seekableStart {
                let winDuration = max(1, seekableEnd - seekableStart)
                let elapsed = max(0, min(winDuration, currentTime - seekableStart))
                return (elapsed, winDuration)
            }
            return (0, 0)
        }
        return (max(0, currentTime), max(0, duration))
    }

    private func updateNowPlaying(video: VideoItem) {
        let timing = nowPlayingTimingInfo()
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: timing.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackSpeed : 0.0,
            MPMediaItemPropertyPlaybackDuration: timing.duration,
            MPNowPlayingInfoPropertyIsLiveStream: isLiveStream
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let videoID = video.id
        if let url = video.highResThumbnailURL {
            Task.detached(priority: .utility) {
                guard let image = await GlowImageLoader.shared.image(for: url, maxPixelSize: 600) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                await MainActor.run { [weak self] in
                    guard let self, self.currentVideo?.id == videoID else { return }
                    var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    updated[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
                }
            }
        }
    }

    private func updateNowPlayingPlaybackState() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        let timing = nowPlayingTimingInfo()
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = timing.elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackSpeed : 0.0
        info[MPMediaItemPropertyPlaybackDuration] = timing.duration
        info[MPNowPlayingInfoPropertyIsLiveStream] = isLiveStream
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
