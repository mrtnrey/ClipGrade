import SwiftUI

struct BrowserView: View {
    @Environment(AppModel.self) private var model
    private let spacing: CGFloat = 12

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Filter", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
                Picker("Sort", selection: $model.sortOrder) {
                    ForEach(SortOrder.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 100)
                Button { model.sortAscending.toggle() } label: {
                    Image(systemName: model.sortAscending ? "arrow.up" : "arrow.down")
                }
                .buttonStyle(.borderless)
                Toggle(isOn: $model.gradedThumbnails) { Image(systemName: "wand.and.stars") }
                    .toggleStyle(.button)
                    .help("Show thumbnails with their grade applied")
                Spacer()
                Text(summary).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Slider(value: $model.thumbSize, in: 130...420).frame(width: 110)
                    .help("Thumbnail size")
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.bar)
            Divider()
            GeometryReader { geo in
                let cols = max(1, Int((geo.size.width - 24 + spacing) / (model.thumbSize + spacing)))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols),
                                  spacing: spacing) {
                            ForEach(model.visibleItems) { item in
                                ThumbCell(item: item,
                                          isFocused: model.focusedURL == item.url,
                                          isSelected: model.selection.contains(item.url))
                                    .id(item.url)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: model.focusedURL) { _, u in
                        if let u { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(u) } }
                    }
                }
                .onAppear { model.gridColumns = cols }
                .onChange(of: cols) { _, c in model.gridColumns = c }
            }
            .overlay {
                if model.currentFolder != nil && model.items.isEmpty {
                    ContentUnavailableView("No media", systemImage: "film",
                                           description: Text("This folder has no videos or photos."))
                }
            }
        }
    }

    private var summary: String {
        let n = model.visibleItems.count
        let s = model.selection.count
        return s > 1 ? "\(s) of \(n) selected" : "\(n) item\(n == 1 ? "" : "s")"
    }
}

struct ThumbCell: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem
    let isFocused: Bool
    let isSelected: Bool

    @ViewState private var poster: CGImage?
    @ViewState private var graded: CGImage?
    @ViewState private var strip: [CGImage] = []
    @ViewState private var hover: Double?
    @ViewState private var hoverGraded: [Int: CGImage] = [:]
    @ViewState private var cellWidth: CGFloat = 200

    private struct GradeKey: Equatable { let grade: Grade; let enabled: Bool; let hasPoster: Bool }

    var body: some View {
        let info = model.infos[item.url]
        let state = model.state(for: item.url)
        let grade = state.grade
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                Rectangle().fill(Color.black.opacity(0.35))
                if let img = displayed(grade: grade) {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cellWidth = $0 }
            .overlay(alignment: .topLeading) { badges(info: info, framing: state.framing) }
            .overlay(alignment: .bottomLeading) {     // stays in view when a low browser cuts off the top of the row
                if let info, info.isDCinelike(item.url) {
                    Badge(text: cellWidth < 170 ? "D-CINE 10" : "D-CINELIKE 10-BIT", color: Badge.dCinelike, solid: true)
                        .padding(6)
                        .help("10-bit D-Cinelike footage. DJI does not write the profile in the file, so 10-bit D-Log clips also get this label.")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.kind == .video, let info, info.duration > 0 {
                    let (a, b) = ExportEngine.timeRange(info, state)
                    HStack(spacing: 3) {
                        if b - a < info.duration - 0.01 { Image(systemName: "scissors") }
                        Text(Fmt.duration(b - a))
                    }
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                }
            }
            .overlay(alignment: .bottom) {
                if let h = hover, !strip.isEmpty {
                    GeometryReader { g in
                        Rectangle().fill(Color.orange).frame(width: 2).offset(x: g.size.width * h - 1)
                    }
                    .frame(height: 3)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(isFocused ? Color.accentColor : (isSelected ? Color.accentColor.opacity(0.6) : .white.opacity(0.06)),
                                  lineWidth: isFocused ? 3 : (isSelected ? 2 : 1))
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    guard item.kind == .video else { return }
                    hover = min(max(p.x / max(cellWidth, 1), 0), 0.999)
                    if strip.isEmpty { Task { strip = await ThumbnailStore.shared.strip(for: item) } }
                case .ended:
                    hover = nil
                }
            }
            HStack(spacing: 4) {
                Text(item.name).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                if model.hasRenders(item) {
                    Image(systemName: "checkmark.seal.fill").font(.caption2).foregroundStyle(.green)
                        .help("Has renders in graded/ or exports/")
                }
            }
            Text(subtitle(info)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.select(item.url, modifiers: NSEvent.modifierFlags) }
        .contextMenu { contextMenu }
        .task(id: item.url) {
            poster = ThumbnailStore.shared.cachedPoster(item.url)
            if poster == nil { poster = await ThumbnailStore.shared.poster(for: item) }
        }
        .task(id: GradeKey(grade: grade, enabled: model.gradedThumbnails, hasPoster: poster != nil)) {
            hoverGraded = [:]
            guard let poster, model.gradedThumbnails, !grade.isIdentity else { graded = nil; return }
            if isFocused { try? await Task.sleep(for: .milliseconds(120)) }
            if Task.isCancelled { return }
            let result = await Task.detached(priority: .utility) {
                CIEnv.graded(poster, cube: CubeCache.shared.cube(for: grade, size: 33))
            }.value
            if !Task.isCancelled { graded = result }
        }
    }

    private func displayed(grade: Grade) -> CGImage? {
        if let h = hover, !strip.isEmpty {
            let i = min(Int(h * Double(strip.count)), strip.count - 1)
            guard model.gradedThumbnails, !grade.isIdentity else { return strip[i] }
            if let g = hoverGraded[i] { return g }
            let g = CIEnv.graded(strip[i], cube: CubeCache.shared.cube(for: grade, size: 33)) ?? strip[i]
            DispatchQueue.main.async { hoverGraded[i] = g }
            return g
        }
        return graded ?? poster
    }

    @ViewBuilder private func badges(info: MediaInfo?, framing: Framing) -> some View {
        HStack(spacing: 3) {
            if let info {
                if !info.resolutionLabel.isEmpty { Badge(text: info.resolutionLabel) }
                if info.bitDepth >= 10, !info.isDCinelike(item.url) { Badge(text: "\(info.bitDepth)-bit") }
                if info.isHDR { Badge(text: "HDR", color: .purple) }
            }
            if item.kind == .image { Badge(text: "PHOTO", color: .teal) }
            if model.hasCustomGrade(item.url) {
                Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.orange)
                    .padding(3).help("Has saved edits")
            }
            if let info, framing.isCropped(width: info.width, height: info.height) {
                Image(systemName: "crop").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                    .padding(2.5).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3)).help("Cropped")
            }
        }
        .padding(5)
    }

    private func subtitle(_ info: MediaInfo?) -> String {
        guard let info, info.width > 0 else { return Fmt.bytes(item.fileSize) }
        var parts = ["\(info.width)×\(info.height)"]
        if item.kind == .video { parts.append("\(Fmt.fps(info.fps)) fps"); parts.append(info.codec) }
        parts.append(Fmt.bytes(item.fileSize))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var contextMenu: some View {
        Button("Go — Render Graded Master") { prepare(); model.go() }
        Button("Export with \(model.preset.name)") { prepare(); model.export() }
        Divider()
        Button("Copy Grade") { model.select(item.url, modifiers: []); model.copyGrade() }
        Button("Paste Grade") { prepare(); model.pasteGrade() }.disabled(model.clipboard == nil)
        Divider()
        Button("Reveal in Finder") { model.reveal([item.url]) }
        Button("Open with Default App") { NSWorkspace.shared.open(item.url) }
    }

    private func prepare() {
        if !model.selection.contains(item.url) { model.select(item.url, modifiers: []) }
    }
}

struct Badge: View {
    let text: String
    var color: Color = .black
    var solid = false      // stands out: dark text on the full colour
    static let dCinelike = Color(red: 1, green: 0.78, blue: 0.2)

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(color.opacity(solid ? 1 : 0.65), in: RoundedRectangle(cornerRadius: 3))
            .foregroundStyle(solid ? .black : .white)
            .fixedSize()
    }
}
