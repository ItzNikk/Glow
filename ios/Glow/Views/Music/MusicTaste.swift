import Foundation

struct MusicTaste {
    private var songs: [String: Int] = [:]
    private var artists: [String: Int] = [:]
    private var recent = Set<String>()

    @MainActor
    init(store: LocalStore) {
        guard !store.isIncognito else { return }
        for track in store.favorites where track.isMusic {
            songs[track.id] = 8
            artists[track.channelName.lowercased(), default: 0] += 4
        }
        for entry in store.history.lazy.filter({ $0.video.isMusic }).prefix(100) {
            let track = entry.video
            if recent.count < 5 { recent.insert(track.id) }
            if entry.completionRatio >= 0.6 {
                songs[track.id, default: 0] += 4
                artists[track.channelName.lowercased(), default: 0] += 2
            } else if entry.completionRatio < 0.12 && track.durationSeconds > 0 {
                songs[track.id, default: 0] -= 5
            }
        }
        artists[""] = nil
    }

    func rank(_ tracks: [VideoItem], limit: Int) -> [VideoItem] {
        var candidates = tracks.filter { !$0.isLive && !$0.isShort }.map { track in
            let artist = track.channelName.lowercased()
            let affinity = min(8, artists[artist, default: 0])
            let score = affinity + songs[track.id, default: 0] - (recent.contains(track.id) ? 6 : 0)
            return (track: track, artist: artist, score: score)
        }.sorted { $0.score > $1.score }
        var result: [VideoItem] = []
        var previous: String?
        while !candidates.isEmpty && result.count < limit {
            let discovery = result.count % 3 == 2
            let index = candidates.firstIndex {
                $0.artist != previous && (!discovery || songs[$0.track.id] == nil)
            } ?? candidates.firstIndex { $0.artist != previous } ?? 0
            let item = candidates.remove(at: index)
            previous = item.artist
            result.append(item.track)
        }
        return result
    }
}
