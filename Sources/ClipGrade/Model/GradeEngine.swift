import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal
import simd

/// The colour math. Operates on display-encoded Rec.709 R'G'B' in 0...1, the
/// same domain ffmpeg's lut3d sees after `scale=...:out_range=pc`.
struct GradeOps: Sendable {
    let lut: LUT3D?
    let strength: Float
    let gain: SIMD3<Float>          // white balance × exposure, in linear light
    let needsLinear: Bool
    let contrastK: Float
    let highlights: Float, shadows: Float, whites: Float, blacks: Float
    let vibrance: Float, saturation: Float

    static let luma = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    init(grade g: Grade, lut: LUT3D?) {
        self.lut = g.usesLUT ? lut : nil
        strength = Float(min(max(g.lutStrength, 0), 1))
        let t = Float(g.temperature), m = Float(g.tint)
        var wb = SIMD3<Float>(expf(0.22 * t), expf(-0.15 * m), expf(-0.22 * t))
        wb /= simd_dot(wb, GradeOps.luma)
        gain = wb * powf(2, Float(g.exposure))
        needsLinear = g.temperature != 0 || g.tint != 0 || g.exposure != 0
        let c = Float(g.contrast)
        contrastK = c >= 0 ? 1 + 1.5 * c : 1 + 0.6 * c
        highlights = Float(g.highlights); shadows = Float(g.shadows)
        whites = Float(g.whites); blacks = Float(g.blacks)
        vibrance = Float(g.vibrance); saturation = Float(g.saturation)
    }

    @inline(__always) private static func pw(_ v: SIMD3<Float>, _ e: Float) -> SIMD3<Float> {
        SIMD3(powf(v.x, e), powf(v.y, e), powf(v.z, e))
    }
    @inline(__always) private func contrast(_ x: Float) -> Float {
        let p: Float = 0.45
        return x < p ? p * powf(x / p, contrastK) : 1 - (1 - p) * powf((1 - x) / (1 - p), contrastK)
    }

    @inline(__always)
    func apply(_ input: SIMD3<Float>) -> SIMD3<Float> {
        let zero = SIMD3<Float>(repeating: 0), one = SIMD3<Float>(repeating: 1)
        var c = simd_clamp(input, zero, one)
        if let lut {
            let l = lut.sample(c)
            c = simd_clamp(c + (l - c) * strength, zero, one)
        }
        if needsLinear {
            let lin = GradeOps.pw(c, 2.4) * gain
            c = simd_clamp(GradeOps.pw(simd_max(lin, zero), 1 / 2.4), zero, one)
        }
        if contrastK != 1 { c = SIMD3(contrast(c.x), contrast(c.y), contrast(c.z)) }
        if shadows != 0 { let q = one - c; c += 0.95 * shadows * c * q * q * q }
        if highlights != 0 { c += 0.95 * highlights * (one - c) * c * c * c }
        if whites != 0 { c *= one + 0.25 * whites * c * c }
        c = simd_clamp(c, zero, one)
        if blacks != 0 { let q = one - c; c += 0.15 * blacks * q * q * q }
        c = simd_clamp(c, zero, one)
        if vibrance != 0 {
            let y = simd_dot(c, GradeOps.luma)
            let s = c.max() - c.min()
            let amt = 1 + vibrance * (1 - min(s * 1.5, 1))
            c = SIMD3(repeating: y) + (c - SIMD3(repeating: y)) * amt
        }
        if saturation != 0 {
            let y = simd_dot(c, GradeOps.luma)
            c = SIMD3(repeating: y) + (c - SIMD3(repeating: y)) * (1 + saturation)
        }
        return simd_clamp(c, zero, one)
    }
}

enum GradeBaker {
    /// Cube size shared by preview and export so they match exactly.
    static let size = 64

    /// RGBA float cube, red fastest (CIColorCube + .cube layout), baked on all cores.
    static func bakeRGBA(grade: Grade, lut: LUT3D?, size: Int = GradeBaker.size) -> [Float] {
        let ops = GradeOps(grade: grade, lut: lut)
        var out = [Float](repeating: 1, count: size * size * size * 4)
        let inv = 1 / Float(size - 1)
        out.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: size) { b in
                for g in 0..<size {
                    for r in 0..<size {
                        let v = ops.apply(SIMD3(Float(r) * inv, Float(g) * inv, Float(b) * inv))
                        let i = ((b * size + g) * size + r) * 4
                        base[i] = v.x; base[i + 1] = v.y; base[i + 2] = v.z
                    }
                }
            }
        }
        return out
    }
}

/// A baked cube ready for Core Image and ffmpeg.
final class BakedCube: @unchecked Sendable {
    let size: Int
    let rgba: [Float]
    let data: Data
    init(size: Int, rgba: [Float]) {
        self.size = size; self.rgba = rgba
        self.data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
    }
    func write(to url: URL, title: String) throws {
        try LUT3D.writeCube(rgba: rgba, size: size, title: title,
                            comment: "Baked by ClipGrade (input: Rec.709 display-encoded RGB)", to: url)
    }
}

/// Memoises baked cubes per grade (and LUT file revision).
final class CubeCache: @unchecked Sendable {
    static let shared = CubeCache()
    private struct Key: Hashable { let grade: Grade; let size: Int; let stamp: Date? }
    private let lock = NSLock()
    private var cubes: [Key: BakedCube] = [:]

    func cube(for grade: Grade, size: Int = GradeBaker.size) -> BakedCube? {
        if grade.isIdentity { return nil }
        let lib = LUTLibrary.shared
        let lut = grade.usesLUT ? lib.lut(named: grade.lutName) : nil
        if !grade.hasAdjustments && lut == nil { return nil }
        let key = Key(grade: grade, size: size, stamp: grade.usesLUT ? lib.stamp(named: grade.lutName) : nil)
        if let hit = lock.withLock({ cubes[key] }) { return hit }
        let baked = BakedCube(size: size, rgba: GradeBaker.bakeRGBA(grade: grade, lut: lut, size: size))
        lock.withLock {
            if cubes.count > 256 { cubes.removeAll() }
            cubes[key] = baked
        }
        return baked
    }

    func invalidate() { lock.withLock { cubes.removeAll() } }
}

/// Shared Core Image / Metal environment. Colour management is disabled on
/// purpose: pixels flow through untouched (display-encoded), exactly like
/// ffmpeg, and only the display layer is tagged with a colour space.
enum CIEnv {
    static let device: MTLDevice = MTLCreateSystemDefaultDevice()!
    static let context = CIContext(mtlDevice: device, options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false,
        .name: "ClipGrade",
    ])
    static let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func applyCube(_ image: CIImage, _ cube: BakedCube?) -> CIImage {
        guard let cube else { return image }
        let f = CIFilter.colorCube()
        f.inputImage = image
        f.cubeDimension = Float(cube.size)
        f.cubeData = cube.data
        return f.outputImage ?? image
    }

    /// Renders to an 8-bit CGImage without colour conversion and tags it.
    static func cgImage(_ image: CIImage, colorSpace: CGColorSpace) -> CGImage? {
        let r = image.extent.integral
        guard r.width > 0, r.height > 0, r.width < 20000, r.height < 20000 else { return nil }
        let w = Int(r.width), h = Int(r.height), rowBytes = w * 4
        var buf = Data(count: rowBytes * h)
        buf.withUnsafeMutableBytes { p in
            context.render(image, toBitmap: p.baseAddress!, rowBytes: rowBytes, bounds: r, format: .RGBA8, colorSpace: nil)
        }
        guard let provider = CGDataProvider(data: buf as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Grades a thumbnail (raw values in, tagged CGImage out).
    static func graded(_ cg: CGImage, cube: BakedCube?) -> CGImage? {
        guard let cube else { return cg }
        let img = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
        return cgImage(applyCube(img, cube), colorSpace: cg.colorSpace ?? rec709)
    }
}
