import Foundation

/// Hands out output file names that no other render uses. A name is taken from the moment a render is
/// planned, not when its file appears: a job can wait in the queue for minutes before it writes anything.
final class OutputNames: @unchecked Sendable {
    private let lock = NSLock()
    private var reserved: Set<String> = []

    /// `base.ext`, or `base_v2.ext` and so on if that is on disk or reserved. Keeps it until `release`.
    func reserve(_ dir: URL, _ base: String, _ ext: String) -> URL {
        lock.withLock {
            var url = dir.appendingPathComponent("\(base).\(ext)")
            var n = 2
            while reserved.contains(Self.key(url)) || FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent("\(base)_v\(n).\(ext)"); n += 1
            }
            reserved.insert(Self.key(url))
            return url
        }
    }

    /// Call once per render, when its files are complete or removed.
    func release(_ urls: [URL]) {
        lock.withLock { for u in urls { reserved.remove(Self.key(u)) } }
    }

    /// Mac disks usually ignore case, and a folder can be reached through a symlink.
    private static func key(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path.lowercased()
    }
}
