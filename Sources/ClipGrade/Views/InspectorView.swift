import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            Picker("", selection: $model.inspectorTab) {
                ForEach(InspectorTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            Group {
                switch model.inspectorTab {
                case .grade: GradeInspector()
                case .crop: CropInspector()
                case .export: ExportInspector()
                case .info: InfoInspector()
                }
            }
            .disabled(model.focusedURL == nil)
        }
    }
}

// MARK: - Grade

struct GradeInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let g = model.currentGrade
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("LUT", selection: Binding(get: { g.lutName ?? "" },
                                                     set: { v in model.updateGrade { $0.lutName = v.isEmpty ? nil : v } })) {
                        Text("None").tag("")
                        ForEach(model.lutEntries) { e in
                            Text(e.name).tag(e.name)
                        }
                        if let n = g.lutName, !model.lutEntries.contains(where: { $0.name == n }) {
                            Text("\(n) (missing)").tag(n)
                        }
                    }
                    if g.lutName != nil {
                        GradeSlider(label: "Strength", value: g.lutStrength, range: 0...1, defaultValue: 1,
                                    display: { "\(Int(($0 * 100).rounded()))%" }) { v in model.updateGrade { $0.lutStrength = v } }
                    }
                    HStack {
                        Button("Import LUT…") { model.importLUT() }
                        Button("Save Look as LUT…") { model.saveLookAsLUT() }
                            .disabled(g.isIdentity)
                    }
                    .controlSize(.small)
                } header: {
                    Text("Look")
                } footer: {
                    if let e = model.lutEntries.first(where: { $0.name == g.lutName }) {
                        if let note = e.note {
                            Text(note).font(.caption2).foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text("\(e.source) · \(e.url.deletingLastPathComponent().path)")
                                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                        }
                    }
                }

                Section("Light") {
                    ForEach(GradeControl.light) { c in slider(c, g) }
                }
                Section("Color") {
                    ForEach(GradeControl.color) { c in slider(c, g) }
                }
                Section {
                    HStack {
                        Button("Reset") { model.resetGrade() }.help("Reset sliders, keep the LUT (⌥⌘R)")
                        Button("Copy") { model.copyGrade() }.help("⌥⌘C")
                        Button("Paste") { model.pasteGrade() }.disabled(model.clipboard == nil).help("⌥⌘V")
                    }
                    if model.selection.count > 1 {
                        Button("Apply to \(model.selection.count - 1) other selected clip\(model.selection.count == 2 ? "" : "s")") {
                            model.applyGradeToSelection()
                        }
                    }
                }
            }
            .formStyle(.grouped)

            GoBar()
        }
    }

    private func slider(_ c: GradeControl, _ g: Grade) -> some View {
        GradeSlider(label: c.label, value: g[keyPath: c.keyPath], range: c.range, defaultValue: 0, display: c.display) { v in
            model.updateGrade { $0[keyPath: c.keyPath] = v }
        }
    }
}

struct GradeSlider: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    let display: (Double) -> String
    let set: (Double) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: 82, alignment: .leading)
                .foregroundStyle(value == defaultValue ? .secondary : .primary)
                .onTapGesture(count: 2) { set(defaultValue) }
                .help("Double-click to reset")
            Slider(value: Binding(get: { value }, set: { set(($0 * 1000).rounded() / 1000) }), in: range)
                .controlSize(.small)
            Text(display(value))
                .font(.caption.monospacedDigit())
                .frame(width: 44, alignment: .trailing)
                .foregroundStyle(value == defaultValue ? .tertiary : .primary)
        }
    }
}

struct GoBar: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let n = model.selectedItems.count
        VStack(spacing: 6) {
            Divider()
            Button { model.go() } label: {
                HStack {
                    Image(systemName: "bolt.fill")
                    Text(n > 1 ? "Go — render \(n) clips" : "Go — render graded master")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)
            .padding(.horizontal, 12)
            Text("\(model.outputSummary(.master) ?? "Full resolution") · HEVC 10-bit → graded/")
                .monospacedDigit()
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.bottom, 8)
        }
    }
}

// MARK: - Export

struct ExportInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let st = model.currentState
        let preset = model.preset
        let info = model.focusedInfo
        VStack(spacing: 0) {
            Form {
                Section("Preset") {
                    ForEach(ExportPreset.all) { p in
                        PresetRow(preset: p, selected: p.id == model.selectedPresetID)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selectedPresetID = p.id }
                    }
                }
                Section("Clip") {
                    Picker("Speed", selection: Binding(get: { st.speed }, set: { v in model.updateState { $0.speed = v } })) {
                        Text("½×").tag(0.5); Text("1×").tag(1.0); Text("2×").tag(2.0); Text("4×").tag(4.0)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Trim") {
                        HStack(spacing: 6) {
                            Text(st.inPoint.map { Fmt.seconds($0) } ?? "start").monospacedDigit()
                            Text("→").foregroundStyle(.secondary)
                            Text(st.outPoint.map { Fmt.seconds($0) } ?? "end").monospacedDigit()
                        }
                        .font(.callout)
                    }
                    if let info, info.width > 0 {
                        let c = st.framing.userCrop(width: info.width, height: info.height)
                        LabeledContent("Crop", value: st.framing.isCropped(width: info.width, height: info.height) ? "\(c.w)×\(c.h)" : "Full frame")
                    }
                    Button("Edit Crop & Trim…") { model.inspectorTab = .crop }.controlSize(.small)
                }
                if let aspect = preset.forcedAspect, let ratio = aspect.ratio, let info, info.width > 0 {
                    Section {
                        let base = st.framing.userCrop(width: info.width, height: info.height)
                        let vertical = Framing.slidesVertically(ratio: ratio, in: base)
                        GradeSlider(label: vertical ? "Position ↕" : "Position ↔", value: st.framing.position,
                                    range: 0...1, defaultValue: 0.5,
                                    display: { "\(Int(($0 * 100).rounded()))%" }) { v in model.updateState { $0.framing.position = v } }
                    } header: {
                        Text("\(aspect.rawValue) window")
                    } footer: {
                        Text("This preset always renders \(aspect.rawValue), cut from your crop as shown on the viewer.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Section("Destination") {
                    LabeledContent("Folder") {
                        Text(model.exportFolder?.path ?? "exports/ next to each clip")
                            .lineLimit(1).truncationMode(.head).font(.callout)
                    }
                    HStack {
                        Button("Choose…") { chooseFolder() }
                        if model.exportFolder != nil { Button("Use default") { model.exportFolder = nil } }
                        Spacer()
                        if let f = model.currentFolder {
                            Button("Reveal") { model.reveal([model.exportFolder ?? f.appendingPathComponent("exports")]) }
                        }
                    }
                    .controlSize(.small)
                }
            }
            .formStyle(.grouped)

            VStack(spacing: 6) {
                Divider()
                let n = model.selectedItems.count
                Button { model.export() } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.up")
                        Text(n > 1 ? "Export \(n) clips" : "Export")
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 12)
                Text(([model.outputSummary(preset)].compactMap { $0 } + [preset.outputs.map(\.label).joined(separator: " + ")]).joined(separator: " · "))
                    .monospacedDigit()
                    .font(.caption2).foregroundStyle(.secondary).padding(.bottom, 8)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK { model.exportFolder = panel.url }
    }
}

struct PresetRow: View {
    let preset: ExportPreset
    let selected: Bool
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: preset.symbol)
                .frame(width: 22)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(preset.name).font(.callout.weight(selected ? .semibold : .regular))
                Text(preset.detail).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
        .padding(.vertical, 1)
    }
}

// MARK: - Info

struct InfoInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            if let item = model.focusedItem {
                let info = model.focusedInfo
                Section("File") {
                    row("Name", item.name)
                    row("Size", Fmt.bytes(item.fileSize))
                    row("Created", (info?.creationDate ?? item.created).formatted(date: .abbreviated, time: .shortened))
                    row("Modified", item.modified.formatted(date: .abbreviated, time: .shortened))
                    HStack {
                        Button("Reveal in Finder") { model.reveal([item.url]) }
                        Button("Open") { NSWorkspace.shared.open(item.url) }
                    }
                    .controlSize(.small)
                }
                if let info {
                    Section(item.kind == .video ? "Video" : "Image") {
                        row("Resolution", "\(info.width) × \(info.height)")
                        if item.kind == .video {
                            row("Frame rate", "\(Fmt.fps(info.fps)) fps")
                            row("Duration", Fmt.timecode(info.duration, fps: info.fps))
                            row("Codec", info.codec)
                            row("Bitrate", Fmt.bitrate(info.dataRate))
                            row("Audio", info.hasAudio ? "Yes" : "None")
                        } else {
                            row("Format", info.codec)
                        }
                        row("Bit depth", "\(info.bitDepth)-bit")
                        row("Color", info.colorDescription)
                        row("Range", info.fullRange ? "Full" : "Video (limited)")
                    }
                    Section("Grading notes") {
                        if item.kind == .video && info.bitDepth >= 10 && item.name.uppercased().hasPrefix("DJI_") {
                            Label("10-bit DJI footage — D-Cinelike profile likely. Default LUT: DCinelike_to_Rec709.",
                                  systemImage: "camera.aperture").font(.caption)
                        } else if info.isHDR {
                            Label("HDR source. ClipGrade grades in Rec.709; results will not be HDR.",
                                  systemImage: "exclamationmark.triangle").font(.caption)
                        } else {
                            Label("Standard Rec.709 source.", systemImage: "checkmark.circle").font(.caption)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ k: String, _ v: String) -> some View {
        LabeledContent(k) { Text(v).textSelection(.enabled).lineLimit(1).truncationMode(.middle) }
    }
}
