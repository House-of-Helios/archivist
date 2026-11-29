import ArchivistCore
import Foundation

/// Everything known about one source folder, in one record (SOUL rule 12). Before this, a row's
/// status was put together from six writers and eight stored pieces (the walk's survey, the
/// saved counts, the run's leftovers, the job's last start, skipped, in-use and problem lists,
/// two reset keys), and each fix to one path left a sibling path wrong.
///
/// Two writers only: a count finished (`JobStore.walked`) and a backup finished
/// (`JobStore.ran`). One reader: `JobStore.folder(_:_:)`. Each piece carries the setup it was made
/// under (the folder, its rules, its place at the destination); a piece made under another setup
/// simply does not count when read, so nothing ever has to be reset.
struct FolderState: Codable {
    var size: Survey?            // files and bytes in the source, from the last count or backup
    var compare: Survey?         // compared with the destination
    var compareSetup = ""
    var compared: Date?          // when: counted again once older than JobStore.recheckAfter
    var run: FolderRun?          // the last backup of this folder that ended cleanly
    var runSetup = ""
}

/// What one clean backup of a folder left for next time, and when it ran.
struct FolderRun: Codable {
    var start: Date
    var end: Date
    var unreadable: [String]     // files the source refused to give
    var inUse: [String]          // files that kept changing all through the copy
    var problems: [String]       // everything else it noted (icons, files deleted meanwhile)
}

/// What a folder's row shows, made in one place from its record.
struct FolderView {
    var size: Survey?
    var compare: Survey?         // nil: not compared under the current setup
    var checked: Date?           // when that comparison was made
    var current = false          // green "current": backed up; whatever is left waits in the ⓘ for next time
    var groups: [FileGroup] = [] // the ⓘ
    /// Bytes the next backup will copy (the space it needs), files left last time included.
    var needed: Int64 { compare?.bytesToCopy ?? 0 }
}

extension JobStore {
    /// What a folder's comparison and last run are tied to: where it goes and what is left out.
    static func setup(_ job: Job, _ s: Source) -> String { (job.target(for: s) ?? "") + "|" + rules(job, s) }

    /// Writer 1: a count finished (or its size is known). A compared survey replaces the comparison.
    func walked(_ job: Job, _ s: Source, _ v: Survey) {
        var f = folders[s.id] ?? FolderState()
        f.size = v
        if v.compared { f.compare = v; f.compareSetup = JobStore.setup(job, s); f.compared = Date() }
        folders[s.id] = f
    }

    /// Writer 2: a backup of this folder ended cleanly. What it left is the new comparison: the
    /// run had just compared every file, so the row needs no walk to know.
    func ran(_ job: Job, _ s: Source, _ run: FolderRun, after v: Survey) {
        let setup = JobStore.setup(job, s)
        folders[s.id] = FolderState(size: v, compare: v, compareSetup: setup, compared: run.end, run: run, runSetup: setup)
    }

    /// The one reader: everything a row shows comes from here.
    func folder(_ job: Job, _ s: Source) -> FolderView {
        guard let f = folders[s.id] else { return FolderView() }
        let setup = JobStore.setup(job, s)
        let compare = f.compareSetup == setup ? f.compare : nil
        let run = f.runSetup == setup ? f.run : nil
        var view = FolderView(size: f.size ?? compare, compare: compare, checked: compare == nil ? nil : f.compared)
        guard let c = compare else { return view }
        // Current: the last backup of this folder ran to its end under this setup (Time Machine and
        // CCC show the last backup's result, not a live count). What it could not copy (open,
        // unreadable) and what changed since go in the ⓘ: the next backup takes them. Without a
        // backup yet, a folder is current only when the destination already holds all of it.
        view.current = c.destinationExists && (run != nil || (c.toCopy == 0 && c.toRetire == 0))
        guard let r = run, view.current else { return view }
        // A full list of what is left (up to Survey.pendingLimit files) drops files since copied or gone.
        let complete = c.pending.count == c.toCopy, left = Set(c.pending.keys)
        let refused = complete ? Set(r.unreadable).intersection(left) : Set(r.unreadable)
        let open = (complete ? Set(r.inUse).intersection(left) : Set(r.inUse)).subtracting(refused)
        let later = left.subtracting(refused).subtracting(open)
        let newer = complete ? later.count : max(later.count, c.toCopy - refused.count - open.count)
        let problems = r.problems.filter { p in !r.unreadable.contains { p.hasPrefix("copy " + $0 + ": ") } }   // said once, in the unreadable group
        let sorted = ProblemWords.groups(problems)
        view.groups = InfoCard.groups(live: open.sorted(), unreadable: refused.sorted(), changed: later.sorted(), changedCount: newer, deleted: c.toRetire)
            + sorted.groups + sorted.other.map { FileGroup(sentence: $0, paths: []) }
        return view
    }

    /// A network share sends no change notes, so a comparison this old is counted again, quietly,
    /// while its tab is open: the row keeps its words until the new count lands.
    static let recheckAfter: TimeInterval = 2 * 3600

    /// Its comparison holds under this setup but is older than `recheckAfter`.
    func stale(_ job: Job, _ s: Source) -> Bool {
        guard !s.skip, !missing.contains(s.id), let f = folders[s.id], f.compareSetup == JobStore.setup(job, s),
              f.compare != nil, let t = f.compared else { return false }
        return Date().timeIntervalSince(t) > JobStore.recheckAfter
    }

    /// A folder's comparison if it holds under the current setup, else its size alone.
    func survey(_ job: Job, _ s: Source) -> Survey? {
        guard let f = folders[s.id] else { return nil }
        if f.compareSetup == JobStore.setup(job, s), let c = f.compare { return c }
        guard var size = f.size ?? f.compare else { return nil }
        size.compared = false
        return size
    }

    /// Every folder's survey (for sizes, the plan at Start and the bar).
    var surveys: [Source.ID: Survey] {
        var out: [Source.ID: Survey] = [:]
        for j in jobs { for s in j.sources { if let v = survey(j, s) { out[s.id] = v } } }
        return out
    }

    /// The records on disk, written whenever a count or a backup finishes: a reopened or updated
    /// app shows every folder's state at once.
    func saveFolders() {
        guard foldersFile.path != "/dev/null" else { return }
        let ids = Set(jobs.flatMap { $0.sources.map(\.id) })
        let out = Dictionary(uniqueKeysWithValues: folders.filter { ids.contains($0.key) }.map { ($0.key.uuidString, $0.value) })
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(out) { try? data.write(to: foldersFile, options: .atomic) }
    }
}
