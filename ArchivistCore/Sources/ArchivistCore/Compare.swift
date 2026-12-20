import Foundation

public struct Changes: Sendable {
    public var copy: [Entry] = []
    public var makeDirs: [Entry] = []
    public var retire: [String] = []
    public var unchanged = 0
    public var new = Set<String>()
    public var dirs: [Entry] = []

    public var bytes: Int64 { copy.reduce(0) { $0 + $1.size } }
}

public enum Compare {
    public static func changes(source: [Entry], destination: [Entry], mtimeWindow: Double, unreadable: [String] = []) -> Changes {
        var dest: [String: Entry] = [:]
        dest.reserveCapacity(destination.count)
        for e in destination { dest[e.path] = e }

        var c = Changes()
        var seen = Set<String>()
        seen.reserveCapacity(source.count)
        for s in source {
            seen.insert(s.path)
            let d = dest[s.path]
            switch s.kind {
            case .directory:
                c.dirs.append(s)
                if let d, d.kind == .directory { continue }
                if d != nil { c.retire.append(s.path) }
                c.makeDirs.append(s)
            case .file, .symlink:
                if let d, d.kind == s.kind, d.size == s.size, abs(d.mtime - s.mtime) <= mtimeWindow {
                    c.unchanged += 1
                    continue
                }
                if let d, d.kind != s.kind { c.retire.append(s.path) }
                if d == nil { c.new.insert(s.path) }
                c.copy.append(s)
            case .other:
                continue
            }
        }
        for d in destination where !seen.contains(d.path) {
            if unreadable.contains(where: { d.path == $0 || d.path.hasPrefix($0 + "/") }) { continue }
            let parent = (d.path as NSString).deletingLastPathComponent
            if !parent.isEmpty && !seen.contains(parent) { continue }
            c.retire.append(d.path)
        }
        return c
    }
}
