import Foundation
import NaturalLanguage

struct MusicTaste {
    private var songs: [String: Double] = [:]
    private var artists: [String: Double] = [:]
    private var recent = Set<String>()
    private var skipped = Set<String>()

    private var preferredArtistsByKey: [String: Double] = [:]
    private var preferredArtistsByChannelId: [String: Double] = [:]
    private var preferredArtistPhrases: [(phrase: String, weight: Double)] = []

    private var mutedArtistKeys = Set<String>()
    private var mutedChannelIds = Set<String>()
    private var mutedArtistPhrases: [String] = []

    private var preferredLanguages: [(id: String, weight: Double, orderBonus: Double)] = []
    private var preferredLanguageSet = Set<String>()
    private var trackLanguageHints: [String: String] = [:]

    static func normalizedArtist(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var stripped = true
        while stripped {
            stripped = false
            for suffix in [" - topic", " vevo", " official"] where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
                name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }
        return name
    }

    @MainActor
    init(store: LocalStore, extraLanguageHints: [String: String] = [:]) {
        guard !store.isIncognito else { return }

        let tasteStore = MusicTasteStore.shared
        tasteStore.syncProfileIfNeeded(store.activeProfileId)

        for track in store.favorites where track.isMusic {
            songs[track.id, default: 0] += 8
            let artist = Self.normalizedArtist(track.channelName)
            if !artist.isEmpty { artists[artist, default: 0] += 4 }
        }
        for (idx, entry) in store.history.lazy.filter({ $0.video.isMusic }).prefix(120).enumerated() {
            let track = entry.video
            let artist = Self.normalizedArtist(track.channelName)
            // Gentle recency decay so recent listens steer recommendations more strongly.
            let recency = max(0.35, 1.0 - (Double(idx) / 160.0))
            if recent.count < 6 { recent.insert(track.id) }
            if entry.completionRatio >= 0.75 {
                songs[track.id, default: 0] += 4.5 * recency
                if !artist.isEmpty { artists[artist, default: 0] += 2.5 * recency }
            } else if entry.completionRatio >= 0.45 {
                songs[track.id, default: 0] += 2.5 * recency
                if !artist.isEmpty { artists[artist, default: 0] += 1.5 * recency }
            } else if entry.completionRatio < 0.12 && track.durationSeconds > 20 {
                songs[track.id, default: 0] -= 5.0 * recency
                if !artist.isEmpty { artists[artist, default: 0] -= 1.2 * recency }
                if idx < 25 { skipped.insert(track.id) }
            }
        }

        for pref in tasteStore.preferredArtists {
            let key = pref.id
            let boost = pref.weight * 1.4
            preferredArtistsByKey[key] = boost
            artists[key, default: 0] += boost
            if !pref.channelId.isEmpty {
                preferredArtistsByChannelId[pref.channelId] = boost
            }
            if key.count >= 3 {
                preferredArtistPhrases.append((phrase: key, weight: pref.weight * 0.9))
            }
        }

        for muted in tasteStore.mutedArtists {
            mutedArtistKeys.insert(muted.id)
            artists[muted.id] = -12.0
            if !muted.channelId.isEmpty {
                mutedChannelIds.insert(muted.channelId)
            }
            if muted.id.count >= 3 {
                mutedArtistPhrases.append(muted.id)
            }
        }

        for (idx, lang) in tasteStore.preferredLanguages.enumerated() {
            let orderBonus = max(0.0, 0.8 - Double(idx) * 0.2)
            preferredLanguages.append((id: lang.id, weight: lang.weight, orderBonus: orderBonus))
            preferredLanguageSet.insert(lang.id)
        }

        trackLanguageHints = tasteStore.allLanguageHints
        for (videoId, lang) in extraLanguageHints {
            trackLanguageHints[videoId] = MusicTasteStore.normalizedLanguage(lang)
        }

        artists[""] = nil
    }

    func artistAffinity(for name: String) -> Double {
        let key = Self.normalizedArtist(name)
        guard !key.isEmpty else { return 0 }
        if mutedArtistKeys.contains(key) { return -12.0 }
        return artists[key, default: 0]
    }

    func isMutedTrack(_ track: VideoItem) -> Bool {
        if !track.channelId.isEmpty && mutedChannelIds.contains(track.channelId) {
            return true
        }
        let artist = Self.normalizedArtist(track.channelName)
        if !artist.isEmpty && mutedArtistKeys.contains(artist) {
            return true
        }
        if !mutedArtistPhrases.isEmpty {
            let haystack = (track.title + " " + track.channelName).lowercased()
            for phrase in mutedArtistPhrases where Self.containsWholePhrase(phrase, in: haystack) {
                return true
            }
        }
        return false
    }

    func languageScore(for track: VideoItem) -> Double {
        guard !preferredLanguages.isEmpty else { return 0 }

        if let hint = resolvedLanguageHint(for: track),
           let pref = preferredLanguages.first(where: { $0.id == hint }) {
            return pref.weight * 1.25 + pref.orderBonus
        }

        let detection = MusicLanguageDetector.detect(track: track, customLanguages: preferredLanguageSet)
        var bestMatch = 0.0
        for pref in preferredLanguages where detection.matched.contains(pref.id) {
            let candidate = pref.weight * 1.15 + pref.orderBonus
            if candidate > bestMatch {
                bestMatch = candidate
            }
        }
        if bestMatch > 0 {
            return bestMatch
        }

        // Only demote when we are confident the track belongs to a different language.
        if let confidentOther = detection.confidentPrimary,
           !preferredLanguageSet.contains(confidentOther) {
            return -4.5
        }
        return 0
    }

    func score(for track: VideoItem, seedArtist: String? = nil, includeRecentPenalty: Bool = true) -> Double {
        let normalizedSeed = seedArtist.map(Self.normalizedArtist) ?? ""
        let artist = Self.normalizedArtist(track.channelName)

        var artistScore = artists[artist, default: 0]
        if !track.channelId.isEmpty, let channelBoost = preferredArtistsByChannelId[track.channelId] {
            artistScore = max(artistScore, channelBoost)
        } else if preferredArtistsByKey[artist] == nil && !preferredArtistPhrases.isEmpty {
            let loweredTitle = track.title.lowercased()
            for item in preferredArtistPhrases where Self.containsWholePhrase(item.phrase, in: loweredTitle) {
                artistScore += item.weight
                break
            }
        }

        let clampedArtist = max(-12.0, min(18.0, artistScore))
        let seedBoost: Double = (!normalizedSeed.isEmpty && artist == normalizedSeed) ? 1.5 : 0
        let songScore = songs[track.id, default: 0]
        let langScore = languageScore(for: track)
        let recentPenalty: Double = (includeRecentPenalty && recent.contains(track.id)) ? 6.5 : 0
        let skipPenalty: Double = skipped.contains(track.id) ? 3.5 : 0
        return clampedArtist + seedBoost + songScore + langScore - recentPenalty - skipPenalty
    }

    func continuationTracks(_ tracks: [VideoItem], after seed: VideoItem) -> [VideoItem] {
        let tags: Set<String> = ["chill", "acoustic", "remix", "live", "party", "lofi", "sad", "dance", "rap", "rock", "ambient", "instrumental", "romantic", "slowed"]
        let mood = tags.intersection(GlowTextTokenizer.tokenize(seed.title))
        let language = MusicLanguageDetector.detect(track: seed, customLanguages: preferredLanguageSet).confidentPrimary
        let candidates = rank(tracks.filter { $0.id != seed.id }, limit: 24, seedArtist: seed.channelName)
        return candidates.enumerated().map { index, track -> (VideoItem, Int) in
            let similar = !mood.isDisjoint(with: GlowTextTokenizer.tokenize(track.title))
            let sameLanguage = language != nil && MusicLanguageDetector.detect(track: track, customLanguages: preferredLanguageSet).confidentPrimary == language
            return (track, (similar ? 8 : 0) + (sameLanguage ? 6 : 0) - index)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    func rank(_ tracks: [VideoItem], limit: Int, seedArtist: String? = nil) -> [VideoItem] {
        rankInternal(tracks, limit: limit, seedArtist: seedArtist, includeRecentPenalty: true)
    }

    func rankForShelf(_ tracks: [VideoItem], limit: Int) -> [VideoItem] {
        rankInternal(tracks, limit: limit, seedArtist: nil, includeRecentPenalty: false)
    }

    // MARK: - Helpers

    private func rankInternal(
        _ tracks: [VideoItem],
        limit: Int,
        seedArtist: String?,
        includeRecentPenalty: Bool
    ) -> [VideoItem] {
        guard limit > 0, !tracks.isEmpty else { return [] }
        var seen = Set<String>()
        var candidates = tracks.compactMap { track -> (track: VideoItem, artist: String, score: Double)? in
            guard !track.isLive, !track.isShort, seen.insert(track.id).inserted else { return nil }
            guard !isMutedTrack(track) else { return nil }
            let artist = Self.normalizedArtist(track.channelName)
            let total = score(for: track, seedArtist: seedArtist, includeRecentPenalty: includeRecentPenalty)
            return (track: track, artist: artist, score: total)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.track.viewCount > rhs.track.viewCount
        }

        var result: [VideoItem] = []
        result.reserveCapacity(min(limit, candidates.count))
        var previousArtist: String?
        while !candidates.isEmpty && result.count < limit {
            let discovery = result.count % 3 == 2
            let index = candidates.firstIndex {
                $0.artist != previousArtist && (!discovery || (songs[$0.track.id] == nil && !skipped.contains($0.track.id)))
            } ?? candidates.firstIndex {
                $0.artist != previousArtist
            } ?? 0
            let item = candidates.remove(at: index)
            if !item.artist.isEmpty { previousArtist = item.artist }
            result.append(item.track)
        }
        return result
    }

    private func resolvedLanguageHint(for track: VideoItem) -> String? {
        trackLanguageHints[track.id]
    }

    fileprivate static func containsWholePhrase(_ phrase: String, in lowercasedText: String) -> Bool {
        guard !phrase.isEmpty, !lowercasedText.isEmpty else { return false }
        var searchRange = lowercasedText.startIndex..<lowercasedText.endIndex
        while let found = lowercasedText.range(of: phrase, range: searchRange) {
            let validStart: Bool = {
                guard found.lowerBound > lowercasedText.startIndex else { return true }
                let prev = lowercasedText[lowercasedText.index(before: found.lowerBound)]
                return !prev.isLetter && !prev.isNumber
            }()
            let validEnd: Bool = {
                guard found.upperBound < lowercasedText.endIndex else { return true }
                let next = lowercasedText[found.upperBound]
                return !next.isLetter && !next.isNumber
            }()
            if validStart && validEnd {
                return true
            }
            searchRange = found.upperBound..<lowercasedText.endIndex
        }
        return false
    }
}

private enum MusicLanguageDetector {
    struct Detection {
        var matched = Set<String>()
        var confidentPrimary: String?
    }

    private static let keywordAliases: [String: [String]] = [
        "hindi": ["hindi", "bollywood", "desi", "hindustani"],
        "punjabi": ["punjabi", "bhangra", "pollywood"],
        "haryanvi": ["haryanvi"],
        "urdu": ["urdu", "qawwali", "ghazal", "coke studio"],
        "tamil": ["tamil", "kollywood"],
        "telugu": ["telugu", "tollywood"],
        "bengali": ["bengali", "bangla"],
        "marathi": ["marathi", "lavani"],
        "gujarati": ["gujarati", "garba"],
        "malayalam": ["malayalam", "mollywood"],
        "kannada": ["kannada", "sandalwood"],
        "english": ["english"],
        "spanish": ["spanish", "espanol", "español", "latino", "reggaeton", "bachata", "corridos"],
        "korean": ["korean", "k-pop", "kpop"],
        "japanese": ["japanese", "j-pop", "jpop", "city pop", "anime ost"],
        "french": ["french", "français", "francais", "chanson"],
        "arabic": ["arabic", "khaleeji"],
        "portuguese": ["portuguese", "português", "sertanejo", "bossa nova"],
        "german": ["german", "deutsch", "schlager"],
        "italian": ["italian", "italiano"],
        "indonesian": ["indonesian", "indonesia", "dangdut"],
        "instrumental": ["instrumental", "lofi", "lo-fi", "ambient", "orchestral", "soundtrack"]
    ]

    static func detect(track: VideoItem, customLanguages: Set<String>) -> Detection {
        var detection = Detection()
        let combined = [track.title, track.channelName, track.descriptionSnippet]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let lower = combined.lowercased()

        // 1. Unicode script detection (high confidence even on short titles).
        var hasKana = false
        var hasCJK = false
        for scalar in combined.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x0900...0x097F:
                detection.matched.insert("hindi")
                detection.matched.insert("marathi")
                detection.confidentPrimary = detection.confidentPrimary ?? "hindi"
            case 0x0A00...0x0A7F:
                detection.matched.insert("punjabi")
                detection.confidentPrimary = detection.confidentPrimary ?? "punjabi"
            case 0x0980...0x09FF:
                detection.matched.insert("bengali")
                detection.confidentPrimary = detection.confidentPrimary ?? "bengali"
            case 0x0A80...0x0AFF:
                detection.matched.insert("gujarati")
                detection.confidentPrimary = detection.confidentPrimary ?? "gujarati"
            case 0x0B80...0x0BFF:
                detection.matched.insert("tamil")
                detection.confidentPrimary = detection.confidentPrimary ?? "tamil"
            case 0x0C00...0x0C7F:
                detection.matched.insert("telugu")
                detection.confidentPrimary = detection.confidentPrimary ?? "telugu"
            case 0x0C80...0x0CFF:
                detection.matched.insert("kannada")
                detection.confidentPrimary = detection.confidentPrimary ?? "kannada"
            case 0x0D00...0x0D7F:
                detection.matched.insert("malayalam")
                detection.confidentPrimary = detection.confidentPrimary ?? "malayalam"
            case 0x0600...0x06FF:
                detection.matched.insert("arabic")
                detection.matched.insert("urdu")
                detection.confidentPrimary = detection.confidentPrimary ?? "arabic"
            case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F:
                detection.matched.insert("korean")
                detection.confidentPrimary = detection.confidentPrimary ?? "korean"
            case 0x3040...0x30FF:
                hasKana = true
                detection.matched.insert("japanese")
                detection.confidentPrimary = "japanese"
            case 0x4E00...0x9FFF:
                hasCJK = true
            case 0x0400...0x04FF:
                detection.matched.insert("russian")
                detection.confidentPrimary = detection.confidentPrimary ?? "russian"
            default:
                break
            }
        }
        if hasCJK && !hasKana {
            detection.matched.insert("chinese")
            detection.matched.insert("mandarin")
            detection.matched.insert("cantonese")
            detection.confidentPrimary = detection.confidentPrimary ?? "chinese"
        }

        // 2. Explicit language & genre keywords.
        for (lang, phrases) in keywordAliases {
            if phrases.contains(where: { MusicTaste.containsWholePhrase($0, in: lower) }) {
                detection.matched.insert(lang)
                detection.confidentPrimary = detection.confidentPrimary ?? lang
            }
        }
        for custom in customLanguages where keywordAliases[custom] == nil && custom.count >= 3 {
            if MusicTaste.containsWholePhrase(custom, in: lower) {
                detection.matched.insert(custom)
                detection.confidentPrimary = detection.confidentPrimary ?? custom
            }
        }

        // 3. NaturalLanguage identification for longer Latin/mixed titles.
        let sample = track.descriptionSnippet.isEmpty ? track.title : "\(track.title) \(track.descriptionSnippet)"
        if sample.count >= 10 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            if let dominant = recognizer.dominantLanguage,
               let mapped = mapNLLanguage(dominant) {
                let confidence = recognizer.languageHypotheses(withMaximum: 2)[dominant] ?? 0
                if confidence >= 0.55 {
                    detection.matched.insert(mapped)
                    if confidence >= 0.72 && detection.confidentPrimary == nil {
                        detection.confidentPrimary = mapped
                    }
                }
            }
        }

        return detection
    }

    private static func mapNLLanguage(_ language: NLLanguage) -> String? {
        switch language.rawValue {
        case "en": return "english"
        case "hi": return "hindi"
        case "pa": return "punjabi"
        case "ur": return "urdu"
        case "ta": return "tamil"
        case "te": return "telugu"
        case "bn": return "bengali"
        case "mr": return "marathi"
        case "gu": return "gujarati"
        case "ml": return "malayalam"
        case "kn": return "kannada"
        case "es": return "spanish"
        case "ko": return "korean"
        case "ja": return "japanese"
        case "fr": return "french"
        case "ar": return "arabic"
        case "pt": return "portuguese"
        case "de": return "german"
        case "it": return "italian"
        case "id": return "indonesian"
        case "ru": return "russian"
        case "tr": return "turkish"
        case "zh", "zh-Hans", "zh-Hant": return "chinese"
        default: return nil
        }
    }
}
