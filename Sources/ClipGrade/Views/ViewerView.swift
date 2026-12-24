import SwiftUI

struct ViewerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                MetalPreview(renderer: model.renderer)
                if let still = model.debugStill { Image(decorative: still, scale: 1).resizable() }
                GeometryReader { geo in
                    if let info = model.focusedInfo, let visible = model.visibleRect {
                        let rect = fitRect(CGSize(width: visible.w, height: visible.h), in: geo.size, inset: model.viewerInset)
                        if model.isCropping { CropEditor(rect: rect, info: info) }
                        if model.inspectorTab == .export { PresetWindowOverlay(rect: rect, info: info, visible: visible) }
                        if model.effectiveCompare == .split { SplitHandle(rect: rect) }
                    }
                }
                .coordinateSpace(name: "viewerArea")
                if model.focusedURL == nil {
                    ContentUnavailableView("Nothing selected", systemImage: "play.rectangle",
                                           description: Text("Pick a clip in the browser below."))
                }
            }
            .background(Color(red: 0.075, green: 0.075, blue: 0.08))
            .overlay(alignment: .topLeading) { ViewerHUD() }
            Divider()
            if model.isCropping, model.focusedItem?.kind == .video {
                TrimStrip()
                    .frame(height: 54)
                    .padding(.horizontal, 12).padding(.top, 8)
                    .background(.bar)
            }
            TransportBar()
        }
    }
}

func fitRect(_ content: CGSize, in box: CGSize, inset: CGFloat = 0) -> CGRect {
    guard content.width > 0, content.height > 0 else { return .zero }
    let s = min(max(box.width - 2 * inset, 1) / content.width, max(box.height - 2 * inset, 1) / content.height)
    let w = content.width * s, h = content.height * s
    return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
}

struct ViewerHUD: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let item = model.focusedItem {
            let g = model.currentGrade
            HStack(spacing: 6) {
                Text(model.compareMode == .original ? "ORIGINAL" : (g.isIdentity ? "NO GRADE" : (g.lutName ?? "ADJUSTED")))
                    .font(.caption2.weight(.bold))
                if model.effectiveCompare == .split { Text("ORIGINAL | GRADED").font(.caption2.weight(.bold)).foregroundStyle(.secondary) }
                if model.currentState.speed != 1 { Text("\(Fmt.fps(model.currentState.speed))×").font(.caption2.weight(.bold)).foregroundStyle(.orange) }
                if item.kind == .video, let info = model.focusedInfo, info.isHDR {
                    Text("HDR source — preview assumes Rec.709").font(.caption2).foregroundStyle(.yellow)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
            .padding(10)
            .allowsHitTesting(false)
        }
    }
}

struct SplitHandle: View {
    @Environment(AppModel.self) private var model
    let rect: CGRect
    var body: some View {
        let x = rect.minX + rect.width * model.splitPosition
        ZStack {
            Rectangle().fill(.white.opacity(0.85)).frame(width: 1.5)
            Circle().fill(.white).frame(width: 22, height: 22)
                .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.black))
                .shadow(radius: 3)
        }
        .frame(width: 30, height: rect.height)
        .contentShape(Rectangle())
        .position(x: x, y: rect.midY)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("viewerArea"))
            .onChanged { v in model.splitPosition = min(max((v.location.x - rect.minX) / rect.width, 0), 1) })
        .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
    }
}

struct TransportBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let p = model.player
        let isVideo = model.focusedItem?.kind == .video
        HStack(spacing: 10) {
            Button { p.togglePlay() } label: {
                Image(systemName: p.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .buttonStyle(.borderless)
            .disabled(!isVideo)
            .help("Play/Pause (Space)")

            Text(Fmt.timecode(p.currentTime, fps: p.fps))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(isVideo ? .primary : .secondary)

            Scrubber()
                .frame(height: 22)
                .disabled(!isVideo)

            Text(Fmt.timecode(p.duration, fps: p.fps))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)

            Group {
                Button("In") { model.setIn() }.help("Set in point (I)")
                Button("Out") { model.setOut() }.help("Set out point (O)")
                Button { model.clearInOut() } label: { Image(systemName: "xmark.circle") }
                    .help("Clear in/out (X)")
                    .disabled(model.currentState.inPoint == nil && model.currentState.outPoint == nil)
                Toggle(isOn: Binding(get: { p.loop }, set: { p.loop = $0 })) { Image(systemName: "repeat") }
                    .toggleStyle(.button)
                    .help("Loop playback")
            }
            .controlSize(.small)
            .disabled(!isVideo)

            Picker("Compare", selection: $model.compareMode) {
                ForEach(CompareMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            .help("Before/after (\\ cycles)")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.bar)
    }
}

struct Scrubber: View {
    @Environment(AppModel.self) private var model
    @ViewState private var dragging = false

    var body: some View {
        let p = model.player
        let st = model.currentState
        GeometryReader { geo in
            let w = geo.size.width
            let d = max(p.duration, 0.001)
            let x = { (t: Double) in CGFloat(t / d) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 5)
                if st.inPoint != nil || st.outPoint != nil {
                    let a = x(st.inPoint ?? 0), b = x(st.outPoint ?? d)
                    Rectangle().fill(Color.orange.opacity(0.55)).frame(width: max(b - a, 1), height: 5).offset(x: a)
                }
                Capsule().fill(Color.accentColor).frame(width: max(x(p.currentTime), 0), height: 5)
                    .opacity(0.8)
                Circle().fill(.white).frame(width: 12, height: 12).shadow(radius: 1)
                    .offset(x: x(p.currentTime) - 6)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !dragging { dragging = true; p.pause() }
                    p.seek(to: Double(min(max(v.location.x / w, 0), 1)) * d, exact: false)
                }
                .onEnded { v in
                    dragging = false
                    p.seek(to: Double(min(max(v.location.x / w, 0), 1)) * d, exact: true)
                })
        }
    }
}
