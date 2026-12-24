import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { AppModel.shared.openExternal(urls) }
    }
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.tuner.cancel()
            AppModel.shared.flushSave()
        }
    }
    /// Quitting mid-render would leave a truncated file behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let jobs = AppModel.shared.jobs
            guard jobs.activeCount > 0 else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "Renders are still running"
            alert.informativeText = "Quitting now cancels \(jobs.activeCount) unfinished render\(jobs.activeCount == 1 ? "" : "s")."
            alert.addButton(withTitle: "Keep Rendering")
            alert.addButton(withTitle: "Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            jobs.cancelAll()
            return .terminateNow
        }
    }
}

struct ClipGradeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel.shared
    @ViewState private var keys = KeyMonitor()

    var body: some Scene {
        Window("ClipGrade", id: "main") {
            ContentView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1100, minHeight: 720)
                .onAppear {
                    keys.install(model: model)
                    model.openInitialFolder()
                    DebugSnapshot.scheduleIfRequested(model: model)
                }
        }
        .defaultSize(width: 1500, height: 960)
        .commands { AppCommands(model: model) }

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Open Folder…") { model.chooseFolder() }.keyboardShortcut("o")
            Button("Rescan Folder") { model.reloadFolder() }.keyboardShortcut("r")
        }
        CommandGroup(after: .pasteboard) {
            Button("Select All Clips") { model.selectAll() }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        CommandMenu("Grade") {
            Button("Go — Render Graded Master") { model.go() }.keyboardShortcut(.return, modifiers: .command)
            Button("Export with Selected Preset") { model.export() }.keyboardShortcut("e")
            Divider()
            Button("Copy Grade") { model.copyGrade() }.keyboardShortcut("c", modifiers: [.command, .option])
            Button("Paste Grade") { model.pasteGrade() }.keyboardShortcut("v", modifiers: [.command, .option])
            Button("Reset Adjustments") { model.resetGrade() }.keyboardShortcut("r", modifiers: [.command, .option])
            Button("Remove Grade") { model.resetAll() }
            Divider()
            Button("Import LUT…") { model.importLUT() }
            Link("Download DJI’s Own LUTs…", destination: URL(string: "https://www.dji.com/lut")!)
            Button("Save Look as LUT…") { model.saveLookAsLUT() }
            Button("Rescan LUTs") { model.reloadLUTs() }
        }
        CommandMenu("Crop") {
            Button(model.inspectorTab == .crop ? "Done Cropping  (C)" : "Crop & Trim…  (C)") { model.toggleCropTab() }
            Picker("Aspect", selection: Binding(get: { model.currentState.framing.aspect }, set: { model.setCropAspect($0) })) {
                ForEach(CropAspect.allCases) { Text($0.rawValue).tag($0) }
            }
            Button("Center Crop") { model.centerCrop() }
            Divider()
            Button("Reset Crop") { model.resetCrop() }
            Button("Reset Trim  (X)") { model.clearInOut() }
        }
        CommandMenu("Playback") {
            Button("Play / Pause  (Space)") { model.player.togglePlay() }
            Button("Set In  (I)") { model.setIn() }
            Button("Set Out  (O)") { model.setOut() }
            Button("Clear In/Out  (X)") { model.clearInOut() }
            Divider()
            Button("Compare: Graded / Split / Original  (\\)") { model.cycleCompare() }
        }
        CommandGroup(after: .sidebar) {
            Button("Toggle Inspector") { model.showInspector.toggle() }.keyboardShortcut("i", modifiers: [.command, .option])
        }
    }
}

/// Single-key shortcuts that must not fire while typing in a text field.
@MainActor
final class KeyMonitor {
    private var monitor: Any?

    func install(model: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model else { return event }
            return MainActor.assumeIsolated { KeyMonitor.handle(event, model) ? nil : event }
        }
    }

    private static func handle(_ e: NSEvent, _ model: AppModel) -> Bool {
        if e.window?.firstResponder is NSText { return false }
        if !e.modifierFlags.intersection([.command, .control, .option]).isEmpty { return false }
        let p = model.player
        switch e.keyCode {
        case 49: p.togglePlay(); return true                         // space
        case 123: model.moveFocus(-1); return true                    // ←
        case 124: model.moveFocus(1); return true                     // →
        case 125: model.moveFocus(model.gridColumns); return true     // ↓
        case 126: model.moveFocus(-model.gridColumns); return true    // ↑
        case 36, 76, 53:                                             // return, enter, esc
            guard model.inspectorTab == .crop else { return false }
            model.toggleCropTab(); return true
        default: break
        }
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "i": model.setIn(); return true
        case "o": model.setOut(); return true
        case "x": model.clearInOut(); return true
        case "c": model.toggleCropTab(); return true
        case "k": p.pause(); return true
        case "l": p.play(); return true
        case ",": p.step(-1); return true
        case ".": p.step(1); return true
        case "\\": model.cycleCompare(); return true
        default: return false
        }
    }
}

extension AppModel {
    func cycleCompare() {
        let all = CompareMode.allCases
        compareMode = all[(all.firstIndex(of: compareMode)! + 1) % all.count]
    }

    func openInitialFolder() {
        guard currentFolder == nil else { return }
        // `open ClipGrade.app --args -folder /path` (a defaults pair, so AppKit does not
        // treat the path as a document to open, which would suppress the main window).
        if let arg = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["folder"] as? String {
            let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath)
            if url.isDirectoryURL { addRoot(url); open(folder: url); return }
        }
        if let last = UserDefaults.standard.string(forKey: "lastFolder"), FileManager.default.fileExists(atPath: last) {
            let url = URL(fileURLWithPath: last)
            if !roots.contains(where: { url.path.hasPrefix($0.path) }) { addRoot(url) }
            open(folder: url)
        }
    }
}
