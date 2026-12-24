import CoreGraphics
import Foundation

/// Aspect constraint of the crop tool, and the fixed window of presets such as the 32:9 banner.
enum CropAspect: String, Codable, CaseIterable, Identifiable, Sendable {
    case free = "Free", original = "Original"
    case r16x9 = "16:9", r21x9 = "21:9", r32x9 = "32:9", r4x3 = "4:3", r1x1 = "1:1", r4x5 = "4:5", r9x16 = "9:16"

    var id: String { rawValue }
    var ratio: Double? {
        switch self {
        case .free, .original: nil
        case .r16x9: 16.0 / 9
        case .r21x9: 21.0 / 9
        case .r32x9: 32.0 / 9
        case .r4x3: 4.0 / 3
        case .r1x1: 1
        case .r4x5: 4.0 / 5
        case .r9x16: 9.0 / 16
        }
    }
    /// Ratio the crop must keep; nil when it can be dragged freely.
    func lockedRatio(width: Int, height: Int) -> Double? {
        self == .original && width > 0 && height > 0 ? Double(width) / Double(height) : ratio
    }
}

struct PixelRect: Equatable, Sendable {
    var x: Int, y: Int, w: Int, h: Int
    var cg: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

/// Crop rectangle as fractions of the displayed frame (top-left origin).
struct CropBox: Codable, Hashable, Sendable {
    var x: Double, y: Double, w: Double, h: Double

    init(_ r: CGRect, width: Int, height: Int) {
        x = r.minX / Double(width); y = r.minY / Double(height)
        w = r.width / Double(width); h = r.height / Double(height)
    }

    /// Source pixels, even-aligned for 4:2:0 and kept inside the frame.
    func pixels(width W: Int, height H: Int) -> PixelRect {
        if x <= 0, y <= 0, w >= 1, h >= 1 { return PixelRect(x: 0, y: 0, w: W, h: H) }
        func even(_ v: Double) -> Int { v.isFinite ? Int((v / 2).rounded()) * 2 : 0 }
        let maxW = W - W % 2, maxH = H - H % 2
        let pw = min(max(even(w * Double(W)), 2), maxW), ph = min(max(even(h * Double(H)), 2), maxH)
        return PixelRect(x: min(max(even(x * Double(W)), 0), maxW - pw), y: min(max(even(y * Double(H)), 0), maxH - ph), w: pw, h: ph)
    }
}

/// Spatial framing of a clip: the user's crop, plus where a fixed-aspect preset
/// (banner, vertical) places its window inside that crop.
struct Framing: Codable, Hashable, Sendable {
    var aspect: CropAspect = .free
    /// Preset window position along its free axis: 0 = top/left, 1 = bottom/right.
    var position: Double = 0.5
    /// The user's crop; nil = full frame.
    var box: CropBox?

    init(aspect: CropAspect = .free, position: Double = 0.5, box: CropBox? = nil) {
        self.aspect = aspect; self.position = position; self.box = box
    }

    private enum CodingKeys: String, CodingKey { case aspect, position, box }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aspect = (try? c.decodeIfPresent(CropAspect.self, forKey: .aspect)) ?? .free
        position = (try? c.decodeIfPresent(Double.self, forKey: .position)) ?? 0.5
        box = try? c.decodeIfPresent(CropBox.self, forKey: .box)
        // Version 1.0 wrote "Original" for "no crop".
        if box == nil && aspect == .original { aspect = .free }
    }

    /// The user's crop in source pixels.
    func userCrop(width W: Int, height H: Int) -> PixelRect {
        let full = PixelRect(x: 0, y: 0, w: W, h: H)
        guard W > 0, H > 0 else { return full }
        if let box { return box.pixels(width: W, height: H) }
        // Version 1.0 sidecars: an aspect plus a sliding position, without a box.
        if let r = aspect.ratio { return Self.window(ratio: r, in: full, position: position) }
        return full
    }

    /// What gets rendered: the user's crop, narrowed to a preset's fixed aspect if it has one.
    func cropRect(width W: Int, height H: Int, forced: CropAspect? = nil) -> PixelRect {
        let base = userCrop(width: W, height: H)
        guard let r = forced?.ratio, base.w > 0, base.h > 0 else { return base }
        return Self.window(ratio: r, in: base, position: position)
    }

    func isCropped(width W: Int, height H: Int) -> Bool {
        userCrop(width: W, height: H) != PixelRect(x: 0, y: 0, w: W, h: H)
    }

    /// Largest window of the given ratio inside `b`, slid along its free axis.
    static func window(ratio r: Double, in b: PixelRect, position: Double) -> PixelRect {
        let p = min(max(position, 0), 1)
        if slidesVertically(ratio: r, in: b) {
            var h = min(Int((Double(b.w) / r).rounded()), b.h); h -= h % 2
            var y = Int((Double(b.h - h) * p).rounded()); y -= y % 2
            return PixelRect(x: b.x, y: b.y + y, w: b.w - b.w % 2, h: max(h, 2))
        }
        var w = min(Int((Double(b.h) * r).rounded()), b.w); w -= w % 2
        var x = Int((Double(b.w - w) * p).rounded()); x -= x % 2
        return PixelRect(x: b.x + x, y: b.y, w: max(w, 2), h: b.h - b.h % 2)
    }

    static func slidesVertically(ratio r: Double, in b: PixelRect) -> Bool { r >= Double(b.w) / Double(max(b.h, 1)) }
}

enum CropHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    /// Which edge follows the pointer: -1 = left/top, 1 = right/bottom, 0 = neither.
    var dx: CGFloat {
        switch self { case .topLeft, .left, .bottomLeft: -1; case .topRight, .right, .bottomRight: 1; default: 0 }
    }
    var dy: CGFloat {
        switch self { case .topLeft, .top, .topRight: -1; case .bottomLeft, .bottom, .bottomRight: 1; default: 0 }
    }
}

/// Crop-tool geometry in source pixels (top-left origin). Pure functions, covered by `--selftest crop-math`.
enum CropMath {
    /// Smaller crops are refused: hardware encoders reject tiny frames.
    static let minSide: CGFloat = 160

    static func move(_ r: CGRect, by d: CGSize, in frame: CGSize) -> CGRect {
        CGRect(x: min(max(r.minX + d.width, 0), frame.width - r.width),
               y: min(max(r.minY + d.height, 0), frame.height - r.height), width: r.width, height: r.height)
    }

    /// Drags one handle; the opposite edge or corner stays put.
    static func resize(_ r: CGRect, _ handle: CropHandle, by d: CGSize, ratio: Double?, in frame: CGSize) -> CGRect {
        let minW = min(minSide, frame.width), minH = min(minSide, frame.height)
        // Room between the fixed edge and the frame border on the side that moves.
        let roomW = handle.dx < 0 ? r.maxX : handle.dx > 0 ? frame.width - r.minX : frame.width
        let roomH = handle.dy < 0 ? r.maxY : handle.dy > 0 ? frame.height - r.minY : frame.height
        var w = r.width + d.width * handle.dx, h = r.height + d.height * handle.dy
        if let ratio {
            let k = CGFloat(ratio)
            if handle.dx == 0 { w = h * k }
            else if handle.dy != 0 { w = (w + h * k) / 2 }   // corners follow the pull along the diagonal
            w = max(min(w, roomW, roomH * k), min(max(minW, minH * k), roomW, roomH * k))
            h = w / k
        } else {
            w = max(min(w, roomW), min(minW, roomW))
            h = max(min(h, roomH), min(minH, roomH))
        }
        // An edge handle with a locked ratio grows the other axis around its centre.
        let x = handle.dx < 0 ? r.maxX - w : handle.dx > 0 ? r.minX : min(max(r.midX - w / 2, 0), frame.width - w)
        let y = handle.dy < 0 ? r.maxY - h : handle.dy > 0 ? r.minY : min(max(r.midY - h / 2, 0), frame.height - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Re-shapes a crop to a ratio: grows to keep everything inside it, limited by the frame.
    static func fit(_ r: CGRect, ratio: Double, in frame: CGSize) -> CGRect {
        let k = CGFloat(ratio)
        let w = min(max(r.width, r.height * k), frame.width, frame.height * k), h = w / k
        return CGRect(x: min(max(r.midX - w / 2, 0), frame.width - w),
                      y: min(max(r.midY - h / 2, 0), frame.height - h), width: w, height: h)
    }
}

/// Converts between seconds and whole frames, so trims land exactly on frame boundaries.
struct FrameClock: Sendable {
    let num: Int, den: Int
    init(fps: Double) { (num, den) = FrameRate.rational(fps > 0 ? fps : 30) }

    var frame: Double { Double(den) / Double(num) }
    func time(_ index: Int) -> Double { Double(index) * Double(den) / Double(num) }
    /// The frame on screen at `t`.
    func index(at t: Double) -> Int { Int((t / frame + 0.01).rounded(.down)) }
    func nearest(_ t: Double) -> Double { time(Int((t / frame).rounded())) }
}
