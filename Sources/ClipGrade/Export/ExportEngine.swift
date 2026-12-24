import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Immutable snapshot of everything needed to render one clip.
struct RenderRequest: Sendable {
    let item: MediaItem
    let info: MediaInfo
    let state: ClipState
    let preset: ExportPreset
    let outputDir: URL
    var hevcSpeed = RenderTuning.current.hevcSpeed
}

struct FFmpegPlan {
    let args: [String]
    let outputs: [URL]
    let duration: Double
}

enum FrameRate {
    static func rational(_ fps: Double) -> (Int, Int) {
        let ntsc = abs(fps * 1.001 - (fps * 1.001).rounded()) < 0.02 && abs(fps - fps.rounded()) > 0.01
        if ntsc { return (Int((fps * 1.001).rounded()) * 1000, 1001) }
        if abs(fps - fps.rounded()) < 0.01 { return (Int(fps.rounded()), 1) }
        return (Int((fps * 1000).rounded()), 1000)
    }

    static func fraction(_ x: Double) -> (Int, Int) {
        for d in [1, 2, 4, 8, 3, 10, 100] {
            let n = x * Double(d)
            if abs(n - n.rounded()) < 1e-6 { return (Int(n.rounded()), d) }
        }
        return (Int((x * 1000).rounded()), 1000)
    }

    static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

    /// Output frame rate as an ffmpeg rational, e.g. "60000/1001".
    static func output(source: Double, speed: Double, cap: Double?) -> (string: String, value: Double) {
        var (n, d) = rational(source > 0 ? source : 30)
        let (sn, sd) = fraction(speed)
        n *= sn; d *= sd
        if let cap, Double(n) / Double(d) > cap + 0.01 {
            (n, d) = d % 1001 == 0 ? (Int(cap.rounded()) * 1000, 1001) : rational(cap)
        }
        let g = gcd(n, d)
        n /= g; d /= g
        return ("\(n)/\(d)", Double(n) / Double(d))
    }
}

enum ExportEngine {
    // MARK: - Shared pieces (also used by the self-test, so preview/export parity is testable)

    /// RGB conversion + baked LUT. Matches the Core Image preview: Rec.709 matrix,
    /// display-encoded RGB, trilinear 64³ cube.
    static func gradeFilters(cube: URL, fullRange: Bool, scaleTo size: (Int, Int)?) -> [String] {
        let wh = size.map { "w=\($0.0):h=\($0.1):" } ?? ""
        return [
            "scale=\(wh)flags=lanczos+accurate_rnd+full_chroma_int:in_color_matrix=bt709:in_range=\(fullRange ? "pc" : "tv"):out_range=pc",
            "format=gbrp16le",
            "lut3d=file='\(escapeFilterValue(cube.path))':interp=trilinear",
        ]
    }

    static func escapeFilterValue(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "'\\''")
    }

    static func outputSize(crop: PixelRect, maxLongEdge: Int?) -> (Int, Int) {
        var w = Double(crop.w), h = Double(crop.h)
        if let m = maxLongEdge, max(w, h) > Double(m) {
            let s = Double(m) / max(w, h); w *= s; h *= s
        }
        var wi = Int(w.rounded()), hi = Int(h.rounded())
        wi -= wi % 2; hi -= hi % 2
        return (max(wi, 2), max(hi, 2))
    }

    /// Source crop and encoded size for a clip with a preset.
    static func frameSizes(_ info: MediaInfo, _ state: ClipState, _ p: ExportPreset) -> (crop: PixelRect, out: (Int, Int)) {
        let crop = state.framing.cropRect(width: info.width, height: info.height, forced: p.forcedAspect)
        var out = outputSize(crop: crop, maxLongEdge: p.maxLongEdge)
        if let ratio = p.forcedAspect?.ratio ?? state.framing.aspect.lockedRatio(width: info.width, height: info.height),
           let m = p.maxLongEdge, max(crop.w, crop.h) > m, abs(Double(crop.w) / Double(max(crop.h, 1)) / ratio - 1) < 0.02 {
            // Exact preset sizes (1080×1920, 1920×540) instead of rounding drift.
            if ratio >= 1 { out = (m - m % 2, Int((Double(m) / ratio / 2).rounded()) * 2) }
            else { out = (Int((Double(m) * ratio / 2).rounded()) * 2, m - m % 2) }
        }
        return (crop, out)
    }

    /// The part of the clip that is rendered, in source seconds.
    static func timeRange(_ info: MediaInfo, _ state: ClipState) -> (inT: Double, outT: Double) {
        let outT = min(info.duration, state.outPoint ?? info.duration)
        let inT = max(0, state.inPoint ?? 0)
        return inT < outT ? (inT, outT) : (0, info.duration)   // a stale trim past the end: use the whole clip
    }

    static func uniqueURL(_ dir: URL, _ base: String, _ ext: String) -> URL {
        var url = dir.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base)_v\(n).\(ext)"); n += 1
        }
        return url
    }

    static func baseName(_ r: RenderRequest) -> String {
        var s = "\(r.item.stem)_\(r.preset.suffix)"
        if r.state.speed != 1 { s += "_\(Fmt.fps(r.state.speed))x" }
        return s
    }

    // MARK: - ffmpeg command

    /// Geometry and timing shared by the CPU and GPU paths.
    static func geometry(_ r: RenderRequest) -> (crop: PixelRect, out: (Int, Int), rate: (string: String, value: Double), inT: Double, outT: Double) {
        let (crop, out) = frameSizes(r.info, r.state, r.preset)
        let (inT, outT) = timeRange(r.info, r.state)
        return (crop, out, FrameRate.output(source: r.info.fps, speed: r.state.speed, cap: r.preset.fpsCap), inT, outT)
    }

    /// GPU path: frames arrive graded, cropped and scaled on stdin; ffmpeg only encodes.
    static func gpuPlan(_ r: RenderRequest, cube: BakedCube?) -> (GPURenderSpec, FFmpegPlan) {
        let g = geometry(r)
        let spec = GPURenderSpec(source: r.item.url, orientation: r.info.orientation, inPoint: g.inT, outPoint: g.outT,
                                 speed: r.state.speed, outRate: g.rate.value, crop: g.crop,
                                 outWidth: g.out.0, outHeight: g.out.1, cube: cube)
        var head = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-progress", "pipe:1", "-nostats",
                    "-f", "rawvideo", "-pix_fmt", "p010le", "-s", "\(g.out.0)x\(g.out.1)", "-framerate", g.rate.string,
                    "-color_range", "tv", "-colorspace", "bt709", "-i", "pipe:0"]
        head += seekArgs(g.inT, g.outT) + ["-i", r.item.url.path]
        let plan = encodePlan(r, head: head, chainHead: "[0:v]setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709", rgb: false, srcRange: "tv", audioInput: 1,
                              size: g.out, rate: g.rate.value, duration: (g.outT - g.inT) / r.state.speed)
        return (spec, plan)
    }

    /// Trims sit exactly on frame timestamps; start a hair early so rounding never drops the first frame.
    static func seekArgs(_ inT: Double, _ outT: Double) -> [String] {
        ["-ss", String(format: "%.6f", max(0, inT - 0.001)), "-to", String(format: "%.6f", max(0, outT - 0.001))]
    }

    /// The work of one video render, graded on the GPU or by ffmpeg on the CPU.
    static func work(_ r: RenderRequest, cube: BakedCube?, gpu: Bool, cubeDir: URL = AppPaths.exportLUTs) async -> ExportJob.Work {
        if gpu {
            let (spec, plan) = gpuPlan(r, cube: cube)
            return .gpu(spec, plan)
        }
        var cubeURL: URL?
        if let cube {
            let u = cubeDir.appendingPathComponent("\(UUID().uuidString).cube")
            let ok: Bool = await Task.detached { (try? cube.write(to: u, title: "ClipGrade export")) != nil }.value
            cubeURL = ok ? u : nil
        }
        return .ffmpeg(ffmpegPlan(r, cube: cubeURL))
    }

    static func ffmpegPlan(_ r: RenderRequest, cube: URL?) -> FFmpegPlan {
        let info = r.info, st = r.state
        let g = geometry(r)
        let crop = g.crop
        let full = crop == PixelRect(x: 0, y: 0, w: info.width, h: info.height)
        let (ow, oh) = g.out
        let needsScale = ow != crop.w || oh != crop.h
        let speed = st.speed
        let srcRange = info.fullRange ? "pc" : "tv"

        var chain: [String] = []
        if speed != 1 { chain.append("setpts=PTS/\(speed)") }
        chain.append("fps=\(g.rate.string)")
        if !full { chain.append("crop=\(crop.w):\(crop.h):\(crop.x):\(crop.y)") }
        let rgb: Bool
        if let cube {
            chain += gradeFilters(cube: cube, fullRange: info.fullRange, scaleTo: needsScale ? (ow, oh) : nil)
            rgb = true
        } else {
            if needsScale { chain.append("scale=w=\(ow):h=\(oh):flags=lanczos+accurate_rnd+full_chroma_int") }
            rgb = false
        }
        var head = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-progress", "pipe:1", "-nostats",
                    "-hwaccel", "videotoolbox"]
        if g.inT > 0 || g.outT < info.duration { head += seekArgs(g.inT, g.outT) }
        head += ["-i", r.item.url.path]
        return encodePlan(r, head: head, chainHead: "[0:v]" + chain.joined(separator: ","), rgb: rgb, srcRange: srcRange,
                          audioInput: 0, size: g.out, rate: g.rate.value, duration: max(0.05, (g.outT - g.inT) / speed))
    }

    /// Output side shared by both paths: split → per-output pixel format → encoder.
    static func encodePlan(_ r: RenderRequest, head: [String], chainHead: String, rgb: Bool, srcRange: String,
                           audioInput: Int, size: (Int, Int), rate: Double, duration: Double) -> FFmpegPlan {
        let p = r.preset, info = r.info, speed = r.state.speed
        let (ow, oh) = size
        var graph = chainHead
        let outs = p.outputs
        if outs.count > 1 {
            graph += ",split=\(outs.count)" + (0..<outs.count).map { "[s\($0)]" }.joined()
        } else {
            graph += "[s0]"
        }
        var outArgs: [String] = []
        var urls: [URL] = []
        let base = baseName(r)
        let pixelRate = Double(ow * oh) * rate
        for (i, o) in outs.enumerated() {
            let toYUV: (String) -> String = { fmt in
                rgb ? "scale=out_color_matrix=bt709:in_range=pc:out_range=tv,format=\(fmt)"
                    : (srcRange == "pc" ? "scale=in_range=pc:out_range=tv,format=\(fmt)" : "format=\(fmt)")
            }
            let toRGB = rgb ? "format=rgb24" : "scale=in_color_matrix=bt709:in_range=\(srcRange):out_range=pc,format=rgb24"
            var a: [String] = []
            var tail: String
            switch o {
            case .hevcVT(let bpp, let container):
                tail = toYUV("p010le")
                // The encoder is the bottleneck (decode + GPU grade run 3× faster). Speed priority makes it
                // 1.7× faster at the same bitrate and VMAF (M5 Max, Dec 2026); H.264 ignores the flag.
                a = ["-c:v", "hevc_videotoolbox"] + (r.hevcSpeed ? ["-prio_speed", "1"] : []) + ["-profile:v", "main10", "-b:v", "\(Int(bpp * pixelRate))", "-tag:v", "hvc1"]
                if container == "mp4" || container == "mov" { a += ["-movflags", "+faststart"] }
            case .h264VT(let bpp):
                tail = toYUV("yuv420p")
                a = ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-b:v", "\(Int(bpp * pixelRate))",
                     "-movflags", "+faststart"]
            case .proresVT(let profile):
                tail = toYUV("p210le")
                // Uses the ProRes hardware if there is any, else Apple's software encoder (the base M1 has none).
                a = ["-c:v", "prores_videotoolbox", "-allow_sw", "1", "-profile:v", profile]
            case .av1(let crf, let preset):
                tail = toYUV("yuv420p10le")
                a = ["-c:v", "libsvtav1", "-preset", "\(preset)", "-crf", "\(crf)", "-g", "300", "-svtav1-params", "tune=0"]
            case .x264(let crf):
                tail = toYUV("yuv420p")
                a = ["-c:v", "libx264", "-preset", "slow", "-crf", "\(crf)", "-profile:v", "high", "-tune", "film",
                     "-g", "300", "-movflags", "+faststart"]
            case .poster:
                tail = rgb ? "scale=out_color_matrix=bt470bg:out_range=pc,format=yuvj420p"
                           : "scale=in_color_matrix=bt709:in_range=\(srcRange):out_color_matrix=bt470bg:out_range=pc,format=yuvj420p"
                a = ["-frames:v", "1", "-update", "1", "-q:v", "3"]
            case .gif:
                tail = "\(toRGB),split[g\(i)a][g\(i)b];[g\(i)a]palettegen=stats_mode=diff[pal\(i)];[g\(i)b][pal\(i)]paletteuse=dither=sierra2_4a"
                a = ["-loop", "0"]
            }
            graph += ";[s\(i)]\(tail)[v\(i)]"
            outArgs += ["-map", "[v\(i)]"]
            if o.isVideo {
                if p.keepAudio && info.hasAudio {
                    outArgs += ["-map", "\(audioInput):a:0?"]
                    if speed != 1 { outArgs += ["-filter:a", atempo(speed)] }
                    switch o {
                    case .proresVT: outArgs += ["-c:a", "pcm_s16le"]
                    case .av1: outArgs += ["-c:a", "libopus", "-b:a", "128k"]
                    default: outArgs += ["-c:a", "aac", "-b:a", "192k"]
                    }
                } else {
                    outArgs += ["-an"]
                }
                outArgs += ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv",
                            "-map_metadata", "\(audioInput)"]
            } else {
                outArgs += ["-an"]
            }
            outArgs += a
            let url = uniqueURL(r.outputDir, base, o.ext)
            urls.append(url)
            outArgs.append(url.path)
        }
        return FFmpegPlan(args: head + ["-filter_complex", graph] + outArgs, outputs: urls, duration: duration)
    }

    static func atempo(_ speed: Double) -> String {
        var parts: [String] = []
        var s = speed
        while s > 2.0 { parts.append("atempo=2.0"); s /= 2 }
        while s < 0.5 { parts.append("atempo=0.5"); s /= 0.5 }
        parts.append("atempo=\(s)")
        return parts.joined(separator: ",")
    }

    // MARK: - Still images (Core Image, same cube)

    static func renderImage(_ r: RenderRequest, cube: BakedCube?) throws -> URL {
        let info = r.info
        let (crop, (ow, _)) = frameSizes(info, r.state, r.preset)
        let scale = Double(ow) / Double(crop.w)
        let decodeMax = Int((Double(max(info.width, info.height)) * min(scale, 1)).rounded())
        guard let src = CGImageSourceCreateWithURL(r.item.url as CFURL, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(decodeMax, 16),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let k = Double(cg.width) / Double(info.width)
        var img = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
        let H = Double(cg.height)
        let rect = CGRect(x: Double(crop.x) * k, y: H - Double(crop.y + crop.h) * k,
                          width: Double(crop.w) * k, height: Double(crop.h) * k).integral
        img = img.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        img = CIEnv.applyCube(img, cube)
        guard let out = CIEnv.cgImage(img, colorSpace: cg.colorSpace ?? CIEnv.sRGB) else { throw CocoaError(.fileWriteUnknown) }
        let url = uniqueURL(r.outputDir, baseName(r), "jpg")
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dst, out, [kCGImageDestinationLossyCompressionQuality: r.preset.jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }
}
