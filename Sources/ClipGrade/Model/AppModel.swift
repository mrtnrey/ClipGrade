import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

enum SortOrder: String, CaseIterable, Identifiable {
    case name = "Name", date = "Date", size = "Size", duration = "Duration"
    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case grade = "Grade", crop = "Crop", export = "Export", info = "Info"
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // Library
    var roots: [URL] = [] { didSet { UserDefaults.standard.set(roots.map(\.path), forKey: "roots") } }
    var currentFolder: URL?
    var items: [MediaItem] = []
    var infos: [URL: MediaInfo] = [:]
    var clipStates: [URL: ClipState] = [:]
    var renderedStems: Set<String> = []
    var lutEntries: [LUTLibrary.Entry] = []

    // Browser
    var search = ""
    var sortOrder: SortOrder = .name
    var sortAscending = true
    var thumbSize: Double = UserDefaults.standard.object(forKey: "thumbSize") as? Double ?? 220 {
        didSet { UserDefaults.standard.set(thumbSize, forKey: "thumbSize") }
    }
    var gradedThumbnails = true
    var selection: Set<URL> = []
    var focusedURL: URL?
    var gridColumns = 4

    // Inspector / viewer
    var inspectorTab: InspectorTab = .grade { didSet { refreshPreviewFraming() } }
    var showInspector = true
    var compareMode: CompareMode = .graded { didSet { refreshPreviewFraming() } }
    var splitPosition: Double = 0.5 { didSet { renderer.split = splitPosition } }
    var clipboard: Grade?
    var selectedPresetID = UserDefaults.standard.string(forKey: "presetID") ?? "light1080" {
        didSet { UserDefaults.standard.set(selectedPresetID, forKey: "presetID") }
    }
    var exportFolder: URL?
    var toast: String?
    /// Stand-in for the Metal view while DebugSnapshot captures the window.
    var debugStill: CGImage?

    @ObservationIgnored let player = PlayerController()
    @ObservationIgnored let renderer = PreviewRenderer()
    let jobs = JobQueue()

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Set by edits: a copy of the app that changed nothing must not overwrite the sidecar.
    @ObservationIgnored private var unsaved = false
    @ObservationIgnored private var infoTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init() {
        player.renderer = renderer
        roots = (UserDefaults.standard.stringArray(forKey: "roots") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        jobs.onFinished = { [weak self] job in self?.jobFinished(job) }
        reloadLUTs()
    }

    // MARK: - Derived

    var visibleItems: [MediaItem] {
        var list = items
        if !search.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(search) } }
        let asc = sortAscending
        switch sortOrder {
        case .name: list.sort { ($0.name.localizedStandardCompare($1.name) == .orderedAscending) == asc }
        case .date: list.sort { ($0.created < $1.created) == asc }
        case .size: list.sort { ($0.fileSize < $1.fileSize) == asc }
        case .duration: list.sort { ((infos[$0.url]?.duration ?? 0) < (infos[$1.url]?.duration ?? 0)) == asc }
        }
        return list
    }

    var focusedItem: MediaItem? { focusedURL.flatMap { u in items.first { $0.url == u } } }
    var focusedInfo: MediaInfo? { focusedURL.flatMap { infos[$0] } }
    var selectedItems: [MediaItem] {
        let sel = selection.isEmpty ? Set(focusedURL.map { [$0] } ?? []) : selection
        return visibleItems.filter { sel.contains($0.url) }
    }
    var preset: ExportPreset { ExportPreset.find(selectedPresetID) }

    func state(for url: URL) -> ClipState {
        if let s = clipStates[url] { return s }
        return ClipState(grade: defaultGrade(for: url))
    }

    func hasCustomGrade(_ url: URL) -> Bool { clipStates[url] != nil }

    /// D-Cinelike 10-bit DJI footage gets the matching conversion LUT by default.
    func defaultGrade(for url: URL) -> Grade {
        guard let info = infos[url], MediaScanner.kind(of: url) == .video, info.bitDepth >= 10, !info.isHDR,
              url.lastPathComponent.uppercased().hasPrefix("DJI_"),
              lutEntries.contains(where: { $0.name == "DCinelike_to_Rec709" }) else { return Grade() }
        return Grade(lutName: "DCinelike_to_Rec709")
    }

    var currentState: ClipState { focusedURL.map { state(for: $0) } ?? ClipState() }
    var currentGrade: Grade { currentState.grade }

    // MARK: - Folders

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { addRoot(url); open(folder: url) }
    }

    /// Files or folders dropped on the window or Dock icon, or opened with "Open With".
    func openExternal(_ urls: [URL]) {
        guard let first = urls.first(where: { $0.isDirectoryURL || MediaScanner.kind(of: $0) != nil }) else { return }
        let folder = first.isDirectoryURL ? first : first.deletingLastPathComponent()
        if !roots.contains(where: { folder.path == $0.path || folder.path.hasPrefix($0.path + "/") }) { addRoot(folder) }
        open(folder: folder)
        guard !first.isDirectoryURL else { return }
        // Match by path: Finder and the folder scan may spell the same file URL differently.
        let paths = Set(urls.map { $0.resolvingSymlinksInPath().path })
        let hits = items.filter { paths.contains($0.url.resolvingSymlinksInPath().path) }
        if let hit = hits.first { select(hit.url, modifiers: []); selection = Set(hits.map(\.url)) }
    }

    func addRoot(_ url: URL) {
        if !roots.contains(url) { roots.append(url) }
    }

    func removeRoot(_ url: URL) { roots.removeAll { $0 == url } }

    func open(folder: URL) {
        guard folder != currentFolder else { return }
        flushSave()
        player.unload()
        renderer.clear()
        currentFolder = folder
        UserDefaults.standard.set(folder.path, forKey: "lastFolder")
        items = MediaScanner.scan(folder: folder)
        let saved = Sidecar.load(folder: folder)
        clipStates = Dictionary(uniqueKeysWithValues: items.compactMap { item in saved[item.name].map { (item.url, $0) } })
        selection = []
        focusedURL = nil
        reloadLUTs()
        scanRenderedOutputs()
        loadInfos()
        if let first = visibleItems.first { select(first.url, modifiers: []) }
    }

    func reloadFolder() {
        guard let f = currentFolder else { return }
        let keepFocus = focusedURL
        flushSave()
        currentFolder = nil
        open(folder: f)
        if let keepFocus, items.contains(where: { $0.url == keepFocus }) { select(keepFocus, modifiers: []) }
    }

    func reloadLUTs() {
        var dirs: [URL] = []
        if let f = currentFolder {
            dirs.append(f.appendingPathComponent("luts"))
            dirs.append(f.deletingLastPathComponent().appendingPathComponent("luts"))
        }
        LUTLibrary.shared.reload(folderDirs: dirs)
        CubeCache.shared.invalidate()
        lutEntries = LUTLibrary.shared.entries
        refreshPreviewCube()
    }

    private func loadInfos() {
        infoTask?.cancel()
        let list = items
        infoTask = Task { [weak self] in
            await withTaskGroup(of: (URL, MediaInfo).self) { group in
                var it = list.makeIterator()
                for _ in 0..<8 {
                    guard let item = it.next() else { break }
                    group.addTask { (item.url, await MediaInfoLoader.load(item)) }
                }
                while let (url, info) = await group.next() {
                    if Task.isCancelled { return }
                    guard let self else { return }
                    self.infos[url] = info
                    if url == self.focusedURL { self.focusDidLoadInfo() }
                    if let item = it.next() { group.addTask { (item.url, await MediaInfoLoader.load(item)) } }
                }
            }
        }
    }

    /// Marks clips that already have renders in `graded/` or `exports/`.
    func scanRenderedOutputs() {
        guard let f = currentFolder else { renderedStems = []; return }
        var files: [String] = []
        for sub in ["graded", "exports"] {
            files += (try? FileManager.default.contentsOfDirectory(atPath: f.appendingPathComponent(sub).path)) ?? []
        }
        renderedStems = Set(items.map(\.stem).filter { stem in files.contains { $0.hasPrefix(stem + "_") } })
    }

    func hasRenders(_ item: MediaItem) -> Bool { renderedStems.contains(item.stem) }

    // MARK: - Selection & focus

    func select(_ url: URL, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if selection.contains(url) { selection.remove(url) } else { selection.insert(url) }
        } else if modifiers.contains(.shift), let anchor = focusedURL {
            let list = visibleItems.map(\.url)
            if let a = list.firstIndex(of: anchor), let b = list.firstIndex(of: url) {
                selection.formUnion(list[min(a, b)...max(a, b)])
            }
        } else {
            selection = [url]
        }
        focus(url)
    }

    func selectAll() { selection = Set(visibleItems.map(\.url)) }

    func moveFocus(_ delta: Int) {
        let list = visibleItems
        guard !list.isEmpty else { return }
        let idx = focusedURL.flatMap { u in list.firstIndex { $0.url == u } } ?? -1
        let n = min(max(idx + delta, 0), list.count - 1)
        guard n != idx else { return }
        select(list[n].url, modifiers: [])
    }

    func focus(_ url: URL) {
        guard url != focusedURL else { return }
        focusedURL = url
        guard let item = focusedItem else { return }
        let st = state(for: url)
        player.inPoint = st.inPoint
        player.outPoint = st.outPoint
        player.setRate(st.speed)
        switch item.kind {
        case .video:
            let info = infos[url]
            player.load(url: url, fps: info?.fps ?? 30, orientation: info?.orientation ?? .up, startAt: st.inPoint ?? 0)
        case .image:
            player.unload()
            let cg = ThumbnailStore.imageThumbnail(url, maxPixel: 3200)
            renderer.showStill(cg.map { CIImage(cgImage: $0, options: [.colorSpace: NSNull()]) }, colorSpace: cg?.colorSpace)
        }
        refreshPreviewCube()
        refreshPreviewFraming()
    }

    private func focusDidLoadInfo() {
        guard let url = focusedURL, let item = focusedItem, let info = infos[url] else { return }
        if item.kind == .video, info.orientation != .up || abs(player.fps - info.fps) > 0.01 {
            let st = state(for: url)
            player.load(url: url, fps: info.fps, orientation: info.orientation, startAt: st.inPoint ?? 0)
        }
        refreshPreviewCube()
        refreshPreviewFraming()
    }

    // MARK: - Grading

    func refreshPreviewCube() {
        renderer.setCube(CubeCache.shared.cube(for: currentGrade))
    }

    func updateState(_ url: URL? = nil, _ mutate: (inout ClipState) -> Void) {
        guard let url = url ?? focusedURL else { return }
        var s = state(for: url)
        mutate(&s)
        guard s != clipStates[url] else { return }
        clipStates[url] = s
        scheduleSave()
        if url == focusedURL {
            refreshPreviewCube()
            refreshPreviewFraming()
            player.inPoint = s.inPoint
            player.outPoint = s.outPoint
            player.setRate(s.speed)
        }
    }

    func updateGrade(_ mutate: (inout Grade) -> Void) { updateState { mutate(&$0.grade) } }

    func resetGrade() { updateGrade { $0 = Grade(lutName: $0.lutName) } }
    func resetAll() { updateGrade { $0 = Grade() } }

    func copyGrade() {
        clipboard = currentGrade
        flash("Grade copied")
    }

    func pasteGrade() {
        guard let g = clipboard else { return }
        let targets = selectedItems
        for item in targets { updateState(item.url) { $0.grade = g } }
        flash(targets.count > 1 ? "Grade pasted to \(targets.count) clips" : "Grade pasted")
    }

    func applyGradeToSelection() {
        let g = currentGrade
        let targets = selectedItems.filter { $0.url != focusedURL }
        for item in targets { updateState(item.url) { $0.grade = g } }
        flash("Grade applied to \(targets.count) clip\(targets.count == 1 ? "" : "s")")
    }

    func importLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for u in panel.urls {
            let dst = AppPaths.userLUTs.appendingPathComponent(u.lastPathComponent)
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: u, to: dst)
        }
        reloadLUTs()
        if let first = panel.urls.first {
            let name = first.deletingPathExtension().lastPathComponent
            if LUTLibrary.shared.lut(named: name) == nil {
                flash("Could not read \(first.lastPathComponent)")
            } else {
                updateGrade { $0.lutName = name; $0.lutStrength = 1 }
            }
        }
    }

    func saveLookAsLUT() {
        guard let cube = CubeCache.shared.cube(for: currentGrade) else { flash("Nothing to save — the grade is neutral"); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.nameFieldStringValue = "\(focusedItem?.stem ?? "Look")_look.cube"
        panel.directoryURL = AppPaths.userLUTs
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try cube.write(to: url, title: url.deletingPathExtension().lastPathComponent)
            reloadLUTs()
            flash("Saved \(url.lastPathComponent)")
        } catch {
            flash("Save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Crop

    /// The Crop tab shows the whole frame with handles; every other tab shows the cropped picture.
    var isCropping: Bool { inspectorTab == .crop && focusedInfo != nil }
    /// Room for the crop handles around the picture, in points.
    static let cropMargin: CGFloat = 18
    var viewerInset: CGFloat { isCropping ? Self.cropMargin : 0 }

    /// The part of the frame on screen, in source pixels.
    var visibleRect: PixelRect? {
        guard let i = focusedInfo, i.width > 0, i.height > 0 else { return nil }
        return isCropping ? PixelRect(x: 0, y: 0, w: i.width, h: i.height)
                          : currentState.framing.userCrop(width: i.width, height: i.height)
    }
    /// Split view would fight the crop handles for the same drags.
    var effectiveCompare: CompareMode { isCropping && compareMode == .split ? .graded : compareMode }

    func refreshPreviewFraming() {
        renderer.compare = effectiveCompare
        renderer.inset = viewerInset
        if let i = focusedInfo, let r = visibleRect, r != PixelRect(x: 0, y: 0, w: i.width, h: i.height) {
            renderer.crop = CGRect(x: CGFloat(r.x) / CGFloat(i.width), y: CGFloat(r.y) / CGFloat(i.height),
                                   width: CGFloat(r.w) / CGFloat(i.width), height: CGFloat(r.h) / CGFloat(i.height))
        } else {
            renderer.crop = nil
        }
    }

    /// Sets the crop in source pixels, keeping the chosen aspect.
    func setCrop(_ rect: CGRect) {
        guard let i = focusedInfo, i.width > 0, i.height > 0 else { return }
        updateState {
            // Store the pixel-aligned rectangle, so what is shown is exactly what is rendered.
            let px = CropBox(rect, width: i.width, height: i.height).pixels(width: i.width, height: i.height)
            $0.framing.box = CropBox(px.cg, width: i.width, height: i.height)
        }
    }

    func setCropAspect(_ aspect: CropAspect) {
        guard let i = focusedInfo, i.width > 0, i.height > 0 else { return }
        let current = currentState.framing.userCrop(width: i.width, height: i.height).cg
        // Pin the current rectangle first: clips from 1.0 derive it from the aspect being replaced.
        setCrop(current)
        updateState { $0.framing.aspect = aspect }
        if let ratio = aspect.lockedRatio(width: i.width, height: i.height) {
            setCrop(CropMath.fit(current, ratio: ratio, in: CGSize(width: i.width, height: i.height)))
        }
    }

    /// Typed-in width or height; the other side follows when the aspect is locked.
    func setCropSize(width: Int? = nil, height: Int? = nil) {
        guard let i = focusedInfo, i.width > 0, i.height > 0 else { return }
        let framing = currentState.framing
        let r = framing.userCrop(width: i.width, height: i.height).cg
        let frame = CGSize(width: i.width, height: i.height)
        let dw = width.map { CGFloat($0) - r.width } ?? 0, dh = height.map { CGFloat($0) - r.height } ?? 0
        let ratio = framing.aspect.lockedRatio(width: i.width, height: i.height)
        // Resize in place, after making room so the size is limited by the frame, not by the position.
        var origin = CropMath.resize(CGRect(origin: .zero, size: r.size), width != nil ? .right : .bottom,
                                     by: CGSize(width: dw, height: dh), ratio: ratio, in: frame)
        origin.origin = r.origin
        setCrop(CropMath.move(origin, by: .zero, in: frame))
    }

    func moveCrop(x: Int? = nil, y: Int? = nil) {
        guard let i = focusedInfo, i.width > 0, i.height > 0 else { return }
        let r = currentState.framing.userCrop(width: i.width, height: i.height).cg
        let d = CGSize(width: x.map { CGFloat($0) - r.minX } ?? 0, height: y.map { CGFloat($0) - r.minY } ?? 0)
        setCrop(CropMath.move(r, by: d, in: CGSize(width: i.width, height: i.height)))
    }

    func centerCrop() {
        guard let i = focusedInfo else { return }
        let r = currentState.framing.userCrop(width: i.width, height: i.height)
        moveCrop(x: (i.width - r.w) / 2, y: (i.height - r.h) / 2)
    }

    func resetCrop() { updateState { $0.framing.box = nil; $0.framing.aspect = .free } }

    func applyCropToSelection() {
        let f = currentState.framing
        let targets = selectedItems.filter { $0.url != focusedURL }
        for item in targets { updateState(item.url) { $0.framing.box = f.box; $0.framing.aspect = f.aspect } }
        flash("Crop applied to \(targets.count) clip\(targets.count == 1 ? "" : "s")")
    }

    func toggleCropTab() {
        showInspector = true
        inspectorTab = inspectorTab == .crop ? .grade : .crop
    }

    // MARK: - Trim

    /// Shortest trim, in seconds.
    static let minTrim = 0.2
    var clock: FrameClock { FrameClock(fps: focusedInfo?.fps ?? player.fps) }
    var clipDuration: Double { focusedInfo.map(\.duration) ?? player.duration }
    /// Current trim in source seconds, with the clip's own ends filled in.
    var trim: (start: Double, end: Double) { (currentState.inPoint ?? 0, currentState.outPoint ?? clipDuration) }

    /// In = the frame on screen; Out = just after it, so that frame is the last one kept.
    func setIn() { guard focusedItem?.kind == .video else { return }; setTrimStart(clock.time(clock.index(at: player.currentTime)), keepOther: false) }
    func setOut() { guard focusedItem?.kind == .video else { return }; setTrimEnd(clock.time(clock.index(at: player.currentTime) + 1), keepOther: false) }
    func clearInOut() { updateState { $0.inPoint = nil; $0.outPoint = nil } }

    /// `keepOther`: stop at the other end (dragging) instead of clearing it (I / O keys).
    func setTrimStart(_ t: Double, keepOther: Bool = true) {
        let d = clipDuration
        guard d > 0, t.isFinite else { return }
        updateState {
            var v = self.clock.nearest(max(t, 0))
            if let out = $0.outPoint, v > out - Self.minTrim, !keepOther { $0.outPoint = nil }
            v = min(v, self.clock.nearest(max(($0.outPoint ?? d) - Self.minTrim, 0)))
            $0.inPoint = v > 0 ? v : nil
        }
    }

    func setTrimEnd(_ t: Double, keepOther: Bool = true) {
        let d = clipDuration
        guard d > 0, t.isFinite else { return }
        updateState {
            var v = self.clock.nearest(min(t, d))
            if let start = $0.inPoint, v < start + Self.minTrim, !keepOther { $0.inPoint = nil }
            v = max(v, self.clock.nearest(min(($0.inPoint ?? 0) + Self.minTrim, d)))
            $0.outPoint = v < d - self.clock.frame / 2 ? v : nil
        }
    }

    /// Shows the first or last kept frame.
    func showTrimStart() { player.pause(); player.seek(to: trim.start) }
    func showTrimEnd() { player.pause(); player.seek(to: max(trim.end - clock.frame / 2, 0)) }

    /// One-line description of what a render of the focused clip produces.
    func outputSummary(_ preset: ExportPreset) -> String? {
        guard let item = focusedItem, let info = focusedInfo, info.width > 0 else { return nil }
        let (w, h) = ExportEngine.frameSizes(info, currentState, preset).out
        guard item.kind == .video else { return "\(w)×\(h)" }
        let (a, b) = ExportEngine.timeRange(info, currentState)
        return "\(w)×\(h) · \(Fmt.seconds((b - a) / currentState.speed))"
    }

    // MARK: - Go / Export

    func go() {
        render(selectedItems, preset: .master, into: { $0.appendingPathComponent("graded") })
    }

    func export() {
        let custom = exportFolder
        render(selectedItems, preset: preset, into: { custom ?? $0.appendingPathComponent("exports") })
    }

    private func render(_ targets: [MediaItem], preset: ExportPreset, into dir: @escaping (URL) -> URL) {
        guard !targets.isEmpty else { flash("Select a clip first"); return }
        let ffmpeg = FFmpegLocator.find()
        jobs.ffmpegURL = ffmpeg
        if ffmpeg == nil, targets.contains(where: { $0.kind == .video }) {
            flash("The built-in ffmpeg is missing. Reinstall ClipGrade or set a path in Settings")
            return
        }
        for item in targets {
            let st = state(for: item.url)
            let outDir = dir(item.url.deletingLastPathComponent())
            let known = infos[item.url]
            let isImage = item.kind == .image
            if isImage && preset.outputs.contains(where: { if case .gif = $0 { return true }; return false }) { continue }
            Task {
                let info: MediaInfo
                if let known { info = known } else { info = await MediaInfoLoader.load(item) }
                let request = RenderRequest(item: item, info: info, state: st, preset: preset, outputDir: outDir)
                let cube = CubeCache.shared.cube(for: st.grade)
                let title = item.name
                if isImage {
                    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                    jobs.add(ExportJob(title: title, presetName: preset.name, work: .image({
                        try ExportEngine.renderImage(request, cube: cube)
                    })))
                    return
                }
                if UserDefaults.standard.object(forKey: "gpuEngine") as? Bool ?? true {
                    let (spec, plan) = ExportEngine.gpuPlan(request, cube: cube)
                    jobs.add(ExportJob(title: title, presetName: preset.name, work: .gpu(spec, plan)))
                    return
                }
                var cubeURL: URL?
                if let cube {
                    let u = AppPaths.exportLUTs.appendingPathComponent("\(UUID().uuidString).cube")
                    let ok: Bool = await Task.detached { (try? cube.write(to: u, title: "ClipGrade export")) != nil }.value
                    cubeURL = ok ? u : nil
                }
                let plan = ExportEngine.ffmpegPlan(request, cube: cubeURL)
                jobs.add(ExportJob(title: title, presetName: preset.name, work: .ffmpeg(plan)))
            }
        }
        flash("\(preset.name): \(targets.count) clip\(targets.count == 1 ? "" : "s") queued")
    }

    private func jobFinished(_ job: ExportJob) {
        scanRenderedOutputs()
        if job.state == .done {
            NSSound(named: "Glass")?.play()
            if jobs.activeCount == 0 { flash("All renders finished") }
        } else if case .failed(let msg) = job.state {
            flash("Render failed: \(msg)")
        }
    }

    // MARK: - Persistence & UI feedback

    private func scheduleSave() {
        unsaved = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.flushSave()
        }
    }

    func flushSave() {
        saveTask?.cancel()
        guard unsaved, let folder = currentFolder else { return }
        unsaved = false
        var out: [String: ClipState] = [:]
        for (u, s) in clipStates { out[u.lastPathComponent] = s }   // always the current folder's clips
        Sidecar.save(folder: folder, clips: out)
    }

    func flash(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func reveal(_ urls: [URL]) { Finder.reveal(urls) }
}
