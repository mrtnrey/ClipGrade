import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class ImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ i: CGImage) { image = i }
}

/// Limits how many decode jobs hit the media engine at once.
actor AsyncLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ n: Int) { available = n }
    func acquire() async {
        if available > 0 { available -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { available += 1 } else { waiters.removeFirst().resume() }
    }
}

/// Poster frames (memory + disk cache) and hover-scrub filmstrips, decoded
/// with AVFoundation (hardware HEVC/H.264 decode on the media engine).
final class ThumbnailStore: @unchecked Sendable {
    static let shared = ThumbnailStore()
    static let stripCount = 12
    static let maxPixel = 480

    private let posters = NSCache<NSURL, ImageBox>()
    private let lock = NSLock()
    private var strips: [URL: [CGImage]] = [:]
    private var posterTasks: [URL: Task<CGImage?, Never>] = [:]
    private var stripTasks: [URL: Task<[CGImage], Never>] = [:]
    private let limiter = AsyncLimiter(8)

    init() { posters.countLimit = 5000 }

    func cachedPoster(_ url: URL) -> CGImage? { posters.object(forKey: url as NSURL)?.image }

    func poster(for item: MediaItem) async -> CGImage? {
        if let hit = posters.object(forKey: item.url as NSURL) { return hit.image }
        let task: Task<CGImage?, Never> = lock.withLock {
            if let t = posterTasks[item.url] { return t }
            let t = Task.detached(priority: .userInitiated) { [self] in await makePoster(item) }
            posterTasks[item.url] = t
            return t
        }
        let img = await task.value
        lock.withLock { posterTasks[item.url] = nil }
        if let img { posters.setObject(ImageBox(img), forKey: item.url as NSURL) }
        return img
    }

    func strip(for item: MediaItem) async -> [CGImage] {
        if let hit = lock.withLock({ strips[item.url] }) { return hit }
        let task: Task<[CGImage], Never> = lock.withLock {
            if let t = stripTasks[item.url] { return t }
            let t = Task.detached(priority: .userInitiated) { [self] in await makeStrip(item) }
            stripTasks[item.url] = t
            return t
        }
        let frames = await task.value
        lock.withLock { stripTasks[item.url] = nil; if !frames.isEmpty { strips[item.url] = frames } }
        return frames
    }

    func clearDiskCache() {
        try? FileManager.default.removeItem(at: AppPaths.posterCache)
        try? FileManager.default.createDirectory(at: AppPaths.posterCache, withIntermediateDirectories: true)
        posters.removeAllObjects()
        lock.withLock { strips.removeAll() }
    }

    // MARK: - Generation

    private func cacheURL(for item: MediaItem) -> URL {
        let key = "\(item.url.path)|\(item.fileSize)|\(item.modified.timeIntervalSince1970)|v2"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return AppPaths.posterCache.appendingPathComponent(hash + ".jpg")
    }

    private func makePoster(_ item: MediaItem) async -> CGImage? {
        let disk = cacheURL(for: item)
        if let src = CGImageSourceCreateWithURL(disk as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { return img }
        await limiter.acquire()
        defer { Task { await limiter.release() } }
        let img: CGImage?
        switch item.kind {
        case .image: img = Self.imageThumbnail(item.url, maxPixel: Self.maxPixel)
        case .video: img = await Self.videoFrames(item.url, fractions: [0.15]).first
        }
        if let img { Self.writeJPEG(img, to: disk) }
        return img
    }

    private func makeStrip(_ item: MediaItem) async -> [CGImage] {
        guard item.kind == .video else { return [] }
        await limiter.acquire()
        defer { Task { await limiter.release() } }
        let n = Self.stripCount
        return await Self.videoFrames(item.url, fractions: (0..<n).map { (Double($0) + 0.5) / Double(n) })
    }

    static func videoFrames(_ url: URL, fractions: [Double]) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let tol = CMTime(seconds: min(1.0, duration / Double(fractions.count * 3)), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        var out: [CGImage] = []
        for f in fractions {
            if let (img, _) = try? await gen.image(at: CMTime(seconds: duration * f, preferredTimescale: 600)) {
                out.append(img)
            }
        }
        return out
    }

    static func imageThumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func writeJPEG(_ img: CGImage, to url: URL, quality: Double = 0.82) {
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(dst)
    }
}
