import Foundation

/// Native Swift InnerTube client ported from Flow's `InnerTube.kt` & `InnerTubeVideoStreamExtractor.kt`.
actor InnerTubeService {
    static let shared = InnerTubeService()

    private let session: URLSession
    private let streamSession: URLSession
    private var visitorData: String?
    private var localeGL: String = Locale.current.region?.identifier ?? "US"
    private var localeHL: String = Locale.current.language.languageCode?.identifier ?? "en"
    private var shortStreamCache: [String: (resolution: StreamResolution, fetchedAt: Date)] = [:]
    private var inFlightShortResolves: [String: Task<StreamResolution, Error>] = [:]
    private let shortCacheTTL: TimeInterval = 20 * 60
    private let maxShortCacheEntries = 60

    private init() {
        let fastConfig = URLSessionConfiguration.default
        fastConfig.timeoutIntervalForRequest = 8
        fastConfig.timeoutIntervalForResource = 16
        fastConfig.httpMaximumConnectionsPerHost = 10
        self.session = URLSession(configuration: fastConfig)

        let streamConfig = URLSessionConfiguration.default
        streamConfig.timeoutIntervalForRequest = 18
        streamConfig.timeoutIntervalForResource = 35
        streamConfig.httpMaximumConnectionsPerHost = 6
        self.streamSession = URLSession(configuration: streamConfig)
    }

    func updateLocale(gl: String, hl: String) {
        let cleanGL = gl.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cleanGL.count == 2 {
            self.localeGL = cleanGL
        }
        let cleanHL = hl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !cleanHL.isEmpty {
            self.localeHL = cleanHL
        }
    }

    // MARK: - Visitor Data Minting (mirrors VisitorDataMint.kt)

    func ensureVisitorData() async -> String? {
        if let existing = visitorData, existing.hasPrefix("Cg") {
            return existing
        }
        if let minted = await mintFromVisitorIdEndpoint() {
            visitorData = minted
            return minted
        }
        if let sw = await mintFromSwJsData() {
            visitorData = sw
            return sw
        }
        return nil
    }

    private func mintFromVisitorIdEndpoint() async -> String? {
        guard let url = URL(string: "\(YouTubeClientConfig.apiYouTube)visitor_id?prettyPrint=false") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(YouTubeClientConfig.web.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(YouTubeClientConfig.web.clientId, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(YouTubeClientConfig.web.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        let body: [String: Any] = ["context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: nil)]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: request),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vd = InnerTubeParsers.firstString(in: json, path: ["responseContext", "visitorData"]),
              vd.hasPrefix("Cg") else {
            return nil
        }
        return vd
    }

    private func mintFromSwJsData() async -> String? {
        guard let url = URL(string: "https://music.youtube.com/sw.js_data") else { return nil }
        var request = URLRequest(url: url)
        request.setValue(YouTubeClientConfig.web.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: request),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let pattern = #"(Cg[ts][A-Za-z0-9%_\-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    // MARK: - Core POST

    private func postJSON(
        urlString: String,
        client: YouTubeClientConfig,
        origin: String,
        body: [String: Any],
        useStreamSession: Bool = false,
        allowAccountAuth: Bool = false
    ) async throws -> [String: Any] {
        guard let url = URL(string: "\(urlString)?prettyPrint=false") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Goog-Api-Format-Version")
        request.setValue(client.clientId, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        request.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("\(localeHL),\(localeHL)-\(localeGL);q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let vd = visitorData, !vd.isEmpty {
            request.setValue(vd, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        // Anonymous-first privacy guard: account cookies are NEVER sent on Home, Trending, Shorts,
        // Channels, Suggestions, or normal Search/Playback unless a specific caller opts in as a fallback.
        let isWebClient = client.clientName == "WEB"
            || client.clientName == "WEB_REMIX"
            || client.clientName == "WEB_EMBEDDED_PLAYER"
            || client.clientName == "MWEB"
            || client.clientName == "TVHTML5_SIMPLY_EMBEDDED_PLAYER"
        if allowAccountAuth,
           isWebClient,
           let authHeaders = YouTubeAuthManager.authHeaders(forOrigin: origin) {
            for (header, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
        } else if origin == YouTubeClientConfig.originYouTube && isWebClient {
            // Explicitly signal Restricted Mode OFF and consent accepted on unauthenticated web requests.
            request.setValue("PREF=f2=8000000; SOCS=CAI", forHTTPHeaderField: "Cookie")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let activeSession = useStreamSession ? streamSession : session
        let (data, response) = try await activeSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "InnerTube", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "InnerTube", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
        }
        if let newVD = InnerTubeParsers.firstString(in: json, path: ["responseContext", "visitorData"]),
           newVD.hasPrefix("Cg") {
            visitorData = newVD
        }
        return json
    }

    // MARK: - Home / Discovery / Music

    func fetchHomeFeed(topicQuery: String? = nil) async throws -> [VideoItem] {
        let page = try await fetchHomeFeedPage(topicQuery: topicQuery, continuation: nil)
        return page.videos
    }

    func fetchHomeFeedPage(topicQuery: String? = nil, continuation: String? = nil) async throws -> (videos: [VideoItem], continuation: String?) {
        let _ = await ensureVisitorData()
        if let continuation, !continuation.isEmpty {
            let body: [String: Any] = [
                "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                "continuation": continuation
            ]
            let json = try await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)browse",
                client: .web,
                origin: YouTubeClientConfig.originYouTube,
                body: body
            )
            return (
                InnerTubeParsers.parseVideos(from: json),
                InnerTubeParsers.parseFeedContinuationToken(from: json)
            )
        }

        if let topicQuery, !topicQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            let page = try await fetchSearchPage(query: topicQuery, filter: .videos, continuation: nil)
            return (page.bundle.videos, page.continuation)
        }

        // Try FEwhat_to_watch browse first; run fallback searches concurrently if empty.
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": "FEwhat_to_watch"
        ]
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        ) {
            let videos = InnerTubeParsers.parseVideos(from: json)
            if videos.count >= 6 {
                return (videos, InnerTubeParsers.parseFeedContinuationToken(from: json))
            }
        }

        let queries = ["trending", "popular tech science", "new music official"]
        var merged: [VideoItem] = []
        var seen = Set<String>()
        var firstToken: String?

        await withTaskGroup(of: (Int, [VideoItem], String?).self) { group in
            for (idx, q) in queries.enumerated() {
                group.addTask {
                    guard let res = try? await self.fetchSearchPage(query: q, filter: .videos, continuation: nil) else {
                        return (idx, [], nil)
                    }
                    return (idx, res.bundle.videos, res.continuation)
                }
            }
            var batches: [(Int, [VideoItem], String?)] = []
            for await item in group {
                batches.append(item)
            }
            for item in batches.sorted(by: { $0.0 < $1.0 }) {
                if firstToken == nil { firstToken = item.2 }
                for v in item.1 where seen.insert(v.id).inserted {
                    merged.append(v)
                }
            }
        }
        return (merged, firstToken)
    }

    func fetchTrendingPage(regionGL: String? = nil, continuation: String? = nil) async throws -> (videos: [VideoItem], continuation: String?) {
        let _ = await ensureVisitorData()
        let gl = (regionGL?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()).flatMap { $0.count == 2 ? $0 : nil } ?? localeGL

        if let continuation, !continuation.isEmpty {
            let body: [String: Any] = [
                "context": YouTubeClientConfig.web.contextDictionary(gl: gl, hl: localeHL, visitorData: visitorData),
                "continuation": continuation
            ]
            let json = try await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)browse",
                client: .web,
                origin: YouTubeClientConfig.originYouTube,
                body: body
            )
            return (
                InnerTubeParsers.parseVideos(from: json).filter { !$0.isShort },
                InnerTubeParsers.parseFeedContinuationToken(from: json)
            )
        }

        // Primary: YouTube regional Trending feed (`FEtrending`) with explicit `gl`.
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: gl, hl: localeHL, visitorData: visitorData),
            "browseId": "FEtrending"
        ]
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        ) {
            let videos = InnerTubeParsers.parseVideos(from: json).filter { !$0.isShort }
            if videos.count >= 4 {
                return (videos, InnerTubeParsers.parseFeedContinuationToken(from: json))
            }
        }

        // Fallback: regional trending search query using explicit country name.
        let regionName = GlowRegions.displayName(for: gl)
        let query = "trending videos today \(regionName)"
        let page = try await fetchSearchPage(query: query, filter: .videos, continuation: nil)
        return (page.bundle.videos.filter { !$0.isShort }, page.continuation)
    }

    func songRadio(seed: VideoItem, excluding: Set<String>) async -> [VideoItem] {
        let client = YouTubeClientConfig.webRemix
        let body: [String: Any] = [
            "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "videoId": seed.id,
            "playlistId": "RDAMVM" + seed.id,
            "isAudioOnly": true
        ]
        var seen = excluding
        var songs: [VideoItem] = []
        if let json = try? await postJSON(urlString: YouTubeClientConfig.apiYouTubeMusic + "next",
                                         client: client, origin: YouTubeClientConfig.originYouTubeMusic, body: body) {
            for (_, row) in InnerTubeParsers.collectObjects(in: json, matching: ["playlistPanelVideoRenderer"]) {
                guard let id = row["videoId"] as? String, id.count == 11,
                      row["unplayableText"] == nil, seen.insert(id).inserted else { continue }
                let title = InnerTubeParsers.text(from: row["title"])
                guard !title.isEmpty else { continue }
                let byline = row["shortBylineText"] ?? row["longBylineText"]
                let artist = InnerTubeParsers.collectObjects(in: byline ?? [:], matching: ["browseEndpoint"])
                    .compactMap { $0.1["browseId"] as? String }.first { $0.hasPrefix("UC") }
                let length = InnerTubeParsers.text(from: row["lengthText"])
                let thumb = InnerTubeParsers.bestThumbnail(from: row["thumbnail"], fallbackVideoId: id)
                songs.append(VideoItem(id: id, title: title, channelName: InnerTubeParsers.text(from: byline),
                                       channelId: artist ?? "", thumbnailURL: thumb,
                                       durationSeconds: GlowFormat.parseDuration(length),
                                       durationText: length, isMusic: true))
            }
        }
        if songs.isEmpty, !Task.isCancelled,
           let results = try? await search(query: seed.channelName + " " + seed.title + " songs", filter: .music) {
            songs = results.videos.filter { seen.insert($0.id).inserted && !$0.isLive && !$0.isShort }
        }
        return songs
    }

    func fetchMusicHome(seeds: [String] = [], mood: String? = nil) async throws -> [(title: String, items: [VideoItem])] {
        let _ = await ensureVisitorData()
        let cleanMood = mood?.trimmingCharacters(in: .whitespacesAndNewlines)

        // When a mood chip is active, build tailored shelves for that mood in one bounded round.
        if let cleanMood, !cleanMood.isEmpty, cleanMood.lowercased() != "all" {
            let moodQueries: [(String, String)] = [
                ("\(cleanMood) picks", "\(cleanMood) music mix official audio"),
                ("Trending in \(cleanMood)", "best \(cleanMood) songs 2026"),
                ("\(cleanMood) playlists & sessions", "\(cleanMood) playlist songs")
            ]
            var moodShelves: [(title: String, items: [VideoItem])] = []
            await withTaskGroup(of: (Int, String, [VideoItem]).self) { group in
                for (idx, pair) in moodQueries.enumerated() {
                    group.addTask {
                        let bundle = try? await self.search(query: pair.1, filter: .music)
                        let items = Array((bundle?.videos ?? []).prefix(16))
                        return (idx, pair.0, items)
                    }
                }
                var raw: [(Int, String, [VideoItem])] = []
                for await item in group where !item.2.isEmpty {
                    raw.append(item)
                }
                moodShelves = raw.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
            }
            if !moodShelves.isEmpty { return moodShelves }
        }

        // Base anonymous YouTube Music home shelves (`FEmusic_home`).
        let client = YouTubeClientConfig.webRemix
        let body: [String: Any] = [
            "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": "FEmusic_home"
        ]
        var baseShelves: [(title: String, items: [VideoItem])] = []
        if let json = try? await postJSON(
            urlString: YouTubeClientConfig.apiYouTubeMusic + "browse",
            client: client,
            origin: YouTubeClientConfig.originYouTubeMusic,
            body: body
        ) {
            baseShelves = InnerTubeParsers.musicShelves(from: json)
        }
        try Task.checkCancellation()

        // Enrich with personalized on-device seed shelves (music search history / top artists) — zero account cookies.
        let cleanSeeds = Array(
            seeds
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(2)
        )
        var personalizedShelves: [(title: String, items: [VideoItem])] = []
        if !cleanSeeds.isEmpty {
            await withTaskGroup(of: (Int, String, [VideoItem]).self) { group in
                for (idx, seed) in cleanSeeds.enumerated() {
                    group.addTask {
                        let bundle = try? await self.search(query: seed, filter: .music)
                        let items = Array((bundle?.videos ?? []).prefix(16))
                        return (idx, "Because you like \(seed)", items)
                    }
                }
                var raw: [(Int, String, [VideoItem])] = []
                for await item in group where !item.2.isEmpty {
                    raw.append(item)
                }
                personalizedShelves = raw.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
            }
        }

        let merged = personalizedShelves + baseShelves
        if !merged.isEmpty { return merged }

        let fallback = try await search(query: "trending songs", filter: .music)
        return fallback.videos.isEmpty ? [] : [("Trending songs", fallback.videos)]
    }

    private static let shortsQueryPool: [String] = [
        "trending shorts",
        "#shorts viral",
        "#shorts comedy",
        "#shorts technology",
        "#shorts science",
        "#shorts gaming",
        "#shorts music",
        "#shorts cooking",
        "#shorts sports",
        "#shorts travel",
        "#shorts movies",
        "#shorts facts",
        "#shorts diy",
        "#shorts design",
        "#shorts history"
    ]

    func fetchShortsFeed(query: String = "trending shorts", rotatePool: Bool = false) async throws -> [VideoItem] {
        let _ = await ensureVisitorData()
        let gl = localeGL
        let hl = localeHL
        let vd = visitorData

        var queries: [String] = [query]
        let others = Self.shortsQueryPool.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        if rotatePool {
            queries.append(contentsOf: others.shuffled().prefix(2))
        } else {
            queries.append(contentsOf: others.shuffled().prefix(2))
        }

        var collected: [VideoItem] = []
        var seen = Set<String>()

        await withTaskGroup(of: [VideoItem].self) { group in
            for q in queries {
                group.addTask {
                    let body: [String: Any] = [
                        "context": YouTubeClientConfig.web.contextDictionary(gl: gl, hl: hl, visitorData: vd),
                        "query": q,
                        "params": "EgIYAQ=="
                    ]
                    guard let json = try? await self.postJSON(
                        urlString: "\(YouTubeClientConfig.apiYouTube)search",
                        client: .web,
                        origin: YouTubeClientConfig.originYouTube,
                        body: body
                    ) else { return [] }

                    var batch = InnerTubeParsers.parseShorts(from: json)
                    if batch.isEmpty {
                        batch = InnerTubeParsers.parseVideos(from: json)
                            .filter { $0.durationSeconds == 0 || $0.durationSeconds <= 90 }
                            .map {
                                var v = $0
                                v.isShort = true
                                return v
                            }
                    }
                    return batch
                }
            }
            for await batch in group {
                for item in batch where item.id.count == 11 && seen.insert(item.id).inserted {
                    collected.append(item)
                }
            }
        }

        // Fallback without params if YouTube returns an empty Shorts shelf for the filtered query.
        if collected.isEmpty {
            let fallbackQueries = ["\(query) shorts", others.randomElement() ?? "#shorts"]
            await withTaskGroup(of: [VideoItem].self) { group in
                for q in fallbackQueries {
                    group.addTask {
                        guard let res = try? await self.fetchSearchPage(query: q, filter: .videos, continuation: nil) else {
                            return []
                        }
                        return res.bundle.videos.filter { $0.isShort || $0.durationSeconds == 0 || $0.durationSeconds <= 75 }
                            .map {
                                var v = $0
                                v.isShort = true
                                return v
                            }
                    }
                }
                for await batch in group {
                    for item in batch where item.id.count == 11 && seen.insert(item.id).inserted {
                        collected.append(item)
                    }
                }
            }
        }

        return Array((rotatePool ? collected.shuffled() : collected).prefix(24))
    }

    // MARK: - Search & Suggestions

    func searchSuggestions(query: String) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: "https://suggestqueries-clients6.youtube.com/complete/search") else {
            return []
        }
        comps.queryItems = [
            URLQueryItem(name: "client", value: "youtube"),
            URLQueryItem(name: "ds", value: "yt"),
            URLQueryItem(name: "hl", value: localeHL),
            URLQueryItem(name: "gl", value: localeGL),
            URLQueryItem(name: "q", value: trimmed)
        ]
        guard let url = comps.url else { return [] }
        var request = URLRequest(url: url)
        request.setValue(YouTubeClientConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: request),
              let raw = String(data: data, encoding: .utf8) else {
            return []
        }
        return InnerTubeParsers.parseSuggestions(from: raw)
    }

    func searchMusicArtists(query: String) async -> [ChannelInfo] {
        let client = YouTubeClientConfig.webRemix
        let body: [String: Any] = [
            "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "query": query,
            "params": "EgWKAQIgAWoMEA4QChADEAQQCRAF"
        ]
        guard let json = try? await postJSON(urlString: YouTubeClientConfig.apiYouTubeMusic + "search",
                                             client: client, origin: YouTubeClientConfig.originYouTubeMusic,
                                             body: body) else { return [] }
        var artists: [ChannelInfo] = []
        var seen = Set<String>()
        for (_, row) in InnerTubeParsers.collectObjects(in: json, matching: ["musicResponsiveListItemRenderer"]) {
            guard let id = InnerTubeParsers.firstString(in: row, path: ["navigationEndpoint", "browseEndpoint", "browseId"]),
                  id.hasPrefix("UC"), let columns = row["flexColumns"] as? [[String: Any]],
                  let first = columns.first else { continue }
            let name = InnerTubeParsers.text(from: InnerTubeParsers.firstNode(in: first,
                path: ["musicResponsiveListItemFlexColumnRenderer", "text"]))
            guard !name.isEmpty, seen.insert(id).inserted else { continue }
            let thumbnail = InnerTubeParsers.firstNode(in: row, path: ["thumbnail", "musicThumbnailRenderer", "thumbnail"])
            artists.append(ChannelInfo(id: id, name: name, handle: "",
                avatarURL: InnerTubeParsers.bestThumbnail(from: thumbnail), bannerURL: "",
                subscriberCountText: "", descriptionText: ""))
            if artists.count == 4 { break }
        }
        return artists
    }

    struct MusicArtistPage {
        let info: ChannelInfo
        let songs: [VideoItem]
    }

    func fetchMusicArtist(
        artistId: String,
        fallbackName: String = "",
        fallbackAvatarURL: String = ""
    ) async throws -> MusicArtistPage {
        let _ = await ensureVisitorData()
        let cleanId = artistId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFallbackName = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFallbackAvatar = fallbackAvatarURL.trimmingCharacters(in: .whitespacesAndNewlines)

        var resolvedId = cleanId
        var resolvedName = cleanFallbackName
        var resolvedAvatar = cleanFallbackAvatar
        var resolvedBanner = ""
        var resolvedSubscribers = ""
        var resolvedDescription = ""
        var songs: [VideoItem] = []

        // Primary: YouTube Music artist browse endpoint (`WEB_REMIX`).
        if !cleanId.isEmpty {
            let client = YouTubeClientConfig.webRemix
            let body: [String: Any] = [
                "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                "browseId": cleanId
            ]
            if let json = try? await postJSON(
                urlString: YouTubeClientConfig.apiYouTubeMusic + "browse",
                client: client,
                origin: YouTubeClientConfig.originYouTubeMusic,
                body: body
            ) {
                let header = (InnerTubeParsers.firstNode(in: json, path: ["header", "musicImmersiveHeaderRenderer"]) as? [String: Any])
                    ?? (InnerTubeParsers.firstNode(in: json, path: ["header", "musicVisualHeaderRenderer"]) as? [String: Any])
                    ?? (InnerTubeParsers.firstNode(in: json, path: ["header", "musicHeaderRenderer"]) as? [String: Any])
                if let header {
                    let headerTitle = InnerTubeParsers.text(from: header["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !headerTitle.isEmpty { resolvedName = headerTitle }

                    let headerDesc = InnerTubeParsers.text(from: header["description"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !headerDesc.isEmpty { resolvedDescription = headerDesc }

                    let thumbNode = InnerTubeParsers.firstNode(in: header, path: ["thumbnail", "musicThumbnailRenderer", "thumbnail"])
                        ?? header["thumbnail"]
                    let headerThumb = InnerTubeParsers.bestThumbnail(from: thumbNode)
                    if !headerThumb.isEmpty {
                        resolvedBanner = headerThumb
                        if resolvedAvatar.isEmpty { resolvedAvatar = headerThumb }
                    }

                    let fgThumb = InnerTubeParsers.bestThumbnail(
                        from: InnerTubeParsers.firstNode(in: header, path: ["foregroundThumbnail", "musicThumbnailRenderer", "thumbnail"])
                    )
                    if !fgThumb.isEmpty { resolvedAvatar = fgThumb }

                    let subText = InnerTubeParsers.text(
                        from: InnerTubeParsers.firstNode(in: header, path: ["subscriptionButton", "subscribeButtonRenderer", "subscriberCountText"])
                    )
                    if !subText.isEmpty {
                        resolvedSubscribers = subText
                    } else {
                        let longSub = InnerTubeParsers.text(
                            from: InnerTubeParsers.firstNode(in: header, path: ["subscriptionButton", "subscribeButtonRenderer", "longSubscriberCountText"])
                        )
                        if !longSub.isEmpty { resolvedSubscribers = longSub }
                    }
                }

                if let micro = InnerTubeParsers.firstNode(in: json, path: ["microformat", "microformatDataRenderer"]) as? [String: Any] {
                    if resolvedName.isEmpty, let title = micro["title"] as? String {
                        resolvedName = title.replacingOccurrences(of: " - YouTube Music", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if resolvedDescription.isEmpty, let desc = micro["description"] as? String {
                        resolvedDescription = desc
                    }
                    if resolvedAvatar.isEmpty {
                        resolvedAvatar = InnerTubeParsers.bestThumbnail(from: micro["thumbnail"])
                    }
                }

                // Prefer the "Songs" shelf and follow its "Show all" browseEndpoint when available.
                var shelfSongs: [VideoItem] = []
                var showAllEndpoint: (browseId: String, params: String?)?
                for (_, shelf) in InnerTubeParsers.collectObjects(in: json["contents"] ?? json, matching: ["musicShelfRenderer"], limit: 12) {
                    let shelfTitle = InnerTubeParsers.text(from: shelf["title"]).lowercased()
                    let items = (shelf["contents"] as? [[String: Any]] ?? [])
                        .compactMap { $0["musicResponsiveListItemRenderer"] as? [String: Any] }
                        .compactMap { InnerTubeParsers.parseMusicListItem($0) }
                    if shelfTitle.contains("song") || shelfTitle.isEmpty {
                        shelfSongs.append(contentsOf: items)
                        if showAllEndpoint == nil,
                           let browseId = InnerTubeParsers.firstString(in: shelf, path: ["bottomEndpoint", "browseEndpoint", "browseId"]),
                           !browseId.isEmpty {
                            let params = InnerTubeParsers.firstString(in: shelf, path: ["bottomEndpoint", "browseEndpoint", "params"])
                            showAllEndpoint = (browseId, params)
                        }
                    }
                }

                if let endpoint = showAllEndpoint {
                    var allSongsBody: [String: Any] = [
                        "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                        "browseId": endpoint.browseId
                    ]
                    if let params = endpoint.params, !params.isEmpty {
                        allSongsBody["params"] = params
                    }
                    if let allSongsJSON = try? await postJSON(
                        urlString: YouTubeClientConfig.apiYouTubeMusic + "browse",
                        client: client,
                        origin: YouTubeClientConfig.originYouTubeMusic,
                        body: allSongsBody
                    ) {
                        let expanded = InnerTubeParsers.parseVideos(from: allSongsJSON, isMusic: true)
                        if !expanded.isEmpty {
                            shelfSongs = expanded
                        }
                    }
                }

                if shelfSongs.isEmpty {
                    shelfSongs = InnerTubeParsers.musicShelves(from: json).flatMap(\.items).filter {
                        $0.channelId == cleanId || $0.channelName.localizedCaseInsensitiveContains(resolvedName)
                    }
                }
                songs = shelfSongs
            }
            try Task.checkCancellation()
        }

        // Fallback: if browse yielded no songs (or no artistId was supplied), search YouTube Music.
        if songs.isEmpty && !resolvedName.isEmpty {
            if resolvedId.isEmpty {
                let matchedArtists = await searchMusicArtists(query: resolvedName)
                if let exact = matchedArtists.first(where: { $0.name.caseInsensitiveCompare(resolvedName) == .orderedSame }) {
                    resolvedId = exact.id
                    if resolvedAvatar.isEmpty { resolvedAvatar = exact.avatarURL }
                }
                try Task.checkCancellation()
            }

            let queries = ["\(resolvedName) songs", resolvedName]
            for q in queries {
                guard songs.isEmpty else { break }
                if let bundle = try? await search(query: q, filter: .music) {
                    let candidates = bundle.videos.filter { !$0.isLive && !$0.isShort }
                    let matching = candidates.filter {
                        (!resolvedId.isEmpty && $0.channelId == resolvedId)
                            || $0.channelName.localizedCaseInsensitiveContains(resolvedName)
                    }
                    songs = matching
                }
                try Task.checkCancellation()
            }
        }

        var seen = Set<String>()
        let normalizedSongs = songs.compactMap { item -> VideoItem? in
            guard item.id.count == 11, seen.insert(item.id).inserted else { return nil }
            var copy = item
            copy.isMusic = true
            if copy.channelId.isEmpty { copy.channelId = resolvedId }
            if copy.channelName.isEmpty { copy.channelName = resolvedName }
            if copy.channelAvatarURL.isEmpty { copy.channelAvatarURL = resolvedAvatar }
            return copy
        }

        let info = ChannelInfo(
            id: resolvedId,
            name: resolvedName.isEmpty ? "Artist" : resolvedName,
            handle: "",
            avatarURL: resolvedAvatar,
            bannerURL: resolvedBanner,
            subscriberCountText: resolvedSubscribers,
            descriptionText: resolvedDescription
        )
        return MusicArtistPage(info: info, songs: normalizedSongs)
    }

    func search(query: String, filter: SearchFilter = .all) async throws -> SearchResultsBundle {
        let page = try await fetchSearchPage(query: query, filter: filter, continuation: nil)
        return page.bundle
    }

    func fetchSearchPage(query: String, filter: SearchFilter = .all, continuation: String? = nil) async throws -> (bundle: SearchResultsBundle, continuation: String?) {
        let _ = await ensureVisitorData()
        if let continuation, !continuation.isEmpty {
            let music = filter == .music && continuation.hasPrefix("music:")
            let client = music ? YouTubeClientConfig.webRemix : YouTubeClientConfig.web
            let body: [String: Any] = [
                "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                "continuation": music ? String(continuation.dropFirst(6)) : continuation
            ]
            let json = try await postJSON(
                urlString: (music ? YouTubeClientConfig.apiYouTubeMusic : YouTubeClientConfig.apiYouTube) + "search",
                client: client,
                origin: music ? YouTubeClientConfig.originYouTubeMusic : YouTubeClientConfig.originYouTube,
                body: body
            )
            var bundle = InnerTubeParsers.parseSearchBundle(from: json, isMusic: filter == .music)
            if music { return (bundle, InnerTubeParsers.musicContinuation(from: json)) }
            if filter == .shorts {
                bundle = SearchResultsBundle(
                    videos: [],
                    channels: [],
                    playlists: [],
                    shorts: Self.normalizeShortsSearchItems(from: bundle)
                )
            }
            return (
                bundle,
                InnerTubeParsers.parseFeedContinuationToken(from: json)
            )
        }

        if filter == .music {
            let body: [String: Any] = [
                "context": YouTubeClientConfig.webRemix.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                "query": query,
                "params": "EgWKAQIIAWoMEA4QChADEAQQCRAF"
            ]
            if let json = try? await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTubeMusic)search",
                client: .webRemix,
                origin: YouTubeClientConfig.originYouTubeMusic,
                body: body
            ) {
                let parsed = InnerTubeParsers.parseSearchBundle(from: json, isMusic: true)
                if !parsed.videos.isEmpty {
                    return (parsed, InnerTubeParsers.musicContinuation(from: json))
                }
            }
            try Task.checkCancellation()
        }

        var body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "query": query
        ]
        switch filter {
        case .videos:
            body["params"] = "EgIQAQ=="
        case .shorts:
            body["params"] = "EgIYAQ=="
        case .channels:
            body["params"] = "EgIQAg=="
        case .playlists:
            body["params"] = "EgIQAw=="
        case .all, .music:
            break
        }

        var bundle = SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: [])
        var nextContinuation: String?
        var primaryError: Error?

        do {
            let json = try await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)search",
                client: .web,
                origin: YouTubeClientConfig.originYouTube,
                body: body
            )
            bundle = InnerTubeParsers.parseSearchBundle(from: json, isMusic: filter == .music)
            nextContinuation = InnerTubeParsers.parseFeedContinuationToken(from: json)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            primaryError = error
        }

        if filter == .shorts {
            let normalizedShorts = Self.normalizeShortsSearchItems(from: bundle)
            bundle = SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: normalizedShorts)
            if bundle.shorts.isEmpty {
                do {
                    let fallbackPage = try await fetchSearchPage(query: "\(query) #shorts", filter: .videos, continuation: nil)
                    bundle.shorts = Self.normalizeShortsSearchItems(from: fallbackPage.bundle)
                    if nextContinuation == nil {
                        nextContinuation = fallbackPage.continuation
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Keep the empty Shorts result rather than discarding the completed request.
                }
            }
        } else if filter == .all && bundle.videos.count < 4 && primaryError == nil {
            do {
                let fallbackPage = try await fetchSearchPage(query: query, filter: .videos, continuation: nil)
                var seenVideoIDs = Set(bundle.videos.map(\.id))
                for video in fallbackPage.bundle.videos where seenVideoIDs.insert(video.id).inserted {
                    bundle.videos.append(video)
                }
                if bundle.shorts.isEmpty && !fallbackPage.bundle.shorts.isEmpty {
                    bundle.shorts = fallbackPage.bundle.shorts
                }
                if nextContinuation == nil {
                    nextContinuation = fallbackPage.continuation
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep the primary `.all` bundle if the fallback video search fails.
            }
        }

        // If WEB search failed or returned empty (e.g. sensitive/explicit query filtered on web),
        // retry with Android/iOS mobile clients (which return `videoWithContextRenderer` nodes).
        if bundle.videos.isEmpty && bundle.shorts.isEmpty && bundle.channels.isEmpty && bundle.playlists.isEmpty {
            let fallbackClients: [YouTubeClientConfig] = [.androidMobile, .iOS]
            for fallbackClient in fallbackClients {
                let paramAttempts: [Any?] = (filter == .channels || filter == .playlists || filter == .shorts)
                    ? [body["params"], nil]
                    : [nil]
                var found = false
                for attemptParams in paramAttempts {
                    var mobileBody: [String: Any] = [
                        "context": fallbackClient.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                        "query": query
                    ]
                    if let attemptParams {
                        mobileBody["params"] = attemptParams
                    }
                    if let mobileJSON = try? await postJSON(
                        urlString: "\(YouTubeClientConfig.apiYouTube)search",
                        client: fallbackClient,
                        origin: YouTubeClientConfig.originYouTube,
                        body: mobileBody
                    ) {
                        let parsed = InnerTubeParsers.parseSearchBundle(from: mobileJSON, isMusic: filter == .music)
                        if !parsed.videos.isEmpty || !parsed.shorts.isEmpty || !parsed.channels.isEmpty || !parsed.playlists.isEmpty {
                            bundle = filter == .shorts
                                ? SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: Self.normalizeShortsSearchItems(from: parsed))
                                : parsed
                            if nextContinuation == nil {
                                nextContinuation = InnerTubeParsers.parseFeedContinuationToken(from: mobileJSON)
                            }
                            found = true
                            break
                        }
                    }
                }
                if found { break }
            }
        }

        // Last-resort HTML `ytInitialData` fallback (anonymous first).
        if bundle.videos.isEmpty && bundle.shorts.isEmpty && bundle.channels.isEmpty && bundle.playlists.isEmpty {
            if let htmlBundle = await fetchSearchPageFromHTML(query: query, filter: filter, allowAccountAuth: false) {
                bundle = htmlBundle.bundle
                if nextContinuation == nil {
                    nextContinuation = htmlBundle.continuation
                }
            }
        }

        // Targeted authenticated fallback ONLY when anonymous search returned zero results
        // and the active profile has an optional YouTube session linked (and Incognito is off).
        if bundle.videos.isEmpty && bundle.shorts.isEmpty && bundle.channels.isEmpty && bundle.playlists.isEmpty,
           YouTubeAuthManager.authHeaders(forOrigin: YouTubeClientConfig.originYouTube) != nil {
            if let authJSON = try? await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)search",
                client: .web,
                origin: YouTubeClientConfig.originYouTube,
                body: body,
                allowAccountAuth: true
            ) {
                let parsed = InnerTubeParsers.parseSearchBundle(from: authJSON, isMusic: filter == .music)
                if !parsed.videos.isEmpty || !parsed.shorts.isEmpty || !parsed.channels.isEmpty || !parsed.playlists.isEmpty {
                    bundle = filter == .shorts
                        ? SearchResultsBundle(videos: [], channels: [], playlists: [], shorts: Self.normalizeShortsSearchItems(from: parsed))
                        : parsed
                    if nextContinuation == nil {
                        nextContinuation = InnerTubeParsers.parseFeedContinuationToken(from: authJSON)
                    }
                }
            }
            if bundle.videos.isEmpty && bundle.shorts.isEmpty && bundle.channels.isEmpty && bundle.playlists.isEmpty,
               let htmlBundle = await fetchSearchPageFromHTML(query: query, filter: filter, allowAccountAuth: true) {
                bundle = htmlBundle.bundle
                if nextContinuation == nil {
                    nextContinuation = htmlBundle.continuation
                }
            }
        }

        if bundle.videos.isEmpty && bundle.shorts.isEmpty && bundle.channels.isEmpty && bundle.playlists.isEmpty,
           let primaryError {
            throw primaryError
        }

        return (bundle, nextContinuation)
    }

    private func fetchSearchPageFromHTML(query: String, filter: SearchFilter, allowAccountAuth: Bool = false) async -> (bundle: SearchResultsBundle, continuation: String?)? {
        guard var comps = URLComponents(string: "https://www.youtube.com/results") else { return nil }
        var items = [URLQueryItem(name: "search_query", value: query)]
        switch filter {
        case .videos: items.append(URLQueryItem(name: "sp", value: "EgIQAQ=="))
        case .shorts: items.append(URLQueryItem(name: "sp", value: "EgIYAQ=="))
        case .channels: items.append(URLQueryItem(name: "sp", value: "EgIQAg=="))
        case .playlists: items.append(URLQueryItem(name: "sp", value: "EgIQAw=="))
        case .all, .music: break
        }
        comps.queryItems = items
        guard let url = comps.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue(YouTubeClientConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("\(localeHL),\(localeHL)-\(localeGL);q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if allowAccountAuth,
           let authHeaders = YouTubeAuthManager.authHeaders(forOrigin: YouTubeClientConfig.originYouTube) {
            for (header, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
        } else {
            request.setValue("PREF=f2=8000000; SOCS=CAI", forHTTPHeaderField: "Cookie")
        }

        guard let (data, resp) = try? await session.data(for: request),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8),
              let marker = html.range(of: "var ytInitialData = ") else {
            return nil
        }
        let remainder = html[marker.upperBound...]
        guard let endRange = remainder.range(of: ";</script>") else { return nil }
        let jsonString = String(remainder[..<endRange.lowerBound])
        guard let jsonData = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        var parsed = InnerTubeParsers.parseSearchBundle(from: json, isMusic: filter == .music)
        if filter == .shorts {
            parsed = SearchResultsBundle(
                videos: [],
                channels: [],
                playlists: [],
                shorts: Self.normalizeShortsSearchItems(from: parsed)
            )
        }
        guard !parsed.videos.isEmpty || !parsed.shorts.isEmpty || !parsed.channels.isEmpty || !parsed.playlists.isEmpty else {
            return nil
        }
        return (parsed, InnerTubeParsers.parseFeedContinuationToken(from: json))
    }

    private static func normalizeShortsSearchItems(from bundle: SearchResultsBundle) -> [VideoItem] {
        var seen = Set<String>()
        var result: [VideoItem] = []

        for item in bundle.shorts where item.id.count == 11 && seen.insert(item.id).inserted {
            var copy = item
            copy.isShort = true
            result.append(copy)
        }
        for item in bundle.videos where item.isShort && item.id.count == 11 && seen.insert(item.id).inserted {
            result.append(item)
        }
        if result.isEmpty {
            for item in bundle.videos where (item.durationSeconds == 0 || item.durationSeconds <= 90)
                && item.id.count == 11
                && seen.insert(item.id).inserted {
                var copy = item
                copy.isShort = true
                result.append(copy)
            }
        }
        return result
    }

    // MARK: - Channel & Playlist

    func fetchChannel(channelId: String, fallbackName: String = "", home: Bool = false) async throws -> ChannelPageData {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": channelId,
            "params": home ? "EghmZWF0dXJlZA==" : "EgZ2aWRlb3PyBgQKAjoA"
        ]
        let json = try await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        )
        return InnerTubeParsers.parseChannelPage(from: json, fallbackId: channelId, fallbackName: fallbackName)
    }

    func fetchChannelShorts(channelId: String, fallbackName: String = "", fallbackAvatarURL: String = "") async throws -> [VideoItem] {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": channelId,
            "params": "EgZzaG9ydHPyBgUKA5oBAA==" // Shorts tab
        ]
        var shorts: [VideoItem] = []
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        ) {
            shorts = InnerTubeParsers.parseShorts(from: json)
            if shorts.isEmpty {
                shorts = InnerTubeParsers.parseVideos(from: json)
                    .filter { $0.isShort || $0.durationSeconds == 0 || $0.durationSeconds <= 90 }
            }
        }

        // Fallback search scoped to the channel name if YouTube omitted the Shorts tab.
        if shorts.isEmpty && !fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let res = try? await fetchSearchPage(query: "\(fallbackName) #shorts", filter: .videos, continuation: nil) {
                let matchingChannel = res.bundle.videos.filter {
                    ($0.channelId == channelId || $0.channelName.localizedCaseInsensitiveContains(fallbackName))
                        && ($0.isShort || $0.durationSeconds == 0 || $0.durationSeconds <= 90)
                }
                shorts = matchingChannel.isEmpty ? [] : matchingChannel
            }
        }

        var seen = Set<String>()
        return shorts.compactMap { item in
            guard item.id.count == 11, seen.insert(item.id).inserted else { return nil }
            var copy = item
            copy.isShort = true
            if copy.channelId.isEmpty { copy.channelId = channelId }
            if copy.channelName.isEmpty { copy.channelName = fallbackName }
            if copy.channelAvatarURL.isEmpty { copy.channelAvatarURL = fallbackAvatarURL }
            return copy
        }
    }

    func fetchChannelLive(channelId: String, fallbackName: String = "", fallbackAvatarURL: String = "") async throws -> [VideoItem] {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": channelId,
            "params": "EgdzdHJlYW1z8gYECgJ6AA==" // Streams (Live) tab
        ]
        var liveItems: [VideoItem] = []
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        ) {
            if let tabs = InnerTubeParsers.firstNode(in: json, path: ["contents", "twoColumnBrowseResultsRenderer", "tabs"]) as? [[String: Any]] {
                if let selectedTab = tabs.compactMap({ $0["tabRenderer"] as? [String: Any] })
                    .first(where: { ($0["selected"] as? Bool) == true }) {
                    let tabTitle = ((selectedTab["title"] as? String) ?? "").lowercased()
                    let tabParams = InnerTubeParsers.firstString(in: selectedTab, path: ["endpoint", "browseEndpoint", "params"]) ?? ""
                    let isLiveTab = tabTitle.contains("live") || tabTitle.contains("stream") || tabParams.hasPrefix("EgdzdHJlYW1z")
                    if isLiveTab, let content = selectedTab["content"] as? [String: Any] {
                        liveItems = InnerTubeParsers.parseVideos(from: content).filter { !$0.isShort }
                    }
                }
            } else {
                liveItems = InnerTubeParsers.parseVideos(from: json).filter { !$0.isShort }
            }
        }

        var seen = Set<String>()
        return liveItems.compactMap { item in
            guard item.id.count == 11, seen.insert(item.id).inserted else { return nil }
            var copy = item
            if copy.channelId.isEmpty { copy.channelId = channelId }
            if copy.channelName.isEmpty { copy.channelName = fallbackName }
            if copy.channelAvatarURL.isEmpty { copy.channelAvatarURL = fallbackAvatarURL }
            return copy
        }
    }

    func fetchChannelPlaylists(channelId: String) async throws -> [PlaylistSummary] {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": channelId,
            "params": "EglwbGF5bGlzdHPyBgQKAkIA" // Playlists tab
        ]
        let json = try await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        )
        return InnerTubeParsers.parseSearchBundle(from: json).playlists
    }

    func fetchPlaylist(playlistId: String, fallbackTitle: String = "Playlist") async throws -> PlaylistDetail {
        let _ = await ensureVisitorData()
        let browseId = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "browseId": browseId
        ]
        let json = try await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)browse",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        )
        return InnerTubeParsers.parsePlaylistDetail(from: json, id: playlistId, fallbackTitle: fallbackTitle)
    }

    // MARK: - Watch Next (Related, Chapters, Comments)

    func fetchWatchNext(videoId: String) async throws -> (related: [VideoItem], chapters: [ChapterItem], commentsToken: String?) {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "videoId": videoId
        ]
        let json = try await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)next",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        )
        let related = InnerTubeParsers.parseVideos(from: json).filter { $0.id != videoId }
        let chapters = InnerTubeParsers.parseChapters(from: json)
        let commentsToken = InnerTubeParsers.parseCommentsContinuationToken(from: json)
        return (related, chapters, commentsToken)
    }

    func fetchComments(token: String) async throws -> [CommentItem] {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "continuation": token
        ]
        let json = try await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)next",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        )
        return InnerTubeParsers.parseComments(from: json)
    }

    // MARK: - Fast Parallel Short Stream Cache & Prefetch

    func cachedShortStream(videoId: String) -> StreamResolution? {
        guard let entry = shortStreamCache[videoId],
              Date().timeIntervalSince(entry.fetchedAt) < shortCacheTTL else {
            return nil
        }
        return entry.resolution
    }

    func prefetchShortStreams(_ videoIds: [String]) async {
        let targets = videoIds.prefix(3).filter { id in
            id.count == 11 && cachedShortStream(videoId: id) == nil && inFlightShortResolves[id] == nil
        }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in targets {
                group.addTask {
                    _ = try? await self.resolveStreams(videoId: id, preferHLS: true, isShort: true)
                }
            }
        }
    }

    private func storeShortStreamCache(_ res: StreamResolution, for videoId: String) {
        shortStreamCache[videoId] = (res, Date())
        if shortStreamCache.count > maxShortCacheEntries {
            let overflow = shortStreamCache.count - (maxShortCacheEntries * 3 / 4)
            let oldest = shortStreamCache.sorted { $0.value.fetchedAt < $1.value.fetchedAt }.prefix(overflow)
            for item in oldest {
                shortStreamCache.removeValue(forKey: item.key)
            }
        }
    }

    // MARK: - Stream Resolution (AVPlayer-friendly client ladder)

    func resolveStreams(videoId: String, preferHLS: Bool = true, isShort: Bool = false) async throws -> StreamResolution {
        if isShort {
            if let cached = cachedShortStream(videoId: videoId) {
                return cached
            }
            if let existing = inFlightShortResolves[videoId] {
                return try await existing.value
            }
            let task = Task<StreamResolution, Error> {
                try await self.resolveShortStreamsFast(videoId: videoId)
            }
            inFlightShortResolves[videoId] = task
            do {
                let resolved = try await task.value
                inFlightShortResolves[videoId] = nil
                storeShortStreamCache(resolved, for: videoId)
                return resolved
            } catch {
                inFlightShortResolves[videoId] = nil
                throw error
            }
        }

        return try await resolveStreamsSequential(videoId: videoId, preferHLS: preferHLS, isShort: false)
    }

    /// Races the top clients in parallel (1 round-trip instead of 5 sequential POSTs) so
    /// Shorts from Home/Search/Channel start playing as fast as YouTube responds.
    private func resolveShortStreamsFast(videoId: String) async throws -> StreamResolution {
        let _ = await ensureVisitorData()
        let gl = localeGL
        let hl = localeHL
        let vd = visitorData

        // Wave 1 races all Apple HLS clients (for full 1080p vertical Shorts HLS) plus Android
        // in parallel in a single round-trip; Wave 2 only runs if Wave 1 returned no video options.
        let waves: [[YouTubeClientConfig]] = [
            [.iOS, .iPadOS, .visionOS, .androidMobile],
            [.androidVR165]
        ]

        var mergedVideoOptions: [StreamOption] = []
        var mergedAudioOptions: [StreamOption] = []
        var bestMeta: (
            title: String, author: String, channelId: String,
            lengthSec: Int, viewCount: Int64, isLive: Bool,
            desc: String, thumb: String, hlsURL: String?,
            clientName: String, userAgent: String
        )?
        var lastError: Error?

        for wave in waves {
            await withTaskGroup(of: (StreamResolution?, Error?).self) { group in
                for client in wave {
                    group.addTask {
                        do {
                            let body: [String: Any] = [
                                "context": client.contextDictionary(gl: gl, hl: hl, visitorData: vd),
                                "videoId": videoId,
                                "contentCheckOk": true,
                                "racyCheckOk": true
                            ]
                            let json = try await self.postJSON(
                                urlString: "\(YouTubeClientConfig.apiYouTube)player",
                                client: client,
                                origin: YouTubeClientConfig.originYouTube,
                                body: body,
                                useStreamSession: false
                            )
                            let res = await self.extractStreamResolution(from: json, videoId: videoId, client: client, preferHLS: true)
                            if let res, !res.videoOptions.isEmpty {
                                return (res, nil)
                            }
                            let playErr = await self.extractPlayabilityError(from: json, client: client)
                            return (nil, playErr)
                        } catch {
                            return (nil, error)
                        }
                    }
                }

                for await (res, err) in group {
                    if let res {
                        if bestMeta == nil {
                            bestMeta = (
                                res.title, res.channelName, res.channelId,
                                res.durationSeconds, res.viewCount, res.isLive,
                                res.descriptionText, res.thumbnailURL, res.hlsURL,
                                res.usedClient, res.clientUserAgent
                            )
                        }
                        let existingV = Set(mergedVideoOptions.map(\.id))
                        for opt in res.videoOptions where !existingV.contains(opt.id) {
                            mergedVideoOptions.append(opt)
                        }
                        let existingA = Set(mergedAudioOptions.map(\.id))
                        for opt in res.audioOptions where !existingA.contains(opt.id) {
                            mergedAudioOptions.append(opt)
                        }
                    } else if let err {
                        lastError = err
                    }
                }
            }

            if !mergedVideoOptions.isEmpty {
                break
            }
        }

        guard let meta = bestMeta, !mergedVideoOptions.isEmpty else {
            if let fallback = await tryWebEmbeddedAndAuthPlayerFallback(videoId: videoId, preferHLS: true) {
                return fallback
            }
            throw lastError ?? NSError(
                domain: "InnerTube",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "No playable AVPlayer stream returned by YouTube clients."]
            )
        }

        mergedVideoOptions.sort { a, b in
            if a.isHLS != b.isHLS { return a.isHLS }
            if a.isHLS && b.isHLS {
                let rank: (String) -> Int = { name in
                    switch name {
                    case "IOS": return 0
                    case "VISIONOS": return 1
                    default: return 2
                    }
                }
                let ra = rank(a.clientName), rb = rank(b.clientName)
                if ra != rb { return ra < rb }
            }
            if a.height != b.height { return a.height > b.height }
            return a.bitrate > b.bitrate
        }
        mergedAudioOptions.sort { $0.bitrate > $1.bitrate }

        return StreamResolution(
            videoId: videoId,
            title: meta.title,
            channelName: meta.author,
            channelId: meta.channelId,
            durationSeconds: meta.lengthSec,
            viewCount: meta.viewCount,
            isLive: meta.isLive,
            descriptionText: meta.desc,
            thumbnailURL: meta.thumb,
            hlsURL: meta.hlsURL,
            videoOptions: mergedVideoOptions,
            audioOptions: mergedAudioOptions,
            chapters: [],
            usedClient: meta.clientName,
            clientUserAgent: meta.userAgent
        )
    }

    private func extractPlayabilityError(from json: [String: Any], client: YouTubeClientConfig) -> Error? {
        if let status = InnerTubeParsers.firstString(in: json, path: ["playabilityStatus", "status"]),
           status != "OK" {
            let reason = InnerTubeParsers.firstString(in: json, path: ["playabilityStatus", "reason"]) ?? status
            return NSError(domain: "InnerTube", code: 403, userInfo: [NSLocalizedDescriptionKey: "\(client.clientName): \(reason)"])
        }
        return nil
    }

    private static func streamLength(details: [String: Any]?, streamingData: [String: Any]) -> Int {
        func number(_ value: Any?) -> Double? {
            if let text = value as? String { return Double(text) }
            return (value as? NSNumber)?.doubleValue
        }
        if let seconds = number(details?["lengthSeconds"]), seconds >= 1, seconds < Double(Int.max) {
            return Int(seconds.rounded())
        }
        guard details?["isLiveContent"] as? Bool != true else { return 0 }
        for key in ["adaptiveFormats", "formats"] {
            for format in streamingData[key] as? [[String: Any]] ?? [] {
                if let ms = number(format["approxDurationMs"]), ms >= 1000, ms < Double(Int.max) {
                    return Int((ms / 1000).rounded())
                }
            }
        }
        return 0
    }

    private func extractStreamResolution(
        from json: [String: Any],
        videoId: String,
        client: YouTubeClientConfig,
        preferHLS: Bool
    ) -> StreamResolution? {
        guard let streamingData = json["streamingData"] as? [String: Any] else { return nil }

        let details = json["videoDetails"] as? [String: Any]
        let title = (details?["title"] as? String) ?? "Video"
        let author = (details?["author"] as? String) ?? ""
        let channelId = (details?["channelId"] as? String) ?? ""
        let lengthSec = Self.streamLength(details: details, streamingData: streamingData)
        let viewCount = Int64((details?["viewCount"] as? String) ?? "0") ?? 0
        let isLive = (details?["isLive"] as? Bool) ?? (lengthSec == 0 && details?["isLiveContent"] as? Bool == true)
        let desc = (details?["shortDescription"] as? String) ?? ""
        let thumb = InnerTubeParsers.bestThumbnail(from: details?["thumbnail"], fallbackVideoId: videoId)

        let hlsURL = streamingData["hlsManifestUrl"] as? String
        let muxedFormats = (streamingData["formats"] as? [[String: Any]]) ?? []
        let adaptiveFormats = (streamingData["adaptiveFormats"] as? [[String: Any]]) ?? []

        var videoOptions: [StreamOption] = []
        var audioOptions: [StreamOption] = []

        let clientTag = "\(client.clientName)_\(client.clientVersion)"
        if let hlsURL, !hlsURL.isEmpty {
            videoOptions.append(
                StreamOption(
                    id: "hls_auto_\(clientTag)",
                    url: hlsURL,
                    label: "Auto (HLS Adaptive)",
                    height: 1080,
                    bitrate: 0,
                    mimeType: "application/vnd.apple.mpegurl",
                    isAudioOnly: false,
                    isHLS: true,
                    userAgent: client.userAgent,
                    clientName: client.clientName
                )
            )
        }

        for f in muxedFormats {
            guard let url = f["url"] as? String, !url.isEmpty else { continue }
            let mime = ((f["mimeType"] as? String) ?? "").lowercased()
            guard mime.contains("mp4") else { continue }
            if mime.contains("av01") || mime.contains("vp09") || mime.contains("vp9") { continue }
            let height = (f["height"] as? Int) ?? 0
            let bitrate = (f["bitrate"] as? Int) ?? 0
            let qLabel = (f["qualityLabel"] as? String) ?? "\(height)p"
            videoOptions.append(
                StreamOption(
                    id: "mp4_\(f["itag"] ?? height)_\(clientTag)",
                    url: url,
                    label: "\(qLabel) (MP4)",
                    height: height,
                    bitrate: bitrate,
                    mimeType: mime,
                    isAudioOnly: false,
                    isHLS: false,
                    userAgent: client.userAgent,
                    clientName: client.clientName
                )
            )
        }

        for f in adaptiveFormats {
            guard let url = f["url"] as? String, !url.isEmpty else { continue }
            let mime = (f["mimeType"] as? String) ?? ""
            if mime.contains("audio/mp4") || mime.contains("audio/m4a") {
                let bitrate = (f["bitrate"] as? Int) ?? 0
                let kbps = max(32, bitrate / 1000)
                let trackObj = f["audioTrack"] as? [String: Any]
                let trackId = trackObj?["id"] as? String
                let trackName = trackObj?["displayName"] as? String
                let isDefaultTrack = (trackObj?["audioIsDefault"] as? Bool) ?? false
                let labelSuffix = trackName.map { " • \($0)" } ?? ""
                audioOptions.append(
                    StreamOption(
                        id: "m4a_\(f["itag"] ?? kbps)_\(trackId ?? "default")_\(client.clientName)",
                        url: url,
                        label: "\(kbps) kbps (M4A)\(labelSuffix)",
                        height: 0,
                        bitrate: bitrate,
                        mimeType: mime,
                        isAudioOnly: true,
                        isHLS: false,
                        userAgent: client.userAgent,
                        clientName: client.clientName,
                        audioTrackId: trackId,
                        audioTrackName: trackName,
                        isDefaultAudioTrack: isDefaultTrack
                    )
                )
            }
        }

        audioOptions.sort { $0.bitrate > $1.bitrate }
        videoOptions.sort { a, b in
            if preferHLS && a.isHLS != b.isHLS { return a.isHLS }
            if a.height != b.height { return a.height > b.height }
            return a.bitrate > b.bitrate
        }

        guard !videoOptions.isEmpty || !audioOptions.isEmpty else { return nil }
        return StreamResolution(
            videoId: videoId,
            title: title,
            channelName: author,
            channelId: channelId,
            durationSeconds: lengthSec,
            viewCount: viewCount,
            isLive: isLive,
            descriptionText: desc,
            thumbnailURL: thumb,
            hlsURL: hlsURL,
            videoOptions: videoOptions,
            audioOptions: audioOptions,
            chapters: [],
            usedClient: client.clientName,
            clientUserAgent: client.userAgent
        )
    }

    private func resolveStreamsSequential(videoId: String, preferHLS: Bool, isShort: Bool) async throws -> StreamResolution {
        let _ = await ensureVisitorData()
        var lastError: Error?

        // For Shorts, try Apple-native HLS clients first (same family that renders video reliably
        // in AVPlayer on iPhone), then Android clients for H.264 muxed MP4 fallbacks.
        let ladder: [YouTubeClientConfig] = isShort
            ? [.iOS, .iPadOS, .visionOS, .androidVR165, .androidMobile]
            : YouTubeClientConfig.streamLadder

        var mergedVideoOptions: [StreamOption] = []
        var mergedAudioOptions: [StreamOption] = []
        var bestResolutionMeta: (
            title: String, author: String, channelId: String,
            lengthSec: Int, viewCount: Int64, isLive: Bool,
            desc: String, thumb: String, hlsURL: String?,
            clientName: String, userAgent: String
        )?

        for client in ladder {
            do {
                let body: [String: Any] = [
                    "context": client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
                    "videoId": videoId,
                    "contentCheckOk": true,
                    "racyCheckOk": true
                ]
                let json = try await postJSON(
                    urlString: "\(YouTubeClientConfig.apiYouTube)player",
                    client: client,
                    origin: YouTubeClientConfig.originYouTube,
                    body: body,
                    useStreamSession: true
                )

                guard let streamingData = json["streamingData"] as? [String: Any] else {
                    if let status = InnerTubeParsers.firstString(in: json, path: ["playabilityStatus", "status"]),
                       status != "OK" {
                        let reason = InnerTubeParsers.firstString(in: json, path: ["playabilityStatus", "reason"]) ?? status
                        lastError = NSError(domain: "InnerTube", code: 403, userInfo: [NSLocalizedDescriptionKey: "\(client.clientName): \(reason)"])
                    }
                    continue
                }

                let details = json["videoDetails"] as? [String: Any]
                let title = (details?["title"] as? String) ?? "Video"
                let author = (details?["author"] as? String) ?? ""
                let channelId = (details?["channelId"] as? String) ?? ""
                let lengthSec = Self.streamLength(details: details, streamingData: streamingData)
                let viewCount = Int64((details?["viewCount"] as? String) ?? "0") ?? 0
                let isLive = (details?["isLive"] as? Bool) ?? (lengthSec == 0 && details?["isLiveContent"] as? Bool == true)
                let desc = (details?["shortDescription"] as? String) ?? ""
                let thumb = InnerTubeParsers.bestThumbnail(from: details?["thumbnail"], fallbackVideoId: videoId)

                let hlsURL = streamingData["hlsManifestUrl"] as? String
                let muxedFormats = (streamingData["formats"] as? [[String: Any]]) ?? []
                let adaptiveFormats = (streamingData["adaptiveFormats"] as? [[String: Any]]) ?? []

                var videoOptions: [StreamOption] = []
                var audioOptions: [StreamOption] = []

                // 1) HLS adaptive (native AVPlayer gold standard — up to 1080p+, subtitles, seamless switching)
                let clientTag = "\(client.clientName)_\(client.clientVersion)"
                if let hlsURL, !hlsURL.isEmpty {
                    videoOptions.append(
                        StreamOption(
                            id: "hls_auto_\(clientTag)",
                            url: hlsURL,
                            label: "Auto (HLS Adaptive)",
                            height: 1080,
                            bitrate: 0,
                            mimeType: "application/vnd.apple.mpegurl",
                            isAudioOnly: false,
                            isHLS: true,
                            userAgent: client.userAgent,
                            clientName: client.clientName
                        )
                    )
                }

                // 2) Progressive muxed H.264 MP4 formats (hardware-decoded on 100% of iPhones!)
                for f in muxedFormats {
                    guard let url = f["url"] as? String, !url.isEmpty else { continue }
                    let mime = ((f["mimeType"] as? String) ?? "").lowercased()
                    guard mime.contains("mp4") else { continue }
                    // Skip AV1/VP9 codecs that AVPlayer can't decode inside progressive MP4 on older hardware.
                    if mime.contains("av01") || mime.contains("vp09") || mime.contains("vp9") { continue }
                    let height = (f["height"] as? Int) ?? 0
                    let bitrate = (f["bitrate"] as? Int) ?? 0
                    let qLabel = (f["qualityLabel"] as? String) ?? "\(height)p"
                    videoOptions.append(
                        StreamOption(
                            id: "mp4_\(f["itag"] ?? height)_\(clientTag)",
                            url: url,
                            label: "\(qLabel) (MP4)",
                            height: height,
                            bitrate: bitrate,
                            mimeType: mime,
                            isAudioOnly: false,
                            isHLS: false,
                            userAgent: client.userAgent,
                            clientName: client.clientName
                        )
                    )
                }

                // 3) Audio-only M4A/AAC adaptive formats (native AVPlayer music, multi-language tracks & offline audio)
                for f in adaptiveFormats {
                    guard let url = f["url"] as? String, !url.isEmpty else { continue }
                    let mime = (f["mimeType"] as? String) ?? ""
                    if mime.contains("audio/mp4") || mime.contains("audio/m4a") {
                        let bitrate = (f["bitrate"] as? Int) ?? 0
                        let kbps = max(32, bitrate / 1000)
                        let trackObj = f["audioTrack"] as? [String: Any]
                        let trackId = trackObj?["id"] as? String
                        let trackName = trackObj?["displayName"] as? String
                        let isDefaultTrack = (trackObj?["audioIsDefault"] as? Bool) ?? false
                        let labelSuffix = trackName.map { " • \($0)" } ?? ""
                        audioOptions.append(
                            StreamOption(
                                id: "m4a_\(f["itag"] ?? kbps)_\(trackId ?? "default")_\(client.clientName)",
                                url: url,
                                label: "\(kbps) kbps (M4A)\(labelSuffix)",
                                height: 0,
                                bitrate: bitrate,
                                mimeType: mime,
                                isAudioOnly: true,
                                isHLS: false,
                                userAgent: client.userAgent,
                                clientName: client.clientName,
                                audioTrackId: trackId,
                                audioTrackName: trackName,
                                isDefaultAudioTrack: isDefaultTrack
                            )
                        )
                    }
                }

                // Sort: highest bitrate audio first; HLS first if preferred, then highest height MP4.
                audioOptions.sort { $0.bitrate > $1.bitrate }
                videoOptions.sort { a, b in
                    if preferHLS && a.isHLS != b.isHLS { return a.isHLS }
                    if a.height != b.height { return a.height > b.height }
                    return a.bitrate > b.bitrate
                }

                if !videoOptions.isEmpty || !audioOptions.isEmpty {
                    if !isShort {
                        return StreamResolution(
                            videoId: videoId,
                            title: title,
                            channelName: author,
                            channelId: channelId,
                            durationSeconds: lengthSec,
                            viewCount: viewCount,
                            isLive: isLive,
                            descriptionText: desc,
                            thumbnailURL: thumb,
                            hlsURL: hlsURL,
                            videoOptions: videoOptions,
                            audioOptions: audioOptions,
                            chapters: [],
                            usedClient: client.clientName,
                            clientUserAgent: client.userAgent
                        )
                    }

                    // For Shorts, gather cross-client options until we have at least one muxed H.264 MP4 AND
                    // one fallback option so the player can recover if a client serves audio-only/blank video.
                    if bestResolutionMeta == nil {
                        bestResolutionMeta = (
                            title, author, channelId, lengthSec, viewCount, isLive,
                            desc, thumb, hlsURL, client.clientName, client.userAgent
                        )
                    }
                    let existingIDs = Set(mergedVideoOptions.map(\.id))
                    for opt in videoOptions where !existingIDs.contains(opt.id) {
                        mergedVideoOptions.append(opt)
                    }
                    let existingAudioIDs = Set(mergedAudioOptions.map(\.id))
                    for opt in audioOptions where !existingAudioIDs.contains(opt.id) {
                        mergedAudioOptions.append(opt)
                    }

                    let hlsCount = mergedVideoOptions.filter { $0.isHLS }.count
                    let mp4Count = mergedVideoOptions.filter { !$0.isHLS }.count
                    // Keep querying until we have at least one HLS AND one H.264 MP4 fallback (or exhaust the ladder).
                    if hlsCount >= 1 && mp4Count >= 1 {
                        break
                    }
                }
            } catch {
                lastError = error
            }
        }

        if isShort, let meta = bestResolutionMeta, (!mergedVideoOptions.isEmpty || !mergedAudioOptions.isEmpty) {
            // Order Shorts candidates: Apple-native HLS first (iOS/iPadOS/VisionOS), then H.264 muxed MP4 fallbacks.
            mergedVideoOptions.sort { a, b in
                if a.isHLS != b.isHLS { return a.isHLS }
                if a.isHLS && b.isHLS {
                    let rank: (String) -> Int = { name in
                        switch name {
                        case "IOS": return 0
                        case "VISIONOS": return 1
                        default: return 2
                        }
                    }
                    let ra = rank(a.clientName), rb = rank(b.clientName)
                    if ra != rb { return ra < rb }
                }
                if a.height != b.height { return a.height > b.height }
                return a.bitrate > b.bitrate
            }
            return StreamResolution(
                videoId: videoId,
                title: meta.title,
                channelName: meta.author,
                channelId: meta.channelId,
                durationSeconds: meta.lengthSec,
                viewCount: meta.viewCount,
                isLive: meta.isLive,
                descriptionText: meta.desc,
                thumbnailURL: meta.thumb,
                hlsURL: meta.hlsURL,
                videoOptions: mergedVideoOptions,
                audioOptions: mergedAudioOptions,
                chapters: [],
                usedClient: meta.clientName,
                clientUserAgent: meta.userAgent
            )
        }

        // Targeted embedded / authenticated fallback ONLY when anonymous clients returned no playable stream
        // (e.g., age-gated or viewer-discretion "inappropriate" videos). Normal videos never touch the account session.
        if let fallback = await tryWebEmbeddedAndAuthPlayerFallback(videoId: videoId, preferHLS: preferHLS) {
            return fallback
        }

        if let lastErr = lastError {
            let msg = lastErr.localizedDescription.lowercased()
            if msg.contains("inappropriate") || msg.contains("age") || msg.contains("sign in") || msg.contains("login") {
                let hasAuth = YouTubeAuthManager.authHeaders(forOrigin: YouTubeClientConfig.originYouTube) != nil
                let friendly = hasAuth
                    ? "YouTube blocked direct playback for this age-restricted video (try Refresh Sign-In in Settings)."
                    : "Age-restricted video — sign in with a secondary YouTube account in Settings to unlock it."
                throw NSError(domain: "InnerTube", code: -4, userInfo: [NSLocalizedDescriptionKey: friendly])
            }
            throw lastErr
        }
        throw NSError(
            domain: "InnerTube",
            code: -3,
            userInfo: [NSLocalizedDescriptionKey: "No playable AVPlayer stream returned by YouTube clients."]
        )
    }

    private func tryWebEmbeddedAndAuthPlayerFallback(videoId: String, preferHLS: Bool) async -> StreamResolution? {
        let hasAuth = YouTubeAuthManager.authHeaders(forOrigin: YouTubeClientConfig.originYouTube) != nil

        let embeddedClients: [YouTubeClientConfig] = [.tvEmbedded, .webEmbedded]
        // 1) Anonymous embedded clients (TVHTML5_SIMPLY_EMBEDDED_PLAYER & WEB_EMBEDDED_PLAYER)
        for client in embeddedClients {
            var ctx = client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData)
            ctx["thirdParty"] = ["embedUrl": "https://www.youtube.com/"]
            let body: [String: Any] = [
                "context": ctx,
                "videoId": videoId,
                "contentCheckOk": true,
                "racyCheckOk": true
            ]
            if let json = try? await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)player",
                client: client,
                origin: YouTubeClientConfig.originYouTube,
                body: body,
                useStreamSession: true,
                allowAccountAuth: false
            ), let parsed = extractStreamResolution(from: json, videoId: videoId, client: client, preferHLS: preferHLS) {
                return parsed
            }
        }

        // 2) Anonymous MWEB (often returns direct HLS manifest on iOS Safari UA)
        let mwebBody: [String: Any] = [
            "context": YouTubeClientConfig.mweb.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)player",
            client: .mweb,
            origin: YouTubeClientConfig.originYouTube,
            body: mwebBody,
            useStreamSession: true,
            allowAccountAuth: false
        ), let parsed = extractStreamResolution(from: json, videoId: videoId, client: .mweb, preferHLS: preferHLS) {
            return parsed
        }

        guard hasAuth else { return nil }

        // 3) Authenticated MWEB (best odds for direct HLS stream on age-gated videos)
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)player",
            client: .mweb,
            origin: YouTubeClientConfig.originYouTube,
            body: mwebBody,
            useStreamSession: true,
            allowAccountAuth: true
        ), let parsed = extractStreamResolution(from: json, videoId: videoId, client: .mweb, preferHLS: preferHLS) {
            return parsed
        }

        // 4) Authenticated embedded clients (TVHTML5_SIMPLY_EMBEDDED_PLAYER & WEB_EMBEDDED_PLAYER)
        for client in embeddedClients {
            var ctx = client.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData)
            ctx["thirdParty"] = ["embedUrl": "https://www.youtube.com/"]
            let body: [String: Any] = [
                "context": ctx,
                "videoId": videoId,
                "contentCheckOk": true,
                "racyCheckOk": true
            ]
            if let json = try? await postJSON(
                urlString: "\(YouTubeClientConfig.apiYouTube)player",
                client: client,
                origin: YouTubeClientConfig.originYouTube,
                body: body,
                useStreamSession: true,
                allowAccountAuth: true
            ), let parsed = extractStreamResolution(from: json, videoId: videoId, client: client, preferHLS: preferHLS) {
                return parsed
            }
        }

        // 5) Authenticated WEB /player fallback
        let webBody: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        if let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)player",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: webBody,
            useStreamSession: true,
            allowAccountAuth: true
        ), let parsed = extractStreamResolution(from: json, videoId: videoId, client: .web, preferHLS: preferHLS) {
            return parsed
        }

        return nil
    }

    /// Resolves `https://www.youtube.com/@handle`, `/c/...`, or `/user/...` into a canonical `UC...` channel ID.
    func resolveChannelId(fromURL urlString: String) async -> String? {
        let _ = await ensureVisitorData()
        let body: [String: Any] = [
            "context": YouTubeClientConfig.web.contextDictionary(gl: localeGL, hl: localeHL, visitorData: visitorData),
            "url": urlString
        ]
        guard let json = try? await postJSON(
            urlString: "\(YouTubeClientConfig.apiYouTube)navigation/resolve_url",
            client: .web,
            origin: YouTubeClientConfig.originYouTube,
            body: body
        ) else {
            return nil
        }
        return InnerTubeParsers.firstString(in: json, path: ["endpoint", "browseEndpoint", "browseId"])
    }
}
