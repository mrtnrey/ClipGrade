import AVFoundation
import CoreImage
import Foundation
import Metal

/// Orientation, crop and trim checks.
extension SelfTest {
    // MARK: Pure geometry and time

    static func cropMath() -> Int32 {
        var failures = 0, checks = 0
        func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
            checks += 1
            if !ok { failures += 1; if failures <= 20 { print("  FAIL \(what())") } }
        }
        var rng = SystemRandomNumberGenerator()
        func rnd(_ r: ClosedRange<Double>) -> CGFloat { CGFloat(Double.random(in: r, using: &rng)) }
        let eps: CGFloat = 1e-6
        for (W, H) in [(3840, 2160), (1080, 1920), (1279, 719), (640, 360)] {
            let frame = CGSize(width: W, height: H), bounds = CGRect(origin: .zero, size: frame)
            for _ in 0..<20_000 {
                let locked = Bool.random() ? CropAspect.allCases.randomElement()!.lockedRatio(width: W, height: H) : nil
                var start = CGRect(x: 0, y: 0, width: rnd(160...Double(W)), height: rnd(160...Double(H)))
                if let locked { start = CropMath.fit(start, ratio: locked, in: frame) }
                start.origin = CGPoint(x: rnd(0...Double(frame.width - start.width)), y: rnd(0...Double(frame.height - start.height)))
                let d = CGSize(width: rnd(-5000...5000), height: rnd(-5000...5000))
                let m = CropMath.move(start, by: d, in: frame)
                expect(bounds.insetBy(dx: -eps, dy: -eps).contains(m) && abs(m.width - start.width) < eps, "move \(start) by \(d) → \(m)")
                let h = CropHandle.allCases.randomElement()!
                let r = CropMath.resize(start, h, by: d, ratio: locked, in: frame)
                expect(bounds.insetBy(dx: -eps, dy: -eps).contains(r), "resize \(h) leaves the frame: \(start) by \(d) ratio \(String(describing: locked)) → \(r)")
                expect(min(r.width, r.height) >= min(CropMath.minSide, start.width, start.height) - eps || (locked != nil && min(r.width, r.height) > 60),
                       "resize \(h) too small: \(r)")
                if let locked { expect(abs(r.width / r.height / CGFloat(locked) - 1) < 1e-6, "ratio lost: \(r) want \(locked)") }
                if h.dx < 0 { expect(abs(r.maxX - start.maxX) < eps, "\(h) moved the right edge") }
                if h.dx > 0 { expect(abs(r.minX - start.minX) < eps, "\(h) moved the left edge") }
                if h.dy < 0 { expect(abs(r.maxY - start.maxY) < eps, "\(h) moved the bottom edge") }
                if h.dy > 0 { expect(abs(r.minY - start.minY) < eps, "\(h) moved the top edge") }
                let zero = CropMath.resize(start, h, by: .zero, ratio: locked, in: frame)
                expect(abs(zero.width - start.width) < 1e-3 && abs(zero.minX - start.minX) < 1e-3 && abs(zero.minY - start.minY) < 1e-3, "zero drag changed \(start) → \(zero)")

                let box = CropBox(r, width: W, height: H), px = box.pixels(width: W, height: H)
                expect(px.w > 0 && px.h > 0 && px.x >= 0 && px.y >= 0 && px.x + px.w <= W && px.y + px.h <= H, "pixels outside frame \(px)")
                let full = px == PixelRect(x: 0, y: 0, w: W, h: H)
                expect(full || (px.x % 2 == 0 && px.y % 2 == 0 && px.w % 2 == 0 && px.h % 2 == 0), "odd pixels \(px)")
                expect(full || (abs(CGFloat(px.w) - r.width) <= 2 && abs(CGFloat(px.x) - r.minX) <= 3), "pixels far from \(r): \(px)")
                expect(CropBox(px.cg, width: W, height: H).pixels(width: W, height: H) == px, "round trip \(px)")
                let framing = Framing(aspect: .free, position: Double(rnd(0...1)), box: box)
                for forced in [CropAspect.r32x9, .r9x16, .r1x1] {
                    let w = framing.cropRect(width: W, height: H, forced: forced)
                    expect(w.x >= px.x && w.y >= px.y && w.x + w.w <= px.x + px.w && w.y + w.h <= px.y + px.h && w.w % 2 == 0 && w.h % 2 == 0,
                           "\(forced) window \(w) outside crop \(px)")
                }
            }
        }

        // Timecode ⇄ seconds, every frame of ten minutes.
        for fps in [23.976, 25, 29.97003, 30, 50, 59.94006, 60] {
            let clock = FrameClock(fps: fps)
            for n in stride(from: 0, to: Int(fps * 600), by: 1) {
                let t = clock.time(n), s = Fmt.timecode(t, fps: fps)
                let back = Fmt.parseTime(s, fps: fps) ?? -1
                expect(clock.index(at: t) == n && abs(back - t) < 1e-6 && abs(clock.nearest(t) - t) < 1e-9, "fps \(fps) frame \(n): \(s) → \(back), want \(t)")
            }
        }
        expect(Fmt.timecode(FrameClock(fps: 29.97003).time(262), fps: 29.97003) == "00:00:08:22", "08:22")
        for (s, v) in [("8.74", 8.74), ("8,5s", 8.5), ("1:02.5", 62.5), ("1:00:01", 3601), ("abc", -1), ("", -1), ("1::2", -1), ("-4", -1), ("nan", -1)] {
            expect(abs((Fmt.parseTime(s, fps: 30) ?? -1) - v) < 1e-9, "parse \(s)")
        }

        // Sidecars written by 1.0 keep their meaning.
        func framing(_ json: String) -> Framing { (try? JSONDecoder().decode(ClipState.self, from: Data("{\"framing\":\(json)}".utf8)))?.framing ?? Framing(aspect: .r32x9) }
        expect(!framing(#"{"aspect":"Original","position":0.5}"#).isCropped(width: 3840, height: 2160), "1.0 no-crop")
        expect(framing(#"{"aspect":"1:1","position":0}"#).userCrop(width: 3840, height: 2160) == PixelRect(x: 0, y: 0, w: 2160, h: 2160), "1.0 square")
        let saved = Framing(aspect: .original, position: 0.2, box: CropBox(CGRect(x: 100, y: 50, width: 1920, height: 1080), width: 3840, height: 2160))
        let back = (try? JSONEncoder().encode(saved)).flatMap { try? JSONDecoder().decode(Framing.self, from: $0) }
        expect(back == saved, "framing round trip")
        print("\(checks) checks, \(failures) failures → \(failures == 0 ? "CROP MATH OK" : "CROP MATH FAILED")")
        return failures == 0 ? 0 : 1
    }

    // MARK: Orientation

    /// Mean brightness on a coarse grid, first row = top of the picture.
    static func grid(_ cg: CGImage, _ n: Int = 24) -> [Double] {
        var px = [UInt8](repeating: 0, count: n * n)
        px.withUnsafeMutableBytes { p in
            let c = CGContext(data: p.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            c.interpolationQuality = .high
            c.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        return px.map(Double.init)
    }

    static func difference(_ a: [Double], _ b: [Double]) -> Double {
        // Compare structure, not tone: the reference is colour-managed, the preview is not.
        func norm(_ v: [Double]) -> [Double] {
            let m = v.reduce(0, +) / Double(v.count), s = max((v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot(), 1e-6)
            return v.map { ($0 - m) / s }
        }
        return zip(norm(a), norm(b)).map { abs($0 - $1) }.reduce(0, +) / Double(a.count)
    }

    /// The preview (as it lands in the display texture) and the GPU export must match what
    /// AVFoundation's own image generator shows for the clip, whatever its rotation flag says.
    static func orientation(video: URL, outDir: URL) async -> Int32 {
        let info = await MediaInfoLoader.loadVideo(video)
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        guard let truth = try? await gen.image(at: .zero).image, let pb = await readFrame(video, index: 0) else { print("cannot decode"); return 1 }
        let n = 24, want = grid(truth)
        func judge(_ label: String, _ cg: CGImage) -> Bool {
            let g = grid(cg)
            let variants: [(String, [Double])] = [
                ("upright", g),
                ("flipped vertically", (0..<n * n).map { g[(n - 1 - $0 / n) * n + $0 % n] }),
                ("mirrored", (0..<n * n).map { g[($0 / n) * n + n - 1 - $0 % n] }),
                ("rotated 180°", g.reversed()),
                ("transposed", (0..<n * n).map { g[($0 % n) * n + $0 / n] }),
            ].map { ($0.0, $0.1) }
            let best = variants.min { difference($0.1, want) < difference($1.1, want) }!
            let d = difference(g, want)
            let aspectOK = abs(Double(cg.width) / Double(cg.height) - Double(truth.width) / Double(truth.height)) < 0.02
            let ok = best.0 == "upright" && d < 0.12 && aspectOK
            print(String(format: "  %@ %@ (difference %.3f, best match: %@, %d×%d)", ok ? "ok  " : "FAIL", label, d, best.0, cg.width, cg.height))
            return ok
        }
        print("\(video.lastPathComponent): \(info.width)×\(info.height), orientation flag \(info.orientation.rawValue)")
        var ok = info.width == truth.width && info.height == truth.height

        // Same calls as PreviewRenderer.drawFrame.
        var img = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
        if info.orientation != .up { img = img.oriented(info.orientation) }
        let size = CGSize(width: info.width / 2, height: info.height / 2)
        for mode in CompareMode.allCases {
            let canvas = PreviewRenderer.compose(img, size: size, cube: nil, compare: mode, split: 0.5, crop: nil, inset: 0)
            guard let shot = PreviewRenderer.screenshot(canvas, size: size, colorSpace: CIEnv.rec709) else { return 1 }
            ok = judge("preview \(mode.rawValue)", shot) && ok
        }
        // Cropped preview: must equal the same region of the reference.
        let crop = CGRect(x: 0.1, y: 0.05, width: 0.5, height: 0.4)
        let cs = CGSize(width: (size.width * 0.5).rounded(), height: (size.height * 0.4).rounded())
        let canvas = PreviewRenderer.compose(img, size: cs, cube: nil, compare: .graded, split: 0.5, crop: crop, inset: 0)
        let px = CGRect(x: crop.minX * Double(truth.width), y: crop.minY * Double(truth.height),
                        width: crop.width * Double(truth.width), height: crop.height * Double(truth.height)).integral
        if let shot = PreviewRenderer.screenshot(canvas, size: cs, colorSpace: CIEnv.rec709), let part = truth.cropping(to: px) {
            let d = difference(grid(shot), grid(part))
            print(String(format: "  %@ preview cropped (difference %.3f)", d < 0.15 ? "ok  " : "FAIL", d))
            ok = ok && d < 0.15
        } else { ok = false }

        // GPU and CPU export of the first frames.
        let item = MediaItem(url: video, kind: .video, fileSize: 0, modified: Date(), created: Date())
        var st = ClipState(); st.outPoint = 0.2
        let req = RenderRequest(item: item, info: info, state: st, preset: .master, outputDir: outDir)
        let (spec, plan) = ExportEngine.gpuPlan(req, cube: nil)
        let done = runGPU(spec, args: plan.args).ok
        let cpu = ExportEngine.ffmpegPlan(RenderRequest(item: item, info: info, state: st, preset: .master, outputDir: outDir), cube: nil)
        let done2 = ffmpeg(cpu.args) != nil
        for (label, good, url) in [("export GPU", done, plan.outputs[0]), ("export CPU", done2, cpu.outputs[0])] {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url)); g.appliesPreferredTrackTransform = true
            guard good, let cg = try? await g.image(at: .zero).image else { print("  FAIL \(label): no output"); ok = false; continue }
            ok = judge(label, cg) && ok
            try? FileManager.default.removeItem(at: url)
        }
        print(ok ? "ORIENTATION OK" : "ORIENTATION FAILED")
        return ok ? 0 : 1
    }

    // MARK: Crop + trim, frame and pixel exact

    /// Renders trimmed crops on both engines and compares the first and last output frame
    /// with ffmpeg's own crop of the expected source frames and their neighbours.
    static func cropExport(video: URL, outDir: URL) async -> Int32 {
        let info = await MediaInfoLoader.loadVideo(video)
        let item = MediaItem(url: video, kind: .video, fileSize: 0, modified: Date(), created: Date())
        let clock = FrameClock(fps: info.fps)
        let W = info.width, H = info.height
        let cases: [(String, PixelRect, Int, Int)] = [   // crop, first frame, one past the last frame
            ("corner", PixelRect(x: 0, y: 0, w: W / 4 * 2, h: H / 4 * 2), 0, 12),
            ("offset", PixelRect(x: W / 3 / 2 * 2, y: H / 5 / 2 * 2, w: W / 5 * 2, h: H / 4 * 2), 31, 47),
            ("smallest", PixelRect(x: W / 2 / 2 * 2, y: H / 2 / 2 * 2, w: 160, h: 160), 17, 29),
            ("bottom-right", PixelRect(x: W - W / 4 * 2, y: H - H / 6 * 2, w: W / 4 * 2, h: H / 6 * 2), 40, 60),
        ]
        // `until` stops decoding after the frames that matter; frame numbers still count from the start.
        func gray(_ url: URL, _ vf: String, _ count: Int, until: Double = 1e6) -> [[UInt8]]? {
            guard let d = ffmpeg(["-v", "error", "-t", String(format: "%.4f", until), "-i", url.path, "-an", "-vf", vf + ",scale=out_range=pc,format=gray", "-fps_mode", "passthrough", "-f", "rawvideo", "pipe:1"]),
                  count > 0, d.count % count == 0 else { return nil }
            return stride(from: 0, to: d.count, by: count).map { [UInt8](d[$0..<$0 + count]) }
        }
        func mae(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }
        var ok = true
        for (name, crop, first, end) in cases {
            var st = ClipState()
            st.framing.box = CropBox(crop.cg, width: W, height: H)
            st.inPoint = first == 0 ? nil : clock.time(first)
            st.outPoint = clock.time(end)
            let size = crop.w * crop.h, lo = max(first - 2, 0)
            guard let ref = gray(video, "select=between(n\\,\(lo)\\,\(end + 1)),crop=\(crop.w):\(crop.h):\(crop.x):\(crop.y)", size,
                                 until: clock.time(end + 3)), ref.count == end + 2 - lo else { print("no reference"); return 1 }
            for engine in ["GPU", "CPU"] {
                let req = RenderRequest(item: item, info: info, state: st, preset: .master, outputDir: outDir)
                let url: URL
                if engine == "GPU" {
                    let (spec, plan) = ExportEngine.gpuPlan(req, cube: nil)
                    guard runGPU(spec, args: plan.args).ok else { print("  FAIL \(name) \(engine): render failed"); ok = false; continue }
                    url = plan.outputs[0]
                } else {
                    let plan = ExportEngine.ffmpegPlan(req, cube: nil)
                    guard ffmpeg(plan.args) != nil else { print("  FAIL \(name) \(engine): render failed"); ok = false; continue }
                    url = plan.outputs[0]
                }
                let made = await MediaInfoLoader.loadVideo(url)
                guard let frames = gray(url, "null", size), !frames.isEmpty else { print("  FAIL \(name) \(engine): unreadable, \(made.width)×\(made.height)"); ok = false; continue }
                // Best matching source frame. Where the picture barely changes between frames, a
                // neighbour can win on encoder noise alone; that only counts as the wanted frame if the
                // two *source* frames differ by less than that noise.
                func match(_ f: [UInt8], want: Int) -> (text: String, ok: Bool, delta: Double) {
                    let s = ref.enumerated().map { ($0.offset + lo, mae($0.element, f)) }
                    let best = s.min { $0.1 < $1.1 }!, wanted = s.first { $0.0 == want }!.1
                    if best.0 == want { return ("\(want)", true, wanted) }
                    let apart = mae(ref[best.0 - lo], ref[want - lo])
                    let tie = apart <= wanted && wanted - best.1 < 0.1
                    return (String(format: "%d (%@: source frames %d and %d differ by only %.2f, noise %.2f)", want, tie ? "tie" : "MISMATCH", best.0, want, apart, wanted), tie, wanted)
                }
                let a = match(frames.first!, want: first), b = match(frames.last!, want: end - 1)
                let good = frames.count == end - first && a.ok && b.ok && max(a.delta, b.delta) < 4 && made.width == crop.w && made.height == crop.h
                ok = ok && good
                print(String(format: "  %@ %@ %@: %d×%d, %d frames (want %d), first = source %@ Δ %.2f, last = %@ Δ %.2f, audio %@",
                             good ? "ok  " : "FAIL", name, engine, made.width, made.height, frames.count, end - first, a.text, a.delta, b.text, b.delta,
                             made.hasAudio ? String(format: "yes, %.3fs", made.duration) : "none"))
                try? FileManager.default.removeItem(at: url)
            }
        }
        print(ok ? "CROP EXPORT OK" : "CROP EXPORT FAILED")
        return ok ? 0 : 1
    }
}
