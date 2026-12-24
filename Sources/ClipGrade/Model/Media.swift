import AVFoundation
import CoreMedia
import Foundation
import ImageIO

enum MediaKind: String, Codable, Sendable { case video, image }

struct MediaItem: Identifiable, Hashable, Sendable {
    let url: URL
    let kind: MediaKind
    let fileSize: Int64
    let modified: Date
    let created: Date
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var stem: String { url.deletingPathExtension().lastPathComponent }
}

struct MediaInfo: Hashable, Sendable {
    var duration: Double = 0
    var width = 0
    var height = 0
    var fps: Double = 0
    var codec = ""
    var bitDepth = 8
    var primaries: String?
    var transfer: String?
    var matrix: String?
    var fullRange = false
    var dataRate: Double = 0
    var hasAudio = false
    var creationDate: Date?
    var orientation: CGImagePropertyOrientation = .up

    var isHDR: Bool {
        guard let t = transfer?.uppercased() else { return false }
        return t.contains("2100") || t.contains("HLG") || t.contains("2084") || t.contains("PQ")
    }
    /// 10-bit D-Cinelike straight from a DJI drone. The files do not name their colour profile (they are
    /// tagged as plain BT.709), so this goes by what they do show; 10-bit D-Log clips look the same.
    func isDCinelike(_ url: URL) -> Bool {
        MediaScanner.kind(of: url) == .video && bitDepth >= 10 && !isHDR
            && url.lastPathComponent.uppercased().hasPrefix("DJI_") && !ExportPreset.isRender(url)
    }
    var resolutionLabel: String {
        let long = max(width, height), short = min(width, height)
        switch (long, short) {
        case (7000..., _): return "8K"
        case (5000..., _): return "5K+"
        case (3800..., _): return "4K"
        case (2600..., _): return "2.7K"
        case (_, 1080...): return "HD"
        case (_, 720...): return "720p"
        default: return long > 0 ? "\(width)×\(height)" : ""
        }
    }
    var colorDescription: String {
        let p = primaries.map(Self.pretty) ?? "?"
        let t = transfer.map(Self.pretty) ?? "?"
        return p == t ? p : "\(p) / \(t)"
    }
    static func pretty(_ s: String) -> String {
        s.replacingOccurrences(of: "ITU_R_", with: "BT.").replacingOccurrences(of: "_2", with: "")
            .replacingOccurrences(of: "SMPTE_ST_2084_PQ", with: "PQ").replacingOccurrences(of: "_", with: " ")
    }
}

enum MediaScanner {
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "3gp"]
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "dng", "webp"]

    static func kind(of url: URL) -> MediaKind? {
        let e = url.pathExtension.lowercased()
        if videoExts.contains(e) { return .video }
        if imageExts.contains(e) { return .image }
        return nil
    }

    static func scan(folder: URL) -> [MediaItem] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        return urls.compactMap { u in
            guard let k = kind(of: u), let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            return MediaItem(url: u, kind: k, fileSize: Int64(v.fileSize ?? 0),
                             modified: v.contentModificationDate ?? .distantPast,
                             created: v.creationDate ?? v.contentModificationDate ?? .distantPast)
        }
    }

    static func subfolders(of url: URL) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles]) else { return [] }
        return urls.filter {
            let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return v?.isDirectory == true && v?.isPackage != true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

enum MediaInfoLoader {
    static func load(_ item: MediaItem) async -> MediaInfo {
        item.kind == .video ? await loadVideo(item.url) : loadImage(item.url)
    }

    static func loadVideo(_ url: URL) async -> MediaInfo {
        var info = MediaInfo()
        let asset = AVURLAsset(url: url)
        do {
            info.duration = try await asset.load(.duration).seconds
            if let v = try await asset.loadTracks(withMediaType: .video).first {
                let (size, transform, fps, rate, fds) = try await v.load(
                    .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions)
                let r = CGRect(origin: .zero, size: size).applying(transform)
                info.width = Int(abs(r.width).rounded()); info.height = Int(abs(r.height).rounded())
                info.orientation = orientation(of: transform)
                info.fps = Double(fps)
                info.dataRate = Double(rate)
                if let fd = fds.first { describe(fd, into: &info) }
            }
            info.hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
            if let item = try await asset.load(.creationDate) {
                info.creationDate = try? await item.load(.dateValue)
            }
        } catch {}
        return info
    }

    static func orientation(of t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a.rounded(), t.b.rounded(), t.c.rounded(), t.d.rounded()) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }

    private static func describe(_ fd: CMFormatDescription, into info: inout MediaInfo) {
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        let fourcc = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xff) }, encoding: .ascii) ?? "?"
        let names: [String: String] = [
            "avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC", "hev1": "HEVC", "apcn": "ProRes 422",
            "apch": "ProRes 422 HQ", "apcs": "ProRes 422 LT", "apco": "ProRes Proxy", "ap4h": "ProRes 4444",
            "ap4x": "ProRes 4444 XQ", "av01": "AV1", "mp4v": "MPEG-4",
        ]
        info.codec = names[fourcc] ?? fourcc
        func ext(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(fd, extensionKey: key) }
        info.primaries = ext(kCMFormatDescriptionExtension_ColorPrimaries) as? String
        info.transfer = ext(kCMFormatDescriptionExtension_TransferFunction) as? String
        info.matrix = ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        info.fullRange = (ext(kCMFormatDescriptionExtension_FullRangeVideo) as? Bool) ?? false
        if let bits = ext(kCMFormatDescriptionExtension_BitsPerComponent) as? Int {
            info.bitDepth = bits
        } else if let atoms = ext(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
            if let avcC = atoms["avcC"] as? Data, avcC.count > 1 {
                // AVCProfileIndication: 110 High 10, 122 High 4:2:2, 244 High 4:4:4
                if [110, 122, 244].contains(Int(avcC[avcC.startIndex + 1])) { info.bitDepth = 10 }
            } else if let hvcC = atoms["hvcC"] as? Data, hvcC.count > 21 {
                info.bitDepth = Int(hvcC[hvcC.startIndex + 21] & 0x7) + 8
            }
        }
    }

    static func loadImage(_ url: URL) -> MediaInfo {
        var info = MediaInfo()
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return info }
        var w = p[kCGImagePropertyPixelWidth] as? Int ?? 0
        var h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        let o = p[kCGImagePropertyOrientation] as? UInt32 ?? 1
        if o >= 5 { swap(&w, &h) }
        info.width = w; info.height = h
        info.bitDepth = p[kCGImagePropertyDepth] as? Int ?? 8
        info.codec = (CGImageSourceGetType(src) as String?)?.components(separatedBy: ".").last?.uppercased() ?? "Image"
        info.primaries = p[kCGImagePropertyProfileName] as? String
        if let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let f = DateFormatter(); f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            info.creationDate = f.date(from: s)
        }
        return info
    }
}

/// Per-folder sidecar (`.clipgrade.json`) holding grades, trims and framing.
enum Sidecar {
    static let fileName = ".clipgrade.json"
    private struct File: Codable { var version = 1; var clips: [String: ClipState] = [:] }

    static func load(folder: URL) -> [String: ClipState] {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let f = try? JSONDecoder().decode(File.self, from: d) else { return [:] }
        return f.clips
    }

    static func save(folder: URL, clips: [String: ClipState]) {
        let url = folder.appendingPathComponent(fileName)
        if clips.isEmpty { try? FileManager.default.removeItem(at: url); return }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(File(clips: clips)) { try? d.write(to: url, options: .atomic) }
    }
}
