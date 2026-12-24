import AppKit
import Foundation

enum AppPaths {
    static let appSupport: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipGrade", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let userLUTs: URL = {
        let u = appSupport.appendingPathComponent("LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let caches: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipGrade", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let posterCache: URL = {
        let u = caches.appendingPathComponent("posters", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let exportLUTs: URL = {
        let u = caches.appendingPathComponent("export-luts", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static var bundledLUTs: URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("LUTs"),
           FileManager.default.fileExists(atPath: r.path) { return r }
        return nil
    }
}

enum FFmpegLocator {
    static let defaultsKey = "ffmpegPath"

    /// The copy inside ClipGrade.app; it brings its own libraries, so nothing else needs installing.
    static func bundled(_ tool: String = "ffmpeg") -> URL? {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(tool)")
        return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
    }

    static func find(tool: String = "ffmpeg") -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if tool == "ffmpeg", let custom = UserDefaults.standard.string(forKey: defaultsKey), !custom.isEmpty {
            candidates.append(custom)
        }
        if let bundled = bundled(tool) { candidates.append(bundled.path) }
        candidates += ["/opt/homebrew/bin/\(tool)", "/usr/local/bin/\(tool)", "/usr/bin/\(tool)"]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/\(tool)")
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
}

enum Fmt {
    /// Non-drop timecode, HH:MM:SS:FF.
    static func timecode(_ t: Double, fps: Double) -> String {
        guard t.isFinite else { return "--:--:--:--" }
        let base = max(Int(fps.rounded()), 1)
        let total = max(FrameClock(fps: fps).index(at: t), 0), secs = total / base
        return String(format: "%02d:%02d:%02d:%02d", secs / 3600, (secs / 60) % 60, secs % 60, total % base)
    }
    /// Accepts timecode ("00:00:08:22"), "1:02.5", or plain seconds ("8.74", "8.74s").
    static func parseTime(_ text: String, fps: Double) -> Double? {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: "s ").union(.whitespacesAndNewlines))
            .replacingOccurrences(of: ",", with: ".")
        let parts = t.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...4).contains(parts.count), !parts.contains(where: { $0 == nil || !$0!.isFinite || $0! < 0 }) else { return nil }
        let v = parts.compactMap { $0 }
        let result: Double
        if v.count == 4 {
            let frames = ((v[0] * 60 + v[1]) * 60 + v[2]) * max(fps.rounded(), 1) + v[3]
            guard frames < 1e9 else { return nil }
            result = FrameClock(fps: fps).time(Int(frames))
        } else {
            result = v.reduce(0) { $0 * 60 + $1 }
        }
        return result < 1e7 ? result : nil
    }
    static func duration(_ t: Double) -> String {
        guard t.isFinite, t > 0 else { return "0:00" }
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
    static func seconds(_ t: Double) -> String { String(format: "%.2fs", t) }
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func bitrate(_ bps: Double) -> String {
        bps >= 1_000_000 ? String(format: "%.1f Mbps", bps / 1_000_000) : String(format: "%.0f kbps", bps / 1000)
    }
    static func fps(_ f: Double) -> String {
        abs(f - f.rounded()) < 0.01 ? String(format: "%.0f", f) : String(format: "%.2f", f)
    }
}

@MainActor
enum Finder {
    static func reveal(_ urls: [URL]) { NSWorkspace.shared.activateFileViewerSelecting(urls) }
}

extension URL {
    var isDirectoryURL: Bool { (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false }
}

import SwiftUI
/// The SDK's `@State` is a macro whose plugin ships only with full Xcode; this
/// alias uses the underlying property wrapper so the app builds with the
/// Command Line Tools alone.
typealias ViewState<Value> = SwiftUI.State<Value>
