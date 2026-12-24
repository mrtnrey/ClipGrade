import Foundation

/// Finds .cube files in: the browsed folder's `luts/` (and its parent's),
/// ~/Library/Application Support/ClipGrade/LUTs, and the app bundle.
final class LUTLibrary: @unchecked Sendable {
    static let shared = LUTLibrary()

    struct Entry: Hashable, Identifiable, Sendable {
        let name: String
        let url: URL
        let source: String
        var note: String?       // built-in LUTs only: the footage it is for
        var id: String { name }
    }

    private let lock = NSLock()
    private var _entries: [Entry] = []
    private var cache: [URL: (stamp: Date, lut: LUT3D)] = [:]

    var entries: [Entry] { lock.withLock { _entries } }

    func reload(folderDirs: [URL]) {
        var dirs: [(URL, String)] = folderDirs.map { ($0, "Folder") }
        dirs.append((AppPaths.userLUTs, "Library"))
        if let b = AppPaths.bundledLUTs { dirs.append((b, "Built-in")) }
        var seen = Set<String>()
        var found: [Entry] = []
        let fm = FileManager.default
        for (dir, source) in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for f in files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })
            where f.pathExtension.lowercased() == "cube" {
                let name = f.deletingPathExtension().lastPathComponent
                if seen.insert(name).inserted { 
                    found.append(Entry(name: name, url: f, source: source, note: dir == AppPaths.bundledLUTs ? Self.note(in: f) : nil))
                }
            }
        }
        lock.withLock { _entries = found }
    }

    /// The first comment line of a .cube file, without reading the whole file.
    static func note(in url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 1024) else { return nil }
        return String(decoding: head, as: UTF8.self).split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
    }

    func entry(named name: String?) -> Entry? {
        guard let name else { return nil }
        return entries.first { $0.name == name }
    }

    func stamp(named name: String?) -> Date? {
        guard let e = entry(named: name) else { return nil }
        return (try? e.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    func lut(named name: String?) -> LUT3D? {
        guard let e = entry(named: name) else { return nil }
        let stamp = (try? e.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let hit = lock.withLock({ cache[e.url] }), hit.stamp == stamp { return hit.lut }
        guard let lut = try? LUT3D.load(from: e.url) else { return nil }
        lock.withLock { cache[e.url] = (stamp, lut) }
        return lut
    }
}
