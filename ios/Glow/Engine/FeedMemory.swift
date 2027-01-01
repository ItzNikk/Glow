import Foundation
import NaturalLanguage

// Inspired by Flow Android Client (https://github.com/Flow-Tube/Flow).
// Persisted inside the active profile's existing brain file.
struct FeedMemory: Codable, Sendable {
    var seen: [String: Date] = [:]
    var rest: [String: Date] = [:]
    var sources: [String] = []
    var neighbours: [String: [String]] = [:]
    var reels: [String: Double] = [:]
    var recent: [String] = []
    var lengths: [Int] = []
    var languages: [String] = []
    var watched: [String] = []

    func visibleCounts(_ counts: [String: Int]) -> [String: Int] {
        let now = Date()
        return counts.filter { id, count in
            guard let date = seen[id] else { return false }
            return now.timeIntervalSince(date) < (count >= 5 ? 172800 : 604800)
        }
    }

    mutating func watch(_ video: VideoItem) {
        guard !watched.contains(video.id) else { return }
        watched = Array((watched + [video.id]).suffix(60))
        recent = Array((recent + [video.channelId]).suffix(10))
        if video.durationSeconds > 0 {
            lengths = Array((lengths + [video.durationSeconds]).suffix(60))
        }
        if let language = NLLanguageRecognizer.dominantLanguage(for: video.title) {
            languages = Array((languages + [language.rawValue]).suffix(50))
        }
    }

    func adjustment(_ video: VideoItem, related: Set<String>) -> Double {
        var score = related.contains(video.channelId) ? 0.09 : 0
        if !video.channelId.isEmpty {
            score -= 0.04 * Double(recent.filter { $0 == video.channelId }.count)
        }
        if lengths.count >= 8 && video.durationSeconds > 0 {
            let shorter = lengths.filter { $0 < video.durationSeconds }.count
            let longer = lengths.filter { $0 > video.durationSeconds }.count
            if max(shorter, longer) > lengths.count * 7 / 8 { score -= 0.045 }
        }
        if languages.count >= 6, let lang = NLLanguageRecognizer.dominantLanguage(for: video.title) {
            score += 0.08 * Double(languages.filter { $0 == lang.rawValue }.count) / Double(languages.count)
        }
        return score
    }

    var relatedChannels: Set<String> {
        var hits = [String: Int]()
        for ids in neighbours.values {
            for id in ids { hits[id, default: 0] += 1 }
        }
        return Set(hits.compactMap { $0.value >= 2 ? $0.key : nil })
    }

    @MainActor func seeds(store: LocalStore, snapshot: GlowNeuroEngine.RankSnapshot) -> [VideoItem] {
        let history = store.history.prefix(120).filter { $0.completionRatio >= 0.5 }.map(\.video)
        let saved = store.playlists.prefix(8).flatMap { $0.items.prefix(6) }
        var pool = Array(history.prefix(1))
        pool.append(contentsOf: store.favorites.prefix(16).shuffled().prefix(1))
        pool.append(contentsOf: saved.shuffled().prefix(1))
        pool.append(contentsOf: history.shuffled())
        var topics = Set<String>(), channels = Set<String>(), ids = Set<String>()
        var selected = [VideoItem](), spare = [VideoItem]()
        for video in pool {
            guard !video.isShort, !video.isMusic, ids.insert(video.id).inserted,
                  !snapshot.suppressedVideoIDs.contains(video.id),
                  !snapshot.suppressedChannelIDs.contains(video.channelId),
                  Date().timeIntervalSince(rest[video.id] ?? .distantPast) >= 604800 else { continue }
            let tokens = GlowTextTokenizer.tokenize(video.title)
            let topic = tokens.max { snapshot.globalTopics[$0, default: 0] < snapshot.globalTopics[$1, default: 0] } ?? video.id
            if !topics.contains(topic) && (video.channelId.isEmpty || channels.insert(video.channelId).inserted) {
                topics.insert(topic)
                selected.append(video)
            } else { spare.append(video) }
            if selected.count == 4 { break }
        }
        return Array((selected + spare).prefix(4))
    }
}

extension FeedMemory {
    // Allocate 20 slots per wave, borrowing the next ranked card when a lane runs dry.
    static func mix(_ ranked: [RankedCandidate], origins: [String: String],
                    snapshot: GlowNeuroEngine.RankSnapshot) -> [RankedCandidate] {
        enum Lane { case taste, related, subscription, session, creator, discovery }
        let plan: [Lane] = [.taste,.related,.subscription,.session,.taste,.creator,.related,.taste,.discovery,.related,
                            .subscription,.taste,.session,.related,.creator,.taste,.subscription,.discovery,.related,.taste]
        let neighbours = snapshot.memory.relatedChannels
        var lanes = [String: Lane]()
        for item in ranked {
            let video = item.video
            let origin = origins[video.id] ?? ""
            if snapshot.subscribedChannelIDs.contains(video.channelId) { lanes[video.id] = .subscription }
            else if neighbours.contains(video.channelId) { lanes[video.id] = .creator }
            else if origin.hasPrefix("Related") { lanes[video.id] = .related }
            else if !snapshot.recentSessionTopics.isDisjoint(with: GlowTextTokenizer.tokenize(video.title)) { lanes[video.id] = .session }
            else if origin.hasPrefix("Trending") || origin.contains("exploration") { lanes[video.id] = .discovery }
            else { lanes[video.id] = .taste }
        }
        var remaining = ranked
        var result = [RankedCandidate]()
        for lane in plan where !remaining.isEmpty {
            let last = result.last?.video.channelId
            let index = remaining.firstIndex { lanes[$0.video.id] == lane && $0.video.channelId != last }
                ?? remaining.firstIndex { $0.video.channelId != last } ?? 0
            result.append(remaining.remove(at: index))
        }
        return (result + remaining).map { item in
            let e = item.explanation
            return RankedCandidate(video: item.video, explanation: RecommendationExplanation(
                videoId: e.videoId, totalScore: e.totalScore, sourceLabel: origins[e.videoId] ?? e.sourceLabel,
                signals: e.signals, languageFallback: e.languageFallback))
        }
    }
}
