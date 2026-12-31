import Foundation

/// On-disk cache for the last Home / category feeds and background-planned Apple AI queries.
final class HomeFeedCache {
    static let shared = HomeFeedCache()

    struct CachedCategoryFeed: Codable {
        var videos: [VideoItem]
        var shorts: [VideoItem]
        var subscriptionShelf: [VideoItem]
        var topicLabel: String?
        var engineLabel: String
        var continuationToken: String?
        var cachedAt: Date
    }

    private struct DiskPayload: Codable {
        var feeds: [String: CachedCategoryFeed] = [:]
        var plannedQueries: [String] = []
        var plannedAt: Date?
    }

    private var payload = DiskPayload()
    private var activeProfileId: String = GlowProfile.defaultID
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "io.github.glow.homecache.io", qos: .utility)
    private var pendingWriteWorkItem: DispatchWorkItem?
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

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlowData", isDirectory: true)
        lock.lock()
        let pid = activeProfileId
        lock.unlock()
        let dir = pid == GlowProfile.defaultID
            ? base
            : base.appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(pid, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("home_feed_cache.json")
    }

    private init() {
        loadFromDisk()
    }

    func switchToProfile(id: String) {
        lock.lock()
        let changed = activeProfileId != id
        activeProfileId = id
        if changed {
            pendingWriteWorkItem?.cancel()
            pendingWriteWorkItem = nil
            payload = DiskPayload()
        }
        lock.unlock()
        if changed {
            loadFromDisk()
        }
    }

    func feed(for category: HomeCategoryTab) -> CachedCategoryFeed? {
        lock.lock()
        defer { lock.unlock() }
        return payload.feeds[category.rawValue]
    }

    func saveFeed(_ feed: CachedCategoryFeed, for category: HomeCategoryTab) {
        let snapshot: DiskPayload
        let targetURL: URL
        lock.lock()
        var trimmed = feed
        if trimmed.videos.count > 80 {
            trimmed.videos = Array(trimmed.videos.prefix(80))
        }
        if trimmed.shorts.count > 16 {
            trimmed.shorts = Array(trimmed.shorts.prefix(16))
        }
        payload.feeds[category.rawValue] = trimmed
        snapshot = payload
        let pid = activeProfileId
        lock.unlock()
        targetURL = fileURLForProfile(pid)

        scheduleWrite(snapshot: snapshot, to: targetURL)
    }

    func removeVideoEverywhere(videoID: String) {
        let snapshot: DiskPayload
        let targetURL: URL
        lock.lock()
        for key in payload.feeds.keys {
            payload.feeds[key]?.videos.removeAll(where: { $0.id == videoID })
            payload.feeds[key]?.shorts.removeAll(where: { $0.id == videoID })
            payload.feeds[key]?.subscriptionShelf.removeAll(where: { $0.id == videoID })
        }
        snapshot = payload
        let pid = activeProfileId
        lock.unlock()
        targetURL = fileURLForProfile(pid)

        scheduleWrite(snapshot: snapshot, to: targetURL)
    }

    func plannedQueries(maxAgeSeconds: TimeInterval = 6 * 3600) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let at = payload.plannedAt, Date().timeIntervalSince(at) < maxAgeSeconds else {
            return []
        }
        return payload.plannedQueries
    }

    func savePlannedQueries(_ queries: [String]) {
        let snapshot: DiskPayload
        let targetURL: URL
        lock.lock()
        payload.plannedQueries = Array(queries.prefix(6))
        payload.plannedAt = Date()
        snapshot = payload
        let pid = activeProfileId
        lock.unlock()
        targetURL = fileURLForProfile(pid)

        scheduleWrite(snapshot: snapshot, to: targetURL)
    }

    private func fileURLForProfile(_ pid: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GlowData", isDirectory: true)
        let dir = pid == GlowProfile.defaultID
            ? base
            : base.appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent(pid, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("home_feed_cache.json")
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? decoder.decode(DiskPayload.self, from: data) else {
            return
        }
        lock.lock()
        payload = decoded
        lock.unlock()
    }

    private func scheduleWrite(snapshot: DiskPayload, to url: URL) {
        lock.lock()
        pendingWriteWorkItem?.cancel()
        let item = DispatchWorkItem {
            let localEncoder = JSONEncoder()
            localEncoder.dateEncodingStrategy = .iso8601
            guard let data = try? localEncoder.encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
        pendingWriteWorkItem = item
        lock.unlock()
        ioQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
}
