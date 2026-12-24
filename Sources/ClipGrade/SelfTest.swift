import AVFoundation
import CoreImage
import Foundation
import simd

/// `ClipGrade --selftest crop-math`
/// `ClipGrade --selftest luts`
/// `ClipGrade --selftest finetune`
/// `ClipGrade --selftest names`
/// `ClipGrade --selftest dcinelike`
/// `ClipGrade --selftest orientation|crop-export|parity|gpu|export|export-gpu <video> <lutDir> <outDir>`
enum SelfTest {
    /// Every built-in LUT loads, has a note, stays in 0...1, and never gets darker as grey gets lighter.
    static func builtInLUTs() -> Int32 {
        LUTLibrary.shared.reload(folderDirs: [])
        let built = LUTLibrary.shared.entries.filter { $0.source == "Built-in" }
        var failed = built.isEmpty
        for e in built {
            guard let l = LUTLibrary.shared.lut(named: e.name) else { print("FAIL \(e.name): does not load"); failed = true; continue }
            let y = (0...256).map { simd_dot(l.sample(SIMD3(repeating: Float($0) / 256)), GradeOps.luma) }
            let rising = zip(y, y.dropFirst()).allSatisfy { $1 >= $0 - 0.001 }
            let inRange = l.values.allSatisfy { $0.min() >= 0 && $0.max() <= 1 }
            let ok = rising && inRange && e.note != nil && y[256] - y[0] > 0.8
            if !ok { failed = true }
            print("\(ok ? "ok  " : "FAIL") \(e.name): \(l.size)³, black \(y[0]), white \(y[256]) · \(e.note ?? "no note")")
        }
        print(failed ? "FAILED" : "\(built.count) built-in LUTs ok")
        return failed ? 1 : 0
    }

    /// Which files get the D-Cinelike label and its default LUT.
    static func dCinelike() -> Int32 {
        let sdr = "ITU_R_709_2", hlg = "ITU_R_2100_HLG"
        let cases: [(path: String, bits: Int, transfer: String, want: Bool)] = [
            ("/f/DJI_0193.MP4", 10, sdr, true), ("/f/dji_0193.mov", 10, sdr, true),
            ("/f/DJI_20260601120000_0001_D.MP4", 10, sdr, true), ("/f/DJI_0193_beach.MP4", 10, sdr, true),
            ("/f/DJI_0193.MP4", 8, sdr, false), ("/f/DJI_0193.MP4", 10, hlg, false),
            ("/f/DJI_0193.JPG", 10, sdr, false), ("/f/C0001.MP4", 10, sdr, false),
            ("/f/graded/DJI_0193_Look_GoldenHour.mov", 10, sdr, false), ("/f/exports/DJI_0193.mp4", 10, sdr, false),
        ] + ExportPreset.all.flatMap { p in
            ["", "_2x", "_0.5x", "_v2", "_2x_v13"].map { ("/custom/DJI_0193_\(p.suffix)\($0).mov", 10, sdr, false) }
        }
        var failures = 0
        for c in cases {
            var info = MediaInfo()
            info.bitDepth = c.bits; info.transfer = c.transfer
            if info.isDCinelike(URL(fileURLWithPath: c.path)) != c.want { failures += 1; print("FAIL \(c.path) \(c.bits)-bit \(c.transfer): expected \(c.want)") }
        }
        print(failures == 0 ? "\(cases.count) files, D-CINELIKE OK" : "D-CINELIKE FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    /// Two renders never share a file, also when one of them fails or is cancelled.
    @MainActor
    static func outputNames() async -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ what: String) { print("\(ok ? "ok  " : "FAIL") \(what)"); if !ok { failures += 1 } }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ClipGrade-names-\(UUID().uuidString)", isDirectory: true)
        let link = dir.appendingPathComponent("link"), real = dir.appendingPathComponent("real", isDirectory: true)
        try? fm.createDirectory(at: real, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? fm.removeItem(at: dir) }

        let n = OutputNames()
        let first = n.reserve(real, "A_graded", "mov")
        check(first.lastPathComponent == "A_graded.mov", "the first render gets the plain name")
        check(n.reserve(real, "A_graded", "mov").lastPathComponent == "A_graded_v2.mov", "a waiting render keeps its name")
        check(n.reserve(real, "a_GRADED", "mov").lastPathComponent == "a_GRADED_v3.mov", "upper and lower case count as the same name")
        check(n.reserve(link, "A_graded", "mov").lastPathComponent == "A_graded_v4.mov", "the same folder through a symlink")
        check(n.reserve(real, "A_graded", "jpg").lastPathComponent == "A_graded.jpg", "another file type is another name")
        n.release([first])
        check(n.reserve(real, "A_graded", "mov") == first, "a released name is free again")
        fm.createFile(atPath: real.appendingPathComponent("B.mov").path, contents: Data())
        check(n.reserve(real, "B", "mov").lastPathComponent == "B_v2.mov", "a file on disk keeps its name")
        let many = await withTaskGroup(of: URL.self) { g in
            for _ in 0..<200 { g.addTask { n.reserve(real, "C", "mov") } }
            return await g.reduce(into: Set<URL>()) { $0.insert($1) }
        }
        check(many.count == 200, "200 renders at the same moment get 200 names")

        // A finished render must survive a second one of the same clip that fails, and one that is cancelled.
        let q = JobQueue(parallel: 1)
        func job(_ input: String) -> ExportJob {
            let u = q.names.reserve(real, "D_graded", "mov")
            let args = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-f", "lavfi", "-i", input, "-t", "1", "-c:v", "mjpeg", "-pix_fmt", "yuvj420p", u.path]
            return ExportJob(title: "test", presetName: "", work: .ffmpeg(FFmpegPlan(args: args, outputs: [u], duration: 1)))
        }
        let good = job("testsrc2=s=320x180:r=30"), bad = job("nosuchsource"), slow = job("testsrc2=s=320x180:r=30,realtime"), waiting = job("testsrc2=s=320x180:r=30")
        let all = [good, bad, slow, waiting]
        all.forEach(q.add)
        q.cancel(waiting)
        for _ in 0..<400 where slow.state == .queued { try? await Task.sleep(for: .milliseconds(25)) }
        q.cancel(slow)
        for _ in 0..<400 where slow.finishedAt == nil { try? await Task.sleep(for: .milliseconds(25)) }
        check(Set(all.flatMap(\.outputs)).count == 4, "four jobs of one clip, four files")
        check(good.state == .done && fm.fileExists(atPath: good.outputs[0].path), "the finished render is still there")
        if case .failed = bad.state { check(true, "the second render failed, as intended") } else { check(false, "the second render should fail") }
        check(slow.state == .cancelled && waiting.state == .cancelled, "the others were cancelled")
        check([bad, slow, waiting].allSatisfy { !fm.fileExists(atPath: $0.outputs[0].path) }, "they left no files")
        check(q.names.reserve(real, "D_graded", "mov").lastPathComponent == "D_graded_v2.mov", "their names are free again")
        print(failures == 0 ? "NAMES OK" : "NAMES FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    /// The choices, stopping halfway, and a real measurement. Changes no settings.
    @MainActor
    static func finetune() async -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ what: String) { print("\(ok ? "ok  " : "FAIL") \(what)"); if !ok { failures += 1 } }
        let before = RenderTuning.current, tmp = FileManager.default.temporaryDirectory
        func leftovers() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []).filter { $0.hasPrefix(FineTuner.dirPrefix) }
        }

        check(RenderTuning.pickParallel([1: 6.9, 2: 8.0, 3: 7.7, 4: 6.8]) == 2, "M5 Max speeds keep 2 renders")
        check(RenderTuning.pickParallel([1: 3.0, 2: 3.1, 3: 3.1]) == 2, "a tie keeps the default")
        check(RenderTuning.pickParallel([1: 3.0, 2: 2.5]) == 1, "one render when two are slower")
        check(RenderTuning.pickParallel([1: 5, 2: 9, 3: 12, 4: 12.3]) == 3, "the smallest number within the margin")
        check(RenderTuning.pickParallel([1: 5]) == 1 && RenderTuning.pickParallel([:]) == 2, "missing measurements")
        check(RenderTuning.pickOn(on: 7, off: 7.2) && RenderTuning.pickOn(on: 7, off: nil) && RenderTuning.pickOn(on: nil, off: nil), "on stays on")
        check(!RenderTuning.pickOn(on: 5, off: 7) && !RenderTuning.pickOn(on: nil, off: 1), "off when clearly faster or the only one that works")

        let stopped = FineTuner()
        stopped.start { _ in check(false, "a stopped finetune must not apply settings") }
        for _ in 0..<400 where stopped.progress < 0.3 { try? await Task.sleep(for: .milliseconds(25)) }
        let was = stopped.step
        stopped.cancel()
        check(leftovers().isEmpty, "stopping during “\(was)” leaves no files")
        try? await Task.sleep(for: .milliseconds(300))
        check(!stopped.isRunning && stopped.message != nil && stopped.report == TuneReport.load(), "stopped: \(stopped.message ?? "-")")

        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (t, report) = try await FineTuner().measure()
            print("\(report.mac): parallel \(t.parallel), GPU \(t.gpu), fast HEVC \(t.hevcSpeed) (\(String(format: "%.0f s", CFAbsoluteTimeGetCurrent() - t0)))")
            for l in report.lines { print("     \(l.title): \(l.value)  [\(l.detail)]") }
            check((1...4).contains(t.parallel) && report.lines.count == 4, "a complete report")
        } catch { check(false, "measuring: \(error.localizedDescription)") }
        check(leftovers().isEmpty, "no test files left behind")
        check(RenderTuning.current == before, "settings unchanged")
        print(failures == 0 ? "FINETUNE OK" : "FINETUNE FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    static func run(_ args: [String]) async -> Int32 {
        if args.first == "crop-math" { return cropMath() }
        if args.first == "luts" { return builtInLUTs() }
        if args.first == "finetune" { return await finetune() }
        if args.first == "dcinelike" { return dCinelike() }
        if args.first == "names" { return await outputNames() }
        guard args.count >= 4 else {
            print("usage: --selftest crop-math | luts | finetune | names | dcinelike | orientation|crop-export|parity|gpu|export|export-gpu <video> <lutDir> <outDir>")
            return 2
        }
        let video = URL(fileURLWithPath: args[1])
        LUTLibrary.shared.reload(folderDirs: [URL(fileURLWithPath: args[2])])
        let outDir = URL(fileURLWithPath: args[3])
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        switch args[0] {
        case "orientation": return await orientation(video: video, outDir: outDir)
        case "crop-export": return await cropExport(video: video, outDir: outDir)
        case "parity": return await parity(video: video, outDir: outDir)
        case "export": return await exportAll(video: video, outDir: outDir, gpu: false)
        case "export-gpu": return await exportAll(video: video, outDir: outDir, gpu: true)
        case "bake": return bakeBench()
        case "gpu": return await gpu(video: video, outDir: outDir)
        case "gpu-concurrent":
            let n = Int(ProcessInfo.processInfo.environment["N"] ?? "2") ?? 2
            let vals = try? video.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let item = MediaItem(url: video, kind: .video, fileSize: Int64(vals?.fileSize ?? 0), modified: vals?.contentModificationDate ?? Date(), created: Date())
            let info = await MediaInfoLoader.load(item)
            var st = ClipState(grade: Grade(lutName: "DCinelike_to_Rec709"))
            // N parallel renders of PRESET over SECONDS of the clip.
            let env = ProcessInfo.processInfo.environment
            let seconds = min(env["SECONDS_"].flatMap(Double.init) ?? 20, info.duration)
            st.outPoint = seconds
            let req = RenderRequest(item: item, info: info, state: st, preset: ExportPreset.find(env["PRESET"] ?? "master"), outputDir: outDir)
            let cube = CubeCache.shared.cube(for: st.grade)
            let t0 = CFAbsoluteTimeGetCurrent()
            let group = DispatchGroup()
            for i in 0..<n {
                group.enter()
                Thread.detachNewThread {
                    let (spec, plan) = ExportEngine.gpuPlan(req, cube: cube)
                    let r = runGPU(spec, args: plan.args)
                    print("job \(i): ok=\(r.ok) frames=\(r.frames)/\(spec.expectedFrames)")
                    group.leave()
                }
            }
            group.wait()
            let dt = CFAbsoluteTimeGetCurrent() - t0
            print(String(format: "%@: %d × %.0f s in %.1f s = %.1f× realtime", req.preset.name, n, seconds, dt, Double(n) * seconds / dt))
            return 0
        case "gpu-full":
            let vals = try? video.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let item = MediaItem(url: video, kind: .video, fileSize: Int64(vals?.fileSize ?? 0), modified: vals?.contentModificationDate ?? Date(), created: Date())
            let info = await MediaInfoLoader.load(item)
            let st = ClipState(grade: Grade(lutName: "DCinelike_to_Rec709"))
            let req = RenderRequest(item: item, info: info, state: st, preset: .master, outputDir: outDir)
            let (spec, plan) = ExportEngine.gpuPlan(req, cube: CubeCache.shared.cube(for: st.grade))
            let t0 = CFAbsoluteTimeGetCurrent()
            let r = runGPU(spec, args: plan.args)
            print("full clip: ok=\(r.ok) frames=\(r.frames)/\(spec.expectedFrames) \(String(format: "%.1fs", CFAbsoluteTimeGetCurrent() - t0))")
            return r.ok ? 0 : 1
        default: print("unknown test"); return 2
        }
    }

    static var fullGrade: Grade {
        var g = Grade(lutName: "Look_GoldenHour")
        g.exposure = 0.3; g.contrast = 0.25; g.highlights = -0.4; g.shadows = 0.3; g.whites = 0.1; g.blacks = -0.2
        g.temperature = 0.2; g.tint = -0.1; g.vibrance = 0.3; g.saturation = 0.1
        return g
    }

    static func bakeBench() -> Int32 {
        _ = CubeCache.shared.cube(for: fullGrade)  // warm LUT load
        var g = fullGrade
        let t0 = CFAbsoluteTimeGetCurrent()
        for i in 0..<20 { g.exposure = Double(i) * 0.01; _ = GradeBaker.bakeRGBA(grade: g, lut: LUTLibrary.shared.lut(named: g.lutName)) }
        print(String(format: "bake 64³: %.2f ms avg", (CFAbsoluteTimeGetCurrent() - t0) / 20 * 1000))
        return 0
    }

    // MARK: Preview vs export parity

    static func parity(video: URL, outDir: URL) async -> Int32 {
        let frameIndex = 150
        guard let pb = await readFrame(video, index: frameIndex) else { print("could not decode frame"); return 1 }
        let src = CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
        let w = Int(src.extent.width), h = Int(src.extent.height)
        let cases: [(String, Grade)] = [
            ("identity", Grade()),
            ("dcinelike", Grade(lutName: "DCinelike_to_Rec709")),
            ("full-grade", fullGrade),
        ]
        var worst = 0.0
        for (name, grade) in cases {
            let cube = CubeCache.shared.cube(for: grade)
            let img = CIEnv.applyCube(src, cube)
            var preview = [Float](repeating: 0, count: w * h * 4)
            preview.withUnsafeMutableBytes { p in
                CIEnv.context.render(img, toBitmap: p.baseAddress!, rowBytes: w * 16, bounds: src.extent, format: .RGBAf, colorSpace: nil)
            }
            var filters = ["select=eq(n\\,\(frameIndex))"]
            if let cube {
                let u = outDir.appendingPathComponent("\(name).cube")
                try? cube.write(to: u, title: name)
                filters += ExportEngine.gradeFilters(cube: u, fullRange: false, scaleTo: nil)
            } else {
                filters += ["scale=in_color_matrix=bt709:in_range=tv:out_range=pc", "format=gbrp16le"]
            }
            filters.append("format=rgb48le")
            guard let raw = ffmpeg(["-v", "error", "-i", video.path, "-vf", filters.joined(separator: ","),
                                    "-frames:v", "1", "-f", "rawvideo", "pipe:1"]), raw.count == w * h * 6 else {
                print("ffmpeg reference failed"); return 1
            }
            let ref: [UInt16] = raw.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            // CI may write bottom-up; measure both and keep the matching orientation.
            func stats(flipped: Bool) -> (mean: Double, p99: Double, max: Double) {
                var hist = [Int](repeating: 0, count: 256)
                var sum = 0.0, mx = 0.0, n = 0
                for y in stride(from: 0, to: h, by: 2) {
                    let py = flipped ? h - 1 - y : y
                    for x in stride(from: 0, to: w, by: 2) {
                        for c in 0..<3 {
                            let a = Double(preview[(py * w + x) * 4 + c]) * 255
                            let b = Double(ref[(y * w + x) * 3 + c]) / 65535 * 255
                            let d = abs(a - b)
                            sum += d; mx = max(mx, d); n += 1
                            hist[min(Int(d * 10), 255)] += 1
                        }
                    }
                }
                var acc = 0, p99 = 0.0
                for (i, c) in hist.enumerated() { acc += c; if Double(acc) >= Double(n) * 0.99 { p99 = Double(i) / 10; break } }
                return (sum / Double(n), p99, mx)
            }
            let a = stats(flipped: false), b = stats(flipped: true)
            let s = a.mean <= b.mean ? a : b
            worst = max(worst, s.p99)
            print(String(format: "%-11@ mean Δ %.3f  p99 Δ %.2f  max Δ %.2f  (8-bit levels%@)",
                         name as NSString, s.mean, s.p99, s.max, a.mean <= b.mean ? "" : ", CI rows flipped"))
            if let cg = CIEnv.cgImage(img.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)), colorSpace: CIEnv.rec709) {
                ThumbnailStore.writeJPEG(cg, to: outDir.appendingPathComponent("preview-\(name).jpg"), quality: 0.9)
            }
        }
        print(worst <= 2.0 ? "PARITY OK" : "PARITY MISMATCH")
        return worst <= 2.0 ? 0 : 1
    }

    static func readFrame(_ url: URL, index: Int) async -> CVPixelBuffer? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
        ])
        reader.add(out)
        reader.startReading()
        var i = 0
        while let sb = out.copyNextSampleBuffer() {
            if i == index { return CMSampleBufferGetImageBuffer(sb) }
            i += 1
        }
        return nil
    }

    static func ffmpeg(_ args: [String]) -> Data? {
        guard let exe = FFmpegLocator.find() else { return nil }
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.standardError
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    // MARK: Every preset on a short trim

    static func exportAll(video: URL, outDir: URL, gpu: Bool) async -> Int32 {
        let vals = try? video.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let item = MediaItem(url: video, kind: .video, fileSize: Int64(vals?.fileSize ?? 0),
                             modified: vals?.contentModificationDate ?? Date(), created: Date())
        let info = await MediaInfoLoader.load(item)
        print("source: \(info.width)x\(info.height) \(info.fps)fps \(info.codec) \(info.bitDepth)-bit \(info.colorDescription) dur \(info.duration)")
        var state = ClipState(grade: Grade(lutName: "DCinelike_to_Rec709"))
        state.inPoint = 4; state.outPoint = 8; state.speed = 2
        state.framing = Framing(aspect: .original, position: 0.05)
        if gpu { state.inPoint = 4; state.outPoint = 14 }
        // CROP=w:h:x:y renders a one-second crop with every preset (encoders have minimum sizes).
        if let c = ProcessInfo.processInfo.environment["CROP"]?.split(separator: ":").compactMap({ Int($0) }), c.count == 4 {
            state.framing = Framing(box: CropBox(CGRect(x: c[2], y: c[3], width: c[0], height: c[1]), width: info.width, height: info.height))
            state.inPoint = 4; state.outPoint = 6
        }
        let cube = CubeCache.shared.cube(for: state.grade)!
        let cubeURL = outDir.appendingPathComponent("export.cube")
        try? cube.write(to: cubeURL, title: "export")
        var failures = 0
        for preset in ExportPreset.all {
            let req = RenderRequest(item: item, info: info, state: state, preset: preset, outputDir: outDir)
            let t0 = CFAbsoluteTimeGetCurrent()
            let plan: FFmpegPlan
            let ok: Bool
            if gpu {
                let (spec, p) = ExportEngine.gpuPlan(req, cube: cube)
                plan = p
                ok = runGPU(spec, args: p.args).ok
            } else {
                plan = ExportEngine.ffmpegPlan(req, cube: cubeURL)
                ok = ffmpeg(plan.args) != nil
            }
            let dt = CFAbsoluteTimeGetCurrent() - t0
            var line = String(format: "%-22@ %@ %5.1fs ", preset.name as NSString, ok ? "ok  " : "FAIL", dt)
            for u in plan.outputs {
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                line += " \(u.lastPathComponent) (\(Fmt.bytes(Int64(size))))"
                if size == 0 { failures += 1 }
            }
            let want = ExportEngine.frameSizes(info, state, preset).out
            for u in plan.outputs where preset.outputs.contains(where: { $0.isVideo && $0.ext == u.pathExtension && $0.ext != "webm" }) {
                let made = await MediaInfoLoader.loadVideo(u)
                line += " \(made.width)×\(made.height)"
                if made.width != want.0 || made.height != want.1 { failures += 1; line += " WANT \(want)" }
            }
            if !ok { failures += 1; print("   args: \(plan.args.joined(separator: " "))") }
            print(line)
        }
        print(failures == 0 ? "PRESETS OK" : "PRESETS FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    // MARK: GPU path: throughput and parity with the CPU (lut3d) path

    static func runGPU(_ spec: GPURenderSpec, args: [String]) -> (ok: Bool, frames: Int) {
        guard let exe = FFmpegLocator.find() else { return (false, 0) }
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.standardError
        var env = ProcessInfo.processInfo.environment; env["SVT_LOG"] = "1"; p.environment = env
        guard (try? p.run()) != nil else { return (false, 0) }
        var frames = 0
        do {
            frames = try GPUPipeline(spec: spec, cancelled: { false }).run(to: input.fileHandleForWriting.fileDescriptor) { _ in }
        } catch {
            print("gpu error: \(error.localizedDescription)")
        }
        try? input.fileHandleForWriting.close()
        p.waitUntilExit()
        return (p.terminationStatus == 0, frames)
    }

    static func gpu(video: URL, outDir: URL) async -> Int32 {
        let vals = try? video.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let item = MediaItem(url: video, kind: .video, fileSize: Int64(vals?.fileSize ?? 0),
                             modified: vals?.contentModificationDate ?? Date(), created: Date())
        let info = await MediaInfoLoader.load(item)
        var st = ClipState(grade: Grade(lutName: "DCinelike_to_Rec709"))
        st.inPoint = 0; st.outPoint = 10
        let cube = CubeCache.shared.cube(for: st.grade)!
        let cubeURL = outDir.appendingPathComponent("gpu-test.cube")
        try? cube.write(to: cubeURL, title: "gpu-test")

        for preset in [ExportPreset.master, ExportPreset.find("light1080"), ExportPreset.find("banner")] {
            let req = RenderRequest(item: item, info: info, state: st, preset: preset, outputDir: outDir)
            var t0 = CFAbsoluteTimeGetCurrent()
            let cpuPlan = ExportEngine.ffmpegPlan(req, cube: cubeURL)
            let cpuOK = ffmpeg(cpuPlan.args) != nil
            let cpuT = CFAbsoluteTimeGetCurrent() - t0
            for u in cpuPlan.outputs { try? FileManager.default.removeItem(at: u) }
            t0 = CFAbsoluteTimeGetCurrent()
            let (spec, gpuPlan) = ExportEngine.gpuPlan(req, cube: cube)
            let (gpuOK, frames) = runGPU(spec, args: gpuPlan.args)
            let gpuT = CFAbsoluteTimeGetCurrent() - t0
            print(String(format: "%-22@ CPU %@ %5.2fs (%.1fx realtime) | GPU %@ %5.2fs (%.1fx realtime, %d frames)",
                         preset.name as NSString, cpuOK ? "ok" : "FAIL", cpuT, 10 / cpuT, gpuOK ? "ok" : "FAIL", gpuT, 10 / gpuT, frames))
        }

        // Parity on final 10-bit YUV (what the encoder receives).
        let (rn, rd) = FrameRate.rational(info.fps)
        let inT = 150 * Double(rd) / Double(rn) - 0.001   // just before frame 150: both paths start there
        var pst = st
        pst.inPoint = inT; pst.outPoint = inT + 0.25
        let req = RenderRequest(item: item, info: info, state: pst, preset: .master, outputDir: outDir)
        let (spec, _) = ExportEngine.gpuPlan(req, cube: cube)
        let g = ExportEngine.geometry(req)
        let w = g.out.0, h = g.out.1
        let gpuRaw = outDir.appendingPathComponent("gpu.p010"), cpuRaw = outDir.appendingPathComponent("cpu.p010")
        _ = runGPU(spec, args: ["-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "p010le", "-s", "\(w)x\(h)", "-framerate", g.rate.string,
                                "-i", "pipe:0", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "p010le", gpuRaw.path])
        let vf = (["fps=\(g.rate.string)"] + ExportEngine.gradeFilters(cube: cubeURL, fullRange: false, scaleTo: nil)
                  + ["scale=out_color_matrix=bt709:in_range=pc:out_range=tv", "format=p010le"]).joined(separator: ",")
        _ = ffmpeg(["-v", "error", "-y", "-ss", String(format: "%.4f", inT), "-i", video.path, "-vf", vf, "-frames:v", "1",
                    "-f", "rawvideo", "-pix_fmt", "p010le", cpuRaw.path])
        guard let a = try? Data(contentsOf: gpuRaw), let b = try? Data(contentsOf: cpuRaw), a.count == b.count, a.count == w * h * 3 else {
            print("parity: missing frames"); return 1
        }
        let A: [UInt16] = a.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        let B: [UInt16] = b.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        func cmp(_ range: Range<Int>, _ label: String) -> Double {
            var sum = 0.0, mx = 0.0
            var diffs = [Double](); diffs.reserveCapacity(range.count / 7 + 1)
            for i in stride(from: range.lowerBound, to: range.upperBound, by: 7) {
                let d = abs(Double(A[i] >> 6) - Double(B[i] >> 6)) / 4   // 10-bit → 8-bit levels
                sum += d; mx = max(mx, d); diffs.append(d)
            }
            diffs.sort()
            let p99 = diffs[Int(Double(diffs.count) * 0.99)]
            print(String(format: "parity %@: mean Δ %.3f  p99 Δ %.2f  max Δ %.2f (8-bit levels)", label, sum / Double(diffs.count), p99, mx))
            return p99
        }
        let yP = cmp(0..<(w * h), "Y ")
        let cP = cmp((w * h)..<(w * h * 3 / 2), "UV")
        let ok = yP <= 2 && cP <= 2
        print(ok ? "GPU PARITY OK" : "GPU PARITY MISMATCH")
        return ok ? 0 : 1
    }
}
