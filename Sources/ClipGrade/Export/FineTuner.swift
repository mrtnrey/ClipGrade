import Foundation
import Observation

/// Render settings whose best value depends on the Mac. They only affect speed: size, bitrate and
/// look of a render stay the same. The defaults were measured on an M5 Max.
struct RenderTuning: Equatable, Sendable {
    var parallel = 2
    var gpu = true
    var hevcSpeed = true

    static let parallelKey = "maxConcurrentJobs", gpuKey = "gpuEngine", hevcSpeedKey = "hevcSpeedPriority"

    static var current: RenderTuning {
        let d = UserDefaults.standard, standard = RenderTuning()
        return RenderTuning(parallel: d.object(forKey: parallelKey) as? Int ?? standard.parallel,
                            gpu: d.object(forKey: gpuKey) as? Bool ?? standard.gpu,
                            hevcSpeed: d.object(forKey: hevcSpeedKey) as? Bool ?? standard.hevcSpeed)
    }

    func save() {
        let d = UserDefaults.standard
        d.set(parallel, forKey: Self.parallelKey)
        d.set(gpu, forKey: Self.gpuKey)
        d.set(hevcSpeed, forKey: Self.hevcSpeedKey)
    }

    // MARK: Choosing from measured speeds

    /// A setting leaves its default only for a win larger than this, so measuring noise changes nothing.
    static let margin = 1.05

    /// `speeds` maps a number of parallel renders to their combined speed.
    static func pickParallel(_ speeds: [Int: Double]) -> Int {
        let standard = RenderTuning().parallel
        guard let best = speeds.values.max() else { return standard }
        if let s = speeds[standard], s * margin >= best { return standard }
        return speeds.filter { $0.value * margin >= best }.keys.min() ?? standard
    }

    /// For settings that are on by default. nil means that way of rendering failed.
    static func pickOn(on: Double?, off: Double?) -> Bool {
        guard let on else { return off == nil }
        return (off ?? 0) <= on * margin
    }
}

/// What the last finetune measured, shown in Settings.
struct TuneReport: Codable, Equatable {
    struct Line: Codable, Equatable { let title, value, detail: String }
    var mac: String
    var date: Date
    var lines: [Line]

    private static let key = "fineTuneReport"
    static func load() -> TuneReport? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(TuneReport.self, from: $0) }
    }
    static func store(_ r: TuneReport?) {
        UserDefaults.standard.set(r.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}

/// "Finetune for This Mac": times real renders of a generated 4K clip through the app's own job
/// queue and keeps the fastest settings.
@MainActor
@Observable
final class FineTuner {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    private(set) var isRunning = false
    private(set) var step = ""
    private(set) var progress = 0.0
    private(set) var message: String?      // why the last run ended without a result
    private(set) var report = TuneReport.load()

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var queue: JobQueue?
    @ObservationIgnored private(set) var workDir: URL?
    @ObservationIgnored private var stepsDone = 0
    @ObservationIgnored private var lastError = ""
    private static let steps = 9
    static let dirPrefix = "ClipGrade-finetune-\(ProcessInfo.processInfo.processIdentifier)-"

    /// Runs the measurements, saves the winning settings and hands them to `apply`.
    func start(apply: @escaping (RenderTuning) -> Void) {
        guard !isRunning else { return }
        isRunning = true
        message = nil
        task = Task {
            do {
                let (tuning, report) = try await measure()
                tuning.save()
                TuneReport.store(report)
                self.report = report
                apply(tuning)
            } catch is CancellationError {
                message = message ?? "Stopped. Your settings were not changed."
            } catch {
                message = "Finetuning failed: \(error.localizedDescription) Your settings were not changed."
            }
            isRunning = false
        }
    }

    /// Stops at once: no encoder keeps running and no test file is left behind.
    func cancel(_ why: String? = nil) {
        guard isRunning else { return }
        message = why
        task?.cancel()
        queue?.cancelAll()
        cleanUp()
    }

    func forgetReport() {
        report = nil
        message = nil
        TuneReport.store(nil)
    }

    private func cleanUp() {
        if let d = workDir { try? FileManager.default.removeItem(at: d) }
        workDir = nil
        queue = nil
    }

    // MARK: Measuring

    /// Changes no settings; `start` does that.
    func measure() async throws -> (RenderTuning, TuneReport) {
        guard FFmpegLocator.find() != nil else { throw Failure("The built-in ffmpeg is missing.") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.dirPrefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        workDir = dir
        defer { cleanUp() }
        let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, free < 3_000_000_000 { throw Failure("It needs 3 GB of free disk space for test renders.") }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Finetuning render settings")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        stepsDone = 0
        progress = 0

        // 1. Two seconds of moving, noisy 4K 10-bit HEVC at a drone's bitrate, looped to 20 s without re-encoding.
        step = "Making a 4K test clip"
        let seed = dir.appendingPathComponent("seed.mov"), clip = dir.appendingPathComponent("clip.mov")
        let tags = ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv", "-tag:v", "hvc1"]
        guard try await ffmpeg(["-f", "lavfi", "-i", "testsrc2=s=3840x2160:r=30", "-t", "2", "-vf", "noise=alls=6:allf=t,format=p010le",
                                "-c:v", "hevc_videotoolbox", "-allow_sw", "1", "-profile:v", "main10", "-b:v", "100M", "-g", "30", "-bf", "0"] + tags, to: seed),
              try await ffmpeg(["-stream_loop", "9", "-i", seed.path, "-c", "copy", "-tag:v", "hvc1"], to: clip)
        else { throw Failure("Could not make a test clip (\(lastError)).") }
        let item = MediaItem(url: clip, kind: .video, fileSize: 0, modified: Date(), created: Date())
        let info = await MediaInfoLoader.load(item)
        guard info.width == 3840, info.duration > 19 else { throw Failure("Could not read the test clip.") }
        var grade = Grade(lutName: "DCinelike_to_Rec709")
        grade.contrast = 0.1     // still a real grade if the LUT is missing
        let cube = CubeCache.shared.cube(for: grade)

        /// Combined speed (× realtime) of `n` renders at once, nil if one failed.
        func speed(_ t: RenderTuning, seconds: Double, preset: ExportPreset = .master) async throws -> Double? {
            var jobs: [ExportJob] = []
            for i in 0..<t.parallel {
                var st = ClipState(grade: grade)
                st.inPoint = 0; st.outPoint = seconds
                let request = RenderRequest(item: item, info: info, state: st, preset: preset,
                                            outputDir: dir.appendingPathComponent("render\(i)"), hevcSpeed: t.hevcSpeed)
                let work = await ExportEngine.work(request, cube: cube, gpu: t.gpu, cubeDir: dir)
                jobs.append(ExportJob(title: "test", presetName: preset.name, work: work))
            }
            return try await run(jobs, parallel: t.parallel).map { Double(t.parallel) * seconds / $0 }
        }

        // 2. Which hardware encoders exist? Rendering falls back to software for ProRes by itself.
        nextStep("Checking the video encoders")
        var hardware: [String] = [], notes: [String] = []
        for (name, encoder, format) in [("HEVC", "hevc_videotoolbox", "p010le"), ("H.264", "h264_videotoolbox", "nv12"),
                                        ("ProRes", "prores_videotoolbox", "p210le")] {
            let works = try await ffmpeg(["-i", clip.path, "-t", "0.5", "-pix_fmt", format, "-c:v", encoder, "-allow_sw", "0", "-b:v", "50M"],
                                         to: dir.appendingPathComponent("encoder.mov"))
            if works { hardware.append(name); continue }
            guard name == "ProRes" else { notes.append("\(name) is not available"); continue }
            let fallback = try await speed(RenderTuning(parallel: 1), seconds: 1, preset: .find("prores"))
            notes.append(fallback == nil ? "ProRes is not available" : "ProRes renders in software on this Mac")
        }

        // 3. A first render loads shaders and shows how much footage gives a few seconds of work.
        nextStep("Warming up")
        var one = RenderTuning(parallel: 1)
        let rough = try await speed(one, seconds: 3)
        let seconds = min(15, max(6, (2.5 * (rough ?? 0)).rounded()))

        // 4–6. One render at a time: HEVC speed mode, then GPU or CPU grading.
        nextStep("Timing GPU grading")
        let fast = try await speed(one, seconds: seconds)
        nextStep("Timing normal HEVC encoding")
        one.hevcSpeed = false
        let normal = try await speed(one, seconds: seconds)
        one.hevcSpeed = RenderTuning.pickOn(on: fast, off: normal)
        let gpu = one.hevcSpeed ? fast : normal
        nextStep("Timing CPU grading")
        one.gpu = false
        let short = max(3, (seconds / 4).rounded())
        var cpu = try await speed(one, seconds: short)
        if gpu == nil, cpu == nil {     // without a GPU result, the HEVC mode may be what fails
            one.hevcSpeed.toggle()
            cpu = try await speed(one, seconds: short)
        }
        guard gpu != nil || cpu != nil else { throw Failure("Test renders do not work on this Mac (\(lastError)).") }
        one.gpu = RenderTuning.pickOn(on: gpu, off: cpu)

        // 7–9. Several at once, until adding one clearly makes the whole batch slower.
        var speeds = [1: (one.gpu ? gpu : cpu) ?? 0]
        for n in 2...4 {
            nextStep("Timing \(n) renders at once")
            var t = one
            t.parallel = n
            guard let s = try await speed(t, seconds: one.gpu ? seconds : short) else { break }
            speeds[n] = s
            if s < 0.85 * speeds.values.max()! { break }
        }
        var best = one
        best.parallel = RenderTuning.pickParallel(speeds)
        progress = 1

        func x(_ s: Double?) -> String { s.map { String(format: "%.1f×", $0) } ?? "failed" }
        let all = speeds.keys.sorted().map { "\($0): \(x(speeds[$0]))" }.joined(separator: " · ")
        return (best, TuneReport(mac: Self.macName, date: Date(), lines: [
            .init(title: "Parallel renders", value: "\(best.parallel)", detail: all),
            .init(title: "Grading", value: best.gpu ? "GPU" : "CPU", detail: "GPU: \(x(gpu)) · CPU: \(x(cpu))"),
            .init(title: "Fast HEVC encoding", value: best.hevcSpeed ? "On" : "Off", detail: "on: \(x(fast)) · off: \(x(normal))"),
            .init(title: "Hardware encoders", value: hardware.isEmpty ? "None" : hardware.joined(separator: ", "), detail: notes.joined(separator: " · ")),
        ]))
    }

    static var macName: String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var name = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0)
        return String(cString: name)
    }

    private func nextStep(_ s: String) {
        stepsDone += 1
        step = s
        progress = Double(stepsDone) / Double(Self.steps)
    }

    /// Runs one ffmpeg command as a job; false if it failed.
    private func ffmpeg(_ args: [String], to url: URL) async throws -> Bool {
        let plan = FFmpegPlan(args: ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"] + args + [url.path], outputs: [url], duration: 1)
        return try await run([ExportJob(title: "test", presetName: "", work: .ffmpeg(plan))], parallel: 1, keep: true) != nil
    }

    /// Wall-clock seconds from the first start to the last finish, nil if a job failed.
    private func run(_ jobs: [ExportJob], parallel: Int, keep: Bool = false) async throws -> Double? {
        try Task.checkCancellation()
        let q = JobQueue(parallel: parallel)
        queue = q
        jobs.forEach(q.add)
        while q.activeCount > 0 {
            try? await Task.sleep(for: .milliseconds(30))
            let part = jobs.map(\.progress).reduce(0, +) / Double(jobs.count)
            progress = max(progress, (Double(stepsDone) + 0.95 * part) / Double(Self.steps))
        }
        try Task.checkCancellation()
        if !keep { for u in jobs.flatMap(\.outputs) { try? FileManager.default.removeItem(at: u) } }
        for job in jobs {
            if case .failed(let why) = job.state { lastError = why; return nil }
        }
        guard let start = jobs.compactMap(\.startedAt).min(), let end = jobs.compactMap(\.finishedAt).max() else { return nil }
        return max(end.timeIntervalSince(start), 0.001)
    }
}
