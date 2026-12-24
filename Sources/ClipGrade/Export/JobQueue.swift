import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class ExportJob: Identifiable {
    enum State: Equatable {
        case queued, running, done, failed(String), cancelled
        var isFinished: Bool { self == .done || self == .cancelled || { if case .failed = self { return true }; return false }() }
    }
    enum Work {
        case ffmpeg(FFmpegPlan)
        case gpu(GPURenderSpec, FFmpegPlan)
        case image(() throws -> URL)
    }

    let id = UUID()
    let title: String
    let presetName: String
    var outputs: [URL]
    var state: State = .queued
    var progress: Double = 0
    var speed = ""
    var startedAt: Date?
    var finishedAt: Date?

    @ObservationIgnored let work: Work
    @ObservationIgnored var process: Process?
    @ObservationIgnored var errorTail: [String] = []
    @ObservationIgnored let cancelFlag = CancelFlag()
    var engine = ""   // "GPU" or "CPU", shown in the queue

    init(title: String, presetName: String, work: Work) {
        self.title = title
        self.presetName = presetName
        self.work = work
        switch work {
        case .ffmpeg(let plan), .gpu(_, let plan): outputs = plan.outputs
        case .image: outputs = []
        }
    }

    var eta: String? {
        guard state == .running, let s = startedAt, progress > 0.02 else { return nil }
        let elapsed = Date().timeIntervalSince(s)
        let remain = elapsed / progress - elapsed
        return remain < 1 ? nil : "\(Fmt.duration(remain)) left"
    }
}

/// Runs exports with bounded parallelism (see RenderTuning; CPU encoders use every core on their own).
@MainActor
@Observable
final class JobQueue {
    var jobs: [ExportJob] = []
    var maxConcurrent: Int {
        didSet { if remembers { UserDefaults.standard.set(maxConcurrent, forKey: RenderTuning.parallelKey) }; pump() }
    }
    @ObservationIgnored private let remembers: Bool
    /// Give this to every RenderRequest for this queue, so waiting renders keep their file names.
    @ObservationIgnored let names = OutputNames()
    @ObservationIgnored var ffmpegURL: URL? = FFmpegLocator.find()
    @ObservationIgnored var onFinished: ((ExportJob) -> Void)?

    /// The app's queue uses the saved setting; a fixed `parallel` is for test renders.
    init(parallel: Int? = nil) {
        remembers = parallel == nil
        maxConcurrent = parallel ?? RenderTuning.current.parallel
    }

    var running: [ExportJob] { jobs.filter { $0.state == .running } }
    var pending: [ExportJob] { jobs.filter { $0.state == .queued } }
    var activeCount: Int { jobs.filter { $0.state == .running || $0.state == .queued }.count }
    var overallProgress: Double {
        let active = jobs.filter { $0.state == .running || $0.state == .queued }
        guard !active.isEmpty else { return 1 }
        return active.map(\.progress).reduce(0, +) / Double(active.count)
    }

    func add(_ job: ExportJob) {
        jobs.append(job)
        pump()
    }

    func cancel(_ job: ExportJob) {
        switch job.state {
        case .queued:
            cancelQueued(job)
        case .running:
            job.state = .cancelled
            job.cancelFlag.set()
            job.process?.terminate()
        default: break
        }
        pump()
    }

    private func cancelQueued(_ job: ExportJob) {
        job.state = .cancelled
        names.release(job.outputs)
    }

    /// Stops everything and removes the partial files, for quitting.
    func cancelAll() {
        for job in pending { cancelQueued(job) }
        for job in running {
            job.state = .cancelled
            job.cancelFlag.set()
            job.process?.terminate()
            job.process?.waitUntilExit()
            for u in job.outputs { try? FileManager.default.removeItem(at: u) }
        }
    }

    func clearFinished() { jobs.removeAll { $0.state.isFinished } }

    private func pump() {
        while running.count < max(1, maxConcurrent), let next = jobs.first(where: { $0.state == .queued }) {
            start(next)
        }
    }

    private func finish(_ job: ExportJob, _ state: ExportJob.State) {
        if job.state != .cancelled { job.state = state }
        if job.state == .done { job.progress = 1 }
        if job.state == .cancelled || { if case .failed = job.state { return true }; return false }() {
            for u in job.outputs { try? FileManager.default.removeItem(at: u) }
        }
        names.release(job.outputs)     // the files are now complete or gone
        job.finishedAt = Date()
        job.process = nil
        onFinished?(job)
        pump()
    }

    private func start(_ job: ExportJob) {
        job.state = .running
        job.startedAt = Date()
        switch job.work {
        case .image(let render):
            Task.detached(priority: .userInitiated) {
                do {
                    let url = try render()
                    await MainActor.run { job.outputs = [url]; self.finish(job, .done) }
                } catch {
                    await MainActor.run { self.finish(job, .failed(error.localizedDescription)) }
                }
            }
        case .ffmpeg(let plan):
            job.engine = "CPU"
            launch(job, plan: plan, gpu: nil)
        case .gpu(let spec, let plan):
            job.engine = "GPU"
            launch(job, plan: plan, gpu: spec)
        }
    }

    private func launch(_ job: ExportJob, plan: FFmpegPlan, gpu: GPURenderSpec?) {
        guard let ffmpeg = ffmpegURL ?? FFmpegLocator.find() else {
            finish(job, .failed("The built-in ffmpeg is missing. Reinstall ClipGrade or set a path in Settings."))
            return
        }
        for dir in Set(plan.outputs.map { $0.deletingLastPathComponent() }) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = plan.args
        p.qualityOfService = .userInitiated
        var env = ProcessInfo.processInfo.environment
        env["SVT_LOG"] = "1"   // SVT-AV1: errors only
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let stdinPipe = gpu != nil ? Pipe() : nil
        if let w = stdinPipe?.fileHandleForWriting.fileDescriptor {
            // Never leak our write end into other children, or ffmpeg never sees EOF.
            _ = fcntl(w, F_SETFD, FD_CLOEXEC)
        }
        p.standardInput = stdinPipe ?? FileHandle.nullDevice
        let total = plan.duration
        let progressBuffer = LineBuffer()
        let usesGPU = gpu != nil
        out.fileHandleForReading.readabilityHandler = { h in
            let lines = progressBuffer.feed(h.availableData)
            var prog: Double?
            var spd: String?
            for l in lines {
                if l.hasPrefix("out_time_us="), let us = Double(l.dropFirst(12)) { prog = min(1, us / 1e6 / total) }
                if l.hasPrefix("speed=") { spd = String(l.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            }
            if prog != nil || spd != nil {
                DispatchQueue.main.async {
                    if let prog, prog.isFinite, !usesGPU { job.progress = max(job.progress, prog) }
                    if let spd, spd != "N/A" { job.speed = spd }
                }
            }
        }
        let errBuffer = LineBuffer()
        err.fileHandleForReading.readabilityHandler = { h in
            let lines = errBuffer.feed(h.availableData).filter { !$0.hasPrefix("Svt[") && !$0.isEmpty }
            if !lines.isEmpty { DispatchQueue.main.async { job.errorTail = Array((job.errorTail + lines).suffix(12)) } }
        }
        let gpuError = ErrorBox()
        p.terminationHandler = { proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                if status == 0, gpuError.value == nil {
                    self.finish(job, .done)
                } else {
                    let msg = gpuError.value ?? job.errorTail.last ?? "ffmpeg exited with status \(status)"
                    self.finish(job, .failed(msg))
                }
            }
        }
        do {
            try p.run()
            job.process = p
        } catch {
            finish(job, .failed(error.localizedDescription))
            return
        }
        guard let spec = gpu, let stdinPipe else { return }
        let flag = job.cancelFlag
        Thread.detachNewThread {
            let pipeline = GPUPipeline(spec: spec, cancelled: { flag.isSet })
            do {
                _ = try pipeline.run(to: stdinPipe.fileHandleForWriting.fileDescriptor) { prog in
                    DispatchQueue.main.async { job.progress = max(job.progress, prog * 0.99) }
                }
            } catch {
                if !flag.isSet { gpuError.value = error.localizedDescription }
                p.terminate()
            }
            try? stdinPipe.fileHandleForWriting.close()
        }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var isSet: Bool { lock.withLock { flag } }
}

final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?
    var value: String? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Splits a byte stream into lines across chunk boundaries.
final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()
    func feed(_ d: Data) -> [String] {
        lock.withLock {
            pending.append(d)
            var lines: [String] = []
            while let nl = pending.firstIndex(of: 10) {
                lines.append(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...nl)
            }
            return lines
        }
    }
}
