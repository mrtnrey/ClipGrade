import SwiftUI

// MARK: - Crop handles on the viewer

/// The crop tool: drag handles or the rectangle itself. Hold Shift to keep the current shape.
struct CropEditor: View {
    @Environment(AppModel.self) private var model
    /// Where the full frame sits in the viewer.
    let rect: CGRect
    let info: MediaInfo

    enum Grip: Equatable { case handle(CropHandle), move }
    @ViewState private var active: (grip: Grip, start: CGRect)?
    @ViewState private var hover: Grip?

    private var scale: CGFloat { rect.width / CGFloat(max(info.width, 1)) }

    var body: some View {
        let px = model.currentState.framing.userCrop(width: info.width, height: info.height)
        let r = CGRect(x: rect.minX + CGFloat(px.x) * scale, y: rect.minY + CGFloat(px.y) * scale,
                       width: CGFloat(px.w) * scale, height: CGFloat(px.h) * scale)
        ZStack {
            Path { p in p.addRect(rect); p.addRect(r) }
                .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            Path { p in
                for i in 1...2 {
                    let f = CGFloat(i) / 3
                    p.move(to: CGPoint(x: r.minX + r.width * f, y: r.minY)); p.addLine(to: CGPoint(x: r.minX + r.width * f, y: r.maxY))
                    p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * f)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * f))
                }
            }
            .stroke(.white.opacity(active == nil ? 0.18 : 0.5), lineWidth: 0.75)
            Path { $0.addRect(r) }.stroke(.white.opacity(0.9), lineWidth: 1)
            handles(r).stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .square)).shadow(color: .black.opacity(0.5), radius: 1.5)
            Text(verbatim: "\(px.w) × \(px.h)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(.white)
                .position(x: r.midX, y: r.maxY - 18)
        }
        .contentShape(Rectangle())
        .pointerStyle(pointer)
        .onContinuousHover(coordinateSpace: .local) { phase in
            if case .active(let p) = phase { hover = grip(at: p, r) } else { hover = nil }
        }
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { v in
                if active == nil {
                    guard let g = grip(at: v.startLocation, r) else { return }
                    active = (g, px.cg)
                }
                guard let a = active, scale > 0 else { return }
                let d = CGSize(width: v.translation.width / scale, height: v.translation.height / scale)
                let frame = CGSize(width: info.width, height: info.height)
                switch a.grip {
                case .move: model.setCrop(CropMath.move(a.start, by: d, in: frame))
                case .handle(let h):
                    let keep = NSEvent.modifierFlags.contains(.shift) ? Double(a.start.width / a.start.height) : nil
                    let ratio = model.currentState.framing.aspect.lockedRatio(width: info.width, height: info.height) ?? keep
                    model.setCrop(CropMath.resize(a.start, h, by: d, ratio: ratio, in: frame))
                }
            }
            .onEnded { _ in active = nil })
    }

    private func handles(_ r: CGRect) -> Path {
        let len = min(18, r.width / 4, r.height / 4)
        return Path { p in
            for h in CropHandle.allCases {
                let c = point(h, r)
                if h.dx != 0 && h.dy != 0 {
                    p.move(to: CGPoint(x: c.x - h.dx * len, y: c.y)); p.addLine(to: c)
                    p.addLine(to: CGPoint(x: c.x, y: c.y - h.dy * len))
                } else {
                    let hx = h.dx == 0 ? len / 2 : 0, hy = h.dy == 0 ? len / 2 : 0
                    p.move(to: CGPoint(x: c.x - hx, y: c.y - hy)); p.addLine(to: CGPoint(x: c.x + hx, y: c.y + hy))
                }
            }
        }
    }

    private func point(_ h: CropHandle, _ r: CGRect) -> CGPoint {
        CGPoint(x: r.midX + h.dx * r.width / 2, y: r.midY + h.dy * r.height / 2)
    }

    /// Corners win over edges, edges are grabbable along their whole length, the rest moves the crop.
    private func grip(at p: CGPoint, _ r: CGRect) -> Grip? {
        let reach = min(14, r.width / 4, r.height / 4), outside = AppModel.cropMargin
        guard r.insetBy(dx: -outside, dy: -outside).contains(p) else { return nil }
        let dx: CGFloat = p.x < r.minX + reach ? -1 : p.x > r.maxX - reach ? 1 : 0
        let dy: CGFloat = p.y < r.minY + reach ? -1 : p.y > r.maxY - reach ? 1 : 0
        if dx == 0 && dy == 0 { return .move }
        return CropHandle.allCases.first { $0.dx == dx && $0.dy == dy }.map(Grip.handle)
    }

    private var pointer: PointerStyle? {
        switch active?.grip ?? hover {
        case nil: return nil
        case .move: return active == nil ? .grabIdle : .grabActive
        case .handle(let h):
            let position: FrameResizePosition = switch h {
            case .topLeft: .topLeading
            case .top: .top
            case .topRight: .topTrailing
            case .right: .trailing
            case .bottomRight: .bottomTrailing
            case .bottom: .bottom
            case .bottomLeft: .bottomLeading
            case .left: .leading
            }
            return .frameResize(position: position)
        }
    }
}

/// Shows where a fixed-aspect preset (banner, vertical) will cut the already cropped picture.
struct PresetWindowOverlay: View {
    @Environment(AppModel.self) private var model
    let rect: CGRect
    let info: MediaInfo
    let visible: PixelRect

    var body: some View {
        if let aspect = model.preset.forcedAspect, visible.w > 0 {
            let c = model.currentState.framing.cropRect(width: info.width, height: info.height, forced: aspect)
            let s = rect.width / CGFloat(visible.w)
            let crop = CGRect(x: rect.minX + CGFloat(c.x - visible.x) * s, y: rect.minY + CGFloat(c.y - visible.y) * s,
                              width: CGFloat(c.w) * s, height: CGFloat(c.h) * s)
            ZStack {
                Path { p in p.addRect(rect); p.addRect(crop) }
                    .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
                Path { $0.addRect(crop.insetBy(dx: 0.75, dy: 0.75)) }.stroke(Color.orange, lineWidth: 1.5)
                Text(verbatim: "\(aspect.rawValue) · \(c.w)×\(c.h)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.orange, in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.black)
                    .position(x: crop.midX, y: crop.maxY - 16)
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Trim filmstrip

/// Filmstrip with yellow handles: drag an end to trim, drag anywhere else to scrub.
struct TrimStrip: View {
    @Environment(AppModel.self) private var model
    @ViewState private var frames: [CGImage] = []
    @ViewState private var target: Target?

    enum Target { case start, end, playhead }
    private static let handle: CGFloat = 13
    private struct Key: Equatable { let url: URL?; let grade: Grade }

    var body: some View {
        let p = model.player
        let d = max(model.clipDuration, 0.001)
        let trim = model.trim
        let trimmed = model.currentState.inPoint != nil || model.currentState.outPoint != nil
        GeometryReader { geo in
            let h = geo.size.height, track = max(geo.size.width - 2 * Self.handle, 1)
            let x = { (t: Double) in Self.handle + CGFloat(min(max(t / d, 0), 1)) * track }
            let a = x(trim.start), b = x(trim.end)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(Array(frames.enumerated()), id: \.offset) { _, f in
                        Image(decorative: f, scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: track / CGFloat(max(frames.count, 1)), height: h - 6).clipped()
                    }
                }
                .frame(width: track, height: h - 6, alignment: .leading)
                .background(Color.white.opacity(0.08))
                .offset(x: Self.handle, y: 3)
                Rectangle().fill(.black.opacity(0.65)).frame(width: max(a - Self.handle, 0), height: h - 6).offset(x: Self.handle, y: 3)
                Rectangle().fill(.black.opacity(0.65)).frame(width: max(Self.handle + track - b, 0), height: h - 6).offset(x: b, y: 3)
                let color = trimmed || target == .start || target == .end ? Color.yellow : Color(white: 0.55)
                Path { p in
                    p.addRoundedRect(in: CGRect(x: a - Self.handle, y: 0, width: b - a + 2 * Self.handle, height: h),
                                     cornerSize: CGSize(width: 6, height: 6))
                    p.addRect(CGRect(x: a, y: 3, width: max(b - a, 0), height: h - 6))
                }
                .fill(color, style: FillStyle(eoFill: true))
                Image(systemName: "chevron.compact.left").font(.system(size: 15, weight: .heavy)).foregroundStyle(.black)
                    .frame(width: Self.handle, height: h).offset(x: a - Self.handle)
                Image(systemName: "chevron.compact.right").font(.system(size: 15, weight: .heavy)).foregroundStyle(.black)
                    .frame(width: Self.handle, height: h).offset(x: b)
                Capsule().fill(.white).frame(width: 3, height: h).shadow(color: .black, radius: 1.5)
                    .offset(x: x(p.currentTime) - 1.5)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if target == nil {
                        p.pause()
                        target = Self.pick(v.startLocation.x, a, b)
                    }
                    // The handles sit outside the kept range, so their inner edge follows the pointer.
                    let t = { (px: CGFloat) in Double(min(max((px - Self.handle) / track, 0), 1)) * d }
                    switch target {
                    case .start: model.setTrimStart(t(v.location.x + Self.handle / 2)); model.showTrimStart()
                    case .end: model.setTrimEnd(t(v.location.x - Self.handle / 2)); model.showTrimEnd()
                    default: p.seek(to: t(v.location.x), exact: false)
                    }
                }
                .onEnded { v in
                    if target == .playhead { p.seek(to: Double(min(max((v.location.x - Self.handle) / track, 0), 1)) * d) }
                    target = nil
                })
        }
        .task(id: Key(url: model.focusedURL, grade: model.currentGrade)) {
            guard let item = model.focusedItem, item.kind == .video else { frames = []; return }
            let grade = model.currentGrade
            let strip = await ThumbnailStore.shared.strip(for: item)
            if Task.isCancelled { return }
            let graded = await Task.detached(priority: .userInitiated) {
                let cube = CubeCache.shared.cube(for: grade, size: 33)
                return strip.map { CIEnv.graded($0, cube: cube) ?? $0 }
            }.value
            if !Task.isCancelled { frames = graded }
        }
    }

    /// Nearest handle within reach, otherwise the playhead.
    private static func pick(_ x: CGFloat, _ a: CGFloat, _ b: CGFloat) -> Target {
        let da = abs(x - (a - handle / 2)), db = abs(x - (b + handle / 2))
        guard min(da, db) <= handle / 2 + 4 else { return .playhead }
        return da <= db ? .start : .end
    }
}

// MARK: - Crop tab

struct CropInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let st = model.currentState
        let info = model.focusedInfo
        VStack(spacing: 0) {
            Form {
                if model.focusedItem?.kind == .video { trimSection(st) }
                if let info, info.width > 0 { cropSection(st, info) }
                if model.selection.count > 1 {
                    Section {
                        Button("Apply crop to \(model.selection.count - 1) other selected clip\(model.selection.count == 2 ? "" : "s")") {
                            model.applyCropToSelection()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            GoBar()
        }
    }

    private func trimSection(_ st: ClipState) -> some View {
        Section {
            let trim = model.trim
            timeRow("Start", trim.start, set: { model.setTrimStart($0); model.showTrimStart() },
                    here: { model.setIn() }, key: "I")
            timeRow("End", trim.end, set: { model.setTrimEnd($0); model.showTrimEnd() },
                    here: { model.setOut() }, key: "O")
            LabeledContent("Length") {
                Text("\(Fmt.seconds(trim.end - trim.start)) of \(Fmt.seconds(model.clipDuration))").monospacedDigit()
            }
            Button("Reset Trim") { model.clearInOut() }
                .controlSize(.small)
                .disabled(st.inPoint == nil && st.outPoint == nil)
        } header: {
            Text("Time")
        } footer: {
            Text("Drag the yellow handles under the picture, or type a timecode or seconds.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func timeRow(_ label: String, _ t: Double, set: @escaping (Double) -> Void, here: @escaping () -> Void, key: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                TimeField(value: t, fps: model.focusedInfo?.fps ?? 30, set: set)
                Stepper(label) { set(t + model.clock.frame) } onDecrement: { set(t - model.clock.frame) }
                    .labelsHidden().help("One frame")
                Button("Here", action: here).controlSize(.small).help("Use the frame on screen (\(key))")
            }
        }
    }

    private func cropSection(_ st: ClipState, _ info: MediaInfo) -> some View {
        Section {
            let c = st.framing.userCrop(width: info.width, height: info.height)
            let cropped = st.framing.isCropped(width: info.width, height: info.height)
            Picker("Aspect", selection: Binding(get: { st.framing.aspect }, set: { model.setCropAspect($0) })) {
                ForEach(CropAspect.allCases) { Text($0.rawValue).tag($0) }
            }
            LabeledContent("Size") {
                HStack(spacing: 4) {
                    PixelField(label: "Width", value: c.w) { model.setCropSize(width: $0) }
                    Text("×").foregroundStyle(.secondary)
                    PixelField(label: "Height", value: c.h) { model.setCropSize(height: $0) }
                }
            }
            LabeledContent("Position") {
                HStack(spacing: 4) {
                    PixelField(label: "X", value: c.x) { model.moveCrop(x: $0) }
                    Text(",").foregroundStyle(.secondary)
                    PixelField(label: "Y", value: c.y) { model.moveCrop(y: $0) }
                }
            }
            HStack {
                Button("Center") { model.centerCrop() }.disabled(!cropped)
                Button("Reset Crop") { model.resetCrop() }.disabled(!cropped && st.framing.aspect == .free)
            }
            .controlSize(.small)
        } header: {
            Text("Picture")
        } footer: {
            Text("Drag the corners or edges on the picture; drag inside to move. Shift keeps the shape. Source is \(String(info.width))×\(String(info.height)).")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Text field that commits on Return or when it loses focus, and then hands the
/// keyboard back so single-key shortcuts work again.
struct CommitField: View {
    let label: String
    let text: String
    let width: CGFloat
    let commit: (String) -> Void
    /// Only set while typing; otherwise the field shows the model's value, so it can never commit a stale one.
    @ViewState private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: Binding(get: { draft ?? text }, set: { if draft != nil || $0 != text { draft = $0 } }))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospacedDigit())
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .focused($focused)
            .onChange(of: text) { draft = nil }
            .onChange(of: focused) { _, f in if !f { finish() } }
            .onSubmit {
                finish()
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
    }

    private func finish() {
        guard let d = draft else { return }
        draft = nil
        if d != text { commit(d) }
    }
}

struct PixelField: View {
    let label: String
    let value: Int
    let set: (Int) -> Void
    var body: some View {
        CommitField(label: label, text: String(value), width: 58) { s in
            if let v = Int(s.trimmingCharacters(in: .whitespaces)), abs(v) < 100_000 { set(v) }
        }
        .help(label)
    }
}

struct TimeField: View {
    let value: Double
    let fps: Double
    let set: (Double) -> Void
    var body: some View {
        CommitField(label: "Time", text: Fmt.timecode(value, fps: fps), width: 92) { s in
            if let t = Fmt.parseTime(s, fps: fps) { set(t) }
        }
    }
}
