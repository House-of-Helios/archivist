import ArchivistCore
import Foundation

struct FolderState: Codable {
    var size: Survey?
    var compare: Survey?
    var compareSetup = ""
    var compared: Date?
    var run: FolderRun?
    var runSetup = ""
}

struct FolderRun: Codable {
    var start: Date
    var end: Date
    var unreadable: [String]
    var inUse: [String]
    var problems: [String]
}

struct FolderView {
    var size: Survey?
    var compare: Survey?
    var checked: Date?
    var current = false
    var groups: [FileGroup] = []
    var needed: Int64 { compare?.bytesToCopy ?? 0 }
}

extension JobStore {
    static func setup(_ job: Job, _ s: Source) -> String { (job.target(for: s) ?? "") + "|" + rules(job, s) }

    func walked(_ job: Job, _ s: Source, _ v: Survey) {
        var f = folders[s.id] ?? FolderState()
        f.size = v
        if v.compared { f.compare = v; f.compareSetup = JobStore.setup(job, s); f.compared = Date() }
        folders[s.id] = f
    }

    func ran(_ job: Job, _ s: Source, _ run: FolderRun, after v: Survey) {
        let setup = JobStore.setup(job, s)
        folders[s.id] = FolderState(size: v, compare: v, compareSetup: setup, compared: run.end, run: run, runSetup: setup)
    }

    func folder(_ job: Job, _ s: Source) -> FolderView {
        guard let f = folders[s.id] else { return FolderView() }
        let setup = JobStore.setup(job, s)
        let compare = f.compareSetup == setup ? f.compare : nil
        let run = f.runSetup == setup ? f.run : nil
        var view = FolderView(size: f.size ?? compare, compare: compare, checked: compare == nil ? nil : f.compared)
        guard let c = compare else { return view }
        view.current = c.destinationExists && (run != nil || (c.toCopy == 0 && c.toRetire == 0))
        guard let r = run, view.current else { return view }
        let complete = c.pending.count == c.toCopy, left = Set(c.pending.keys)
        let refused = complete ? Set(r.unreadable).intersection(left) : Set(r.unreadable)
        let open = (complete ? Set(r.inUse).intersection(left) : Set(r.inUse)).subtracting(refused)
        let later = left.subtracting(refused).subtracting(open)
        let newer = complete ? later.count : max(later.count, c.toCopy - refused.count - open.count)
        let problems = r.problems.filter { p in !r.unreadable.contains { p.hasPrefix("copy " + $0 + ": ") } }
        let sorted = ProblemWords.groups(problems)
        view.groups = InfoCard.groups(live: open.sorted(), unreadable: refused.sorted(), changed: later.sorted(), changedCount: newer, deleted: c.toRetire)
            + sorted.groups + sorted.other.map { FileGroup(sentence: $0, paths: []) }
        return view
    }

    static let recheckAfter: TimeInterval = 2 * 3600

    func stale(_ job: Job, _ s: Source) -> Bool {
        guard !s.skip, !missing.contains(s.id), let f = folders[s.id], f.compareSetup == JobStore.setup(job, s),
              f.compare != nil, let t = f.compared else { return false }
        return Date().timeIntervalSince(t) > JobStore.recheckAfter
    }

    func survey(_ job: Job, _ s: Source) -> Survey? {
        guard let f = folders[s.id] else { return nil }
        if f.compareSetup == JobStore.setup(job, s), let c = f.compare { return c }
        guard var size = f.size ?? f.compare else { return nil }
        size.compared = false
        return size
    }

    var surveys: [Source.ID: Survey] {
        var out: [Source.ID: Survey] = [:]
        for j in jobs { for s in j.sources { if let v = survey(j, s) { out[s.id] = v } } }
        return out
    }

    func saveFolders() {
        guard foldersFile.path != "/dev/null" else { return }
        let ids = Set(jobs.flatMap { $0.sources.map(\.id) })
        let out = Dictionary(uniqueKeysWithValues: folders.filter { ids.contains($0.key) }.map { ($0.key.uuidString, $0.value) })
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(out) { try? data.write(to: foldersFile, options: .atomic) }
    }
}
