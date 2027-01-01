import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

struct HomeFeedResult: Sendable {
    var videos: [VideoItem]
    var shorts: [VideoItem]
    var subscriptionShelf: [VideoItem]
    var topicLabel: String?
    var engineLabel: String
    var continuationToken: String?
    var isFromCache: Bool
}

enum HomeFeedUpdate: Sendable {
    case videosBatch([VideoItem], continuation: String?, source: String)
    case shortsBatch([VideoItem])
    case subscriptionShelfBatch([VideoItem])
    case finished(hadAnySuccess: Bool, errorMessage: String?)
}

/// Phase 2 off-main-actor recommendation pipeline:
/// 1) Filter: watched, blocked, not interested, duplicates, heavily over-shown.
/// 2) Score: named signals (34% topic+semantic, 24% channel+subs, 18% completion, 14% freshness,
///    10% exploration) plus post-sum penalties for repeat impressions & rejections.
/// 3) Diversify: strictly prevent adjacent same-channel cards across the top 16 and cap topic/channel
///    repeats inside the top 12.
/// 4) Persist embeddings keyed by video ID and guard non-English titles with NLLanguageRecognizer.
actor FeedRanker {
    static let shared = FeedRanker()

    private struct EmbeddingDiskEntry: Codable {
        var vectors: [String: [Double]] = [:]
        var updatedAt: [String: Date] = [:]
    }

    private var embeddingStore = EmbeddingDiskEntry()
    private let maxCachedEmbeddings = 800
    private var isDirty = false
    private var loadedFromDisk = false

    private var cacheFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlowData", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("embedding_cache.json")
    }

    func rankWithExplanations(
        candidates: [VideoItem],
        sourceLabel: String,
        snapshot: GlowNeuroEngine.RankSnapshot
    ) -> [RankedCandidate] {
        ensureCacheLoaded()
        guard !candidates.isEmpty else { return [] }

        // Stage 1: Filter (duplicates, blocked, not interested, fully watched, over-shown)
        var seenIDs = Set<String>()
        let filtered = candidates.filter { video in
            guard seenIDs.insert(video.id).inserted else { return false }
            guard !snapshot.suppressedVideoIDs.contains(video.id) else { return false }
            if !video.channelId.isEmpty && snapshot.suppressedChannelIDs.contains(video.channelId) {
                return false
            }
            if !video.isMusic, let done = snapshot.completionByVideo[video.id], done >= 0.85 {
                return false
            }
            if let shown = snapshot.impressionCounts[video.id], shown >= 5 {
                return false
            }
            return true
        }
        guard !filtered.isEmpty else { return [] }

        if !snapshot.neuroEnabled {
            return filtered.map {
                RankedCandidate(
                    video: $0,
                    explanation: RecommendationExplanation(
                        videoId: $0.id,
                        totalScore: 0.5,
                        sourceLabel: sourceLabel,
                        signals: [],
                        languageFallback: false
                    )
                )
            }
        }

        // Prepare anchor embeddings (English-only; skip non-English anchors cleanly)
        let nlEmbedding: NLEmbedding? = snapshot.appleAIEnabled ? NLEmbedding.sentenceEmbedding(for: .english) : nil
        var anchorVectors: [[Double]] = []
        if let nlEmbedding {
            for title in snapshot.recentWatchedTitles {
                if isLikelyEnglish(title), let vec = cachedVector(key: "anchor_\(title.lowercased())", text: title, using: nlEmbedding) {
                    anchorVectors.append(vec)
                }
            }
        }

        let docs = Double(max(1, snapshot.totalDocuments))
        let isColdStart = snapshot.totalInteractions < 30

        // Stage 2: Score with explicit named signals (starting mix from Flow iOS guide)
        let relatedChannels = snapshot.memory.relatedChannels
        let scored: [(candidate: RankedCandidate, primaryTopic: String)] = filtered.map { video in
            let tokens = extractTokens(from: video)
            let primaryTopic = tokens.sorted().max { snapshot.globalTopics[$0, default: 0] < snapshot.globalTopics[$1, default: 0] } ?? ""
            let globalSim = cosineLike(tokens: tokens, vector: snapshot.globalTopics, dfMap: snapshot.documentFrequency, docs: docs)
            let timeSim = cosineLike(tokens: tokens, vector: snapshot.bucketTopics, dfMap: snapshot.documentFrequency, docs: docs)

            var semanticSim = 0.0
            var languageFallback = false
            if let nlEmbedding, !anchorVectors.isEmpty {
                if isLikelyEnglish(video.title),
                   let candVec = cachedVector(key: "vid_\(video.id)", text: video.title, using: nlEmbedding) {
                    for anchor in anchorVectors {
                        let s = cosineSimilarity(candVec, anchor)
                        if s > semanticSim { semanticSim = s }
                    }
                } else {
                    languageFallback = true
                }
            }

            // Combined topic + semantic signal (34%)
            let topicBlend = isColdStart ? max(0.35, globalSim) : globalSim
            let topicAndSemanticRaw = languageFallback || anchorVectors.isEmpty
                ? topicBlend
                : (topicBlend * 0.55) + (semanticSim * 0.45)
            let topicContribution = topicAndSemanticRaw * 0.34

            // Channel affinity & subscriptions (24%)
            let isSub = snapshot.subscribedChannelIDs.contains(video.channelId)
            let chAffinity = snapshot.channelScores[video.channelId] ?? 0.5
            let channelRaw = min(1.0, (isSub ? 0.55 : 0.0) + (chAffinity * 0.65))
            let channelContribution = channelRaw * 0.24

            // Watch completion history & popularity signal (18%)
            let completionRatio = snapshot.completionByVideo[video.id]
            let completionRaw: Double
            if let completionRatio {
                // Penalize already-sampled or half-watched videos here so fresh videos win FeedRanker
                // (partially watched videos already live in Continue Watching).
                completionRaw = completionRatio < 0.15 ? 0.10 : (completionRatio < 0.50 ? 0.30 : 0.15)
            } else if let likes = video.likeCount, video.viewCount >= 1000 {
                let ratio = Double(likes) / Double(video.viewCount)
                completionRaw = min(1.0, max(0.35, ratio / 0.08))
            } else if video.viewCount > 0 {
                let logViews = log10(Double(max(100, video.viewCount)))
                completionRaw = min(0.82, max(0.32, 0.18 + (logViews * 0.09)))
            } else {
                completionRaw = 0.42
            }
            let completionContribution = completionRaw * 0.18

            // Freshness signal (14%) — stronger weighting for uploads within the last 48h
            let freshnessRaw = freshnessScore(from: video.publishedText, isLive: video.isLive)
            let freshnessContribution = freshnessRaw * 0.14

            // Exploration signal (10%) — boosts genuinely novel topics / explore source
            let isExplore = (sourceLabel == "New topic exploration") || (globalSim < 0.06 && !isColdStart)
            let explorationRaw = isExplore ? 0.90 : (globalSim < 0.25 ? 0.55 : 0.20)
            let explorationContribution = explorationRaw * 0.10

            // Time-of-day context bonus (small tie-breaker)
            let timeBonus = timeSim * 0.08

            var total = topicContribution + channelContribution + completionContribution + freshnessContribution + explorationContribution + timeBonus

            var signals: [SignalContribution] = [
                SignalContribution(
                    name: "Topic & Match",
                    value: topicContribution,
                    detail: primaryTopic.isEmpty ? "General topic relevance" : "Matched taste around \"\(primaryTopic)\""
                ),
                SignalContribution(
                    name: "Channel & Subs",
                    value: channelContribution,
                    detail: isSub ? "From a channel you subscribe to" : String(format: "Channel affinity %.0f%%", chAffinity * 100)
                ),
                SignalContribution(
                    name: "Completion & Popularity",
                    value: completionContribution,
                    detail: completionRatio != nil
                        ? String(format: "Past watch %.0f%%", (completionRatio ?? 0) * 100)
                        : (video.viewCountText.isEmpty ? "Popularity baseline" : video.viewCountText)
                ),
                SignalContribution(
                    name: "Freshness",
                    value: freshnessContribution,
                    detail: video.isLive ? "Live right now" : (video.publishedText.isEmpty ? "Recent upload" : video.publishedText)
                ),
                SignalContribution(
                    name: "Exploration",
                    value: explorationContribution,
                    detail: isExplore ? "Introduces a fresh topic for variety" : "Balances familiar & new content"
                )
            ]

            if semanticSim > 0.05 && !languageFallback {
                signals.append(
                    SignalContribution(
                        name: "Semantic AI",
                        value: semanticSim * 0.15,
                        detail: "Apple NaturalLanguage similarity to recent watches"
                    )
                )
            }
            if timeBonus > 0.01 {
                signals.append(
                    SignalContribution(
                        name: "Time of Day",
                        value: timeBonus,
                        detail: "Matches your usual viewing pattern right now"
                    )
                )
            }

            // Post-sum penalties (applied after weighted score, per guide)
            var penaltyTotal = 0.0
            let sessionOverlap = tokens.filter { snapshot.recentSessionTopics.contains($0) }.count
            if sessionOverlap >= 3 {
                penaltyTotal -= 0.08
                signals.append(
                    SignalContribution(
                        name: "Session Variety",
                        value: -0.08,
                        detail: "Balanced to avoid repeating recent session topics"
                    )
                )
            }

            if let shown = snapshot.impressionCounts[video.id], shown >= 1 {
                let p = shown >= 3 ? -0.35 : (shown >= 2 ? -0.18 : -0.05)
                penaltyTotal += p
                signals.append(
                    SignalContribution(
                        name: "Repeat Impression",
                        value: p,
                        detail: "Shown \(shown)x before"
                    )
                )
            }

            var rejectHits = 0.0
            for tok in tokens {
                if let rw = snapshot.rejectionWeights[tok], rw >= 1.0 {
                    rejectHits += rw
                }
            }
            if rejectHits > 0 {
                let p = rejectHits >= 2.0 ? -0.40 : -0.20
                penaltyTotal += p
                signals.append(
                    SignalContribution(
                        name: "Skip / Not Interested",
                        value: p,
                        detail: "Similar topics were previously skipped or dismissed"
                    )
                )
            }

            if video.isShort {
                let weights = snapshot.memory.reels
                let affinity = GlowTextTokenizer.tokenize(video.title).prefix(5).reduce(0.0) { $0 + (weights[$1] ?? 0) }
                let channel = weights["#" + video.channelId] ?? 0
                total = 0.45 + freshnessContribution + explorationContribution + min(0.4, max(-0.4, affinity * 0.035 + channel * 0.06))
                penaltyTotal = 0
                signals = [SignalContribution(name: "Shorts taste", value: total, detail: "Separate viewing and swipe history")]
            } else {
                let adjustment = snapshot.memory.adjustment(video, related: relatedChannels)
                total += adjustment
                if abs(adjustment) > 0.01 {
                    signals.append(SignalContribution(name: "Viewing patterns", value: adjustment, detail: "Creator discovery, language, duration and recent repeats"))
                }
            }
            total = max(0.01, total + penaltyTotal)
            signals.sort { abs($0.value) > abs($1.value) }

            let explanation = RecommendationExplanation(
                videoId: video.id,
                totalScore: total,
                sourceLabel: sourceLabel,
                signals: signals,
                languageFallback: languageFallback
            )
            return (RankedCandidate(video: video, explanation: explanation), primaryTopic)
        }

        // Persist newly cached embeddings gently without blocking.
        flushCacheIfDirty()

        // Stage 3: Diversify (max 1 per channel & max 2 per topic in top 12; strictly no adjacent same-channel in top 16)
        return diversify(scored)
    }

    private func diversify(_ scored: [(candidate: RankedCandidate, primaryTopic: String)]) -> [RankedCandidate] {
        var pool = scored.sorted { $0.candidate.explanation.totalScore > $1.candidate.explanation.totalScore }
        var result: [RankedCandidate] = []
        var channelCounts: [String: Int] = [:]
        var topicCounts: [String: Int] = [:]
        var lastChannelKey: String?
        var lastTopic: String?

        func channelKey(for video: VideoItem) -> String {
            video.channelId.isEmpty ? video.channelName.lowercased() : video.channelId
        }

        while !pool.isEmpty {
            let inTop12 = result.count < 12
            let inTop16 = result.count < 16
            let maxPerChannel = inTop12 ? 1 : 2
            let maxPerTopicInTop = 2

            // Tier 1: enforce channel cap, topic cap (top 12), no adjacent same channel (top 16), and no adjacent same topic.
            let pickIdx = pool.firstIndex(where: { item in
                let chKey = channelKey(for: item.candidate.video)
                let chOK = chKey.isEmpty || (channelCounts[chKey] ?? 0) < maxPerChannel
                let chNotAdj = !inTop16 || chKey.isEmpty || lastChannelKey != chKey
                let topic = item.primaryTopic
                let topicLimitOK = !inTop12 || topic.isEmpty || (topicCounts[topic] ?? 0) < maxPerTopicInTop
                let topicNotAdj = topic.isEmpty || lastTopic != topic
                return chOK && chNotAdj && topicLimitOK && topicNotAdj
            })
            // Tier 2: still enforce no adjacent same channel (top 16) and topic cap (top 12).
            ?? pool.firstIndex(where: { item in
                let chKey = channelKey(for: item.candidate.video)
                let chNotAdj = !inTop16 || chKey.isEmpty || lastChannelKey != chKey
                let topic = item.primaryTopic
                let topicLimitOK = !inTop12 || topic.isEmpty || (topicCounts[topic] ?? 0) < maxPerTopicInTop
                return chNotAdj && topicLimitOK
            })
            // Tier 3: strictly avoid adjacent same-channel cards across the whole top 16.
            ?? (inTop16 ? pool.firstIndex(where: { item in
                let chKey = channelKey(for: item.candidate.video)
                return chKey.isEmpty || lastChannelKey != chKey
            }) : nil)
            // Tier 4: only if every remaining item shares the same channel.
            ?? 0

            let chosen = pool.remove(at: pickIdx)
            result.append(chosen.candidate)
            let chKey = channelKey(for: chosen.candidate.video)
            if !chKey.isEmpty {
                channelCounts[chKey] = (channelCounts[chKey] ?? 0) + 1
                lastChannelKey = chKey
            } else {
                lastChannelKey = nil
            }
            if !chosen.primaryTopic.isEmpty {
                topicCounts[chosen.primaryTopic] = (topicCounts[chosen.primaryTopic] ?? 0) + 1
                lastTopic = chosen.primaryTopic
            } else {
                lastTopic = nil
            }
        }
        return result
    }

    // MARK: - Language Guard & Disk Embedding Cache

    private func isLikelyEnglish(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage else { return false }
        if dominant != .english { return false }
        let conf = recognizer.languageHypotheses(withMaximum: 2)[.english] ?? 0
        return conf >= 0.45
    }

    private func cachedVector(key: String, text: String, using embedding: NLEmbedding) -> [Double]? {
        if let existing = embeddingStore.vectors[key] {
            embeddingStore.updatedAt[key] = Date()
            return existing
        }
        guard let vec = embedding.vector(for: text), !vec.isEmpty else {
            return nil
        }
        embeddingStore.vectors[key] = vec
        embeddingStore.updatedAt[key] = Date()
        isDirty = true

        if embeddingStore.vectors.count > maxCachedEmbeddings {
            let sortedKeys = embeddingStore.updatedAt.sorted { $0.value < $1.value }
            let toRemove = sortedKeys.prefix(embeddingStore.vectors.count - (maxCachedEmbeddings * 3 / 4))
            for item in toRemove {
                embeddingStore.vectors.removeValue(forKey: item.key)
                embeddingStore.updatedAt.removeValue(forKey: item.key)
            }
        }
        return vec
    }

    private func ensureCacheLoaded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = try? Data(contentsOf: cacheFileURL),
              let decoded = try? JSONDecoder().decode(EmbeddingDiskEntry.self, from: data) else {
            return
        }
        embeddingStore = decoded
    }

    private func flushCacheIfDirty() {
        guard isDirty else { return }
        isDirty = false
        let snapshotData = try? JSONEncoder().encode(embeddingStore)
        let url = cacheFileURL
        guard let snapshotData else { return }
        Task.detached(priority: .utility) {
            try? snapshotData.write(to: url, options: [.atomic])
        }
    }

    // MARK: - Signal Helpers

    private func freshnessScore(from publishedText: String, isLive: Bool) -> Double {
        if isLive { return 1.0 }
        let lower = publishedText.lowercased()
        if lower.isEmpty { return 0.5 }
        let num = Double(lower.filter { $0.isNumber }) ?? 1.0
        if lower.contains("minute") || lower.contains("second") { return 1.0 }
        if lower.contains("hour") { return max(0.82, 0.98 - (num * 0.004)) }
        if lower.contains("yesterday") { return 0.85 }
        if lower.contains("day") {
            if num <= 2.0 { return max(0.80, 0.88 - (num * 0.04)) }
            return max(0.42, 0.74 - (num * 0.045))
        }
        if lower.contains("week") { return max(0.30, 0.50 - (num * 0.05)) }
        if lower.contains("month") { return max(0.14, 0.32 - (num * 0.02)) }
        if lower.contains("year") { return max(0.05, 0.14 - (num * 0.02)) }
        return 0.45
    }

    private func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0
        var magA = 0.0
        var magB = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            magA += a[i] * a[i]
            magB += b[i] * b[i]
        }
        let denom = sqrt(magA) * sqrt(magB)
        return denom > 0 ? max(0.0, min(1.0, dot / denom)) : 0
    }

    private func extractTokens(from video: VideoItem) -> [String] {
        GlowTextTokenizer.extractTokens(from: video)
    }

    private func tokenize(_ text: String) -> [String] {
        GlowTextTokenizer.tokenize(text)
    }

    private func cosineLike(tokens: [String], vector: [String: Double], dfMap: [String: Int], docs: Double) -> Double {
        guard !tokens.isEmpty, !vector.isEmpty else { return 0 }
        var dot = 0.0
        for tok in tokens {
            guard let weight = vector[tok] else { continue }
            let df = Double(max(1, dfMap[tok] ?? 1))
            dot += weight * log(1.0 + docs / df)
        }
        let topEnergy = vector.values.sorted(by: >).prefix(12).reduce(0.0) { $0 + $1 * $1 }
        let norm = sqrt(Double(tokens.count)) * max(1.0, sqrt(topEnergy))
        return min(1.0, dot / norm)
    }
}

/// Progressive multi-source feed engine with explainable "Why this video?" breakdowns.
@MainActor
final class GlowFeedEngine {
    static let shared = GlowFeedEngine()

    private var explanations: [String: RecommendationExplanation] = [:]

    private let explorationTopics: [String] = [
        "science documentary",
        "engineering explained",
        "space astronomy",
        "world history essay",
        "design architecture",
        "nature wildlife 4k",
        "economics explained",
        "cinema video essay"
    ]

    private init() {}

    func explanation(for videoID: String) -> RecommendationExplanation? {
        explanations[videoID]
    }

    func immediateQueries(for category: HomeCategoryTab, store: LocalStore, neuro: GlowNeuroEngine) -> (queries: [String], label: String) {
        let currentYear = Calendar.current.component(.year, from: Date())
        switch category {
        case .trending: return ([], "Trending (\(store.settings.regionCode.uppercased()))")
        case .subs: return ([], "Subscriptions")
        case .music: return (["new music official audio \(currentYear)"], "Music")
        case .live: return (["live stream now"], "Live")
        case .podcasts: return (["full podcast interview episode"], "Podcasts")
        case .gaming: return (["gaming gameplay review \(currentYear)"], "Gaming")
        case .tech: return (["tech review smartphone ai software"], "Tech")
        case .sports: return (["sports highlights match"], "Sports")
        case .home:
            if store.isIncognito {
                let neutralExplore = Array(explorationTopics.shuffled().prefix(2))
                return (["trending videos"] + neutralExplore, "Incognito")
            }
            let cachedPlanned = HomeFeedCache.shared.plannedQueries()
            var queries: [String] = []
            var usedLower = Set<String>()

            func appendDistinct(_ raw: String) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = trimmed.lowercased()
                guard !trimmed.isEmpty, usedLower.insert(key).inserted else { return }
                queries.append(trimmed)
            }

            let label: String
            if store.settings.appleAIEnabled && !cachedPlanned.isEmpty {
                label = "Apple AI + Neuro"
                for q in cachedPlanned.shuffled().prefix(2) {
                    appendDistinct(q)
                }
            } else {
                label = "GlowNeuro"
                let distinctTopics = neuro.topTopicDisplayQueries
                for topic in distinctTopics.shuffled().prefix(2) {
                    appendDistinct(topic)
                }
                if queries.count < 2, let firstSearch = store.recentSearches.first {
                    appendDistinct(firstSearch)
                }
                if queries.count < 2 {
                    appendDistinct("trending videos")
                }
                if queries.count < 2 {
                    appendDistinct("popular technology science")
                }
            }

            // Always blend 1 exploration angle so refreshes feel visibly fresher.
            let explorePool = explorationTopics.filter { topic in
                let tl = topic.lowercased()
                return !usedLower.contains(where: { tl.contains($0) || $0.contains(tl) })
            }
            if let explore = (explorePool.isEmpty ? explorationTopics : explorePool).randomElement() {
                appendDistinct(explore)
            }
            return (Array(queries.prefix(3)), label)
        }
    }

    func streamFeed(
        for category: HomeCategoryTab,
        store: LocalStore,
        neuro: GlowNeuroEngine,
        isManualRefresh: Bool = false
    ) -> AsyncStream<HomeFeedUpdate> {
        let isIncognito = store.isIncognito
        let snapshot = neuro.rankSnapshot(subscribedChannelIDs: isIncognito ? [] : store.subscribedChannelIDs)
        let subscriptions = isIncognito ? [] : Array(store.subscriptions.shuffled().prefix(category == .subs ? 15 : (isManualRefresh ? 3 : 6)))
        var planned = immediateQueries(for: category, store: store, neuro: neuro)
        if isManualRefresh && category == .home && !isIncognito {
            var blended: [String] = []
            var usedLower = Set<String>()
            let cachedPlanned = store.settings.appleAIEnabled ? HomeFeedCache.shared.plannedQueries() : []
            let seedPool = cachedPlanned.isEmpty
                ? neuro.topTopicDisplayQueries.shuffled()
                : cachedPlanned.shuffled()
            for item in seedPool.prefix(2) {
                let key = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty && usedLower.insert(key).inserted {
                    blended.append(item)
                }
            }
            if blended.count < 2 {
                for extra in explorationTopics.shuffled() where blended.count < 2 {
                    let key = extra.lowercased()
                    if usedLower.insert(key).inserted {
                        blended.append(extra)
                    }
                }
            }
            let explorePool = explorationTopics.filter { topic in
                let tl = topic.lowercased()
                return !usedLower.contains(where: { tl.contains($0) || $0.contains(tl) })
            }
            if let explore = (explorePool.isEmpty ? explorationTopics : explorePool).randomElement() {
                blended.append(explore)
            }
            if !blended.isEmpty {
                planned = (Array(blended.prefix(3)), planned.label)
            }
        }
        let topTopics = isIncognito ? [] : neuro.topTopicDisplayQueries.prefix(8).map { $0 }
        let recentTitles = isIncognito ? [] : Array(neuro.recentWatchedTitles.prefix(10))
        let shouldPlanNextRefresh = (!isIncognito && !isManualRefresh && category == .home && store.settings.appleAIEnabled)

        let profile = store.activeProfileId
        let seeds = isIncognito || !snapshot.neuroEnabled ? [] : snapshot.memory.seeds(store: store, snapshot: snapshot)
        let seedLimit = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 4

        let exploreTopicSet = Set(explorationTopics.map { $0.lowercased() })
        let plannedLowerSet = Set(planned.queries.map { $0.lowercased() })
        let plannedHasExplore = !plannedLowerSet.isDisjoint(with: exploreTopicSet)

        // Pick 1 exploration topic not already dominating topTopics or planned.queries
        let explorePool = explorationTopics.filter { topic in
            let tl = topic.lowercased()
            return !plannedLowerSet.contains(tl)
                && !topTopics.contains(where: { tl.contains($0.lowercased()) })
        }
        let exploreQuery = (isManualRefresh ? explorePool.randomElement() : explorePool.first)
            ?? explorationTopics.first(where: { !plannedLowerSet.contains($0.lowercased()) })
            ?? explorationTopics.randomElement() ?? "science documentary"

        return AsyncStream { continuation in
            let work = Task {
                var gotSuccess = false
                var firstError: String?

                if category == .subs {
                    if isIncognito {
                        continuation.yield(.finished(hadAnySuccess: true, errorMessage: nil))
                        continuation.finish()
                        return
                    }
                    if !subscriptions.isEmpty {
                        var hydratedInfos: [ChannelInfo] = []
                        await withTaskGroup(of: (ChannelInfo?, [VideoItem]).self) { group in
                            for ch in subscriptions {
                                group.addTask {
                                    guard !Task.isCancelled else { return (nil, []) }
                                    let page = try? await InnerTubeService.shared.fetchChannel(channelId: ch.id, fallbackName: ch.name)
                                    return (page?.info, Array((page?.videos ?? []).prefix(4)))
                                }
                            }
                            for await (info, batch) in group {
                                guard !Task.isCancelled else { break }
                                if let info { hydratedInfos.append(info) }
                                if !batch.isEmpty {
                                    gotSuccess = true
                                    let ranked = await FeedRanker.shared.rankWithExplanations(
                                        candidates: batch,
                                        sourceLabel: "Subscriptions",
                                        snapshot: snapshot
                                    )
                                    self.storeExplanations(ranked)
                                    continuation.yield(.videosBatch(ranked.map(\.video), continuation: nil, source: "subs"))
                                }
                            }
                        }
                        if !hydratedInfos.isEmpty {
                            LocalStore.shared.updateChannelInfoBatch(hydratedInfos)
                        }
                    }
                    continuation.yield(.finished(hadAnySuccess: gotSuccess || subscriptions.isEmpty, errorMessage: gotSuccess ? nil : "Could not load subscriptions."))
                    continuation.finish()
                    return
                }

                if category == .home {
                    enum TaskOutcome: Sendable {
                        case ok
                        case failed(String)
                        case none
                    }

                    actor HomeWaveCoordinator {
                        private var pending: [(videos: [VideoItem], sourceLabel: String, continuation: String?)] = []
                        private var emittedIDs = Set<String>()
                        private var emittedWave1 = false

                        func add(videos: [VideoItem], sourceLabel: String, continuation: String?) {
                            guard !videos.isEmpty else { return }
                            pending.append((videos, sourceLabel, continuation))
                        }

                        var shouldEmitWave1: Bool {
                            !emittedWave1 && (pending.count >= 3 || (pending.count >= 2 && pending.contains { $0.sourceLabel == "Trending / Home" }))
                        }

                        func drain(markWave1: Bool) -> [(videos: [VideoItem], sourceLabel: String, continuation: String?)] {
                            if markWave1 {
                                guard !emittedWave1 else { return [] }
                                emittedWave1 = true
                            }
                            let items = pending
                            pending.removeAll()
                            return items
                        }

                        var hasEmittedWave1: Bool { emittedWave1 }

                        func deduplicate(_ ranked: [RankedCandidate]) -> [RankedCandidate] {
                            ranked.filter { emittedIDs.insert($0.video.id).inserted }
                        }
                    }

                    let waveBuffer = HomeWaveCoordinator()

                    func flushWave(markWave1: Bool) async {
                        let batches = await waveBuffer.drain(markWave1: markWave1)
                        guard !batches.isEmpty else { return }
                        var pool: [VideoItem] = []
                        var seen = Set<String>()
                        var firstContinuation: String?
                        var origins = [String: String]()
                        var dominantLabel = "For your taste"
                        for batch in batches {
                            if firstContinuation == nil, let tok = batch.continuation, !tok.isEmpty {
                                firstContinuation = tok
                            }
                            if batch.sourceLabel.hasPrefix("Topic:") {
                                dominantLabel = batch.sourceLabel
                            }
                            for video in batch.videos where seen.insert(video.id).inserted {
                                origins[video.id] = batch.sourceLabel
                                pool.append(video)
                            }
                        }
                        guard !pool.isEmpty else { return }
                        let ranked = await FeedRanker.shared.rankWithExplanations(
                            candidates: pool,
                            sourceLabel: dominantLabel,
                            snapshot: snapshot
                        )
                        let ordered = snapshot.neuroEnabled && !isIncognito
                            ? FeedMemory.mix(ranked, origins: origins, snapshot: snapshot) : ranked
                        let fresh = await waveBuffer.deduplicate(ordered)
                        guard !fresh.isEmpty else { return }
                        await self.storeExplanations(fresh)
                        continuation.yield(.videosBatch(fresh.map(\.video), continuation: firstContinuation, source: markWave1 ? "wave1" : "wave2"))
                    }

                    let timerTask = Task {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        guard !Task.isCancelled else { return }
                        await flushWave(markWave1: true)
                    }

                    await withTaskGroup(of: TaskOutcome.self) { group in

                        // A) Browse / trending Home feed
                        group.addTask {
                            do {
                                let page = try await InnerTubeService.shared.fetchHomeFeedPage(topicQuery: nil, continuation: nil)
                                guard !Task.isCancelled else { return .none }
                                let items = page.videos.filter { !$0.isShort }
                                if !items.isEmpty {
                                    await waveBuffer.add(videos: items, sourceLabel: "Trending / Home", continuation: page.continuation)
                                    if await waveBuffer.shouldEmitWave1 {
                                        await flushWave(markWave1: true)
                                    }
                                    return .ok
                                }
                                return .none
                            } catch {
                                return .failed(error.localizedDescription)
                            }
                        }

                        // B) Topic searches (from cached AI plan or FlowNeuro) + blended exploration angle
                        for q in planned.queries {
                            let isExploreQuery = exploreTopicSet.contains(q.lowercased())
                            group.addTask {
                                guard !Task.isCancelled else { return .none }
                                do {
                                    let page = try await InnerTubeService.shared.fetchSearchPage(query: q, filter: .videos, continuation: nil)
                                    guard !Task.isCancelled else { return .none }
                                    let items = page.bundle.videos.filter { !$0.isShort }
                                    if !items.isEmpty {
                                        await waveBuffer.add(
                                            videos: items,
                                            sourceLabel: isExploreQuery ? "New topic exploration" : "Topic: \(q)",
                                            continuation: page.continuation
                                        )
                                        if await waveBuffer.shouldEmitWave1 {
                                            await flushWave(markWave1: true)
                                        }
                                        return .ok
                                    }
                                    return .none
                                } catch {
                                    return .failed(error.localizedDescription)
                                }
                            }
                        }

                        // C) Related videos of recent good watches
                        for seed in seeds.prefix(seedLimit) {
                            group.addTask {
                                guard !Task.isCancelled else { return .none }
                                guard let next = try? await InnerTubeService.shared.fetchWatchNext(videoId: seed.id),
                                      !next.related.isEmpty else { return .none }
                                guard !Task.isCancelled else { return .none }
                                let items = Array(next.related.filter { !$0.isShort && !$0.isMusic }.prefix(16))
                                await neuro.judgeSeed(seed, results: items, profile: profile)
                                if !items.isEmpty {
                                    await waveBuffer.add(videos: items, sourceLabel: "Related to recent watch", continuation: nil)
                                    if await waveBuffer.shouldEmitWave1 {
                                        await flushWave(markWave1: true)
                                    }
                                    return .ok
                                }
                                return .none
                            }
                        }

                        // Regional Trending blend inside Home for fresh YouTube-like discovery
                        let regionCode = store.settings.regionCode
                        group.addTask {
                            guard !Task.isCancelled else { return .none }
                            guard let page = try? await InnerTubeService.shared.fetchTrendingPage(regionGL: regionCode, continuation: nil),
                                  !page.videos.isEmpty else { return .none }
                            guard !Task.isCancelled else { return .none }
                            let items = Array(page.videos.shuffled().prefix(5))
                            if !items.isEmpty {
                                await waveBuffer.add(videos: items, sourceLabel: "Trending in \(regionCode.uppercased())", continuation: nil)
                                if await waveBuffer.shouldEmitWave1 {
                                    await flushWave(markWave1: true)
                                }
                                return .ok
                            }
                            return .none
                        }

                        // D) Small share of new/exploration topics (skip if planned.queries already includes an exploration angle)
                        if !plannedHasExplore {
                            group.addTask {
                                guard !Task.isCancelled else { return .none }
                                guard let page = try? await InnerTubeService.shared.fetchSearchPage(query: exploreQuery, filter: .videos, continuation: nil),
                                      !page.bundle.videos.isEmpty else { return .none }
                                guard !Task.isCancelled else { return .none }
                                let items = Array(page.bundle.videos.filter { !$0.isShort }.prefix(4))
                                if !items.isEmpty {
                                    await waveBuffer.add(videos: items, sourceLabel: "New topic exploration", continuation: nil)
                                    if await waveBuffer.shouldEmitWave1 {
                                        await flushWave(markWave1: true)
                                    }
                                    return .ok
                                }
                                return .none
                            }
                        }

                        // E) Subscribed channels shelf + interleaved contribution to combined Home feed
                        if !subscriptions.isEmpty {
                            group.addTask {
                                var hydratedInfos: [ChannelInfo] = []
                                var perChannelVideos: [[VideoItem]] = []
                                await withTaskGroup(of: (ChannelInfo?, [VideoItem]).self) { subGroup in
                                    for ch in subscriptions {
                                        subGroup.addTask {
                                            guard !Task.isCancelled else { return (nil, []) }
                                            let page = try? await InnerTubeService.shared.fetchChannel(channelId: ch.id, fallbackName: ch.name)
                                            return (page?.info, Array((page?.videos ?? []).prefix(3)))
                                        }
                                    }
                                    for await (info, batch) in subGroup {
                                        guard !Task.isCancelled else { break }
                                        if let info { hydratedInfos.append(info) }
                                        if !batch.isEmpty {
                                            perChannelVideos.append(batch)
                                        }
                                    }
                                }
                                if !hydratedInfos.isEmpty {
                                    await LocalStore.shared.updateChannelInfoBatch(hydratedInfos)
                                }
                                guard !perChannelVideos.isEmpty else { return .none }
                                // Interleave round-robin across channels so no single creator dominates the shelf.
                                var interleaved: [VideoItem] = []
                                var idx = 0
                                while interleaved.count < 16 {
                                    var addedAny = false
                                    for list in perChannelVideos where idx < list.count {
                                        interleaved.append(list[idx])
                                        addedAny = true
                                    }
                                    if !addedAny { break }
                                    idx += 1
                                }
                                let rankedSubs = await FeedRanker.shared.rankWithExplanations(
                                    candidates: interleaved,
                                    sourceLabel: "Subscriptions",
                                    snapshot: snapshot
                                )
                                await self.storeExplanations(rankedSubs)
                                let vids = rankedSubs.map(\.video)
                                continuation.yield(.subscriptionShelfBatch(vids))
                                await waveBuffer.add(videos: Array(vids.prefix(8)), sourceLabel: "Subscriptions", continuation: nil)
                                return .ok
                            }
                        }

                        // F) Personalized Shorts shelf (taste + subscribed channels)
                        group.addTask {
                            guard !Task.isCancelled else { return .none }
                            let items = await GlowFeedEngine.shared.fetchPersonalizedShorts(
                                store: store,
                                neuro: neuro,
                                pageIndex: isManualRefresh ? Int.random(in: 1...12) : 0,
                                excludeIDs: [],
                                limit: 10
                            )
                            guard !Task.isCancelled, !items.isEmpty else { return .none }
                            continuation.yield(.shortsBatch(items))
                            return .none
                        }

                        for await outcome in group {
                            switch outcome {
                            case .ok:
                                gotSuccess = true
                            case .failed(let message):
                                if firstError == nil { firstError = message }
                            case .none:
                                break
                            }
                        }
                    }

                    timerTask.cancel()
                    if !Task.isCancelled {
                        let isFirst = !(await waveBuffer.hasEmittedWave1)
                        await flushWave(markWave1: isFirst)
                    }

                    if shouldPlanNextRefresh && !Task.isCancelled {
                        Task.detached(priority: .utility) {
                            await GlowFeedEngine.planQueriesForNextRefresh(topics: topTopics, titles: recentTitles)
                        }
                    }
                } else if category == .trending {
                    do {
                        let page = try await InnerTubeService.shared.fetchTrendingPage(regionGL: store.settings.regionCode, continuation: nil)
                        guard !Task.isCancelled else {
                            continuation.finish()
                            return
                        }
                        if !page.videos.isEmpty {
                            gotSuccess = true
                            continuation.yield(.videosBatch(page.videos, continuation: page.continuation, source: "trending"))
                        }
                    } catch {
                        firstError = error.localizedDescription
                    }
                } else {
                    let filter: SearchFilter = (category == .music) ? .music : .videos
                    let query = planned.queries.first ?? category.rawValue
                    do {
                        let page = try await InnerTubeService.shared.fetchSearchPage(query: query, filter: filter, continuation: nil)
                        guard !Task.isCancelled else {
                            continuation.finish()
                            return
                        }
                        var items = page.bundle.videos
                        if category == .live {
                            items.sort { ($0.isLive ? 1 : 0) > ($1.isLive ? 1 : 0) }
                        } else {
                            let ranked = await FeedRanker.shared.rankWithExplanations(
                                candidates: items,
                                sourceLabel: category.rawValue,
                                snapshot: snapshot
                            )
                            self.storeExplanations(ranked)
                            items = ranked.map(\.video)
                        }
                        if !items.isEmpty {
                            gotSuccess = true
                            continuation.yield(.videosBatch(items, continuation: page.continuation, source: category.rawValue))
                        }
                    } catch {
                        firstError = error.localizedDescription
                    }
                }

                continuation.yield(.finished(hadAnySuccess: gotSuccess, errorMessage: gotSuccess ? nil : (firstError ?? "No videos returned.")))
                continuation.finish()
            }

            continuation.onTermination = { _ in
                work.cancel()
            }
        }
    }

    func fetchPersonalizedShorts(
        store: LocalStore,
        neuro: GlowNeuroEngine,
        pageIndex: Int = 0,
        excludeIDs: Set<String> = [],
        limit: Int = 20
    ) async -> [VideoItem] {
        let isIncognito = store.isIncognito
        let defaultPool = [
            "trending shorts", "#shorts viral", "#shorts comedy",
            "#shorts technology", "#shorts science", "#shorts gaming",
            "#shorts music", "#shorts cooking", "#shorts sports",
            "#shorts travel", "#shorts movies", "#shorts facts",
            "#shorts diy", "#shorts design", "#shorts history"
        ]

        if isIncognito {
            let q = defaultPool[pageIndex % defaultPool.count]
            let fetched = (try? await InnerTubeService.shared.fetchShortsFeed(query: q, rotatePool: true)) ?? []
            let fresh = fetched.filter { !excludeIDs.contains($0.id) }
            return Array((fresh.isEmpty ? fetched.shuffled() : fresh).prefix(limit))
        }

        let snapshot = neuro.rankSnapshot(subscribedChannelIDs: store.subscribedChannelIDs)
        let subTargets = Array(store.subscriptions.shuffled().prefix(4))

        // Build taste-matched Shorts query (top learned topic + recent search + general fallback)
        var tasteQueries: [String] = []
        let topTopicList = snapshot.memory.reels.filter { !$0.key.hasPrefix("#") && $0.value > 0.5 }
            .sorted { $0.value > $1.value }.prefix(10).map(\.key)
        if !topTopicList.isEmpty {
            let topic = topTopicList[pageIndex % topTopicList.count]
            tasteQueries.append("\(topic) #shorts")
        }
        if tasteQueries.isEmpty {
            tasteQueries.append(defaultPool[pageIndex % defaultPool.count])
        }
        let tasteQuery = tasteQueries[0]

        var subShorts: [VideoItem] = []
        var tasteShorts: [VideoItem] = []

        await withTaskGroup(of: (isSub: Bool, items: [VideoItem]).self) { group in
            // A) Real Shorts from up to 4 subscribed channels (bounded parallel fetch)
            for ch in subTargets {
                group.addTask {
                    guard !Task.isCancelled else { return (true, []) }
                    let fetched = (try? await InnerTubeService.shared.fetchChannelShorts(
                        channelId: ch.id,
                        fallbackName: ch.name,
                        fallbackAvatarURL: ch.avatarURL
                    )) ?? []
                    return (true, Array(fetched.shuffled().prefix(3)))
                }
            }

            // B) Taste-matched Shorts search + discovery pool
            group.addTask {
                guard !Task.isCancelled else { return (false, []) }
                let fetched = (try? await InnerTubeService.shared.fetchShortsFeed(
                    query: tasteQuery,
                    rotatePool: true
                )) ?? []
                return (false, fetched)
            }

            for await batch in group {
                if batch.isSub {
                    subShorts.append(contentsOf: batch.items)
                } else {
                    tasteShorts.append(contentsOf: batch.items)
                    if pageIndex == 0 && tasteShorts.count >= 5 { group.cancelAll(); break }
                }
            }
        }

        let rankedSubs = await FeedRanker.shared.rankWithExplanations(
            candidates: subShorts,
            sourceLabel: "Subscribed Shorts",
            snapshot: snapshot
        ).map(\.video)

        let rankedTaste = await FeedRanker.shared.rankWithExplanations(
            candidates: tasteShorts,
            sourceLabel: "For your taste",
            snapshot: snapshot
        ).map(\.video)

        // Deduplicate & prefer unseen IDs
        var seen = excludeIDs
        let freshSubs = rankedSubs.filter { seen.insert($0.id).inserted }
        let freshTaste = rankedTaste.filter { seen.insert($0.id).inserted }

        // Interleave so subscribed Shorts show up regularly (~1 in every 2–3 Shorts!)
        var merged: [VideoItem] = []
        var sIdx = 0
        var tIdx = 0
        while merged.count < limit && (sIdx < freshSubs.count || tIdx < freshTaste.count) {
            if tIdx < freshTaste.count {
                merged.append(freshTaste[tIdx])
                tIdx += 1
            }
            if merged.count < limit && sIdx < freshSubs.count {
                merged.append(freshSubs[sIdx])
                sIdx += 1
            }
            if merged.count < limit && tIdx < freshTaste.count {
                merged.append(freshTaste[tIdx])
                tIdx += 1
            }
        }

        // If excludeIDs filtered almost everything out, fall back gracefully to shuffled ranked results.
        if merged.isEmpty {
            var fallbackSeen = Set<String>()
            merged = (rankedSubs + rankedTaste)
                .filter { fallbackSeen.insert($0.id).inserted }
                .shuffled()
        }

        return Array(merged.prefix(limit))
    }

    func loadMore(
        category: HomeCategoryTab,
        token: String?,
        pageNumber: Int,
        store: LocalStore,
        neuro: GlowNeuroEngine
    ) async -> (videos: [VideoItem], nextToken: String?) {
        let isIncognito = store.isIncognito
        if category == .subs && isIncognito {
            return ([], nil)
        }
        let snapshot = neuro.rankSnapshot(subscribedChannelIDs: isIncognito ? [] : store.subscribedChannelIDs)

        // 1) Try native InnerTube continuation token first.
        if let token, !token.isEmpty {
            do {
                if category == .home {
                    let page = try await InnerTubeService.shared.fetchHomeFeedPage(topicQuery: nil, continuation: token)
                    let ranked = await FeedRanker.shared.rankWithExplanations(
                        candidates: page.videos.filter { !$0.isShort },
                        sourceLabel: "More videos",
                        snapshot: snapshot
                    )
                    if !ranked.isEmpty {
                        storeExplanations(ranked)
                        return (ranked.map(\.video), page.continuation)
                    }
                } else if category != .subs {
                    let filter: SearchFilter = (category == .music) ? .music : .videos
                    let page = try await InnerTubeService.shared.fetchSearchPage(query: "", filter: filter, continuation: token)
                    let ranked = await FeedRanker.shared.rankWithExplanations(
                        candidates: page.bundle.videos,
                        sourceLabel: category.rawValue,
                        snapshot: snapshot
                    )
                    if !ranked.isEmpty {
                        storeExplanations(ranked)
                        return (ranked.map(\.video), page.continuation)
                    }
                }
            } catch {
                // Fall through cleanly to query-rotation infinite paging below.
            }
        }

        // 2) Infinite fallback: neutral trending/exploration queries in Incognito; otherwise rotate topics, searches, subs & exploration.
        let fallbackQueries = buildInfiniteFallbackQueries(for: category, store: store, neuro: neuro, isIncognito: isIncognito)
        guard !fallbackQueries.isEmpty else { return ([], nil) }
        let query = fallbackQueries[pageNumber % fallbackQueries.count]
        let filter: SearchFilter = (category == .music) ? .music : .videos

        do {
            let page = try await InnerTubeService.shared.fetchSearchPage(query: query, filter: filter, continuation: nil)
            let raw = (category == .home) ? page.bundle.videos.filter { !$0.isShort } : page.bundle.videos
            let ranked = await FeedRanker.shared.rankWithExplanations(
                candidates: raw,
                sourceLabel: category == .home ? (isIncognito ? "Trending / Explore" : "Topic: \(query)") : category.rawValue,
                snapshot: snapshot
            )
            storeExplanations(ranked)
            return (ranked.map(\.video), page.continuation)
        } catch {
            return ([], nil)
        }
    }

    private func buildInfiniteFallbackQueries(
        for category: HomeCategoryTab,
        store: LocalStore,
        neuro: GlowNeuroEngine,
        isIncognito: Bool
    ) -> [String] {
        let currentYear = Calendar.current.component(.year, from: Date())
        switch category {
        case .trending:
            let regionName = GlowRegions.displayName(for: store.settings.regionCode)
            return ["trending videos \(regionName)", "viral videos \(regionName)", "popular today \(regionName)", "top news \(regionName)", "popular entertainment \(regionName)"]
        case .subs:
            guard !isIncognito else { return [] }
            return store.subscriptions.map { $0.name }.filter { !$0.isEmpty }
        case .music:
            return ["top music hits \(currentYear)", "indie pop official audio", "hip hop new releases", "electronic chill music", "rock classics official", "acoustic live sessions"]
        case .live:
            return ["live stream now", "live news 24/7", "lofi live radio", "gaming live stream", "music live stream"]
        case .podcasts:
            return ["full podcast episode", "interview podcast \(currentYear)", "tech podcast", "science podcast", "history podcast"]
        case .gaming:
            return ["gaming gameplay \(currentYear)", "video game review", "esports highlights", "indie game showcase", "speedrun world record"]
        case .tech:
            return ["tech review \(currentYear)", "iphone ios tips", "ai news explained", "software engineering", "hardware teardown"]
        case .sports:
            return ["sports highlights", "football highlights", "basketball highlights", "formula 1 highlights", "tennis highlights"]
        case .home:
            var pool: [String] = []
            if !isIncognito {
                pool.append(contentsOf: HomeFeedCache.shared.plannedQueries())
                pool.append(contentsOf: neuro.topTopicDisplayQueries.prefix(10).map { "\($0) new" })
                pool.append(contentsOf: store.recentSearches.prefix(8))
            }
            pool.append(contentsOf: explorationTopics)
            pool.append(contentsOf: ["trending videos today", "documentary full", "popular videos today", "how it works explained", "deep dive video essay", "behind the scenes"])
            var seen = Set<String>()
            return pool.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && seen.insert($0.lowercased()).inserted }
        }
    }

    private func storeExplanations(_ ranked: [RankedCandidate]) {
        for item in ranked {
            explanations[item.video.id] = item.explanation
        }
        if explanations.count > 500 {
            explanations.removeAll(keepingCapacity: true)
            for item in ranked {
                explanations[item.video.id] = item.explanation
            }
        }
    }

    nonisolated private static func planQueriesForNextRefresh(topics: [String], titles: [String]) async {
        guard !topics.isEmpty || !titles.isEmpty else { return }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard model.isAvailable else { return }
            let prompt = """
            Based on these YouTube watch topics: \(topics.joined(separator: ", "))
            And recent watched titles: \(titles.joined(separator: " | "))
            Output exactly 4 short YouTube search queries (one per line, no numbering, no quotes) that discover fresh related videos matching the viewer's taste while adding variety.
            """
            do {
                let session = LanguageModelSession()
                let response = try await session.respond(to: prompt)
                let lines = response.content
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0.count <= 60 }
                if !lines.isEmpty {
                    HomeFeedCache.shared.savePlannedQueries(Array(lines.prefix(4)))
                }
            } catch {
                // Keep previous cached queries silently.
            }
        }
        #endif
    }
}
