import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 170, ideal: 220, max: 320)
        } detail: {
            VSplitView {
                ViewerView()
                    .frame(minHeight: 280, idealHeight: 520)
                    .layoutPriority(1)
                BrowserView()
                    .frame(minHeight: 170, idealHeight: 300)
            }
            .inspector(isPresented: $model.showInspector) {
                InspectorView()
                    .inspectorColumnWidth(min: 290, ideal: 330, max: 440)
            }
        }
        .navigationTitle(model.currentFolder?.lastPathComponent ?? "ClipGrade")
        .navigationSubtitle(model.focusedItem?.name ?? "")
        .toolbar { MainToolbar() }
        .overlay(alignment: .bottom) { ToastView() }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Task { @MainActor in
                var urls: [URL] = []
                for p in providers {
                    let url: URL? = await withCheckedContinuation { c in
                        _ = p.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) }
                    }
                    if let url { urls.append(url) }
                }
                model.openExternal(urls)
            }
            return true
        }
    }
}

struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    @ViewState private var showJobs = false

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !model.jobs.jobs.isEmpty {
                Button { showJobs.toggle() } label: {
                    JobsBadge()
                }
                .help("Render queue")
                .popover(isPresented: $showJobs, arrowEdge: .bottom) { JobsView().frame(width: 420) }
            }
            Button { model.toggleCropTab() } label: { Label("Crop & Trim", systemImage: "crop") }
                .disabled(model.focusedURL == nil)
                .help("Crop the picture and trim the length (C)")

            Button {
                model.inspectorTab = .export
                model.showInspector = true
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export presets (⌘E exports with the selected preset)")

            Button { model.go() } label: {
                Label("Go", systemImage: "bolt.fill")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(model.focusedURL == nil)
            .help("Go — render the graded master of the selected clip(s) (⌘↩)")

            Button { model.showInspector.toggle() } label: {
                Label("Inspector", systemImage: "sidebar.right")
            }
        }
    }
}

struct JobsBadge: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let active = model.jobs.activeCount
        HStack(spacing: 6) {
            if active > 0 {
                ProgressView(value: model.jobs.overallProgress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("\(active)").monospacedDigit()
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }
}

struct ToastView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let t = model.toast {
            Text(t)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 8)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.snappy, value: model.toast)
        }
    }
}
