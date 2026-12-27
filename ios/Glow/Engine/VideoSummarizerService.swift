import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

struct TranscriptSegment: Sendable {
    let startSeconds: Double
    let text: String

    var formattedLine: String {
        "[\(GlowFormat.duration(startSeconds))] \(text)"
    }
}

struct SummaryChatMessage: Identifiable, Hashable {
    let id = UUID()
    let isUser: Bool
    let text: String
    let timestamps: [TimestampChip]
}

struct TimestampChip: Identifiable, Hashable {
    var id: String { "\(Int(seconds.rounded()))-\(label)" }
    let label: String
    let seconds: Double
}

struct VideoSummaryResult: Sendable {
    let summaryText: String
    let bulletPoints: [String]
    let sourceNote: String
    let engineName: String
    let contextText: String
    let hasTranscript: Bool
    let promptSuggestions: [String]
}

/// Full-context on-device video summarizer & multi-turn Q&A assistant
/// powered by Apple `FoundationModels` (iOS 26+/27) with a timestamp-aware
/// `NaturalLanguage` extractive fallback.
actor VideoSummarizerService {
    static let shared = VideoSummarizerService()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 14
        return URLSession(configuration: cfg)
    }()

    func summarize(
        video: VideoItem,
        description: String,
        chapters: [ChapterItem],
        topComments: [CommentItem] = [],
        appleAIEnabled: Bool = true,
        preferredLanguage: String = "en"
    ) async -> VideoSummaryResult {
        let segments = await fetchTranscriptSegments(videoId: video.id, preferredLanguage: preferredLanguage)
        let hasTranscript = !segments.isEmpty

        let contextText = buildFullContext(
            video: video,
            description: description,
            chapters: chapters,
            segments: segments,
            topComments: topComments,
            budget: 14_000
        )

        let sourceNote: String
        if hasTranscript {
            var extras: [String] = []
            if !chapters.isEmpty { extras.append("\(chapters.count) chapters") }
            if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { extras.append("description") }
            if !topComments.isEmpty { extras.append("comments") }
            let extraSuffix = extras.isEmpty ? "" : " + " + extras.joined(separator: " + ")
            sourceNote = "Full transcript (\(segments.count) segments)\(extraSuffix)"
        } else {
            var parts: [String] = ["title"]
            if !chapters.isEmpty { parts.append("chapters") }
            if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append("description") }
            if !topComments.isEmpty { parts.append("comments") }
            sourceNote = "Based on " + parts.joined(separator: ", ") + " (no captions available)"
        }

        let suggestions = buildPromptSuggestions(video: video, chapters: chapters, hasTranscript: hasTranscript)

        // 1) Try Apple Intelligence on-device LLM (FoundationModels)
        if appleAIEnabled,
           let ai = await summarizeWithFoundationModels(title: video.title, context: contextText) {
            return VideoSummaryResult(
                summaryText: ai.tldr,
                bulletPoints: ai.bullets,
                sourceNote: sourceNote,
                engineName: "Apple Intelligence",
                contextText: contextText,
                hasTranscript: hasTranscript,
                promptSuggestions: suggestions
            )
        }

        // 2) Timestamp-aware extractive fallback using NaturalLanguage on all devices
        let extractive = extractiveSummary(
            segments: segments,
            description: description,
            chapters: chapters
        )
        return VideoSummaryResult(
            summaryText: extractive.tldr,
            bulletPoints: extractive.bullets,
            sourceNote: sourceNote,
            engineName: "On-Device NLP",
            contextText: contextText,
            hasTranscript: hasTranscript,
            promptSuggestions: suggestions
        )
    }

    func ask(
        question: String,
        videoTitle: String,
        videoId: String = "",
        context: String,
        history: [(isUser: Bool, text: String)] = [],
        appleAIEnabled: Bool = true
    ) async -> String {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Ask anything about this video." }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), appleAIEnabled {
            let model = SystemLanguageModel.default
            if model.isAvailable {
                let recentHistory = history.suffix(6).map { turn in
                    "\(turn.isUser ? "User" : "Assistant"): \(String(turn.text.prefix(400)))"
                }.joined(separator: "\n")

                let prompt = """
                You are a concise, sharp YouTube-style video assistant.
                STRICT ISOLATION: Answer ONLY about the single video identified below (title: "\(videoTitle)"\(videoId.isEmpty ? "" : ", id: \(videoId)")). Do NOT reference, blend, or recall any other video or conversation.
                Answer ONLY using the video context below. Be direct—do not start with filler like "Based on the video context", and do not repeat points.
                Whenever you reference a specific moment, section, step, or quote, include its exact timestamp in brackets like [1:42] or [12:05] so the viewer can tap to jump directly to it. Never invent timestamps that do not appear in the context.
                Keep your answer concise (2-5 short sentences or up to 5 tight bullet points). If the context does not answer the question, state that plainly in one sentence.

                Video: \(videoTitle)
                Full Video Context:
                \(String(context.prefix(11_000)))

                \(recentHistory.isEmpty ? "" : "Recent Conversation:\n\(recentHistory)\n")
                User Question: \(trimmed)
                """
                do {
                    let fmSession = LanguageModelSession()
                    let response = try await fmSession.respond(to: prompt)
                    let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { return text }
                } catch {
                    // Fall through to timestamp-aware keyword matching below.
                }
            }
        }
        #endif

        return keywordAnswer(question: trimmed, context: context)
    }

    // MARK: - AI Chapter Generation (Strictly Per-Video)

    func generateChapters(
        video: VideoItem,
        description: String,
        appleAIEnabled: Bool = true,
        preferredLanguage: String = "en"
    ) async -> [ChapterItem] {
        let segments = await fetchTranscriptSegments(videoId: video.id, preferredLanguage: preferredLanguage)
        let contextText = buildFullContext(
            video: video,
            description: description,
            chapters: [],
            segments: segments,
            topComments: [],
            budget: 13_000
        )

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), appleAIEnabled, !segments.isEmpty {
            let model = SystemLanguageModel.default
            if model.isAvailable {
                let prompt = """
                Create concise chapter markers for ONLY this single YouTube video ("\(video.title)", id: \(video.id)).
                Do NOT reference any other video.
                Rules:
                - Start with 0:00.
                - Create 4 to 8 chapters ordered chronologically covering the entire video.
                - Copy real timestamps directly from the transcript below. Never invent timestamps beyond the video length.
                - Keep each chapter title short (3 to 6 words), clear, and descriptive.

                Transcript:
                \(String(contextText.prefix(11_000)))

                Format strictly as one chapter per line:
                0:00 Intro
                M:SS Chapter Title
                """
                do {
                    let fmSession = LanguageModelSession()
                    let response = try await fmSession.respond(to: prompt)
                    let parsed = parseGeneratedChapters(response.content, maxDuration: Double(video.durationSeconds))
                    if parsed.count >= 2 {
                        return parsed
                    }
                } catch {
                    // Fall through to deterministic on-device chaptering below.
                }
            }
        }
        #endif

        return heuristicChapters(from: segments, durationSeconds: video.durationSeconds)
    }

    private func parseGeneratedChapters(_ raw: String, maxDuration: Double) -> [ChapterItem] {
        let pattern = #"^\s*(?:[-•*]\s*)?\[?(\d{1,2}:\d{2}(?::\d{2})?)\]?\s*[-–—:]?\s*(.+?)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seenSeconds = Set<Int>()
        var chapters: [ChapterItem] = []

        for line in raw.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges >= 3 else { continue }
            let ts = ns.substring(with: match.range(at: 1))
            let title = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            let secs = Double(GlowFormat.parseDuration(ts))
            guard !title.isEmpty, secs >= 0 else { continue }
            if maxDuration > 0 && secs >= maxDuration { continue }
            guard seenSeconds.insert(Int(secs)).inserted else { continue }
            chapters.append(ChapterItem(title: title, startSeconds: secs, thumbnailURL: ""))
        }

        chapters.sort { $0.startSeconds < $1.startSeconds }
        return chapters
    }

    private func heuristicChapters(from segments: [TranscriptSegment], durationSeconds: Int) -> [ChapterItem] {
        guard !segments.isEmpty else {
            guard durationSeconds >= 90 else { return [] }
            let step = max(45, durationSeconds / 4)
            var out: [ChapterItem] = [ChapterItem(title: "Intro", startSeconds: 0, thumbnailURL: "")]
            var t = step
            var idx = 1
            while t < durationSeconds - 20 && out.count < 6 {
                out.append(ChapterItem(title: "Part \(idx + 1)", startSeconds: Double(t), thumbnailURL: ""))
                t += step
                idx += 1
            }
            return out
        }

        let targetCount = min(6, max(3, segments.count / 5))
        var result: [ChapterItem] = []
        var seen = Set<Int>()
        let step = max(1, segments.count / targetCount)
        var i = 0
        while i < segments.count && result.count < targetCount {
            let seg = segments[i]
            let start = i == 0 ? 0.0 : seg.startSeconds
            guard seen.insert(Int(start)).inserted else { i += step; continue }
            let words = seg.text
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 && !answerStopWords.contains($0.lowercased()) }
                .prefix(4)
            let rawTitle = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let title = i == 0
                ? "Intro"
                : (rawTitle.isEmpty ? "Section \(result.count + 1)" : rawTitle.capitalized)
            result.append(ChapterItem(title: title, startSeconds: start, thumbnailURL: ""))
            i += step
        }
        return result
    }

    // MARK: - Context Builder (Full-Video Coverage)

    private func buildFullContext(
        video: VideoItem,
        description: String,
        chapters: [ChapterItem],
        segments: [TranscriptSegment],
        topComments: [CommentItem],
        budget: Int
    ) -> String {
        var sections: [String] = []

        var meta = "Title: \(video.title)"
        if !video.channelName.isEmpty { meta += "\nChannel: \(video.channelName)" }
        if video.durationSeconds > 0 { meta += "\nDuration: \(GlowFormat.duration(video.durationSeconds))" }
        if !video.viewCountText.isEmpty { meta += "\nViews: \(video.viewCountText)" }
        sections.append(meta)

        if !chapters.isEmpty {
            let chLines = chapters.prefix(30).map { "[\(GlowFormat.duration($0.startSeconds))] \($0.title)" }
            sections.append("Chapters:\n" + chLines.joined(separator: "\n"))
        }

        let cleanDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDesc.isEmpty {
            let descLimit = segments.isEmpty ? 4_000 : 1_800
            sections.append("Description:\n" + String(cleanDesc.prefix(descLimit)))
        }

        if !segments.isEmpty {
            let header = sections.joined(separator: "\n\n")
            let commentsReserve = topComments.isEmpty ? 0 : 700
            let transcriptBudget = max(2_500, budget - header.count - commentsReserve)
            let transcriptBlock = formatTranscriptWithinBudget(segments: segments, maxChars: transcriptBudget)
            sections.append("Timestamped Transcript:\n" + transcriptBlock)
        }

        if !topComments.isEmpty {
            let commentLines = topComments.prefix(6).map { "\($0.author): \(String($0.text.prefix(180)))" }
            sections.append("Top Viewer Comments:\n" + commentLines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    /// Ensures long videos cover beginning, middle, and ending rather than truncating after minute 5.
    private func formatTranscriptWithinBudget(segments: [TranscriptSegment], maxChars: Int) -> String {
        let allLines = segments.map(\.formattedLine)
        let joined = allLines.joined(separator: "\n")
        if joined.count <= maxChars {
            return joined
        }

        // Sample evenly across the entire video timeline so the ending is never cut off.
        let avgLineLen = max(24, joined.count / max(1, allLines.count))
        let targetCount = max(20, maxChars / avgLineLen)
        guard targetCount < allLines.count else { return String(joined.prefix(maxChars)) }

        var sampled: [String] = []
        sampled.reserveCapacity(targetCount)
        let step = Double(allLines.count - 1) / Double(max(1, targetCount - 1))
        var lastIdx = -1
        for i in 0..<targetCount {
            let idx = min(allLines.count - 1, Int((Double(i) * step).rounded()))
            if idx != lastIdx {
                sampled.append(allLines[idx])
                lastIdx = idx
            }
        }
        return String(sampled.joined(separator: "\n").prefix(maxChars))
    }

    private func buildPromptSuggestions(video: VideoItem, chapters: [ChapterItem], hasTranscript: Bool) -> [String] {
        var prompts = [
            "Summarize key moments with timestamps",
            "What are the main takeaways?"
        ]
        if let featuredChapter = chapters.dropFirst().first ?? chapters.first {
            let timestamp = GlowFormat.duration(featuredChapter.startSeconds)
            let rawTitle = featuredChapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTitle.isEmpty && rawTitle.count <= 26 {
                prompts.append("What happens in \"\(rawTitle)\" (\(timestamp))?")
            } else {
                prompts.append("What happens at \(timestamp)?")
            }
        }
        if hasTranscript {
            prompts.append("Break this down step by step")
        }
        prompts.append("Is this worth watching? Give a quick verdict")
        return prompts
    }

    // MARK: - FoundationModels Summarization

    private func summarizeWithFoundationModels(title: String, context: String) async -> (tldr: String, bullets: [String])? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard model.isAvailable else { return nil }
            let prompt = """
            Summarize this YouTube video sharply and accurately from start to finish using only the context below.
            Rules:
            - Do not repeat the same point across the summary and the bullets.
            - Order bullets chronologically across the beginning, middle, and ending of the video.
            - Include exact inline timestamps in brackets like [0:45] or [4:18] copied directly from the context. Never invent timestamps.
            - Keep each bullet to one crisp, specific sentence.

            Video title: \(title)
            Full Context:
            \(String(context.prefix(11_000)))

            Format your response strictly as:
            SUMMARY: <2 clear sentences stating the core premise and final conclusion>
            - [M:SS] <distinct key moment 1>
            - [M:SS] <distinct key moment 2>
            - [M:SS] <distinct key moment 3>
            - [M:SS] <distinct key moment 4>
            - [M:SS] <distinct key moment 5>
            """
            do {
                let fmSession = LanguageModelSession()
                let response = try await fmSession.respond(to: prompt)
                return parseStructuredSummary(response.content)
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    private func parseStructuredSummary(_ raw: String) -> (tldr: String, bullets: [String]) {
        var summaryLines: [String] = []
        var bullets: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.uppercased().hasPrefix("SUMMARY:") {
                let rest = String(trimmed.dropFirst("SUMMARY:".count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { summaryLines.append(rest) }
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("* ") {
                bullets.append(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            } else {
                summaryLines.append(trimmed)
            }
        }
        let tldr = summaryLines.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : summaryLines.joined(separator: " ")
        return (tldr, bullets)
    }

    // MARK: - Timestamp-Aware Extractive Fallback

    private func extractiveSummary(
        segments: [TranscriptSegment],
        description: String,
        chapters: [ChapterItem]
    ) -> (tldr: String, bullets: [String]) {
        var tldr = ""
        var bullets: [String] = []

        if !segments.isEmpty {
            let firstChunk = segments.prefix(2).map(\.text).joined(separator: " ")
            let midIdx = segments.count / 2
            let midChunk = segments.count > 4 ? segments[midIdx].text : ""
            tldr = [firstChunk, midChunk].filter { !$0.isEmpty }.joined(separator: " ")
            if tldr.count > 340 {
                tldr = String(tldr.prefix(340)) + "…"
            }
        } else {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = description
            var sentences: [String] = []
            tokenizer.enumerateTokens(in: description.startIndex..<description.endIndex) { range, _ in
                let s = String(description[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if s.count >= 35 && s.count <= 260 {
                    sentences.append(s)
                }
                return sentences.count < 40
            }
            tldr = sentences.prefix(2).joined(separator: " ")
        }

        if !chapters.isEmpty {
            bullets = chapters.prefix(7).map { "[\(GlowFormat.duration($0.startSeconds))] \($0.title)" }
        } else if !segments.isEmpty {
            let pickCount = min(5, segments.count)
            let step = max(1, segments.count / pickCount)
            var idx = 0
            while idx < segments.count && bullets.count < pickCount {
                bullets.append(segments[idx].formattedLine)
                idx += step
            }
        }

        return (
            tldr.isEmpty ? "No transcript or detailed description available for this video yet." : tldr,
            bullets
        )
    }

    private let answerStopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "you", "your", "are", "was", "were",
        "have", "has", "had", "not", "but", "what", "whats", "how", "why", "who", "when", "where",
        "which", "does", "did", "can", "could", "would", "should", "will", "about", "into", "over",
        "after", "before", "there", "their", "they", "them", "then", "than", "just", "very", "more",
        "some", "any", "all", "video", "explain", "tell", "give", "mean", "talk", "say", "says",
        "said", "like", "make", "made", "been", "also", "only", "much", "many"
    ]

    private func keywordAnswer(question: String, context: String) -> String {
        let rawQWords = question.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 }
        let filteredQWords = rawQWords.filter { !answerStopWords.contains($0) }
        let qTerms = Array(Set((filteredQWords.isEmpty ? rawQWords : filteredQWords).map(simpleStem)))

        let lines = context.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }

        guard !qTerms.isEmpty, !lines.isEmpty else {
            return "I couldn't find an exact match for that in the video's transcript or description. Try asking about a specific topic or chapter."
        }

        var scored: [(index: Int, score: Double, line: String)] = []
        for (idx, line) in lines.enumerated() {
            // Skip bare section headings such as "Chapters:" or "Timestamped Transcript:".
            if line.hasSuffix(":") && !line.hasPrefix("[") { continue }

            let lineStems = line.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 && !answerStopWords.contains($0) }
                .map(simpleStem)
            guard !lineStems.isEmpty else { continue }

            var score = 0.0
            var matchedTerms = 0
            for qTerm in qTerms {
                var exactHits = 0
                var prefixHits = 0
                for tok in lineStems {
                    if tok == qTerm {
                        exactHits += 1
                    } else if qTerm.count >= 4 && tok.count >= 4 && (tok.hasPrefix(qTerm) || qTerm.hasPrefix(tok)) {
                        prefixHits += 1
                    }
                }
                if exactHits > 0 {
                    matchedTerms += 1
                    // Base match weight plus capped term-frequency (TF) bonus.
                    score += 2.0 + (0.6 * Double(min(exactHits - 1, 2)))
                } else if prefixHits > 0 {
                    matchedTerms += 1
                    score += 1.4 + (0.4 * Double(min(prefixHits - 1, 2)))
                }
            }

            guard matchedTerms > 0 else { continue }
            // Coverage bonus when multiple distinct query terms hit the same line.
            score += Double(matchedTerms - 1) * 0.9
            // Slightly prefer timestamped transcript/chapter lines.
            if line.hasPrefix("[") { score += 1.0 }
            scored.append((idx, score, line))
        }

        let ranked = scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.index < $1.index
        }

        var selected: [(index: Int, line: String)] = []
        var usedIndices = Set<Int>()
        for entry in ranked {
            guard selected.count < 3 else { break }
            if usedIndices.insert(entry.index).inserted {
                selected.append((entry.index, entry.line))
            }
        }

        guard !selected.isEmpty else {
            return "I couldn't find an exact match for that in the video's transcript or description. Try asking about a specific topic or chapter."
        }

        // Include one adjacent context line right after the top hit when it adds continuation.
        var output: [String] = []
        let top = selected[0]
        output.append(top.line)
        let nextIdx = top.index + 1
        if nextIdx < lines.count, !usedIndices.contains(nextIdx) {
            let nextLine = lines[nextIdx]
            let isHeader = nextLine.hasSuffix(":") && !nextLine.hasPrefix("[")
            let bothTranscript = top.line.hasPrefix("[") && nextLine.hasPrefix("[")
            if !isHeader && (bothTranscript || top.line.count < 220) && nextLine.count <= 280 {
                usedIndices.insert(nextIdx)
                output.append(nextLine)
            }
        }

        for extra in selected.dropFirst() where output.count < 3 {
            output.append(extra.line)
        }
        return output.joined(separator: "\n\n")
    }

    private func simpleStem(_ word: String) -> String {
        if word.count > 4 && (word.hasSuffix("ies") || word.hasSuffix("ied")) {
            return String(word.dropLast(3)) + "y"
        }
        for suffix in ["ations", "ation", "tions", "tion", "ments", "ment", "ness", "ings", "ing", "ers", "ed", "es", "ly", "s"] {
            if word.hasSuffix(suffix), word.count - suffix.count >= 3 {
                return String(word.dropLast(suffix.count))
            }
        }
        return word
    }

    // MARK: - Timestamp Extraction Helper (for clickable UI links)

    nonisolated static func extractTimestamps(from text: String) -> [TimestampChip] {
        let pattern = #"\[?(\d{1,2}:\d{2}(?::\d{2})?)\]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<Int>()
        var chips: [TimestampChip] = []
        for match in matches {
            let label = nsText.substring(with: match.range(at: 1))
            let seconds = Double(GlowFormat.parseDuration(label))
            guard seconds >= 0, seen.insert(Int(seconds)).inserted else { continue }
            chips.append(TimestampChip(label: label, seconds: seconds))
        }
        return chips
    }

    // MARK: - Multi-Client Timestamped Transcript Fetch

    private func fetchTranscriptSegments(videoId: String, preferredLanguage: String = "en") async -> [TranscriptSegment] {
        let clients: [YouTubeClientConfig] = [.web, .androidMobile, .iPadOS]
        for client in clients {
            if let segs = await fetchCaptions(videoId: videoId, client: client, preferredLanguage: preferredLanguage), !segs.isEmpty {
                return mergeIntoReadableChunks(segs)
            }
        }
        return []
    }

    private func fetchCaptions(
        videoId: String,
        client: YouTubeClientConfig,
        preferredLanguage: String = "en"
    ) async -> [TranscriptSegment]? {
        let normalizedPref = normalizeLanguageCode(preferredLanguage)
        let basePref = normalizedPref.split(separator: "-").first.map(String.init) ?? "en"
        guard let url = URL(string: "\(YouTubeClientConfig.apiYouTube)player?prettyPrint=false") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientId, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        let body: [String: Any] = [
            "context": client.contextDictionary(gl: "US", hl: basePref, visitorData: nil),
            "videoId": videoId
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await session.data(for: request),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tracks = InnerTubeParsers.firstNode(
                in: json,
                path: ["captions", "playerCaptionsTracklistRenderer", "captionTracks"]
              ) as? [[String: Any]],
              !tracks.isEmpty else {
            return nil
        }

        // Preference order:
        // manual in preferredLanguage -> auto in preferredLanguage
        // -> manual English -> auto English -> any manual -> first track
        let isAuto: ([String: Any]) -> Bool = { (($0["kind"] as? String) ?? "").lowercased() == "asr" }
        let codeOf: ([String: Any]) -> String = { (($0["languageCode"] as? String) ?? "").lowercased() }

        let preferred = tracks.first(where: { matchesLanguage(codeOf($0), target: normalizedPref, base: basePref) && !isAuto($0) })
            ?? tracks.first(where: { matchesLanguage(codeOf($0), target: normalizedPref, base: basePref) && isAuto($0) })
            ?? tracks.first(where: { matchesLanguage(codeOf($0), target: "en", base: "en") && !isAuto($0) })
            ?? tracks.first(where: { matchesLanguage(codeOf($0), target: "en", base: "en") && isAuto($0) })
            ?? tracks.first(where: { !isAuto($0) })
            ?? tracks[0]

        guard let baseURLString = preferred["baseUrl"] as? String else { return nil }

        // 1) Try JSON3 format (exact millisecond timestamps, cleanest text)
        let json3String = baseURLString.contains("fmt=")
            ? baseURLString
            : (baseURLString + (baseURLString.contains("?") ? "&" : "?") + "fmt=json3")
        if let json3URL = URL(string: json3String),
           let (capData, _) = try? await session.data(from: json3URL),
           let capJSON = try? JSONSerialization.jsonObject(with: capData) as? [String: Any] {
            let parsed = parseJSON3Captions(capJSON)
            if !parsed.isEmpty { return parsed }
        }

        // 2) Fall back to timed XML format preserving `start` / `t` attributes
        guard let xmlURL = URL(string: baseURLString),
              let (xmlData, _) = try? await session.data(from: xmlURL),
              let xml = String(data: xmlData, encoding: .utf8) else {
            return nil
        }
        return parseXMLCaptionsWithTimestamps(xml)
    }

    private func parseJSON3Captions(_ json: [String: Any]) -> [TranscriptSegment] {
        guard let events = json["events"] as? [[String: Any]] else { return [] }
        var segments: [TranscriptSegment] = []
        for event in events {
            guard let segs = event["segs"] as? [[String: Any]] else { continue }
            let rawText = segs.compactMap { $0["utf8"] as? String }.joined()
            let clean = decodeEntities(rawText)
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != "[Music]" else { continue }
            let startMs = (event["tStartMs"] as? Double) ?? Double((event["tStartMs"] as? Int) ?? 0)
            segments.append(TranscriptSegment(startSeconds: startMs / 1000.0, text: clean))
        }
        return segments
    }

    private func parseXMLCaptionsWithTimestamps(_ xml: String) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        let patterns = [
            #"<text[^>]*start="([0-9.]+)"[^>]*>([\s\S]*?)</text>"#,
            #"<p[^>]*t="([0-9]+)"[^>]*>([\s\S]*?)</p>"#
        ]
        for (idx, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsXML = xml as NSString
            let matches = regex.matches(in: xml, range: NSRange(location: 0, length: nsXML.length))
            for match in matches where match.numberOfRanges >= 3 {
                let rawStart = nsXML.substring(with: match.range(at: 1))
                let rawBody = nsXML.substring(with: match.range(at: 2))
                let startSec = (Double(rawStart) ?? 0) / (idx == 1 ? 1000.0 : 1.0)
                let text = decodeEntities(rawBody.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression))
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty && text != "[Music]" {
                    segments.append(TranscriptSegment(startSeconds: startSec, text: text))
                }
            }
            if !segments.isEmpty { break }
        }
        return segments
    }

    /// Groups rapid 2-second caption snippets into ~15s readable timestamped lines
    /// while stripping rolling/repeated auto-ASR overlap phrases across adjacent segments.
    private func mergeIntoReadableChunks(_ raw: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !raw.isEmpty else { return [] }
        var merged: [TranscriptSegment] = []
        var chunkStart = raw[0].startSeconds
        var buffer: [String] = []
        var charCount = 0
        var previousSegmentNorm: [String] = []
        var rollingTailNorm: [String] = []

        for seg in raw {
            let curWords = seg.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let curNorm = curWords.map(normalizeWordForOverlap)
            let cleaned = stripOverlappingPrefix(
                currentWords: curWords,
                currentNorm: curNorm,
                previousSegmentNorm: previousSegmentNorm,
                rollingTailNorm: rollingTailNorm
            )
            previousSegmentNorm = curNorm
            guard !cleaned.isEmpty else { continue }

            let cleanedWords = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let cleanedNorm = cleanedWords.map(normalizeWordForOverlap)
            rollingTailNorm.append(contentsOf: cleanedNorm)
            if rollingTailNorm.count > 10 {
                rollingTailNorm.removeFirst(rollingTailNorm.count - 10)
            }

            let elapsed = seg.startSeconds - chunkStart
            if !buffer.isEmpty && (elapsed >= 15.0 || charCount >= 180) {
                merged.append(TranscriptSegment(startSeconds: chunkStart, text: buffer.joined(separator: " ")))
                chunkStart = seg.startSeconds
                buffer = []
                charCount = 0
            } else if buffer.isEmpty {
                chunkStart = seg.startSeconds
            }
            buffer.append(cleaned)
            charCount += cleaned.count + 1
        }
        if !buffer.isEmpty {
            merged.append(TranscriptSegment(startSeconds: chunkStart, text: buffer.joined(separator: " ")))
        }
        return merged
    }

    private func stripOverlappingPrefix(
        currentWords: [String],
        currentNorm: [String],
        previousSegmentNorm: [String],
        rollingTailNorm: [String]
    ) -> String {
        guard !currentWords.isEmpty else { return "" }
        if !previousSegmentNorm.isEmpty && currentNorm == previousSegmentNorm {
            return ""
        }

        let maxOverlap = min(6, rollingTailNorm.count, currentNorm.count)
        if maxOverlap >= 2 {
            for k in stride(from: maxOverlap, through: 2, by: -1) {
                let tailSlice = rollingTailNorm[(rollingTailNorm.count - k)...]
                let headSlice = currentNorm[0..<k]
                if tailSlice.elementsEqual(headSlice) && tailSlice.allSatisfy({ !$0.isEmpty }) {
                    return currentWords.dropFirst(k).joined(separator: " ")
                }
            }
        }
        return currentWords.joined(separator: " ")
    }

    private func normalizeWordForOverlap(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }

    private func normalizeLanguageCode(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "en" : trimmed
    }

    private func matchesLanguage(_ trackCode: String, target: String, base: String) -> Bool {
        guard !trackCode.isEmpty else { return false }
        return trackCode == target || trackCode == base || trackCode.hasPrefix(base + "-")
    }

    private func decodeEntities(_ input: String) -> String {
        input
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}
