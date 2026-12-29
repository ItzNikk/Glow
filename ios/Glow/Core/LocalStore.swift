import Foundation
import SwiftUI
import Combine

@MainActor
final class LocalStore: ObservableObject {
    static let shared = LocalStore()

    @Published var history: [HistoryEntry] = []
    @Published var favorites: [VideoItem] = []
    @Published var subscriptions: [ChannelInfo] = []
    @Published var playlists: [UserPlaylist] = []
    @Published var bookmarkedShorts: [VideoItem] = []
    @Published var downloads: [OfflineDownload] = []
    @Published var recentSearches: [String] = []
    @Published var musicRecentSearches: [String] = []
    @Published var notifications: [NotificationItem] = []
    @Published var seenUploadIDs: [String: [String]] = [:]
    @Published var settings: AppSettings = AppSettings()

    // Multi-profile & Incognito state
    @Published var profiles: [GlowProfile] = [GlowProfile.defaultProfile]
    @Published var activeProfileId: String = GlowProfile.defaultID
    @Published var isIncognito: Bool = false
    @Published var incognitoSearches: [String] = []
    @Published var musicIncognitoSearches: [String] = []
    @Published var profileRevision: Int = 0

    // O(1) lookup indexes so large Takeout imports (25k+ history entries) never lag scroll/rendering.
    private var historyByID: [String: HistoryEntry] = [:]
    private var favoriteIDs: Set<String> = []
    private var bookmarkedShortIDs: Set<String> = []
    private var subscriptionByID: [String: ChannelInfo] = [:]
    private var watchLaterIDs: Set<String> = []

    var activeProfile: GlowProfile {
        profiles.first(where: { $0.id == activeProfileId }) ?? profiles.first ?? GlowProfile.defaultProfile
    }

    var unreadNotificationCount: Int {
        notifications.filter { !$0.isRead }.count
    }

    private let fm = FileManager.default
    private var isHydratingChannels = false
    private let ioQueue = DispatchQueue(label: "io.github.glow.store.io", qos: .utility)
    private var pendingSaveTask: Task<Void, Never>?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private var baseDirectory: URL {
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlowData", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    var downloadsDirectory: URL {
        let dir = baseDirectory.appendingPathComponent("Downloads", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var profilesFileURL: URL {
        baseDirectory.appendingPathComponent("profiles.json")
    }

    private func profileDirectory(for id: String) -> URL {
        if id == GlowProfile.defaultID {
            return baseDirectory
        }
        let dir = baseDirectory
            .appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var stateFileURL: URL {
        profileDirectory(for: activeProfileId).appendingPathComponent("store.json")
    }

    private struct ProfilesRegistry: Codable {
        var profiles: [GlowProfile]
        var activeProfileId: String
    }

    private struct Snapshot: Codable {
        var history: [HistoryEntry]
        var favorites: [VideoItem]
        var subscriptions: [ChannelInfo]
        var playlists: [UserPlaylist]
        var bookmarkedShorts: [VideoItem]
        var downloads: [OfflineDownload]
        var recentSearches: [String]
        var musicRecentSearches: [String]?
        var notifications: [NotificationItem]?
        var seenUploadIDs: [String: [String]]?
        var settings: AppSettings
    }

    private init() {
        loadProfilesRegistry()
        load()
        YouTubeAuthManager.shared.switchToProfile(id: activeProfileId)
        GlowNeuroEngine.shared.switchToProfile(id: activeProfileId, saveCurrent: false)
        HomeFeedCache.shared.switchToProfile(id: activeProfileId)
    }

    private func loadProfilesRegistry() {
        guard let data = try? Data(contentsOf: profilesFileURL),
              let reg = try? decoder.decode(ProfilesRegistry.self, from: data),
              !reg.profiles.isEmpty else {
            profiles = [GlowProfile.defaultProfile]
            activeProfileId = GlowProfile.defaultID
            return
        }
        profiles = reg.profiles
        activeProfileId = reg.profiles.contains(where: { $0.id == reg.activeProfileId })
            ? reg.activeProfileId
            : reg.profiles[0].id
    }

    private func saveProfilesRegistry() {
        let reg = ProfilesRegistry(profiles: profiles, activeProfileId: activeProfileId)
        guard let data = try? encoder.encode(reg) else { return }
        try? data.write(to: profilesFileURL, options: [.atomic])
    }

    // MARK: - Profile & Incognito Actions

    func setIncognito(_ enabled: Bool) {
        guard isIncognito != enabled else { return }
        isIncognito = enabled
        YouTubeAuthManager.setIncognito(enabled)
        if !enabled {
            incognitoSearches.removeAll()
            musicIncognitoSearches.removeAll()
        }
        profileRevision += 1
    }

    func createProfile(name: String, colorName: String, switchImmediately: Bool = true) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let safeColor = GlowProfile.paletteNames.contains(colorName) ? colorName : "blue"
        let profile = GlowProfile(id: UUID().uuidString, name: trimmed, colorName: safeColor)
        profiles.append(profile)
        saveProfilesRegistry()
        if switchImmediately {
            switchProfile(to: profile.id)
        }
    }

    func updateProfile(id: String, name: String, colorName: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].name = trimmed
        if GlowProfile.paletteNames.contains(colorName) {
            profiles[idx].colorName = colorName
        }
        saveProfilesRegistry()
    }

    func deleteProfile(id: String) {
        guard profiles.count > 1,
              let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = (activeProfileId == id)
        profiles.remove(at: idx)
        YouTubeAuthManager.shared.deleteAccountData(forProfileId: id)
        if id != GlowProfile.defaultID {
            let dir = baseDirectory
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(id, isDirectory: true)
            try? fm.removeItem(at: dir)
        }
        if wasActive {
            let nextID = profiles[0].id
            activeProfileId = nextID
            isIncognito = false
            incognitoSearches.removeAll()
            saveProfilesRegistry()
            let sharedDownloads = downloads
            load()
            downloads = sharedDownloads
            YouTubeAuthManager.shared.switchToProfile(id: nextID)
            GlowNeuroEngine.shared.switchToProfile(id: nextID, saveCurrent: false)
            HomeFeedCache.shared.switchToProfile(id: nextID)
            profileRevision += 1
        } else {
            saveProfilesRegistry()
        }
    }

    func switchProfile(to id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        if activeProfileId == id && !isIncognito { return }
        if !isIncognito {
            saveNow()
        }
        let sharedDownloads = downloads
        let sharedSettings = settings
        activeProfileId = id
        isIncognito = false
        YouTubeAuthManager.setIncognito(false)
        YouTubeAuthManager.shared.switchToProfile(id: id)
        incognitoSearches.removeAll()
        saveProfilesRegistry()
        history = []
        favorites = []
        subscriptions = []
        playlists = []
        bookmarkedShorts = []
        recentSearches = []
        musicRecentSearches = []
        notifications = []
        seenUploadIDs = [:]
        rebuildIndexes()
        load()
        // Keep shared device downloads accessible across profiles and inherit theme/quality if new profile is empty.
        if downloads.isEmpty && !sharedDownloads.isEmpty {
            downloads = sharedDownloads
        } else {
            var seen = Set(downloads.map(\.video.id))
            for dl in sharedDownloads where seen.insert(dl.video.id).inserted {
                downloads.append(dl)
            }
        }
        if !fm.fileExists(atPath: stateFileURL.path) {
            settings = sharedSettings
        }
        GlowNeuroEngine.shared.switchToProfile(id: id, saveCurrent: !isIncognito)
        HomeFeedCache.shared.switchToProfile(id: id)
        profileRevision += 1
    }

    func load() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let snap = try? decoder.decode(Snapshot.self, from: data) else {
            return
        }
        history = snap.history
        favorites = snap.favorites
        subscriptions = snap.subscriptions
        playlists = snap.playlists
        bookmarkedShorts = snap.bookmarkedShorts
        downloads = snap.downloads.filter {
            fm.fileExists(atPath: downloadsDirectory.appendingPathComponent($0.localFileName).path)
        }
        recentSearches = snap.recentSearches
        musicRecentSearches = snap.musicRecentSearches ?? []
        notifications = snap.notifications ?? []
        seenUploadIDs = snap.seenUploadIDs ?? [:]
        settings = snap.settings
        rebuildIndexes()
    }

    func rebuildIndexes() {
        historyByID.removeAll(keepingCapacity: true)
        for entry in history {
            if historyByID[entry.video.id] == nil {
                historyByID[entry.video.id] = entry
            }
        }
        favoriteIDs = Set(favorites.map(\.id))
        bookmarkedShortIDs = Set(bookmarkedShorts.map(\.id))
        rebuildSubscriptionIndex()
        rebuildWatchLaterIndex()
    }

    private func rebuildSubscriptionIndex() {
        subscriptionByID.removeAll(keepingCapacity: true)
        for ch in subscriptions {
            subscriptionByID[ch.id] = ch
        }
    }

    private func rebuildWatchLaterIndex() {
        if let wl = watchLaterPlaylist {
            watchLaterIDs = Set(wl.items.map(\.id))
        } else {
            watchLaterIDs.removeAll(keepingCapacity: true)
        }
    }

    func save() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            self.flushSnapshot(synchronous: false)
        }
    }

    func saveNow() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        flushSnapshot(synchronous: true)
    }

    private func flushSnapshot(synchronous: Bool) {
        let snap = Snapshot(
            history: history,
            favorites: favorites,
            subscriptions: subscriptions,
            playlists: playlists,
            bookmarkedShorts: bookmarkedShorts,
            downloads: downloads,
            recentSearches: recentSearches,
            musicRecentSearches: musicRecentSearches,
            notifications: notifications,
            seenUploadIDs: seenUploadIDs,
            settings: settings
        )
        let targetURL = stateFileURL
        let writeWork: @Sendable () -> Void = {
            let localEncoder = JSONEncoder()
            localEncoder.dateEncodingStrategy = .iso8601
            guard let data = try? localEncoder.encode(snap) else { return }
            try? data.write(to: targetURL, options: [.atomic])
        }
        if synchronous {
            ioQueue.sync(execute: writeWork)
        } else {
            ioQueue.async(execute: writeWork)
        }
    }

    func markAllNotificationsRead() {
        for idx in notifications.indices {
            notifications[idx].isRead = true
        }
        save()
    }

    func addNotification(video: VideoItem, channelName: String) {
        guard !notifications.contains(where: { $0.video.id == video.id }) else { return }
        notifications.insert(NotificationItem(video: video, channelName: channelName, receivedAt: Date(), isRead: false), at: 0)
        if notifications.count > 100 {
            notifications = Array(notifications.prefix(100))
        }
        save()
    }

    // MARK: - History & Resume Positions

    func recordHistory(video: VideoItem, positionSeconds: Double, durationSeconds: Double) {
        guard !isIncognito else { return }
        let ratio = durationSeconds > 0 ? min(1.0, max(0.0, positionSeconds / durationSeconds)) : 0
        let updated: HistoryEntry
        if let idx = history.firstIndex(where: { $0.video.id == video.id }) {
            var entry = history.remove(at: idx)
            entry.video = video
            entry.lastWatchedAt = Date()
            entry.positionSeconds = positionSeconds
            entry.completionRatio = max(entry.completionRatio, ratio)
            entry.watchCount += 1
            updated = entry
        } else {
            updated = HistoryEntry(
                video: video,
                lastWatchedAt: Date(),
                positionSeconds: positionSeconds,
                completionRatio: ratio,
                watchCount: 1
            )
        }
        history.insert(updated, at: 0)
        historyByID[video.id] = updated
        if history.count > 25000 {
            let dropped = history.suffix(from: 25000)
            for item in dropped {
                historyByID.removeValue(forKey: item.video.id)
            }
            history = Array(history.prefix(25000))
        }
        save()
    }

    func historyEntry(for videoId: String) -> HistoryEntry? {
        guard !isIncognito else { return nil }
        return historyByID[videoId]
    }

    func watchProgress(for videoId: String) -> Double {
        guard !isIncognito, let entry = historyByID[videoId] else { return 0 }
        return entry.completionRatio > 0.05 ? min(1.0, entry.completionRatio) : 0
    }

    func resumePosition(for videoId: String) -> Double {
        guard !isIncognito, let entry = historyByID[videoId] else { return 0 }
        if entry.positionSeconds < 10 || entry.completionRatio >= 0.92 { return 0 }
        return entry.positionSeconds
    }

    func clearResumePosition(for videoId: String) {
        guard let idx = history.firstIndex(where: { $0.video.id == videoId }) else { return }
        history[idx].positionSeconds = 0
        history[idx].completionRatio = 0
        historyByID[videoId] = history[idx]
        save()
    }

    func removeHistoryEntry(videoId: String) {
        history.removeAll(where: { $0.video.id == videoId })
        historyByID.removeValue(forKey: videoId)
        save()
    }

    var continueWatching: [HistoryEntry] {
        guard !isIncognito else { return [] }
        return history.filter { !$0.video.isShort && !$0.video.isMusic && $0.positionSeconds > 15 && $0.completionRatio < 0.88 }
    }

    func clearHistory() {
        history.removeAll()
        historyByID.removeAll()
        save()
    }

    // MARK: - Favorites

    func isFavorite(_ videoId: String) -> Bool {
        favoriteIDs.contains(videoId)
    }

    func toggleFavorite(_ video: VideoItem) {
        if let idx = favorites.firstIndex(where: { $0.id == video.id }) {
            favorites.remove(at: idx)
            favoriteIDs.remove(video.id)
        } else {
            favorites.insert(video, at: 0)
            favoriteIDs.insert(video.id)
        }
        save()
    }

    func removeFavorite(videoId: String) {
        favorites.removeAll(where: { $0.id == videoId })
        favoriteIDs.remove(videoId)
        save()
    }

    // MARK: - Bookmarked Shorts

    func isShortBookmarked(_ videoId: String) -> Bool {
        bookmarkedShortIDs.contains(videoId)
    }

    func toggleShortBookmark(_ video: VideoItem) {
        if let idx = bookmarkedShorts.firstIndex(where: { $0.id == video.id }) {
            bookmarkedShorts.remove(at: idx)
            bookmarkedShortIDs.remove(video.id)
        } else {
            bookmarkedShorts.insert(video, at: 0)
            bookmarkedShortIDs.insert(video.id)
        }
        save()
    }

    func removeBookmarkedShort(videoId: String) {
        bookmarkedShorts.removeAll(where: { $0.id == videoId })
        bookmarkedShortIDs.remove(videoId)
        save()
    }

    // MARK: - Subscriptions

    func isSubscribed(_ channelId: String) -> Bool {
        subscriptionByID[channelId] != nil
    }

    func toggleSubscription(_ channel: ChannelInfo) {
        if let idx = subscriptions.firstIndex(where: { $0.id == channel.id }) {
            subscriptions.remove(at: idx)
            subscriptionByID.removeValue(forKey: channel.id)
        } else {
            var copy = channel
            copy.isSubscribed = true
            subscriptions.insert(copy, at: 0)
            subscriptionByID[copy.id] = copy
        }
        save()
    }

    var subscribedChannelIDs: Set<String> {
        Set(subscriptionByID.keys)
    }

    func resolvedChannelAvatar(channelId: String, current: String) -> String {
        if !current.isEmpty { return current }
        guard !channelId.isEmpty, let match = subscriptionByID[channelId] else {
            return ""
        }
        return match.avatarURL
    }

    func resolvedChannelName(channelId: String, current: String) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !trimmed.hasPrefix("UC") && trimmed.lowercased() != "unknown" {
            return trimmed
        }
        if !channelId.isEmpty, let match = subscriptionByID[channelId],
           !match.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return match.name
        }
        return trimmed
    }

    func updateChannelInfo(_ info: ChannelInfo) {
        updateChannelInfoBatch([info])
    }

    func updateChannelInfoBatch(_ infos: [ChannelInfo]) {
        guard !infos.isEmpty else { return }
        var changed = false
        for info in infos {
            guard !info.id.isEmpty,
                  let idx = subscriptions.firstIndex(where: { $0.id == info.id }) else {
                continue
            }
            var existing = subscriptions[idx]
            let newName = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newName.isEmpty && !newName.hasPrefix("UC") && existing.name != newName {
                existing.name = newName
                changed = true
            }
            if !info.avatarURL.isEmpty && existing.avatarURL != info.avatarURL {
                existing.avatarURL = info.avatarURL
                changed = true
            }
            if !info.handle.isEmpty && existing.handle != info.handle {
                existing.handle = info.handle
                changed = true
            }
            if !info.subscriberCountText.isEmpty && existing.subscriberCountText != info.subscriberCountText {
                existing.subscriberCountText = info.subscriberCountText
                changed = true
            }
            if !info.descriptionText.isEmpty && existing.descriptionText != info.descriptionText {
                existing.descriptionText = info.descriptionText
                changed = true
            }
            subscriptions[idx] = existing
        }
        if changed {
            rebuildSubscriptionIndex()
            save()
        }
    }

    /// Lazily fetches missing profile pictures / real names for imported or subscribed channels
    /// in bounded parallel batches of 6 so we never flood InnerTube.
    func hydrateMissingChannelMetadata(maxCount: Int = 24) async {
        guard !isHydratingChannels else { return }
        let missing = Array(subscriptions.filter { ch in
            ch.avatarURL.isEmpty ||
            ch.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            ch.name.hasPrefix("UC")
        }.prefix(maxCount))
        guard !missing.isEmpty else { return }

        isHydratingChannels = true
        defer { isHydratingChannels = false }

        let chunkSize = 6
        var offset = 0
        while offset < missing.count && !Task.isCancelled {
            let end = min(missing.count, offset + chunkSize)
            let chunk = Array(missing[offset..<end])
            offset = end

            var fetched: [ChannelInfo] = []
            await withTaskGroup(of: ChannelInfo?.self) { group in
                for ch in chunk {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let page = try? await InnerTubeService.shared.fetchChannel(channelId: ch.id, fallbackName: ch.name)
                        return page?.info
                    }
                }
                for await info in group {
                    if let info { fetched.append(info) }
                }
            }
            updateChannelInfoBatch(fetched)
        }
    }

    // MARK: - Playlists & Watch Later

    var watchLaterPlaylist: UserPlaylist? {
        playlists.first(where: { $0.name.caseInsensitiveCompare("Watch later") == .orderedSame })
    }

    func isInWatchLater(_ videoId: String) -> Bool {
        watchLaterIDs.contains(videoId)
    }

    func toggleWatchLater(_ video: VideoItem) {
        if let idx = playlists.firstIndex(where: { $0.name.caseInsensitiveCompare("Watch later") == .orderedSame }) {
            if let itemIdx = playlists[idx].items.firstIndex(where: { $0.id == video.id }) {
                playlists[idx].items.remove(at: itemIdx)
                watchLaterIDs.remove(video.id)
            } else {
                playlists[idx].items.insert(video, at: 0)
                watchLaterIDs.insert(video.id)
            }
            save()
        } else {
            playlists.insert(UserPlaylist(name: "Watch later", items: [video]), at: 0)
            watchLaterIDs.insert(video.id)
            save()
        }
    }

    func createPlaylist(name: String, initialVideo: VideoItem? = nil) {
        createPlaylist(name: name, items: initialVideo.map { [$0] } ?? [])
    }

    func createPlaylist(name: String, items: [VideoItem]) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playlists.insert(UserPlaylist(name: trimmed, items: items), at: 0)
        rebuildWatchLaterIndex()
        save()
    }

    func deletePlaylist(id: String) {
        playlists.removeAll(where: { $0.id == id })
        rebuildWatchLaterIndex()
        save()
    }

    func addVideo(_ video: VideoItem, toPlaylist id: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        if !playlists[idx].items.contains(where: { $0.id == video.id }) {
            playlists[idx].items.append(video)
            if playlists[idx].name.caseInsensitiveCompare("Watch later") == .orderedSame {
                watchLaterIDs.insert(video.id)
            }
            save()
        }
    }

    func removeVideo(at offsets: IndexSet, fromPlaylist id: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].items.remove(atOffsets: offsets)
        if playlists[idx].name.caseInsensitiveCompare("Watch later") == .orderedSame {
            rebuildWatchLaterIndex()
        }
        save()
    }

    func moveVideo(from source: IndexSet, to destination: Int, inPlaylist id: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].items.move(fromOffsets: source, toOffset: destination)
        save()
    }

    // MARK: - Offline Downloads

    func download(for videoId: String) -> OfflineDownload? {
        downloads.first(where: { $0.video.id == videoId })
    }

    func localURL(for download: OfflineDownload) -> URL {
        downloadsDirectory.appendingPathComponent(download.localFileName)
    }

    func addDownload(_ item: OfflineDownload) {
        downloads.removeAll(where: { $0.video.id == item.video.id })
        downloads.insert(item, at: 0)
        save()
    }

    func removeDownload(videoId: String) {
        if let existing = downloads.first(where: { $0.video.id == videoId }) {
            try? fm.removeItem(at: localURL(for: existing))
        }
        downloads.removeAll(where: { $0.video.id == videoId })
        save()
    }

    // MARK: - Recent Searches

    func addRecentSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isIncognito {
            addIncognitoSearch(trimmed)
            return
        }
        recentSearches.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        recentSearches.insert(trimmed, at: 0)
        if recentSearches.count > 20 {
            recentSearches = Array(recentSearches.prefix(20))
        }
        save()
    }

    func removeRecentSearch(_ query: String) {
        recentSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        save()
    }

    func clearRecentSearches() {
        recentSearches.removeAll()
        save()
    }

    func addIncognitoSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        incognitoSearches.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        incognitoSearches.insert(trimmed, at: 0)
        if incognitoSearches.count > 12 {
            incognitoSearches = Array(incognitoSearches.prefix(12))
        }
    }

    func removeIncognitoSearch(_ query: String) {
        incognitoSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
    }

    func clearIncognitoSearches() {
        incognitoSearches.removeAll()
    }

    // MARK: - Music Recent Searches (isolated from video search history)

    func addMusicRecentSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isIncognito {
            addMusicIncognitoSearch(trimmed)
            return
        }
        musicRecentSearches.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        musicRecentSearches.insert(trimmed, at: 0)
        if musicRecentSearches.count > 20 {
            musicRecentSearches = Array(musicRecentSearches.prefix(20))
        }
        save()
    }

    func removeMusicRecentSearch(_ query: String) {
        musicRecentSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        save()
    }

    func clearMusicRecentSearches() {
        musicRecentSearches.removeAll()
        save()
    }

    func addMusicIncognitoSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        musicIncognitoSearches.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        musicIncognitoSearches.insert(trimmed, at: 0)
        if musicIncognitoSearches.count > 12 {
            musicIncognitoSearches = Array(musicIncognitoSearches.prefix(12))
        }
    }

    func removeMusicIncognitoSearch(_ query: String) {
        musicIncognitoSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
    }

    func clearMusicIncognitoSearches() {
        musicIncognitoSearches.removeAll()
    }

    // MARK: - Export / Import Backup

    func exportBackupJSON() -> Data? {
        let bundle = GlowBackupBundle(
            history: history,
            favorites: favorites,
            subscriptions: subscriptions,
            playlists: playlists,
            bookmarkedShorts: bookmarkedShorts,
            settings: settings,
            neuroProfileJSON: GlowNeuroEngine.shared.exportJSONString()
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try? enc.encode(bundle)
    }

    func importBackupJSON(_ data: Data) -> Bool {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let bundle = try? dec.decode(GlowBackupBundle.self, from: data) else { return false }
        history = bundle.history
        favorites = bundle.favorites
        subscriptions = bundle.subscriptions
        playlists = bundle.playlists
        bookmarkedShorts = bundle.bookmarkedShorts
        settings = bundle.settings
        if let neuroJSON = bundle.neuroProfileJSON {
            _ = GlowNeuroEngine.shared.importJSONString(neuroJSON)
        }
        rebuildIndexes()
        save()
        return true
    }

    func wipeAllData() {
        for item in downloads {
            try? fm.removeItem(at: localURL(for: item))
        }
        history.removeAll()
        favorites.removeAll()
        subscriptions.removeAll()
        playlists.removeAll()
        bookmarkedShorts.removeAll()
        downloads.removeAll()
        recentSearches.removeAll()
        musicRecentSearches.removeAll()
        incognitoSearches.removeAll()
        musicIncognitoSearches.removeAll()
        rebuildIndexes()
        GlowNeuroEngine.shared.reset()
        save()
    }
}
