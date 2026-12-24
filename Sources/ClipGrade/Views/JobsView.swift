import SwiftUI

struct JobsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Renders").font(.headline)
                Spacer()
                Stepper("Parallel: \(model.jobs.maxConcurrent)", value: Binding(
                    get: { model.jobs.maxConcurrent }, set: { model.jobs.maxConcurrent = $0 }), in: 1...4)
                    .font(.caption)
                    .help("How many renders run at once")
                Button("Clear Finished") { model.jobs.clearFinished() }
                    .controlSize(.small)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.jobs.jobs.reversed()) { job in
                        JobRow(job: job)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 420)
        }
    }
}

struct JobRow: View {
    @Environment(AppModel.self) private var model
    let job: ExportJob

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(job.title).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer()
                    Text(job.engine.isEmpty ? job.presetName : "\(job.presetName) · \(job.engine)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                switch job.state {
                case .queued:
                    Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                case .running:
                    ProgressView(value: job.progress)
                    HStack {
                        Text("\(Int(job.progress * 100))%").monospacedDigit()
                        if !job.speed.isEmpty { Text("· \(job.speed) realtime") }
                        if let eta = job.eta { Text("· \(eta)") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                case .done:
                    let size = job.outputs.compactMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }.reduce(0, +)
                    let secs = job.finishedAt.flatMap { f in job.startedAt.map { f.timeIntervalSince($0) } } ?? 0
                    Text("\(job.outputs.map(\.lastPathComponent).joined(separator: ", ")) · \(Fmt.bytes(Int64(size))) · \(String(format: "%.1fs", secs))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                case .failed(let msg):
                    Text(msg).font(.caption).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                }
            }
            if job.state == .running || job.state == .queued {
                Button { model.jobs.cancel(job) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).help("Cancel")
            } else if job.state == .done {
                Button { model.reveal(job.outputs) } label: { Image(systemName: "magnifyingglass.circle.fill") }
                    .buttonStyle(.borderless).help("Reveal in Finder")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    @ViewBuilder private var icon: some View {
        switch job.state {
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .cancelled: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(FFmpegLocator.defaultsKey) private var ffmpegPath = ""
    @AppStorage("gpuEngine") private var gpuEngine = true

    var body: some View {
        Form {
            Section("ffmpeg") {
                TextField("Custom path", text: $ffmpegPath, prompt: Text("Built-in"))
                let found = FFmpegLocator.find()
                LabeledContent("In use", value: found == nil ? "Not found" : found == FFmpegLocator.bundled() ? "Built-in" : found!.path)
            }
            Section("Rendering") {
                Toggle("Grade on the GPU (Metal) and stream to ffmpeg", isOn: $gpuEngine)
                Text("Off: ffmpeg applies the baked LUT on the CPU (lut3d). Both give the same result; the GPU path is faster.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("Parallel renders: \(model.jobs.maxConcurrent)", value: Binding(
                    get: { model.jobs.maxConcurrent }, set: { model.jobs.maxConcurrent = $0 }), in: 1...4)
                Text("Hardware encodes run on the media engines; AV1/x264 use every CPU core.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("LUTs") {
                LabeledContent("Library", value: AppPaths.userLUTs.path)
                HStack {
                    Button("Reveal LUT Folder") { model.reveal([AppPaths.userLUTs]) }
                    Button("Rescan") { model.reloadLUTs() }
                }
            }
            Section("Cache") {
                Button("Clear Thumbnail Cache") { ThumbnailStore.shared.clearDiskCache() }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 420)
    }
}
