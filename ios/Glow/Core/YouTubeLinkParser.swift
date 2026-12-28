import Foundation

/// Parses YouTube URLs and `glow://` deep links into native in-app destinations.
enum YouTubeLinkDestination: Equatable {
    case video(id: String, startSeconds: Double?, isMusic: Bool)
    case short(id: String)
    case playlist(id: String)
    case channelId(String)
    case channelURL(String, displayName: String)
}

enum YouTubeLinkParser {
    static func parse(_ raw: String) -> YouTubeLinkDestination? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Support bare video IDs (11 chars) only if they look like URLs; skip plain words.
        let candidate: String
        if trimmed.lowercased().hasPrefix("http://") ||
            trimmed.lowercased().hasPrefix("https://") ||
            trimmed.lowercased().hasPrefix("glow://") {
            candidate = trimmed
        } else if trimmed.lowercased().hasPrefix("youtube.com/") ||
                    trimmed.lowercased().hasPrefix("www.youtube.com/") ||
                    trimmed.lowercased().hasPrefix("m.youtube.com/") ||
                    trimmed.lowercased().hasPrefix("music.youtube.com/") ||
                    trimmed.lowercased().hasPrefix("youtu.be/") {
            candidate = "https://\(trimmed)"
        } else {
            return nil
        }

        guard let url = URL(string: candidate) else { return nil }
        return parse(url: url)
    }

    static func parse(url: URL) -> YouTubeLinkDestination? {
        guard let scheme = url.scheme?.lowercased() else { return nil }

        // Custom deep-link scheme: glow://open?url=..., glow://watch?v=..., glow://shorts/ID, etc.
        if scheme == "glow" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let host = (url.host ?? "").lowercased()
            let queryItems = comps?.queryItems ?? []

            if host == "open",
               let nested = queryItems.first(where: { $0.name == "url" })?.value,
               !nested.isEmpty,
               nested != url.absoluteString {
                return parse(nested)
            }
            if host == "watch",
               let v = queryItems.first(where: { $0.name == "v" })?.value,
               isValidVideoID(v) {
                let start = parseStartTime(from: queryItems)
                return .video(id: v, startSeconds: start, isMusic: false)
            }
            if host == "shorts" {
                let id = url.pathComponents.dropFirst().first ?? ""
                if isValidVideoID(id) {
                    return .short(id: id)
                }
            }
            if host == "playlist",
               let list = queryItems.first(where: { $0.name == "list" })?.value,
               !list.isEmpty {
                return .playlist(id: list)
            }
            if host == "channel" {
                let id = url.pathComponents.dropFirst().first ?? ""
                if id.hasPrefix("UC") && id.count >= 12 {
                    return .channelId(id)
                }
            }
            return nil
        }

        guard scheme == "http" || scheme == "https" else { return nil }
        let host = (url.host ?? "").lowercased()
        let isMusicHost = host.contains("music.youtube.com")
        let isYouTubeHost = host == "youtu.be"
            || host == "youtube.com"
            || host.hasSuffix(".youtube.com")
            || host == "youtube-nocookie.com"
            || host.hasSuffix(".youtube-nocookie.com")
        guard isYouTubeHost else { return nil }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []
        let pathParts = url.pathComponents.filter { $0 != "/" }

        // Short link: youtu.be/VIDEO_ID
        if host == "youtu.be", let id = pathParts.first, isValidVideoID(id) {
            return .video(id: id, startSeconds: parseStartTime(from: queryItems), isMusic: false)
        }

        // Watch URL: youtube.com/watch?v=VIDEO_ID
        if let v = queryItems.first(where: { $0.name == "v" })?.value, isValidVideoID(v) {
            return .video(id: v, startSeconds: parseStartTime(from: queryItems), isMusic: isMusicHost)
        }

        // Shorts / Live / Embed URLs
        if let first = pathParts.first?.lowercased(), pathParts.count >= 2 {
            let second = pathParts[1]
            if first == "shorts", isValidVideoID(second) {
                return .short(id: second)
            }
            if (first == "live" || first == "embed" || first == "v"), isValidVideoID(second) {
                return .video(id: second, startSeconds: parseStartTime(from: queryItems), isMusic: isMusicHost)
            }
            if first == "channel", second.hasPrefix("UC") {
                return .channelId(second)
            }
            if first == "c" || first == "user" {
                return .channelURL("https://www.youtube.com/\(first)/\(second)", displayName: second)
            }
        }

        // Handle URL: youtube.com/@handle
        if let first = pathParts.first, first.hasPrefix("@"), first.count >= 2 {
            return .channelURL("https://www.youtube.com/\(first)", displayName: first)
        }

        // Playlist URL: youtube.com/playlist?list=PL...
        if let list = queryItems.first(where: { $0.name == "list" })?.value, !list.isEmpty {
            return .playlist(id: list)
        }

        return nil
    }

    static func isValidVideoID(_ id: String) -> Bool {
        guard id.count == 11 else { return false }
        return id.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }

    private static func parseStartTime(from items: [URLQueryItem]) -> Double? {
        guard let raw = items.first(where: { $0.name == "t" || $0.name == "start" })?.value,
              !raw.isEmpty else { return nil }
        if let secs = Double(raw) { return secs }

        // Parse formats like "1h2m3s", "4m15s", "90s".
        var total: Double = 0
        var num = ""
        for ch in raw.lowercased() {
            if ch.isNumber {
                num.append(ch)
            } else if let number = Double(num) {
                switch ch {
                case "h": total += number * 3600
                case "m": total += number * 60
                case "s": total += number
                default: break
                }
                num = ""
            }
        }
        if let trailing = Double(num) { total += trailing }
        return total > 0 ? total : nil
    }
}
