import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Verification aid: drives and captures the real UI without any system permissions.
@MainActor
enum DebugSnapshot {
    /// `-demoScript "tab crop; drag 0.1 0.2 0.3 0.4; key c; wait 1; state /tmp/s.txt; shot /tmp/x.png; quit"`
    /// drives the real UI with mouse and key events sent to the app's own window
    /// (positions are fractions of the window content, top-left origin).
    static func run(script: String, model: AppModel) async {
        var inSettings = false
        func window() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && $0.frame.height > 300 && ($0.identifier?.rawValue.contains("Settings") ?? false) == inSettings }
        }
        for step in script.split(separator: ";") {
            let w = step.split(separator: " ").map(String.init)
            guard let command = w.first else { continue }
            switch command {
            case "tab": if let t = InspectorTab.allCases.first(where: { $0.rawValue.lowercased() == w[1] }) { model.inspectorTab = t }
            case "compare": if let c = CompareMode.allCases.first(where: { $0.rawValue.lowercased() == w[1] }) { model.compareMode = c }
            case "preset": model.selectedPresetID = w[1]
            case "aspect": if let a = CropAspect(rawValue: w[1]) { model.setCropAspect(a) }
            case "select" where w[1] == "all": model.selectAll()
            case "select": if let n = Int(w[1]), n < model.visibleItems.count { model.select(model.visibleItems[n].url, modifiers: []) }
            case "size": if let win = window(), let x = Double(w[1]), let y = Double(w[2]) { win.setContentSize(NSSize(width: x, height: y)) }
            case "settings":   // opens the Settings window; the next commands act on it until "main"
                if let menu = NSApp.mainMenu?.item(at: 0)?.submenu, let i = menu.items.firstIndex(where: { $0.title.hasPrefix("Settings") }) {
                    menu.performActionForItem(at: i)
                }
                try? await Task.sleep(for: .seconds(1))
                inSettings = true
            case "main": inSettings = false
            case "tuned":      // waits for the finetuner, then appends its outcome to a file
                for _ in 0..<1200 where model.tuner.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                let t = RenderTuning.current
                let line = "\(w.dropFirst(2).joined(separator: " ")): parallel=\(t.parallel)/\(model.jobs.maxConcurrent) gpu=\(t.gpu) hevcSpeed=\(t.hevcSpeed) report=\(model.tuner.report?.lines.map(\.value) ?? []) message=\(model.tuner.message ?? "-")\n"
                if let h = FileHandle(forWritingAtPath: w[1]) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
                else { try? line.write(toFile: w[1], atomically: true, encoding: .utf8) }
            case "wait": try? await Task.sleep(for: .seconds(Double(w[1]) ?? 1))
            case "seek": model.player.seek(to: Double(w[1]) ?? 0)
            case "drag", "click":
                guard let win = window(), let size = win.contentView?.bounds.size else { continue }
                let v = w.dropFirst().compactMap(Double.init)
                let from = CGPoint(x: v[0] * size.width, y: (1 - v[1]) * size.height)
                let to = v.count > 3 ? CGPoint(x: v[2] * size.width, y: (1 - v[3]) * size.height) : from
                let target = win.contentView.flatMap { $0.hitTest($0.superview?.convert(from, from: nil) ?? from) }
                // A button's mouseDown waits for the mouse-up in its own event loop: press it instead.
                if let button = sequence(first: target, next: { $0?.superview }).prefix(4).lazy.compactMap({ $0 as? NSButton }).first {
                    button.performClick(nil)
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                func send(_ type: NSEvent.EventType, _ p: CGPoint) {
                    guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
                    // Straight to the view: an inactive window (screen locked) swallows clicks.
                    switch type {
                    case .leftMouseDown: target?.mouseDown(with: e)
                    case .leftMouseDragged: target?.mouseDragged(with: e)
                    default: target?.mouseUp(with: e)
                    }
                }
                send(.leftMouseDown, from)
                try? await Task.sleep(for: .milliseconds(40))
                if from != to {
                    for i in 1...12 {
                        let f = CGFloat(i) / 12
                        send(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * f, y: from.y + (to.y - from.y) * f))
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
                send(.leftMouseUp, to)
                try? await Task.sleep(for: .milliseconds(250))
            case "key", "type":
                guard let win = window() else { continue }
                let codes: [String: (String, UInt16)] = ["return": ("\r", 36), "esc": ("\u{1b}", 53), "space": (" ", 49), "tab": ("\t", 48)]
                let keys = command == "key" ? [codes[w[1]] ?? (w[1], 0)] : w[1].map { (String($0), UInt16(0)) }
                for (chars, code) in keys {
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: win.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                                    isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
                    }
                    try? await Task.sleep(for: .milliseconds(40))
                }
                try? await Task.sleep(for: .milliseconds(200))
            case "state":
                let i = model.focusedInfo, st = model.currentState
                let c = st.framing.userCrop(width: i?.width ?? 0, height: i?.height ?? 0)
                let responder = window()?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                let line = "\(w.dropFirst(2).joined(separator: " ")): tab=\(model.inspectorTab.rawValue) clip=\(model.focusedItem?.name ?? "-") crop=\(c.w)x\(c.h)+\(c.x)+\(c.y) aspect=\(st.framing.aspect.rawValue) "
                    + "in=\(st.inPoint.map { Fmt.timecode($0, fps: i?.fps ?? 30) } ?? "-") out=\(st.outPoint.map { Fmt.timecode($0, fps: i?.fps ?? 30) } ?? "-") "
                    + "t=\(Fmt.timecode(model.player.currentTime, fps: i?.fps ?? 30)) playing=\(model.player.isPlaying) focus=\(responder)\n"
                if let h = FileHandle(forWritingAtPath: w[1]) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
                else { try? line.write(toFile: w[1], atomically: true, encoding: .utf8) }
            case "shot":
                // AppKit cannot draw Metal layers into a bitmap, so the viewer briefly shows the
                // preview texture (read back top row first, as the display scans it) as an image.
                model.debugStill = model.renderer.snapshot()
                try? await Task.sleep(for: .milliseconds(150))
                if let content = window()?.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: w[1]))
                }
                model.debugStill = nil
            case "field":   // field <n> <text>: types into the n-th text field of the inspector, then Return
                guard let win = window(), let n = Int(w[1]) else { continue }
                var fields: [NSTextField] = []
                func collect(_ v: NSView) { if let f = v as? NSTextField, f.isEditable { fields.append(f) }; v.subviews.forEach(collect) }
                win.contentView.map(collect)
                func at(_ f: NSTextField) -> CGPoint { f.convert(CGPoint(x: f.bounds.midX, y: f.bounds.midY), to: nil) }
                fields = fields.filter { at($0).x > win.frame.width * 0.75 }
                    .sorted { abs(at($0).y - at($1).y) > 4 ? at($0).y > at($1).y : at($0).x < at($1).x }
                guard n < fields.count, win.makeFirstResponder(fields[n]), let editor = fields[n].currentEditor() as? NSTextView else { continue }
                editor.selectAll(nil)
                editor.insertText(w[2], replacementRange: editor.selectedRange())
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try? await Task.sleep(for: .milliseconds(300))
            case "start": model.go()
            case "start-export": model.export()
            case "quit-answer":   // asks to quit, then presses the alert button starting with this word
                // Run-loop timers, like a real ⌘Q: the main queue is not re-entrant while an alert is up.
                RunLoop.main.add(Timer(timeInterval: 0.1, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }, forMode: .common)
                RunLoop.main.add(Timer(timeInterval: 1.1, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        func press(_ v: NSView) { if let b = v as? NSButton, b.title.hasPrefix(w[1]) { b.performClick(nil) }; v.subviews.forEach(press) }
                        NSApp.modalWindow?.contentView.map(press)
                    }
                }, forMode: .common)
                try? await Task.sleep(for: .seconds(1.6))
            case "go", "export":
                command == "go" ? model.go() : model.export()
                try? await Task.sleep(for: .milliseconds(500))
                for _ in 0..<1200 where model.jobs.activeCount > 0 { try? await Task.sleep(for: .milliseconds(100)) }
                let report = model.jobs.jobs.map { "\($0.title) \($0.presetName) [\($0.engine)] \($0.state) → \($0.outputs.map(\.path))" }
                try? (report.joined(separator: "\n") + "\n").write(toFile: w[1], atomically: true, encoding: .utf8)
            case "debug": try? model.renderer.debugState.write(toFile: w[1], atomically: true, encoding: .utf8)
            case "quit": NSApp.terminate(nil)
            default: break
            }
        }
    }

    static func scheduleIfRequested(model: AppModel) {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let script = args["demoScript"] as? String {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                await run(script: script, model: model)
            }
        }
    }
}
