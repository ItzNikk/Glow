import Foundation
import UIKit
import ImageIO
import CryptoKit

/// Bounded memory + disk thumbnail loader with off-main-thread ImageIO downsampling,
/// in-flight request coalescing, and prefetch support.
actor GlowImageLoader {
    static let shared = GlowImageLoader()

    /// Synchronous memory lookup used by views to avoid a placeholder flash on scroll.
    static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 220
        cache.totalCostLimit = 120 * 1024 * 1024 // 120 MB
        return cache
    }()

    private static let maxDiskBytes: Int64 = 160 * 1024 * 1024 // 160 MB

    private let diskDirectory: URL
    private let session: URLSession
    private var inFlightData: [String: Task<Data?, Never>] = [:]
    private var inFlightImages: [String: Task<UIImage?, Never>] = [:]
    private var writeCount = 0
    private var isPruning = false

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("FlowThumbnails", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        self.diskDirectory = dir

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 20
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    static func cacheKey(for url: URL, maxPixelSize: Int) -> String {
        "\(url.absoluteString)@\(maxPixelSize)"
    }

    static func cachedMemoryImage(for url: URL, maxPixelSize: Int) -> UIImage? {
        if let exact = memoryCache.object(forKey: cacheKey(for: url, maxPixelSize: maxPixelSize) as NSString) {
            return exact
        }
        // Reuse a higher-resolution decoded variant already in RAM to avoid placeholder flashes.
        for candidateSize in [1280, 900, 640] where candidateSize > maxPixelSize {
            if let larger = memoryCache.object(forKey: cacheKey(for: url, maxPixelSize: candidateSize) as NSString) {
                return larger
            }
        }
        return nil
    }

    func image(for url: URL, maxPixelSize: Int = 1280, priority: TaskPriority = .userInitiated) async -> UIImage? {
        let key = Self.cacheKey(for: url, maxPixelSize: maxPixelSize)

        if let mem = Self.memoryCache.object(forKey: key as NSString) {
            return mem
        }

        if let existing = inFlightImages[key] {
            return await existing.value
        }

        let task = Task<UIImage?, Never>(priority: priority) { [weak self] in
            guard let self, !Task.isCancelled else { return nil }
            guard let data = await self.fetchData(for: url, priority: priority),
                  !Task.isCancelled else {
                return nil
            }
            return await Task.detached(priority: priority) {
                guard !Task.isCancelled else { return nil }
                return Self.downsample(data: data, maxPixelSize: maxPixelSize)
            }.value
        }

        inFlightImages[key] = task
        let result = await task.value
        inFlightImages[key] = nil

        if let img = result {
            Self.memoryCache.setObject(img, forKey: key as NSString, cost: Self.estimatedByteCost(img))
        }
        return result
    }

    func prefetch(urls: [URL], maxPixelSize: Int = 1280) {
        var queuedKeys = Set<String>()
        var scheduled = 0
        for url in urls {
            guard scheduled < 8 else { break }
            let key = Self.cacheKey(for: url, maxPixelSize: maxPixelSize)
            if Self.memoryCache.object(forKey: key as NSString) != nil
                || inFlightImages[key] != nil
                || inFlightData[url.absoluteString] != nil
                || !queuedKeys.insert(key).inserted {
                continue
            }
            scheduled += 1
            Task.detached(priority: .utility) {
                _ = await GlowImageLoader.shared.image(for: url, maxPixelSize: maxPixelSize, priority: .utility)
            }
        }
    }

    private func fetchData(for url: URL, priority: TaskPriority) async -> Data? {
        let rawKey = url.absoluteString
        if let existing = inFlightData[rawKey] {
            return await existing.value
        }

        // Key disk cache by URL only so different maxPixelSize requests never re-download the same asset.
        let diskURL = diskFileURL(for: rawKey)
        let session = self.session
        let candidates = GlowThumbnailURL.fallbackCandidates(for: url)

        let task = Task.detached(priority: priority) { () -> Data? in
            if let diskData = try? Data(contentsOf: diskURL), !diskData.isEmpty {
                if let attrs = try? diskURL.resourceValues(forKeys: [.contentModificationDateKey]),
                   let mtime = attrs.contentModificationDate,
                   Date().timeIntervalSince(mtime) > 3600 {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: diskURL.path)
                }
                return diskData
            }

            for candidate in candidates {
                guard !Task.isCancelled else { return nil }
                guard let (data, response) = try? await session.data(from: candidate),
                      let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      !data.isEmpty,
                      Self.isUsableImageData(data, for: candidate) else {
                    continue
                }
                try? data.write(to: diskURL, options: [.atomic])
                return data
            }
            return nil
        }

        inFlightData[rawKey] = task
        let data = await task.value
        inFlightData[rawKey] = nil

        if data != nil {
            writeCount += 1
            if writeCount % 25 == 0 {
                scheduleDiskPruneIfNeeded()
            }
        }
        return data
    }

    private func diskFileURL(for key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return diskDirectory.appendingPathComponent(hash)
    }

    private func scheduleDiskPruneIfNeeded() {
        guard !isPruning else { return }
        isPruning = true
        let dir = diskDirectory
        let maxBytes = Self.maxDiskBytes
        Task.detached(priority: .background) {
            Self.pruneDiskCacheIfNeeded(in: dir, maxDiskBytes: maxBytes)
            await GlowImageLoader.shared.finishPruning()
        }
    }

    private func finishPruning() {
        isPruning = false
    }

    nonisolated private static func pruneDiskCacheIfNeeded(in diskDirectory: URL, maxDiskBytes: Int64) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: diskDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0
        for file in urls {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast
            entries.append((file, size, date))
            totalSize += size
        }

        guard totalSize > maxDiskBytes else { return }
        let targetSize = (maxDiskBytes * 3) / 4
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard totalSize > targetSize else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }

    nonisolated private static func isUsableImageData(_ data: Data, for url: URL) -> Bool {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, opts),
              CGImageSourceGetCount(source) > 0 else {
            return false
        }
        // YouTube sometimes serves a 120x90 gray placeholder for missing maxresdefault/hq720.
        if (url.host ?? "").lowercased().contains("ytimg.com"),
           url.lastPathComponent != "default.jpg",
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           width <= 120 && height <= 90 {
            return false
        }
        return true
    }

    nonisolated private static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            guard let fallback = UIImage(data: data) else { return nil }
            return fallback.preparingForDisplay() ?? fallback
        }
        let downsampleOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions) else {
            guard let fallback = UIImage(data: data) else { return nil }
            return fallback.preparingForDisplay() ?? fallback
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func estimatedByteCost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}
