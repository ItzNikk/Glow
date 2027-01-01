import Foundation
import Combine
import SwiftUI

struct MusicArtistPreference: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var channelId: String
    var avatarURL: String
    var weight: Double
    var isMuted: Bool
    var updatedAt: Date
}

struct MusicLanguagePreference: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var weight: Double
    var updatedAt: Date
}

/// Per-profile persisted store for user-customized Music artists and song languages.
@MainActor
final class MusicTasteStore: ObservableObject {
    static let shared = MusicTasteStore()

    static let supportedLanguages: [String] = [
        "English", "Hindi", "Punjabi", "Haryanvi", "Urdu", "Tamil",
        "Telugu", "Bengali", "Marathi", "Gujarati", "Malayalam", "Kannada",
        "Spanish", "Korean", "Japanese", "French", "Arabic", "Portuguese",
        "German", "Italian", "Indonesian", "Instrumental"
    ]

    static let minWeight: Double = 1.0
    static let maxWeight: Double = 10.0
    nonisolated static let defaultArtistWeight: Double = 7.0
    nonisolated static let defaultLanguageWeight: Double = 7.0

    @Published private(set) var artists: [MusicArtistPreference] = []
    @Published private(set) var languages: [MusicLanguagePreference] = []
    @Published private(set) var revision: Int = 0

    private var trackLanguageHints: [String: String] = [:]
    private var hintOrder: [String] = []
    private var loadedProfileId: String
    private var cancellables = Set<AnyCancellable>()
    private var pendingSaveTask: Task<Void, Never>?
    private let ioQueue = DispatchQueue(label: "io.github.glow.musictaste.io", qos: .utility)

    private struct Snapshot: Codable {
        var artists: [MusicArtistPreference] = []
        var languages: [MusicLanguagePreference] = []
        var trackLanguageHints: [String: String] = [:]
        var hintOrder: [String] = []
    }

    private init() {
        loadedProfileId = LocalStore.shared.activeProfileId
        loadFromDisk(for: loadedProfileId)

        LocalStore.shared.$activeProfileId
            .dropFirst()
            .sink { [weak self] newId in
                self?.switchToProfile(id: newId)
            }
            .store(in: &cancellables)
    }

    // MARK: - Derived Views

    var preferredArtists: [MusicArtistPreference] {
        syncProfileIfNeeded()
        return artists
            .filter { !$0.isMuted }
            .sorted {
                if $0.weight != $1.weight { return $0.weight > $1.weight }
                return $0.updatedAt > $1.updatedAt
            }
    }

    var mutedArtists: [MusicArtistPreference] {
        syncProfileIfNeeded()
        return artists
            .filter(\.isMuted)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var preferredLanguages: [MusicLanguagePreference] {
        syncProfileIfNeeded()
        return languages
    }

    var hasCustomTaste: Bool {
        syncProfileIfNeeded()
        return !artists.isEmpty || !languages.isEmpty
    }

    var summaryLabel: String {
        syncProfileIfNeeded()
        let artistCount = artists.filter { !$0.isMuted }.count
        let mutedCount = artists.filter(\.isMuted).count
        let langNames = languages.prefix(2).map(\.name)
        var parts: [String] = []
        if artistCount > 0 {
            parts.append(artistCount == 1 ? "1 artist" : "\(artistCount) artists")
        }
        if !langNames.isEmpty {
            let extra = languages.count > 2 ? " +\(languages.count - 2)" : ""
            parts.append(langNames.joined(separator: ", ") + extra)
        }
        if mutedCount > 0 {
            parts.append(mutedCount == 1 ? "1 muted" : "\(mutedCount) muted")
        }
        return parts.isEmpty ? "Artists & languages" : parts.joined(separator: " · ")
    }

    // MARK: - Normalization & Lookup

    static func normalizedLanguage(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func syncProfileIfNeeded(_ profileId: String? = nil) {
        let target = profileId ?? LocalStore.shared.activeProfileId
        if target != loadedProfileId {
            switchToProfile(id: target)
        }
    }

    func artistPreference(forName name: String, channelId: String = "") -> MusicArtistPreference? {
        syncProfileIfNeeded()
        let cleanId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanId.isEmpty,
           let byChannel = artists.first(where: { !$0.channelId.isEmpty && $0.channelId == cleanId }) {
            return byChannel
        }
        let key = MusicTaste.normalizedArtist(name)
        guard !key.isEmpty else { return nil }
        return artists.first(where: { $0.id == key })
    }

    func isMuted(name: String, channelId: String = "") -> Bool {
        artistPreference(forName: name, channelId: channelId)?.isMuted == true
    }

    func isLanguageSelected(_ name: String) -> Bool {
        syncProfileIfNeeded()
        let key = Self.normalizedLanguage(name)
        return languages.contains(where: { $0.id == key })
    }

    func languageHint(for videoId: String) -> String? {
        syncProfileIfNeeded()
        return trackLanguageHints[videoId]
    }

    var allLanguageHints: [String: String] {
        syncProfileIfNeeded()
        return trackLanguageHints
    }

    // MARK: - Editable Artists

    func addOrBoostArtist(
        name: String,
        channelId: String = "",
        avatarURL: String = "",
        weight: Double = defaultArtistWeight
    ) {
        syncProfileIfNeeded()
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = MusicTaste.normalizedArtist(display)
        guard !key.isEmpty else { return }

        let clamped = clampWeight(weight)
        let cleanChannelId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAvatar = avatarURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = existingArtistIndex(key: key, channelId: cleanChannelId) {
            artists[idx].name = display
            if !cleanChannelId.isEmpty { artists[idx].channelId = cleanChannelId }
            if !cleanAvatar.isEmpty { artists[idx].avatarURL = cleanAvatar }
            artists[idx].weight = clamped
            artists[idx].isMuted = false
            artists[idx].updatedAt = Date()
        } else {
            let pref = MusicArtistPreference(
                id: key,
                name: display,
                channelId: cleanChannelId,
                avatarURL: cleanAvatar,
                weight: clamped,
                isMuted: false,
                updatedAt: Date()
            )
            artists.insert(pref, at: 0)
        }
        commitChange()
    }

    func setArtistWeight(id: String, weight: Double) {
        syncProfileIfNeeded()
        guard let idx = artists.firstIndex(where: { $0.id == id }) else { return }
        let clamped = clampWeight(weight)
        guard abs(artists[idx].weight - clamped) > 0.01 || artists[idx].isMuted else { return }
        artists[idx].weight = clamped
        artists[idx].isMuted = false
        artists[idx].updatedAt = Date()
        commitChange()
    }

    func updateArtistMetadata(
        forName name: String,
        channelId: String,
        avatarURL: String
    ) {
        syncProfileIfNeeded()
        let key = MusicTaste.normalizedArtist(name)
        guard let idx = existingArtistIndex(key: key, channelId: channelId) else { return }
        var changed = false
        let cleanId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAvatar = avatarURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanId.isEmpty && artists[idx].channelId.isEmpty {
            artists[idx].channelId = cleanId
            changed = true
        }
        if !cleanAvatar.isEmpty && artists[idx].avatarURL != cleanAvatar {
            artists[idx].avatarURL = cleanAvatar
            changed = true
        }
        if changed {
            scheduleSave()
        }
    }

    func muteArtist(name: String, channelId: String = "", avatarURL: String = "") {
        syncProfileIfNeeded()
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = MusicTaste.normalizedArtist(display)
        guard !key.isEmpty else { return }

        let cleanChannelId = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAvatar = avatarURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = existingArtistIndex(key: key, channelId: cleanChannelId) {
            artists[idx].isMuted = true
            if !cleanChannelId.isEmpty { artists[idx].channelId = cleanChannelId }
            if !cleanAvatar.isEmpty { artists[idx].avatarURL = cleanAvatar }
            artists[idx].updatedAt = Date()
        } else {
            let pref = MusicArtistPreference(
                id: key,
                name: display,
                channelId: cleanChannelId,
                avatarURL: cleanAvatar,
                weight: Self.defaultArtistWeight,
                isMuted: true,
                updatedAt: Date()
            )
            artists.insert(pref, at: 0)
        }
        commitChange()
    }

    func unmuteArtist(id: String, weight: Double = defaultArtistWeight) {
        syncProfileIfNeeded()
        guard let idx = artists.firstIndex(where: { $0.id == id }) else { return }
        artists[idx].isMuted = false
        artists[idx].weight = clampWeight(weight)
        artists[idx].updatedAt = Date()
        commitChange()
    }

    func removeArtist(id: String) {
        syncProfileIfNeeded()
        let before = artists.count
        artists.removeAll(where: { $0.id == id })
        if artists.count != before {
            commitChange()
        }
    }

    // MARK: - Editable Languages

    func toggleLanguage(_ name: String, defaultWeight: Double = defaultLanguageWeight) {
        syncProfileIfNeeded()
        let key = Self.normalizedLanguage(name)
        guard !key.isEmpty else { return }
        if languages.contains(where: { $0.id == key }) {
            removeLanguage(id: key)
        } else {
            addLanguage(name, weight: defaultWeight)
        }
    }

    func addLanguage(_ name: String, weight: Double = defaultLanguageWeight) {
        syncProfileIfNeeded()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.normalizedLanguage(trimmed)
        guard !key.isEmpty else { return }
        let clamped = clampWeight(weight)
        let canonicalName = Self.supportedLanguages.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) ?? trimmed
        if let idx = languages.firstIndex(where: { $0.id == key }) {
            languages[idx].name = canonicalName
            languages[idx].weight = clamped
            languages[idx].updatedAt = Date()
        } else {
            languages.append(
                MusicLanguagePreference(
                    id: key,
                    name: canonicalName,
                    weight: clamped,
                    updatedAt: Date()
                )
            )
        }
        commitChange()
    }

    func setLanguageWeight(id: String, weight: Double) {
        syncProfileIfNeeded()
        guard let idx = languages.firstIndex(where: { $0.id == id }) else { return }
        let clamped = clampWeight(weight)
        guard abs(languages[idx].weight - clamped) > 0.01 else { return }
        languages[idx].weight = clamped
        languages[idx].updatedAt = Date()
        commitChange()
    }

    func moveLanguages(from source: IndexSet, to destination: Int) {
        syncProfileIfNeeded()
        languages.move(fromOffsets: source, toOffset: destination)
        commitChange()
    }

    func moveLanguage(id: String, direction: Int) {
        syncProfileIfNeeded()
        guard let idx = languages.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + direction
        guard languages.indices.contains(target) else { return }
        languages.swapAt(idx, target)
        commitChange()
    }

    func removeLanguage(id: String) {
        syncProfileIfNeeded()
        let before = languages.count
        languages.removeAll(where: { $0.id == id })
        if languages.count != before {
            commitChange()
        }
    }

    // MARK: - Language Hints & Reset

    func recordTrackLanguageHints(_ items: [VideoItem], language: String) {
        guard !LocalStore.shared.isIncognito else { return }
        syncProfileIfNeeded()
        let key = Self.normalizedLanguage(language)
        guard !key.isEmpty else { return }
        var changed = false
        for item in items where !item.id.isEmpty {
            if trackLanguageHints[item.id] != key {
                trackLanguageHints[item.id] = key
                hintOrder.removeAll(where: { $0 == item.id })
                hintOrder.append(item.id)
                changed = true
            }
        }
        if hintOrder.count > 300 {
            let overflow = hintOrder.count - 300
            for oldId in hintOrder.prefix(overflow) {
                trackLanguageHints.removeValue(forKey: oldId)
            }
            hintOrder.removeFirst(overflow)
        }
        if changed {
            scheduleSave()
        }
    }

    func resetAll() {
        syncProfileIfNeeded()
        artists = []
        languages = []
        trackLanguageHints = [:]
        hintOrder = []
        revision += 1
        saveNow(for: loadedProfileId)
    }

    // MARK: - Profile & Persistence

    private func switchToProfile(id: String) {
        guard id != loadedProfileId else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        saveNow(for: loadedProfileId)
        loadedProfileId = id
        loadFromDisk(for: id)
        revision += 1
    }

    private func existingArtistIndex(key: String, channelId: String) -> Int? {
        if !channelId.isEmpty,
           let idx = artists.firstIndex(where: { !$0.channelId.isEmpty && $0.channelId == channelId }) {
            return idx
        }
        return artists.firstIndex(where: { $0.id == key })
    }

    private func clampWeight(_ value: Double) -> Double {
        min(Self.maxWeight, max(Self.minWeight, (value * 2).rounded() / 2))
    }

    private func commitChange() {
        revision += 1
        scheduleSave()
    }

    private func fileURL(for profileId: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlowData", isDirectory: true)
        let dir = profileId == GlowProfile.defaultID
            ? base
            : base
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(profileId, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("music_taste.json")
    }

    private func loadFromDisk(for profileId: String) {
        let url = fileURL(for: profileId)
        guard let data = try? Data(contentsOf: url) else {
            artists = []
            languages = []
            trackLanguageHints = [:]
            hintOrder = []
            return
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let snap = try? dec.decode(Snapshot.self, from: data) else {
            artists = []
            languages = []
            trackLanguageHints = [:]
            hintOrder = []
            return
        }
        artists = snap.artists
        languages = snap.languages
        trackLanguageHints = snap.trackLanguageHints
        hintOrder = snap.hintOrder
    }

    private func scheduleSave() {
        let profileId = loadedProfileId
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            self.saveNow(for: profileId)
        }
    }

    private func saveNow(for profileId: String) {
        let snap = Snapshot(
            artists: artists,
            languages: languages,
            trackLanguageHints: trackLanguageHints,
            hintOrder: hintOrder
        )
        let targetURL = fileURL(for: profileId)
        ioQueue.async {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            guard let data = try? enc.encode(snap) else { return }
            try? data.write(to: targetURL, options: [.atomic])
        }
    }
}
