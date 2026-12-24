import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = Binding<URL?>(
            get: { model.currentFolder },
            set: { if let u = $0 { model.open(folder: u) } }
        )
        List(selection: selection) {
            Section("Folders") {
                ForEach(model.roots, id: \.self) { root in
                    FolderRow(url: root, isRoot: true)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { model.chooseFolder() } label: { Label("Add Folder", systemImage: "plus") }
                    .buttonStyle(.borderless)
                Spacer()
                if model.currentFolder != nil {
                    Button { model.reloadFolder() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Rescan folder")
                }
            }
            .padding(10)
        }
        .overlay {
            if model.roots.isEmpty {
                ContentUnavailableView {
                    Label("No folders", systemImage: "folder.badge.plus")
                } description: {
                    Text("Add a folder or drop one onto the window.")
                } actions: {
                    Button("Add Folder…") { model.chooseFolder() }
                }
            }
        }
    }
}

struct FolderRow: View {
    @Environment(AppModel.self) private var model
    let url: URL
    var isRoot = false
    @ViewState private var expanded = false
    @ViewState private var children: [URL]?

    var body: some View {
        let subs = children ?? []
        Group {
            if children == nil || !subs.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(subs, id: \.self) { FolderRow(url: $0) }
                } label: { label }
            } else {
                label
            }
        }
        .onAppear { if children == nil { children = MediaScanner.subfolders(of: url) } }
        .onChange(of: model.currentFolder) { _, cur in
            if let cur, cur.path.hasPrefix(url.path + "/") { expanded = true }
        }
    }

    private var label: some View {
        Label(url.lastPathComponent, systemImage: isRoot ? "externaldrive" : icon)
            .tag(url)
            .contextMenu {
                Button("Reveal in Finder") { model.reveal([url]) }
                if isRoot { Button("Remove from Sidebar") { model.removeRoot(url) } }
            }
    }

    private var icon: String {
        switch url.lastPathComponent.lowercased() {
        case "graded": "wand.and.stars"
        case "exports": "square.and.arrow.up.on.square"
        case "luts": "cube"
        default: "folder"
        }
    }
}
