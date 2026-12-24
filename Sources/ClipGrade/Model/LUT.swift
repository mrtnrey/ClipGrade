import Foundation
import simd

enum LUTError: LocalizedError {
    case unreadable, malformed(String)
    var errorDescription: String? {
        switch self {
        case .unreadable: "The LUT file could not be read."
        case .malformed(let s): "Malformed .cube file: \(s)"
        }
    }
}

/// A parsed .cube LUT (3D, or 1D per-channel curves). Values are stored with
/// red varying fastest, exactly like the .cube file and CIColorCube.
struct LUT3D: Sendable {
    enum Kind: Sendable { case cube, curves }
    let kind: Kind
    let size: Int
    let values: [SIMD3<Float>]
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    let title: String

    init(kind: Kind = .cube, size: Int, values: [SIMD3<Float>], title: String,
         domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one) {
        self.kind = kind; self.size = size; self.values = values; self.title = title
        self.domainMin = domainMin; self.domainMax = domainMax
    }

    static func load(from url: URL) throws -> LUT3D {
        guard let data = try? Data(contentsOf: url) else { throw LUTError.unreadable }
        let text = String(decoding: data, as: UTF8.self)
        var size3 = 0, size1 = 0
        var dmin = SIMD3<Float>(0, 0, 0), dmax = SIMD3<Float>(1, 1, 1)
        var title = url.deletingPathExtension().lastPathComponent
        var vals: [SIMD3<Float>] = []
        vals.reserveCapacity(35_937)

        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let first = raw.first(where: { $0 != " " && $0 != "\t" }) else { continue }
            if first == "#" { continue }
            let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if first.isNumber || first == "-" || first == "." || first == "+" {
                guard parts.count >= 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2])
                else { throw LUTError.malformed("bad data line '\(raw.prefix(40))'") }
                vals.append(SIMD3(r, g, b))
                continue
            }
            switch parts[0].uppercased() {
            case "TITLE":
                title = raw.drop(while: { $0 != "\"" }).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            case "LUT_3D_SIZE": size3 = Int(parts.count > 1 ? parts[1] : "") ?? 0
            case "LUT_1D_SIZE": size1 = Int(parts.count > 1 ? parts[1] : "") ?? 0
            case "DOMAIN_MIN":
                if parts.count >= 4, let a = Float(parts[1]), let b = Float(parts[2]), let c = Float(parts[3]) { dmin = SIMD3(a, b, c) }
            case "DOMAIN_MAX":
                if parts.count >= 4, let a = Float(parts[1]), let b = Float(parts[2]), let c = Float(parts[3]) { dmax = SIMD3(a, b, c) }
            case "LUT_3D_INPUT_RANGE", "LUT_1D_INPUT_RANGE":
                if parts.count >= 3, let a = Float(parts[1]), let b = Float(parts[2]) { dmin = SIMD3(repeating: a); dmax = SIMD3(repeating: b) }
            default: continue
            }
        }
        if size3 > 1 {
            guard vals.count == size3 * size3 * size3 else {
                throw LUTError.malformed("expected \(size3 * size3 * size3) entries, found \(vals.count)")
            }
            return LUT3D(kind: .cube, size: size3, values: vals, title: title, domainMin: dmin, domainMax: dmax)
        }
        if size1 > 1 {
            guard vals.count == size1 else { throw LUTError.malformed("expected \(size1) entries, found \(vals.count)") }
            return LUT3D(kind: .curves, size: size1, values: vals, title: title, domainMin: dmin, domainMax: dmax)
        }
        throw LUTError.malformed("missing LUT_3D_SIZE")
    }

    /// Tetrahedral interpolation (3D) or linear per-channel interpolation (1D).
    @inline(__always)
    func sample(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let n = Float(size - 1)
        let x = simd_clamp((p - domainMin) / (domainMax - domainMin), SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)) * n
        return values.withUnsafeBufferPointer { v in
            if kind == .curves {
                func ch(_ t: Float, _ k: Int) -> Float {
                    let i = min(Int(t), size - 2); let f = t - Float(i)
                    return v[i][k] * (1 - f) + v[i + 1][k] * f
                }
                return SIMD3(ch(x.x, 0), ch(x.y, 1), ch(x.z, 2))
            }
            let s = size
            let ri = min(Int(x.x), s - 2), gi = min(Int(x.y), s - 2), bi = min(Int(x.z), s - 2)
            let fr = x.x - Float(ri), fg = x.y - Float(gi), fb = x.z - Float(bi)
            let o = ri + gi * s + bi * s * s
            let dr = 1, dg = s, db = s * s
            let c000 = v[o], c111 = v[o + dr + dg + db]
            if fr > fg {
                if fg > fb {
                    return (1 - fr) * c000 + (fr - fg) * v[o + dr] + (fg - fb) * v[o + dr + dg] + fb * c111
                } else if fr > fb {
                    return (1 - fr) * c000 + (fr - fb) * v[o + dr] + (fb - fg) * v[o + dr + db] + fg * c111
                } else {
                    return (1 - fb) * c000 + (fb - fr) * v[o + db] + (fr - fg) * v[o + dr + db] + fg * c111
                }
            } else {
                if fb > fg {
                    return (1 - fb) * c000 + (fb - fg) * v[o + db] + (fg - fr) * v[o + dg + db] + fr * c111
                } else if fb > fr {
                    return (1 - fg) * c000 + (fg - fb) * v[o + dg] + (fb - fr) * v[o + dg + db] + fr * c111
                } else {
                    return (1 - fg) * c000 + (fg - fr) * v[o + dg] + (fr - fb) * v[o + dr + dg] + fb * c111
                }
            }
        }
    }

    /// Writes a standard .cube file (fast, no String(format:)).
    static func writeCube(rgba: [Float], size: Int, title: String, comment: String, to url: URL) throws {
        var out = [UInt8]()
        out.reserveCapacity(size * size * size * 28 + 256)
        out += Array("TITLE \"\(title)\"\n# \(comment)\nLUT_3D_SIZE \(size)\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n".utf8)
        func put(_ v: Float) {
            let i = Int((min(max(v, 0), 1) * 1_000_000).rounded())
            out.append(UInt8(ascii: "0") + UInt8(i / 1_000_000))
            out.append(UInt8(ascii: "."))
            var frac = i % 1_000_000
            var digits = [UInt8](repeating: 0, count: 6)
            for k in stride(from: 5, through: 0, by: -1) { digits[k] = UInt8(ascii: "0") + UInt8(frac % 10); frac /= 10 }
            out += digits
        }
        let count = size * size * size
        for i in 0..<count {
            put(rgba[i * 4]); out.append(32); put(rgba[i * 4 + 1]); out.append(32); put(rgba[i * 4 + 2]); out.append(10)
        }
        try Data(out).write(to: url, options: .atomic)
    }
}
