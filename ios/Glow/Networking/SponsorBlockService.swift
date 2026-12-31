import Foundation
import CryptoKit

/// Privacy-preserving SponsorBlock client mirroring Flow's `SponsorBlockRepository.kt`:
/// sends only the first 4 hex chars of the video ID's SHA-256 hash.
actor SponsorBlockService {
    static let shared = SponsorBlockService()

    private let baseURL = "https://sponsor.ajay.app/api/skipSegments"
    private let cacheTTL: TimeInterval = 600
    private let maxCacheEntries = 200
    private var cache: [String: (segments: [SponsorBlockSegment], storedAt: Date)] = [:]
    private var inFlight: [String: Task<[SponsorBlockSegment], Never>] = [:]
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    private struct HashedVideoPayload: Decodable {
        let videoID: String
        let segments: [HashedSegment]
    }

    private struct HashedSegment: Decodable {
        let category: String
        let segment: [Double]
        let UUID: String?
        let actionType: String?
    }

    func fetchSegments(videoId: String) async -> [SponsorBlockSegment] {
        if let entry = cache[videoId], Date().timeIntervalSince(entry.storedAt) < cacheTTL {
            return entry.segments
        }
        if let existing = inFlight[videoId] {
            return await existing.value
        }

        let prefix = hashPrefix(for: videoId)
        let categories = SponsorBlockCategory.allCases.map(\.rawValue)
        let actionTypes = ["skip", "mute", "full", "poi"]

        guard let catJSON = jsonArrayString(categories),
              let actionJSON = jsonArrayString(actionTypes),
              var comps = URLComponents(string: "\(baseURL)/\(prefix)") else {
            return []
        }
        comps.queryItems = [
            URLQueryItem(name: "categories", value: catJSON),
            URLQueryItem(name: "actionTypes", value: actionJSON)
        ]
        guard let url = comps.url else { return [] }

        let session = self.session
        let task = Task<[SponsorBlockSegment], Never> {
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse else { return [] }
                if http.statusCode == 404 {
                    self.store(segments: [], for: videoId)
                    return []
                }
                guard http.statusCode == 200 else { return [] }
                let videos = try JSONDecoder().decode([HashedVideoPayload].self, from: data)
                let parsed = videos.first(where: { $0.videoID == videoId })?.segments.compactMap { seg -> SponsorBlockSegment? in
                    guard seg.segment.count >= 2 else { return nil }
                    return SponsorBlockSegment(
                        category: seg.category,
                        startSeconds: seg.segment[0],
                        endSeconds: seg.segment[1],
                        uuid: seg.UUID ?? "",
                        actionType: seg.actionType ?? "skip"
                    )
                }.sorted(by: { $0.startSeconds < $1.startSeconds }) ?? []
                self.store(segments: parsed, for: videoId)
                return parsed
            } catch {
                return []
            }
        }

        inFlight[videoId] = task
        let result = await task.value
        inFlight[videoId] = nil
        return result
    }

    private func store(segments: [SponsorBlockSegment], for videoId: String) {
        if cache.count >= maxCacheEntries,
           let oldest = cache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[videoId] = (segments, Date())
    }

    private func hashPrefix(for videoId: String) -> String {
        let digest = SHA256.hash(data: Data(videoId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(4))
    }

    private func jsonArrayString(_ items: [String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: items) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
