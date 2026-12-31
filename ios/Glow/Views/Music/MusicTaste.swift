import Foundation

struct MusicTaste {
    private var songs: [String: Double] = [:]
    private var artists: [String: Double] = [:]
    private var recent = Set<String>()
    private var skipped = Set<String>()

    static func normalizedArtist(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in [" - topic", " vevo", " official"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name
    }

    @MainActor
    init(store: LocalStore) {
        guard !store.isIncognito else { return }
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
        artists[""] = nil
    }

    func artistAffinity(for name: String) -> Double {
        let key = Self.normalizedArtist(name)
        guard !key.isEmpty else { return 0 }
        return artists[key, default: 0]
    }

    func rank(_ tracks: [VideoItem], limit: Int, seedArtist: String? = nil) -> [VideoItem] {
        guard limit > 0, !tracks.isEmpty else { return [] }
        let normalizedSeed = seedArtist.map(Self.normalizedArtist) ?? ""
        var seen = Set<String>()
        var candidates = tracks.compactMap { track -> (track: VideoItem, artist: String, score: Double)? in
            guard !track.isLive, !track.isShort, seen.insert(track.id).inserted else { return nil }
            let artist = Self.normalizedArtist(track.channelName)
            let affinity = max(-4, min(10, artists[artist, default: 0]))
            let seedBoost: Double = (!normalizedSeed.isEmpty && artist == normalizedSeed) ? 1.5 : 0
            let songScore = songs[track.id, default: 0]
            let recentPenalty: Double = recent.contains(track.id) ? 6.5 : 0
            let skipPenalty: Double = skipped.contains(track.id) ? 3.5 : 0
            let score = affinity + seedBoost + songScore - recentPenalty - skipPenalty
            return (track: track, artist: artist, score: score)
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
}
