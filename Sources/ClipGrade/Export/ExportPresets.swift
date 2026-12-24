import Foundation

/// One encoded file produced by a preset.
enum OutputKind: Hashable, Sendable {
    case hevcVT(bpp: Double, container: String)   // VideoToolbox HEVC 10-bit (media engine)
    case h264VT(bpp: Double)                       // VideoToolbox H.264
    case proresVT(profile: String)                 // VideoToolbox ProRes (hardware, or software without it)
    case av1(crf: Int, preset: Int)                // SVT-AV1, all CPU cores
    case x264(crf: Int)                            // libx264, all CPU cores
    case poster                                    // JPEG of the first frame
    case gif(fps: Int)                             // palette-optimised GIF

    var ext: String {
        switch self {
        case .hevcVT(_, let c): c
        case .h264VT, .x264: "mp4"
        case .proresVT: "mov"
        case .av1: "webm"
        case .poster: "jpg"
        case .gif: "gif"
        }
    }
    var isVideo: Bool { if case .poster = self { return false }; if case .gif = self { return false }; return true }
    var label: String {
        switch self {
        case .hevcVT: "HEVC 10-bit"
        case .h264VT: "H.264"
        case .proresVT(let p): "ProRes \(p.uppercased())"
        case .av1: "AV1"
        case .x264: "H.264"
        case .poster: "Poster JPG"
        case .gif: "GIF"
        }
    }
}

struct ExportPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let detail: String
    let symbol: String
    let suffix: String
    var maxLongEdge: Int?
    var fpsCap: Double?
    var forcedAspect: CropAspect?
    var keepAudio = true
    let outputs: [OutputKind]
    var jpegQuality = 0.92

    static let master = ExportPreset(
        id: "master", name: "Graded Master", detail: "HEVC 10-bit · full res · hardware encode",
        symbol: "film.stack", suffix: "graded", outputs: [.hevcVT(bpp: 0.36, container: "mov")])

    static let all: [ExportPreset] = [
        master,
        ExportPreset(id: "prores", name: "ProRes 422 HQ", detail: "For editing in Final Cut / Resolve",
                     symbol: "slider.horizontal.3", suffix: "proreshq", outputs: [.proresVT(profile: "hq")]),
        ExportPreset(id: "h264", name: "High Quality H.264", detail: "Plays everywhere · full res",
                     symbol: "play.rectangle", suffix: "h264", outputs: [.h264VT(bpp: 0.16)]),
        ExportPreset(id: "hevc1080", name: "Compact HEVC 1080p", detail: "Small, sharp, 10-bit",
                     symbol: "rectangle.compress.vertical", suffix: "1080p", maxLongEdge: 1920,
                     outputs: [.hevcVT(bpp: 0.12, container: "mp4")]),
        ExportPreset(id: "light1080", name: "Lightweight Web 1080p", detail: "AV1 + H.264 fallback + poster · muted",
                     symbol: "leaf", suffix: "web1080", maxLongEdge: 1920, fpsCap: 30, keepAudio: false,
                     outputs: [.av1(crf: 40, preset: 5), .x264(crf: 27), .poster], jpegQuality: 0.8),
        ExportPreset(id: "light720", name: "Ultra-light 720p", detail: "Smallest files · AV1 + H.264 + poster",
                     symbol: "hare", suffix: "web720", maxLongEdge: 1280, fpsCap: 30, keepAudio: false,
                     outputs: [.av1(crf: 44, preset: 5), .x264(crf: 30), .poster], jpegQuality: 0.75),
        ExportPreset(id: "banner", name: "Web Banner 32:9", detail: "1920×540 · AV1 + H.264 + poster",
                     symbol: "pano", suffix: "banner", maxLongEdge: 1920, fpsCap: 30,
                     forcedAspect: .r32x9, keepAudio: false,
                     outputs: [.av1(crf: 42, preset: 4), .x264(crf: 28), .poster], jpegQuality: 0.8),
        ExportPreset(id: "vertical", name: "Vertical 9:16", detail: "1080×1920 for Reels / Shorts / TikTok",
                     symbol: "iphone", suffix: "vertical", maxLongEdge: 1920, forcedAspect: .r9x16,
                     outputs: [.h264VT(bpp: 0.25)]),
        ExportPreset(id: "gif", name: "Animated GIF", detail: "640 px · 15 fps loop",
                     symbol: "photo.stack", suffix: "loop", maxLongEdge: 640, fpsCap: 15, keepAudio: false,
                     outputs: [.gif(fps: 15)]),
    ]

    /// Renders go into these folders next to the clip, unless a custom export folder is set.
    static let gradedFolder = "graded", exportsFolder = "exports"

    /// Whether a file is one of our own renders, by its folder or by the ending the presets give it.
    static func isRender(_ url: URL) -> Bool {
        if [gradedFolder, exportsFolder].contains(url.deletingLastPathComponent().lastPathComponent.lowercased()) { return true }
        let endings = all.map(\.suffix).joined(separator: "|")
        return url.deletingPathExtension().lastPathComponent
            .range(of: "_(\(endings))(_[0-9.,]+x)?(_v[0-9]+)?$", options: .regularExpression) != nil
    }

    static func find(_ id: String) -> ExportPreset { all.first { $0.id == id } ?? master }
}
