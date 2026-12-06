import Darwin
import Foundation
import os

/// How wide each lane runs, from the two drives (measured: SSDs gain from parallel small-file copies, spinning disks don't).
public struct Lanes: Sendable, Equatable {
    public var small: Int
    public var big: Int
    public var together: Bool       // run both lanes at once (never when a disk seeks)
    public var diskOrder: Bool      // sort small files by physical offset on the source

    public init(small: Int, big: Int, together: Bool, diskOrder: Bool) {
        self.small = small; self.big = big; self.together = together; self.diskOrder = diskOrder
    }

    public static func choose(source: DriveKind, destination: DriveKind) -> Lanes {
        if source == .network || destination == .network {
            return Lanes(small: 64, big: 2, together: true, diskOrder: false)       // §6; SMB/WiFi race: small 16 50 s, 32 37, 64 31, 128 28; big 1 35 s, 2 32 s (the link was full)
        }
        if source.seeks {
            return Lanes(small: 1, big: 1, together: false, diskOrder: true)        // §3b: disk order 2.7-4x
        }
        if destination.seeks {
            return Lanes(small: 1, big: 1, together: false, diskOrder: false)       // §3 + race: one stream beat two onto SMR
        }
        return Lanes(small: 8, big: 2, together: true, diskOrder: false)            // §1-2: 8 small, 1-2 big
    }
}

public struct Options: Sendable {
    public var excluded: Set<String> = []
    public var patterns: [String] = []       // names left out anywhere (`*.tmp`); destination copies of them are kept, not retired
    /// Finder's per-folder view settings: Finder rewrites them whenever a folder is opened, so
    /// copying them only fills _Archive with noise (seen on a first backup).
    public static let alwaysLeftOut = [".DS_Store"]
    public var dryRun = false
    public var sourceKind: DriveKind?
    public var destinationKind: DriveKind?
    public var lanes: Lanes?                 // override (bench, tests)
    public var bigFile: Int64 = 8 << 20      // at or above: the big-file lane
    public var allowClone = true             // tests turn it off to exercise the copy path on one volume
    /// The full drive flush at the end. A backup of several sources asks it only of the last:
    /// on a spinning or SMR drive each full flush empties the drive's whole cache. Earlier
    /// sources are still ordered by their write barriers (no half files after a crash).
    public var finalFlush = true
    public var threads: Int?                 // the person's own number of copies at once; nil = chosen by the drives
    /// Bench switch: run the big lane before the small one (one after the other). nil: the lanes decide.
    public var bigFirst: Bool?
    /// A write barrier per batch of 64 files. Off: on a spinning disk each one is a journal flush
    /// and head moves (HFS+ image: 1.95 s vs 1.5 s for 3,000 files; ditto 0.8 s). Crash safety comes
    /// from the run lock instead: a run that died has everything it wrote copied again.
    public var barrier = false
    /// A file new to the destination is written at its own name: nothing good can be lost there,
    /// and a half file from a crash is copied again (run lock). Replacements still go temp → rename.
    public var directNew = true
    public var callbackFrom: Int64 = 8 << 20  // files this big get the Stop callback (bench switch)
    /// Small files written with Archivist's own few calls instead of copyfile. nil: on for a
    /// network destination, where each call is a trip to the server (tests force it on).
    public var trimmedWrites: Bool?
    /// The source as the window just listed it (minutes old, same rules): the run starts copying
    /// at once instead of listing a big tree again (minutes over WiFi). The caller only passes it
    /// when nothing gets deleted at the destination (keepDeleted), so a stale list can at worst
    /// archive a file that appeared since, never remove one.
    public var sourceListing: (entries: [Entry], unreadable: [String])?
    /// Earlier versions. keepDeleted off: a file gone from the source is removed from the backup
    /// (a mirror). keepChanged off: a changed file is replaced in place.
    public var keepDeleted = true
    public var keepChanged = true
    /// One _Archive per backup: <pastRoot>/<stamp>/<pastSubfolder>/<path>. nil: <destination>/_Archive.
    public var pastRoot: String?
    public var pastSubfolder: String?
    public var stamp: String?          // shared by every source of one backup run
    public init() {}
}

public struct Progress: Sendable {
    /// finishing: every file has been dealt with (copied, linked, failed or left for next time);
    /// folder dates and the flush remain. The window shows "Finishing…" from here.
    public enum Stage: Sendable { case looking, copying, finishing }
    public var stage: Stage = .looking
    public var filesDone = 0, filesTotal = 0
    public var looked = 0                 // files found so far while the source is listed (stage .looking)
    public var lookedDestination = 0      // then the same at the destination: comparing has both halves
    public var bytesDone: Int64 = 0, bytesTotal: Int64 = 0
    /// The two kinds of work, apart: small files cost time per file, big files time per byte.
    public var smallDone = 0, smallTotal = 0
    public var bigBytesDone: Int64 = 0, bigBytesTotal: Int64 = 0
    /// Bytes of big files still being copied (counted as they go, not when the file is whole).
    public var inFlight: Int64 = 0
    public var current = ""
    public init() {}
}

public struct Report: Sendable {
    public var source: Drive
    public var destination: Drive
    public var lanes: Lanes
    public var copied = 0
    public var bytes: Int64 = 0
    public var retired = 0
    public var unchanged = 0
    public var problems: [String] = []
    public var failed: [String] = []      // relative paths of files that could not be copied (the window shows them apart)
    public var inUse: [String] = []       // changing all through the run (logs, databases): copied next time, not a problem
    /// After a run that ended cleanly: the source's file count, and the files it left for next time
    /// (failed, in use) with their dates and bytes, so the window can show the folder's state at
    /// once instead of walking the whole tree again to learn what the run already knew.
    public var sourceFiles = 0
    public var destinationFiles = 0       // files the destination held when compared (with sourceFiles: what was looked at)
    public var leftover: [String: Double] = [:]
    public var leftoverBytes: Int64 = 0
    public var seconds = 0.0
    public var pastFolder: String?
    public var stopped = false
    public var sourceGone = false         // the source drive went away mid-run: one message, not one per file
    public var sourceBytes: Int64 = 0     // everything the source holds (after leaving out): "Last backup: date, size"
}

/// Names Archivist owns at the destination root. Never compared, never copied over.
public enum Names {
    public static let past = "_📚archive"        // earlier versions, at the destination's top
    /// Earlier names: never treated as the person's files; the app renames them to `past` before a backup.
    public static let legacyPasts = ["_Past", "_Archive"]
    public static let state = ".archivist"
    public static let tempPrefix = ".archivist-tmp-"
}

public final class Engine {
    let source: String
    let destination: String
    let options: Options
    private let lock = NSLock()
    private var progress = Progress()
    private var problems: [String] = []
    private var failed: [String] = []
    private var inUse: [String] = []
    private var retired = 0
    private var copied = 0
    private var copiedBytes: Int64 = 0
    private var stamp = ""
    private var newPaths = Set<String>()
    private var deadRunStarted: Double?
    /// Files a dead run wrote: Archivist's own unfinished output, replaced without keeping a copy in _📚archive.
    private var suspect = Set<String>()
    private var inFlight: [UnsafeRawPointer: Int64] = [:]   // per copy in progress
    private var lastInFlightReport = Date.distantPast
    private var busy: [Entry] = []          // files that kept changing: tried again once at the end
    private var retryingBusy = false
    public var onProgress: ((Progress) -> Void)?
    private var stopped = false

    /// Stop after the files in flight: they finish and are renamed whole; nothing is left half-done.
    public func stop() { lock.lock(); stopped = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    public init(source: String, destination: String, options: Options = Options()) {
        // Absolute, always: a relative path has no "/" to stop the overlap walk at.
        // Symlinks resolved too, so the overlap check sees a destination that is a link into
        // the source (or the reverse) for what it is.
        self.source = Engine.resolved(URL(fileURLWithPath: source).standardizedFileURL.path)
        self.destination = Engine.resolved(URL(fileURLWithPath: destination).standardizedFileURL.path)
        var options = options
        options.pastRoot = options.pastRoot.map(Engine.resolvedAbove)   // folders above it may be links; it and below may not (Guard)
        self.options = options
    }

    /// The folder that holds `path` resolved, its own name kept: a link at `path` itself stays a
    /// link, and the guard refuses it (an earlier-versions folder swapped for a link before a run).
    static func resolvedAbove(_ path: String) -> String {
        resolved((path as NSString).deletingLastPathComponent) + "/" + (path as NSString).lastPathComponent
    }

    /// The real path, links followed; for a path not there yet, its nearest existing parent's
    /// real path with the rest added back.
    static func resolved(_ path: String) -> String {
        var head = path, tail: [String] = []
        while head != "/" && !head.isEmpty {
            if let r = realpath(head, nil) {
                defer { free(r) }
                return ([String(cString: r)] + tail.reversed()).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return path
    }

    // MARK: run

    public func run() throws -> Report {
        let start = Date()
        let src = try Drive.of(path: source, override: options.sourceKind)
        // A new destination folder is made, but only inside a folder that already exists.
        if !FileManager.default.fileExists(atPath: destination) && !options.dryRun {
            guard FileManager.default.fileExists(atPath: (destination as NSString).deletingLastPathComponent) else {
                throw ArchivistError.refused("The destination's parent folder doesn't exist: \((destination as NSString).deletingLastPathComponent)")
            }
            try makeDirs(destination)
        }
        let dst = try Drive.of(path: FileManager.default.fileExists(atPath: destination) ? destination
                               : (destination as NSString).deletingLastPathComponent, override: options.destinationKind)
        try refuseOverlap()
        let lanes = options.lanes ?? {
            var l = Lanes.choose(source: src.kind, destination: dst.kind)
            if let n = options.threads, n > 0 { l.small = n; l.big = max(1, min(n, 2)); l.together = n > 1 }
            return l
        }()

        let stateDir = destination + "/" + Names.state
        // A dry run reads both sides and writes nothing: no state folder, no lock, no cleanup.
        let lockFD: Int32 = options.dryRun ? -1 : try { try makeDirs(stateDir); return try takeRunLock(stateDir) }()
        defer { if lockFD >= 0 { releaseRunLock(lockFD, stateDir) } }
        // A dead run's mark outlives the run that found it until one finishes cleanly: a run
        // that is itself stopped must not let the next one trust the dead run's half files.
        let dirtyMark = stateDir + "/dirty-since"
        if !options.dryRun {
            if let text = try? String(contentsOfFile: dirtyMark, encoding: .utf8), let t = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                deadRunStarted = min(deadRunStarted ?? t, t)
            }
            if let t = deadRunStarted {
                let fd = Guard.open(dirtyMark, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if fd >= 0 { _ = "\(t)\n".withCString { write(fd, $0, strlen($0)) }; close(fd) }
            }
        }

        // Scans. AppleDouble `._` twins on FAT-family drives belong to macOS, not the person.
        let fat = Engine.fat
        // A source that is itself an Archivist backup keeps its own _Archive and .archivist: they
        // belong to that backup, so they are never copied (backing up a backup is normal; the
        // race found the old refusal copied nothing).
        // The earlier names (_Past, _Archive) count as Archivist's only in a source that is itself
        // a backup (it has .archivist): anywhere else they are the person's own folders (a race
        // found a folder's own _Past left out of every backup).
        var srcScanner = Survey.sourceScanner(source, excluded: options.excluded)   // the window's numbers use the same rule
        srcScanner.patterns = options.patterns + Options.alwaysLeftOut
        // The destination skips exactly what the source skips (plus our own folders), so every
        // destination entry the source also has is compared, and a stray symlink is retired.
        var dstScanner = TreeScanner(skipRootNames: srcScanner.skipRootNames.union([Names.past, Names.state]))
        dstScanner.skipAppleDouble = fat.contains(dst.fileSystem)
        dstScanner.patterns = options.patterns + Options.alwaysLeftOut // left out = not managed: never retired to _Past either
        dstScanner.excluded = options.excluded   // an Exclude row keeps its old backup as it is, never archived

        srcScanner.shouldStop = { [unowned self] in self.isStopped }
        srcScanner.onCount = { [unowned self] n in   // a live count while a big tree is listed
            self.lock.lock(); self.progress.looked = n; let p = self.progress; self.lock.unlock()
            self.onProgress?(p)
        }
        dstScanner.shouldStop = srcScanner.shouldStop
        dstScanner.onCount = { [unowned self] n in
            self.lock.lock(); self.progress.lookedDestination = n; let p = self.progress; self.lock.unlock()
            self.onProgress?(p)
        }
        var srcEntries: [Entry], srcProblems: [String], srcUnreadable: [String]
        if let given = options.sourceListing {
            srcEntries = given.entries; srcProblems = []; srcUnreadable = given.unreadable
            sourceACLsScanned = false   // looked up per copied file, whatever the listing asked
        } else {
            (srcEntries, srcProblems) = try srcScanner.scan(source)
            srcUnreadable = srcScanner.unreadable
            sourceACLsScanned = srcScanner.askedACL
        }
        // An old archive folder at the destination stays untouched, unless the source has a
        // folder of that name: then it is that folder's copy, and only the dated versions inside
        // it are Archivist's own (left alone, never "gone from the source").
        for name in Names.legacyPasts {
            if srcEntries.contains(where: { $0.path == name }) {
                dstScanner.excluded.formUnion(Past.versionNames(in: destination + "/" + name).map { name + "/" + $0 })
            } else { dstScanner.skipRootNames.insert(name) }
        }
        var (dstEntries, dstProblems) = FileManager.default.fileExists(atPath: destination) ? try dstScanner.scan(destination) : ([], [])
        let dstFileCount = dstEntries.reduce(0) { $0 + ($1.kind == .file ? 1 : 0) }
        problems += srcProblems
        problems += dstProblems
        // Stopped while scanning: a half scan must never decide what is gone. Nothing was written.
        if isStopped {
            var r = Report(source: src, destination: dst, lanes: lanes)
            r.problems = problems; r.stopped = true; r.seconds = Date().timeIntervalSince(start)
            return r
        }
        problems += srcScanner.otherVolumes.map { "\($0): another drive mounted here; not copied" }
        // An empty source next to a full backup is almost always a drive that is not there
        // (an unmounted share, a disconnected disk), never a wish to archive everything.
        if srcEntries.isEmpty && !dstEntries.isEmpty {
            throw ArchivistError.refused("The source has no files; the backup was left alone.")
        }
        // A source under /Volumes that is not a drive of its own (a share or disk not mounted,
        // its empty mount folder left on the Mac's disk) is not the source the backup was made of.
        if source.hasPrefix("/Volumes/"), src.mountPoint == "/" || src.mountPoint == "/System/Volumes/Data",
           !dstEntries.isEmpty {
            throw ArchivistError.refused("The source's drive is not connected; the backup was left alone.")
        }
        // Temp files from a run that died are Archivist's own and never complete: remove them.
        func isTemp(_ path: String) -> Bool {
            (path as NSString).lastPathComponent.range(of: "^\\" + Names.tempPrefix + "[0-9A-F]{8}$", options: .regularExpression) != nil
        }
        if !options.dryRun { for e in dstEntries where isTemp(e.path) { Guard.unlink(destination + "/" + e.path) } }
        if let since = deadRunStarted {   // a run died mid-way: its files are suspect until copied again
            for e in dstEntries where e.kind == .file {
                var st = stat()
                if lstat(destination + "/" + e.path, &st) == 0 && Double(st.st_ctimespec.tv_sec) >= since { suspect.insert(e.path) }
            }
            dstEntries.removeAll { suspect.contains($0.path) }
        }
        dstEntries.removeAll { isTemp($0.path) }

        // A destination that folds case (or Unicode form) holds one file where the source has two
        // ("Report.txt" and "report.txt"): they would overwrite each other every run. The second is
        // left out and named.
        if pathconf(FileManager.default.fileExists(atPath: destination) ? destination : (destination as NSString).deletingLastPathComponent, _PC_CASE_SENSITIVE) == 0 {
            var seen: [String: String] = [:], clash: Set<String> = []
            for e in srcEntries {
                let k = e.path.precomposedStringWithCanonicalMapping.lowercased()
                if let first = seen[k], first != e.path { clash.insert(e.path); problems.append("\(e.path): the destination can't tell it from \(first) (same name but for case); left out") }
                else { seen[k] = e.path }
            }
            if !clash.isEmpty { srcEntries.removeAll { e in clash.contains { e.path == $0 || e.path.hasPrefix($0 + "/") } } }
        }
        var changes = Compare.changes(source: srcEntries, destination: dstEntries,
                                      mtimeWindow: src.mtimeWindow(with: dst), unreadable: srcUnreadable)
        // A destination folder that could not be read is left alone too: nothing copied into it,
        // nothing moved out of it.
        if !dstScanner.unreadable.isEmpty {
            func underUnreadable(_ p: String) -> Bool { dstScanner.unreadable.contains { p == $0 || p.hasPrefix($0 + "/") } }
            changes.copy.removeAll { underUnreadable($0.path) }
            changes.makeDirs.removeAll { underUnreadable($0.path) }
            changes.retire.removeAll { underUnreadable($0) }
        }
        // A folder's custom icon lives in the resource fork of its "Icon\r" file, which size and date
        // don't see: one copied without it (a failed fork over SMB) looked unchanged forever and the
        // folder stayed iconless (the Mini, 2026-11-28). They are few: each is checked, and one whose
        // fork is missing or differs is copied again.
        let queued = Set(changes.copy.map(\.path))
        for e in srcEntries where e.kind == .file && (e.path as NSString).lastPathComponent == "Icon\r" && !queued.contains(e.path) {
            let want = getxattr(source + "/" + e.path, XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW)
            guard want > 0 else { continue }
            if getxattr(destination + "/" + e.path, XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW) != want {
                changes.copy.append(e); changes.unchanged -= 1
            }
        }
        var report = Report(source: src, destination: dst, lanes: lanes, unchanged: changes.unchanged)
        report.sourceBytes = srcEntries.reduce(0) { $0 + ($1.kind == .file ? $1.size : 0) }
        // Not enough room: say so before writing anything (a full disk once took 10 minutes of
        // failing file by file).
        var fs = statfs()
        if statfs(destination, &fs) == 0 {
            let free = Int64(fs.f_bavail) * Int64(fs.f_bsize)
            if changes.bytes > free && !src.canClone(to: dst) {
                throw ArchivistError.refused("Not enough space on \(dst.name): this backup needs \(ByteCountFormatter.string(fromByteCount: changes.bytes, countStyle: .file)), \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) is free.")
            }
        }
        if options.dryRun {
            report.copied = changes.copy.count
            report.bytes = changes.bytes
            report.retired = changes.retire.count
            report.seconds = Date().timeIntervalSince(start)
            return report
        }

        stamp = options.stamp ?? Past.stampFormat.string(from: start)

        // 1. Retire what is gone or changed kind. 2. Folders. 3. Files. 4. Hard links. 5. Folder dates.
        let inSource = Set(srcEntries.map(\.path))
        // Mirror mode deletes what is gone. Most of a backup gone at once is a source that is
        // not what it seems (a partial listing, the wrong folder), never a wish: refuse.
        let goneCount = changes.retire.filter { !inSource.contains($0) }.count
        if !options.keepDeleted, goneCount > 100, goneCount * 2 > dstEntries.count {
            throw ArchivistError.refused("More than half the backup would be removed (\(goneCount) items); nothing was changed. Check the source, or keep deleted files in Settings.")
        }
        for path in changes.retire where !isStopped { retire(path, gone: !inSource.contains(path)) }
        // Never write through something that is not a real folder (a symlink, a file): a refused
        // folder takes everything under it out of the run.
        // A folder swapped for a link after this check: every write below goes through Guard and
        // fails rather than follow it.
        var refused: [String] = []
        func underRefused(_ path: String) -> Bool { refused.contains { path == $0 || path.hasPrefix($0 + "/") } }
        for d in changes.makeDirs where !underRefused(d.path) {
            let p = destination + "/" + d.path
            allowWriting((p as NSString).deletingLastPathComponent)
            if Guard.mkdir(p, 0o700) != 0 {
                var st = stat()
                if errno == ENOSPC { note(ArchivistError.refused("The destination is full; stopped.")); stop(); break }
                if errno != EEXIST || lstat(p, &st) != 0 || st.st_mode & S_IFMT != S_IFDIR {
                    refused.append(d.path)
                    note(ArchivistError.refused("\(d.path): the destination has something other than a folder here; left alone"))
                }
            }
        }
        if !refused.isEmpty {
            changes.copy.removeAll { underRefused($0.path) }
            changes.dirs.removeAll { underRefused($0.path) }
        }

        // Folders this run writes into must be writable (a read-only source folder arrived
        // read-only); their real modes go back on in the metadata pass at the end.
        for dir in Set((changes.copy.map(\.path) + changes.retire).map { ($0 as NSString).deletingLastPathComponent }) {
            allowWriting(destination + "/" + dir)
        }
        newPaths = changes.new.subtracting(suspect)   // something is there: replace it via temp → rename, never in place
        progress.filesTotal = changes.copy.count
        progress.bytesTotal = changes.bytes
        progress.stage = .copying
        onProgress?(progress)
        let cloneOK = options.allowClone && src.canClone(to: dst)
        trimmed = options.trimmedWrites ?? (dst.kind == .network)
        _ = Engine.fileLimitRaised

        // Hard links: the first path of each inode is copied, the rest are linked to it after.
        var firstOfInode: [UInt64: String] = [:]
        var linkLater: [(Entry, String)] = []
        var jobs: [Entry] = []
        for e in changes.copy {
            if e.kind == .file && e.links > 1 {
                if let first = firstOfInode[e.inode] { linkLater.append((e, first)); continue }
                firstOfInode[e.inode] = e.path
            }
            jobs.append(e)
        }
        // Hard-link groups whose first member is unchanged still link to it.
        for e in srcEntries where e.kind == .file && e.links > 1 && firstOfInode[e.inode] == nil {
            firstOfInode[e.inode] = e.path
        }

        var small = jobs.filter { $0.size < options.bigFile }
        let big = jobs.filter { $0.size >= options.bigFile }
        lock.lock()
        progress.smallTotal = small.count + linkLater.count
        progress.bigBytesTotal = big.reduce(0) { $0 + $1.size }
        lock.unlock()
        if lanes.diskOrder { small = sortedByDiskOffset(small) }

        if let bigFirst = options.bigFirst {
            if bigFirst { runLane(big, width: lanes.big, cloneOK: cloneOK); runLane(small, width: lanes.small, cloneOK: cloneOK) }
            else { runLane(small, width: lanes.small, cloneOK: cloneOK); runLane(big, width: lanes.big, cloneOK: cloneOK) }
        } else if lanes.together {
            let g = DispatchGroup()
            DispatchQueue.global().async(group: g) { self.runLane(small, width: lanes.small, cloneOK: cloneOK) }
            DispatchQueue.global().async(group: g) { self.runLane(big, width: lanes.big, cloneOK: cloneOK) }
            g.wait()
        } else {
            runLane(small, width: lanes.small, cloneOK: cloneOK)
            runLane(big, width: lanes.big, cloneOK: cloneOK)
        }

        if isStopped {   // stopped: finished files are already renamed whole; flush them and go
            fullSync(lockFD)
            report.copied = copied; report.bytes = copiedBytes; report.retired = retired
            report.problems = problems; report.failed = failed; report.inUse = inUse; report.seconds = Date().timeIntervalSince(start); report.stopped = true
            report.sourceGone = sourceGone
            report.pastFolder = retired > 0 ? pastFolder : nil
            return report
        }
        if !busy.isEmpty && !isStopped {   // a file in use may be closed by now (an editor saving, git writing)
            retryingBusy = true
            runLane(busy, width: 1, cloneOK: cloneOK)
        }
        for (e, first) in linkLater { link(e, to: firstOfInode[e.inode] ?? first) }
        // Every file dealt with: copied, linked, failed or left for next time. The counts close
        // here, so the % reaches 100 and the window says "Finishing…" for the folder dates and
        // the flush (failed and busy files never counted as done before, and the run sat at 98%).
        lock.lock()
        progress.filesDone = progress.filesTotal; progress.bytesDone = progress.bytesTotal
        progress.smallDone = progress.smallTotal; progress.bigBytesDone = progress.bigBytesTotal
        progress.inFlight = 0; progress.stage = .finishing
        let closed = progress
        lock.unlock()
        onProgress?(closed)

        // Folder dates and metadata last (writing files inside changed them), deepest level
        // first: a parent's mode or ACL may shut its children once applied. Within a level the
        // folders go in parallel, as wide as the small lanes: one at a time, 41,893 folders over
        // SMB on WiFi took longer than their 100k files.
        let levels = Dictionary(grouping: changes.dirs) { $0.path.utf8.filter { $0 == UInt8(ascii: "/") }.count }
        for depth in levels.keys.sorted(by: >) where !isStopped {
            let dirs = levels[depth]!
            let nextDir = NSLock(); var dirIndex = 0
            TreeScanner.onThreads(max(1, min(lanes.small, dirs.count))) {
                while !self.isStopped {
                    nextDir.lock(); let i = dirIndex; dirIndex += 1; nextDir.unlock()
                    guard i < dirs.count else { return }
                    let s = self.source + "/" + dirs[i].path, t = self.destination + "/" + dirs[i].path
                    if Guard.copyMetadata(from: s, to: t, COPYFILE_METADATA) != 0 {
                        self.note(ArchivistError.io("copyfile metadata", t, errno))
                    }
                }
            }
        }
        // The top folder too, last of all: its own dates and Finder details, among them the "has a
        // custom icon" flag (the backed-up HouseOfHelios folder lost its icon). Not for a whole
        // drive: a volume's root is no folder to copy.
        if !isStopped && source != src.mountPoint,
           Guard.copyMetadata(from: source, to: destination, COPYFILE_METADATA) != 0 {
            note(ArchivistError.io("copyfile metadata", destination, errno))
        }
        // The lock goes once this returns: what it guarded must be on the disk. A barrier is enough
        // on APFS; elsewhere (HFS+, exFAT, many USB bridges) it may do nothing, so a full flush.
        if options.finalFlush || dst.fileSystem != "apfs" { fullSync(lockFD) } else { barrierSync(lockFD) }

        report.copied = copied
        report.bytes = copiedBytes
        report.retired = retired
        report.problems = problems
        report.failed = failed
        report.inUse = inUse
        report.seconds = Date().timeIntervalSince(start)
        report.stopped = isStopped
        if !isStopped && !sourceGone { Guard.unlink(dirtyMark) }   // every suspect file was copied again
        report.sourceFiles = srcEntries.reduce(0) { $0 + ($1.kind == .file ? 1 : 0) }
        report.destinationFiles = dstFileCount
        let byPath = Dictionary(srcEntries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        for p in failed { if let e = byPath[p] { report.leftover[p] = e.mtime; report.leftoverBytes += e.size } }
        for p in inUse {   // its date now, not as listed: it changed while the run went on
            var st = stat()
            let now = lstat(source + "/" + p, &st) == 0 ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : Date().timeIntervalSince1970
            report.leftover[p] = now; report.leftoverBytes += byPath[p]?.size ?? 0
        }
        report.pastFolder = retired > 0 ? pastFolder : nil
        return report
    }

    // MARK: lanes


    private var sourceACLsScanned = true

    /// Which install of Archivist holds a run lock: a random id made once and kept in this Mac's
    /// preferences. No name of the Mac, nothing personal, no network (ProcessInfo.hostName asked
    /// macOS for local-network access; a Mac's name has no place in a backup's files).
    static let machineName: String = {
        let key = "archivist.installID", d = UserDefaults.standard
        if let id = d.string(forKey: key) { return id }
        let id = UUID().uuidString
        d.set(id, forKey: key)
        return id
    }()
    static let fat: Set = ["exfat", "msdos"]   // no xattrs: AppleDouble `._` twins stand in
    private var trimmed = false
    private var sourceGone = false

    /// A failed read: did the whole source go (a share dropped, a disk unplugged)? Then the run
    /// stops with one message instead of a problem per file (28,061 seen for one pulled share).
    private func sourceVanished() -> Bool {
        guard access(source, F_OK) != 0 else { return false }
        lock.lock(); let first = !sourceGone; sourceGone = true; lock.unlock()
        if first { note(ArchivistError.refused("The source was disconnected partway. Start again when it is back.")) }
        stop()
        return true
    }

    /// 64 lanes each hold a source, a destination and a batch file open: past the 256 open
    /// files a process starts with. Raised once to what the system allows.
    static let fileLimitRaised: Bool = {
        var l = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &l) == 0 else { return false }
        l.rlim_cur = min(l.rlim_max, rlim_t(OPEN_MAX))
        return setrlimit(RLIMIT_NOFILE, &l) == 0
    }()

    /// Whether the source itself refuses to be read (the file's problem) rather than the
    /// destination refusing the write (the drive's problem): the window tells them apart.
    static func cannotRead(_ path: String, kind: EntryKind) -> Bool {
        if kind == .symlink {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            return readlink(path, &buf, buf.count) < 0
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 { return true }
        close(fd)
        return false
    }

    /// The bits a new file's mode loses to this process's umask.
    static let umaskBits: mode_t = { let m = umask(0); umask(m); return m }()

    /// A small file in as few calls as the destination allows: create, write, its extended
    /// attributes on the open file, its dates in one call, close. On a network drive each call
    /// is a trip to the server, and copyfile made about a dozen per file (stat, statfs, lstat
    /// twice, chmod twice…): a 5,265-file push over SMB on WiFi took 176 s with copyfile, 107 s
    /// this way (bench/pushprobe.swift). Returns 0 or an errno; ERANGE means an attribute too big
    /// for one piece (the caller copies attributes piece by piece then). Special mode bits, lock
    /// flags and ACLs are the caller's, after the rename, as for copyfile.
    static func writeSmall(from s: String, to t: String, exclusive: Bool) -> Int32 {
        var created = false
        return writeSmall(from: s, to: t, exclusive: exclusive, created: &created)
    }

    static func writeSmall(from s: String, to t: String, exclusive: Bool, created: inout Bool) -> Int32 {
        created = false
        let a = open(s, O_RDONLY | O_NOFOLLOW)
        guard a >= 0 else { return errno }
        defer { close(a) }
        var st = stat()
        guard fstat(a, &st) == 0 else { return errno }
        // Created writable by its owner: an SMB server marks a file made read-only (git's objects)
        // read-only at once and refuses the writes. The real mode goes on last.
        let b = Guard.open(t, O_WRONLY | O_CREAT | O_NOFOLLOW | (exclusive ? O_EXCL : O_TRUNC), (st.st_mode & 0o777) | S_IWUSR)
        guard b >= 0 else { return errno }
        created = true
        let r = fill(a, b, st)
        // A server may report a failed write only at close (write-behind): then the file is not whole.
        if close(b) != 0 { let e = errno; return r != 0 ? r : e }
        return r
    }

    private static func fill(_ a: Int32, _ b: Int32, _ st: stat) -> Int32 {
        var buf = [UInt8](repeating: 0, count: Int(min(max(st.st_size, 4096), 1 << 20)))
        while true {
            let n = read(a, &buf, buf.count)
            if n < 0 { return errno }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { write(b, $0.baseAddress! + off, n - off) }
                if w < 0 { return errno }
                off += w
            }
        }
        // Extended attributes, the ones copyfile would keep (xattr_preserve_for_intent).
        let size = flistxattr(a, nil, 0, 0)
        if size > 0 {
            var raw = [CChar](repeating: 0, count: size)
            let got = flistxattr(a, &raw, size, 0)
            if got < 0 { return errno }
            for name in raw[0..<got].split(separator: 0).map({ Array($0) + [0] }) {
                guard xattr_preserve_for_intent(name, UInt32(XATTR_OPERATION_INTENT_COPY)) != 0 else { continue }
                let len = fgetxattr(a, name, nil, 0, 0, 0)
                if len < 0 { return errno }
                var value = [UInt8](repeating: 0, count: len)
                if fgetxattr(a, name, &value, len, 0, 0) != len { return ERANGE }
                // A server with no room for attributes (a NAS, exFAT behind SMB): the file still
                // arrives, as with copyfile, which skips what the destination cannot hold.
                if fsetxattr(b, name, value, len, 0, 0) != 0, ![ENOTSUP, EPERM, EINVAL, ERANGE, E2BIG].contains(errno) { return errno }
            }
        }
        let flags = st.st_flags & UInt32(UF_NODUMP | UF_OPAQUE | UF_HIDDEN)
        if flags != 0 { _ = fchflags(b, flags) }   // best effort, as copyfile: many servers hold no flags
        // Creation, modification and access dates in one call (written last: the data and the
        // attributes would move them).
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_ACCTIME)
        var times = [st.st_birthtimespec, st.st_mtimespec, st.st_atimespec]
        if fsetattrlist(b, &list, &times, MemoryLayout<timespec>.stride * 3, 0) != 0 {
            // No creation date here (a server that keeps only two dates): modification and access at least.
            var two = [st.st_atimespec, st.st_mtimespec]
            if futimens(b, &two) != 0 { return errno }
        }
        let mode = st.st_mode & 0o777
        if (mode & S_IWUSR == 0 || mode & umaskBits != 0), fchmod(b, mode) != 0 { return errno }
        return 0
    }

    /// Extended attributes one by one; the resource fork in 64 KB pieces (the one attribute
    /// macOS reads and writes by position). Returns the names that could not be copied.
    static func copyAttributesInPieces(from s: String, to t: String) -> [String] {
        let n = listxattr(s, nil, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return [] }
        var raw = [CChar](repeating: 0, count: n)
        guard listxattr(s, &raw, n, XATTR_NOFOLLOW) == n else { return ["(list)"] }
        let names = raw.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        var failed: [String] = []
        let piece = 64 << 10
        var buf = [UInt8](repeating: 0, count: piece)
        for name in names {
            // The ones copyfile keeps: names macOS marks as not-for-copies (com.apple.macl…) are left.
            guard xattr_preserve_for_intent(name, UInt32(XATTR_OPERATION_INTENT_COPY)) != 0 else { continue }
            if name == XATTR_RESOURCEFORK_NAME {
                if let why = copyResourceFork(from: s, to: t) { failed.append(name + " (" + why + ")") }
            } else {
                let size = getxattr(s, name, nil, 0, 0, XATTR_NOFOLLOW)
                var value = [UInt8](repeating: 0, count: max(size, 0))
                if size < 0 || getxattr(s, name, &value, size, 0, XATTR_NOFOLLOW) != size
                    || setxattr(t, name, value, size, 0, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY) != 0 { failed.append(name) }
            }
        }
        return failed
    }

    /// A resource fork (a folder icon's picture lives in its `Icon\r` file's) three ways, the first
    /// that works: pieces of 64, 16, then 4 KB by position; then the fork read as a plain stream
    /// through `..namedfork/rsrc`, another road through the SMB client. Every folder icon failed
    /// over SMB from a Mac on WiFi (the Mini pulling the laptop, 2026-11-28) though each read fine
    /// the other way round, so no one way is trusted alone. Failures are logged with their errno.
    static func copyResourceFork(from s: String, to t: String) -> String? {
        let name = XATTR_RESOURCEFORK_NAME
        var why: [String] = []
        for piece in [64 << 10, 16 << 10, 4 << 10] {
            removexattr(t, name, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)   // a failed try leaves part of a fork behind
            var buf = [UInt8](repeating: 0, count: piece), pos: UInt32 = 0, ok = true
            while true {
                let got = getxattr(s, name, &buf, piece, pos, XATTR_NOFOLLOW)
                if got < 0 { why.append("read \(piece / 1024) KB at \(pos): \(String(cString: strerror(errno)))"); ok = false; break }
                if got == 0 { break }   // a fork of exactly n pieces: nothing after the last
                if setxattr(t, name, buf, got, pos, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY) != 0 { why.append("write at \(pos): \(String(cString: strerror(errno)))"); ok = false; break }
                if got < piece { break }
                pos += UInt32(got)
            }
            if ok { return nil }
        }
        removexattr(t, name, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)
        let fd = open(s + "/..namedfork/rsrc", O_RDONLY)
        if fd >= 0 {
            var data = [UInt8](), buf = [UInt8](repeating: 0, count: 64 << 10), okRead = true
            while true {
                let n = read(fd, &buf, buf.count)
                if n < 0 { why.append("stream read: \(String(cString: strerror(errno)))"); okRead = false; break }
                if n == 0 { break }
                data.append(contentsOf: buf[0..<n])
            }
            close(fd)
            if okRead {
                if data.isEmpty || setxattr(t, name, data, data.count, 0, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY) == 0 { return nil }
                why.append("write whole: \(String(cString: strerror(errno)))")
            }
        } else { why.append("stream open: \(String(cString: strerror(errno)))") }
        return why.joined(separator: "; ")
    }

    private func runLane(_ jobs: [Entry], width: Int, cloneOK: Bool) {
        guard !jobs.isEmpty else { return }
        var next = 0
        let nextLock = NSLock()
        // Real threads, `width` of them: concurrentPerform stops at the core count (8 here), and a
        // copy mostly waits on a drive or a network, so 16 lanes ran as 8.
        TreeScanner.onThreads(max(1, min(width, jobs.count))) {
            var batch = Batch()
            while true {
                nextLock.lock()
                let i = next
                next += 1
                nextLock.unlock()
                if i >= jobs.count || self.isStopped { break }
                self.copyToTemp(jobs[i], cloneOK: cloneOK, into: &batch)
                if batch.files.count >= 64 || batch.bytes >= 64 << 20 { self.commit(&batch) }
            }
            self.commit(&batch)
        }
    }

    /// Files copied to temp names, waiting for one drive flush and their renames.
    struct Batch {
        var files: [(entry: Entry, temp: String, fd: Int32, finish: Bool)] = []
        var bytes: Int64 = 0
    }

    /// Copy one file or symlink to a temp name beside its target. The source is only read.
    private func copyToTemp(_ e: Entry, cloneOK: Bool, into batch: inout Batch) {
        let s = source + "/" + e.path
        let target = destination + "/" + e.path
        let dir = (target as NSString).deletingLastPathComponent
        // ACLs and lock flags (uchg, "deny delete") go on after the rename: on the temp file
        // they would forbid the rename itself (round-trip test).
        var flags = COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW
        // Gap-keeping only where gaps can matter (disk images, VMs, databases are big); on small
        // files it is extra work per file for nothing.
        flags |= cloneOK ? COPYFILE_CLONE : (e.size >= 1 << 20 ? COPYFILE_DATA_SPARSE : 0)   // probe: CLONE's fallback drops holes

        var direct = options.directNew && newPaths.contains(e.path)
        var attributesInPieces = false
        for attempt in 1...4 {
            let temp = direct ? target : dir + "/" + Names.tempPrefix + UUID().uuidString.prefix(8)
            report(current: e.path)
            // A status callback lets Stop cut a file mid-copy (COPYFILE_QUIT); its temp is removed,
            // never renamed, so nothing half-copied is kept.
            let state = copyfile_state_alloc()
            defer {   // a failed or stopped copy no longer counts as in flight
                lock.lock(); inFlight[UnsafeRawPointer(state!)] = nil; progress.inFlight = inFlight.values.reduce(0, +); lock.unlock()
                copyfile_state_free(state)
            }
            let me = Unmanaged.passUnretained(self).toOpaque()
            let cb: copyfile_callback_t = { what, stage, state, _, _, ctx in
                // A failed write (the drive unplugged): give up on this file. CONTINUE here means
                // "retry the write", and copyfile retries forever (seen: 190% CPU, never returning).
                if stage == COPYFILE_ERR { return COPYFILE_QUIT }
                guard let ctx else { return COPYFILE_CONTINUE }
                let engine = Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue()
                if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS, let state {
                    var copied: off_t = 0   // how far this big file has got: the bar moves while it copies
                    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    engine.copying(Int64(copied), of: state)
                }
                return engine.isStopped ? COPYFILE_QUIT : COPYFILE_CONTINUE
            }
            // Only on big files: a small one is done in a blink anyway (measured: the callback itself
            // costs little; the per-batch flush was the cost).
            if e.size >= options.callbackFrom {
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), me)
            }
            // copyfile reads and writes in the destination's block size (4–8 KB on HFS+): a 64 KB
            // file took 8–16 trips through the kernel, 60% of the time per small file (sample).
            // One buffer of up to 1 MB: a small file goes in one read and one write.
            var bsize = UInt32(min(max(e.size, 4096), 1 << 20))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_BSIZE), &bsize)
            // Straight to its own name only if nothing is there (EXCL): never over a file that appeared.
            let copyFailed: Bool
            var created = true   // whether a failed call made the file at `temp` (then it is ours to remove)
            if trimmed && !cloneOK && e.kind == .file && e.size < options.bigFile && !attributesInPieces {
                let r = Engine.writeSmall(from: s, to: temp, exclusive: direct, created: &created)
                if r != 0 { errno = r }
                copyFailed = r != 0
            } else {
                // Always a new name (EXCL), written through a descriptor the guard opened (Guard).
                copyFailed = Guard.copy(s, to: temp, kind: e.kind, state: state, flags: flags, created: &created) != 0
            }
            if copyFailed {
                let err = errno
                if direct && err == EEXIST { direct = false; continue }   // not ours: go the temp → rename way
                // A direct write is at the file's own name: remove only what this call made, never
                // a file already there (a case-insensitive drive's "a.txt" for a new "A.txt").
                if !direct || created { Guard.unlink(temp) }
                // A server that won't hand over a big attribute in one piece (a folder's custom
                // icon: a 400 KB resource fork, over SMB from macOS 27): the data alone, then
                // the attributes piece by piece.
                if err == ERANGE && !attributesInPieces {
                    attributesInPieces = true
                    flags &= ~COPYFILE_XATTR
                    continue
                }
                if err == ENOSPC || err == EDQUOT {   // the destination filled up: stop, don't fail file after file
                    if !isStopped { note(ArchivistError.refused("The destination is full; stopped.")) }
                    stop()
                    return
                }
                if sourceVanished() { return }
                if !isStopped {
                    note(ArchivistError.io("copy", e.path, err))
                    if Engine.cannotRead(s, kind: e.kind) { lock.lock(); failed.append(e.path); lock.unlock() }
                }
                return
            }
            if attributesInPieces {
                for name in Engine.copyAttributesInPieces(from: s, to: temp) {
                    note(ArchivistError.refused("\(e.path): its \(name) attribute could not be copied; the file is copied without it"))
                }
            }
            // The file must not have changed while it was read (rclone's rule).
            var after = stat()
            if lstat(s, &after) != 0 { Guard.unlink(temp); if !sourceVanished() { note(ArchivistError.io("lstat", s, errno)) }; return }
            let mtime = Double(after.st_mtimespec.tv_sec) + Double(after.st_mtimespec.tv_nsec) / 1e9
            if (e.kind == .file && after.st_size != e.size) || abs(mtime - e.mtime) > 0.000_001 {
                Guard.unlink(temp)
                if attempt == 4 {   // in use right now: once more at the end of the run, then the next backup
                    lock.lock(); let later = !retryingBusy; if later { busy.append(e) }; lock.unlock()
                    if !later { inUse.append(e.path) }   // still changing at the end: live, copied next backup
                }
                continue
            }
            // Lock flags off on the temp; restored after the rename with the ACL.
            let locked = after.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) != 0
            if locked { Guard.chflags(temp, 0) }
            // Read by the scan (a separate check cost a head move per file on a spinning disk); a
            // network scan skips it, so it is looked up here, for copied files only.
            let hasACL = sourceACLsScanned ? e.hasACL : TreeScanner.hasACL(s)
            // Until its ACL is on, a file whose ACL limits access stays private to the owner.
            if hasACL { Guard.chmod(temp, 0o600) }
            // One open file per batch carries the write barrier; opening every temp again cost a
            // step per file.
            let fd = e.kind == .symlink || batch.files.contains(where: { $0.fd >= 0 }) ? -1 : Guard.open(temp, O_RDONLY)
            // copyfile and clonefile drop setuid/setgid (clonefile(2), round-trip test): put them back.
            let special = after.st_mode & (S_ISUID | S_ISGID | S_ISVTX) != 0
            batch.files.append((e, temp, fd, locked || hasACL || special))
            batch.bytes += e.size
            // Progress moves per file copied, not per batch renamed (a batch is up to 64 files).
            lock.lock()
            inFlight[UnsafeRawPointer(state!)] = nil
            progress.inFlight = inFlight.values.reduce(0, +)
            progress.filesDone += 1
            progress.bytesDone += e.size
            if e.size < options.bigFile { progress.smallDone += 1 } else { progress.bigBytesDone += e.size }
            let p = progress
            lock.unlock()
            onProgress?(p)
            return
        }
    }

    /// A big file's copy has reached `bytes`: shown at most twice a second.
    fileprivate func copying(_ bytes: Int64, of state: copyfile_state_t) {
        lock.lock()
        inFlight[UnsafeRawPointer(state)] = bytes
        progress.inFlight = inFlight.values.reduce(0, +)
        let due = Date().timeIntervalSince(lastInFlightReport) > 0.5
        if due { lastInFlightReport = Date() }
        let p = progress
        lock.unlock()
        if due { onProgress?(p) }
    }

    /// A write barrier puts every temp file's data ahead of the renames that follow, then each is
    /// renamed into place (the old version to _Archive first). A crash leaves temps, never a half
    /// file. The barrier keeps order without emptying the drive's cache: a full flush per batch
    /// made an SMR drive 2x slower than ditto (race 2). One full flush ends the run.
    private func commit(_ batch: inout Batch) {
        guard !batch.files.isEmpty else { return }
        if options.barrier, let fd = batch.files.first(where: { $0.fd >= 0 })?.fd, fcntl(fd, F_BARRIERFSYNC) != 0 { fsync(fd) }
        for f in batch.files {
            if f.fd >= 0 { close(f.fd) }
            let target = destination + "/" + f.entry.path
            var st = stat()
            if f.temp != target, Guard.lstat(target, &st) == 0 && options.keepChanged && !suspect.contains(f.entry.path) && !retire(f.entry.path, gone: false) {   // off: the rename replaces it
                Guard.unlink(f.temp)   // the old version could not be archived: it stays, this copy waits for the next run
                continue
            }
            if f.temp != target, Guard.rename(f.temp, target) != 0 {
                note(ArchivistError.io("rename", target, errno))
                Guard.unlink(f.temp)
                continue
            }
            if f.finish, Guard.copyMetadata(from: source + "/" + f.entry.path, to: target, COPYFILE_ACL | COPYFILE_STAT) != 0 {
                note(ArchivistError.io("copy ACL and flags", target, errno))
                Guard.chmod(target, 0o600) // fail closed: never leave it wider than its ACL meant
            }
            if f.finish {
                var st = stat()
                if lstat(source + "/" + f.entry.path, &st) == 0, st.st_mode & (S_ISUID | S_ISGID | S_ISVTX) != 0,
                   Guard.chmod(target, st.st_mode & 0o7777) != 0 {
                    note(ArchivistError.io("set special mode", target, errno))
                }
            }
            lock.lock()
            copied += 1
            copiedBytes += f.entry.size
            lock.unlock()
        }
        batch = Batch()
    }

    private func link(_ e: Entry, to first: String) {
        let target = destination + "/" + e.path
        let temp = (target as NSString).deletingLastPathComponent + "/" + Names.tempPrefix + UUID().uuidString.prefix(8)
        guard Guard.link(destination + "/" + first, temp) == 0 else {
            // exFAT, FAT and some shares can't hard-link: a plain copy keeps the file at least.
            var b = Batch()
            copyToTemp(e, cloneOK: false, into: &b)
            commit(&b)
            return
        }
        var st = stat()
        if Guard.lstat(target, &st) == 0 && options.keepChanged && !suspect.contains(e.path) && !retire(e.path, gone: false) { Guard.unlink(temp); return }
        if Guard.rename(temp, target) != 0 { note(ArchivistError.io("rename", target, errno)); Guard.unlink(temp); return }
        lock.lock()
        copied += 1; progress.filesDone += 1; progress.bytesDone += e.size   // counted in the totals: counted when done
        if e.size < options.bigFile { progress.smallDone += 1 } else { progress.bigBytesDone += e.size }
        let p = progress
        lock.unlock()
        onProgress?(p)
    }

    // MARK: _Archive (earlier versions)

    /// Where this run's earlier versions go.
    var pastFolder: String {
        (options.pastRoot ?? destination + "/" + Names.past) + "/" + stamp + (options.pastSubfolder.map { "/" + $0 } ?? "")
    }

    /// Move a destination path into the earlier versions (same path inside). When the person
    /// chose not to keep that kind (deleted / changed), remove it instead.
    /// False when the old version is still in place and must not be replaced.
    @discardableResult
    private func retire(_ path: String, gone: Bool) -> Bool {
        let from = destination + "/" + path
        if gone ? !options.keepDeleted : !options.keepChanged {
            let r = Guard.removeTree(from)   // never through a link: a swapped folder can't aim a delete outside
            if r != 0 && r != ENOENT { note(ArchivistError.io("remove", from, r)); return false }
            return true
        }
        // The destination gone (unplugged): never build the archive's folders on whatever is
        // left at its path (a mount folder on the Mac's own disk).
        guard access(destination, F_OK) == 0 else { return false }
        let to = pastFolder + "/" + path
        do { try makeDirs((to as NSString).deletingLastPathComponent) } catch { note(error); return false }
        var r = Engine.moveExclusive(from, to)
        if r == EPERM {   // locked (uchg) or append-only at the destination: unlock, move, lock again
            var st = stat()
            if Guard.lstat(from, &st) == 0, st.st_flags != 0, Guard.chflags(from, 0) == 0 {
                r = Engine.moveExclusive(from, to)
                Guard.chflags(r == 0 ? to : from, st.st_flags)
            }
        }
        if r == EEXIST { r = Engine.moveExclusive(from, to + "~" + UUID().uuidString.prefix(8)) }
        if r == ENOENT { return true }   // already moved with its parent
        guard r == 0 else { note(ArchivistError.io("move to \(Names.past)", from, r)); return false }
        lock.lock(); retired += 1; lock.unlock()
        return true
    }

    /// Rename that never replaces what is at `to`; 0 or an errno. SMB refuses RENAME_EXCL
    /// (ENOTSUP, measured on a Mac share): there, a look first and a plain rename (the archive
    /// folder is this run's own, so nothing else writes into it meanwhile).
    public static func moveExclusive(_ from: String, _ to: String) -> Int32 {
        if Guard.rename(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { return e }
        var st = stat()
        if Guard.lstat(to, &st) == 0 { return EEXIST }
        return Guard.rename(from, to) == 0 ? 0 : errno
    }

    /// A folder copied from a read-only source arrives read-only too; the next run must still
    /// write inside it. Its real mode goes back on in the metadata pass at the end.
    private func allowWriting(_ dir: String) {
        var st = stat()
        if Guard.lstat(dir, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_mode & S_IWUSR == 0 { Guard.chmod(dir, st.st_mode & 0o7777 | S_IWUSR) }
    }

    // MARK: helpers

    private func offset(_ e: Entry) -> Int64 {
        let fd = open(source + "/" + e.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return Int64.max }
        defer { close(fd) }
        var l2p = log2phys(l2p_flags: 0, l2p_contigbytes: 1, l2p_devoffset: 0)
        return fcntl(fd, F_LOG2PHYS_EXT, &l2p) == 0 ? l2p.l2p_devoffset : Int64.max
    }

    /// Disk order pays on a scattered, well-used disk (2.7-4x, measured) and costs an open per
    /// file; a disk filled in one go is already in folder order (race: sorting lost ~5 s). So
    /// sample the first 64 files: mostly ascending already means leave the order alone.
    private func sortedByDiskOffset(_ jobs: [Entry]) -> [Entry] {
        let sample = jobs.prefix(64).map(offset)
        if sample.count >= 8 {
            let ascending = zip(sample, sample.dropFirst()).filter { $0 <= $1 }.count
            if Double(ascending) / Double(sample.count - 1) >= 0.8 { return jobs }
        }
        return jobs.map { ($0, offset($0)) }
        .sorted { $0.1 < $1.1 }
        .map(\.0)
    }

    /// Compared by device and inode, so case, firmlinks and symlinks can't hide one inside the other.
    private func refuseOverlap() throws {
        func id(_ p: String) -> (UInt32, UInt64)? { var st = stat(); return stat(p, &st) == 0 ? (UInt32(st.st_dev), st.st_ino) : nil }
        func ancestors(_ p: String) -> [String] {
            var out: [String] = [], cur = (p as NSString).standardizingPath
            while true {
                out.append(cur)
                let up = (cur as NSString).deletingLastPathComponent
                if cur == "/" || up == cur || up.isEmpty { break }
                cur = up
            }
            return out
        }
        func inside(_ a: String, _ b: String) -> Bool {   // a is b or lies under b
            guard let bid = id(b) else { return false }
            return ancestors(a).contains { id($0).map { $0 == bid } ?? false }
        }
        let dstOrParent = FileManager.default.fileExists(atPath: destination) ? destination : (destination as NSString).deletingLastPathComponent
        if inside(dstOrParent, source) || inside(source, dstOrParent) {
            throw ArchivistError.refused("The destination can't be inside the source, or the source inside the destination.")
        }
        if let past = options.pastRoot, inside(past, source) {
            throw ArchivistError.refused("The earlier-versions folder can't be inside the source.")
        }
    }

    /// Locks this process holds right now. A lock naming this process but missing here was left by
    /// one of its own runs that died (the drive was unplugged and the lock could not be removed).
    private static var held = Set<String>()
    private static let heldLock = NSLock()

    private func takeRunLock(_ stateDir: String) throws -> Int32 {
        let path = stateDir + "/run.lock"
        for _ in 0..<2 {
            // The pid and host are written before the lock exists (a temp file linked into place), so
            // no other run ever reads an empty lock and takes it for a dead one.
            let temp = path + "." + UUID().uuidString.prefix(8)
            let tfd = Guard.open(temp, O_CREAT | O_EXCL | O_RDWR, 0o644)
            if tfd >= 0 {
                let body = "\(getpid())\n\(Engine.machineName)\n"
                _ = body.withCString { write(tfd, $0, strlen($0)) }
                close(tfd)
            }
            var linked = tfd >= 0 && Guard.link(temp, path) == 0
            let linkErr = errno
            Guard.unlink(temp)
            var fd = linked ? Guard.open(path, O_RDWR) : -1
            // No hard links here (SMB shares refuse them, measured): an exclusive create, written at once.
            if !linked && tfd >= 0 && linkErr != EEXIST {
                fd = Guard.open(path, O_CREAT | O_EXCL | O_RDWR, 0o644)
                if fd >= 0 {
                    let body = "\(getpid())\n\(Engine.machineName)\n"
                    _ = body.withCString { write(fd, $0, strlen($0)) }
                    linked = true
                }
            }
            if fd >= 0 {
                // On the platter before any file: after an unplug, the lock is what tells this
                // run's half files from good ones.
                if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
                Self.heldLock.lock(); Self.held.insert(path); Self.heldLock.unlock()
                return fd
            }
            // A lock left by a run that died: take it over. A live run: refuse.
            Self.heldLock.lock(); let ours = Self.held.contains(path); Self.heldLock.unlock()
            let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            // Another Mac's run (a shared destination): its pid means nothing here. Refused unless
            // the lock is half a day old (that Mac's run died).
            if lines.count > 1, lines[1] != Engine.machineName {
                var lst = stat()
                let age = lstat(path, &lst) == 0 ? Date().timeIntervalSince1970 - Double(lst.st_mtimespec.tv_sec) : 0
                if age < 12 * 3600 { throw ArchivistError.refused("Archivist on another Mac is copying to this destination.") }
            } else if let pid = lines.first.flatMap({ Int32($0) }),
               pid == getpid() ? ours : (kill(pid, 0) == 0 || errno == EPERM) {
                throw ArchivistError.refused("Another Archivist run (pid \(pid)) is copying to this destination.")
            }
            // The dead run started when its lock was made: whatever it wrote since then may not
            // have reached the platter (no flush per file), so this run copies it again.
            var st = stat()
            if lstat(path, &st) == 0 { deadRunStarted = Double(st.st_birthtimespec.tv_sec) - 2 }
            Guard.unlink(path)
        }
        throw ArchivistError.io("lock", path, errno)
    }

    private func releaseRunLock(_ fd: Int32, _ stateDir: String) {
        close(fd)
        Self.heldLock.lock(); Self.held.remove(stateDir + "/run.lock"); Self.heldLock.unlock()
        Guard.unlink(stateDir + "/run.lock")
        unlinkat(AT_FDCWD, stateDir, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY)   // only when empty: nothing else of Archivist's is kept there
    }

    private func barrierSync(_ fd: Int32) {
        if fcntl(fd, F_BARRIERFSYNC) != 0 { fsync(fd) }
    }

    private func fullSync(_ fd: Int32) {
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) } // some USB bridges refuse the full flush
    }

    private func makeDirs(_ path: String) throws { try Guard.makeDirs(path) }

    private func note(_ error: Error) {
        lock.lock(); problems.append("\(error)"); lock.unlock()
    }

    private func report(current: String) {
        guard onProgress != nil else { return }
        lock.lock(); progress.current = current; lock.unlock()
    }
}

/// What a run would do, without doing it: for the window's source rows.
public struct Survey: Sendable, Codable {
    public init() {}
    public var files = 0
    public var bytes: Int64 = 0            // everything in the source (after leaving out)
    public var toCopy = 0
    public var bytesToCopy: Int64 = 0
    public var smallToCopy = 0               // files under the big-file size
    public var bigBytesToCopy: Int64 = 0     // bytes of files at or above it
    public var destinationExists = false
    public var compared = true             // false: only the source's size is known so far
    /// Files still to copy, path → modification time, so the window can tell live files (changed
    /// since the last backup started) and unreadable ones from real gaps.
    /// shortcut: filled only up to `pendingLimit` files; past that the window shows the plain count.
    public var pending: [String: Double] = [:]
    public static let pendingLimit = 2000
    public var toRetire = 0                // files and folders gone from the source: the run moves them to _📚archive

    /// The root names a run leaves out of a source, and whether it is on FAT (AppleDouble `._`
    /// twins skipped): one rule for the run and for the window's numbers.
    static func sourceScanner(_ source: String, excluded: Set<String>) -> TreeScanner {
        let sourceIsBackup = FileManager.default.fileExists(atPath: source + "/" + Names.state)
        let drive = try? Drive.of(path: source)
        var src = TreeScanner(excluded: excluded,
                              skipRootNames: (drive?.mountPoint == source ? Drive.systemRootNames : []).union([Names.past, Names.state] + (sourceIsBackup ? Names.legacyPasts : [])))
        src.skipAppleDouble = drive.map { Engine.fat.contains($0.fileSystem) } ?? false
        return src
    }

    /// Just the source's size: a local scan, quick, so the window can size things before the
    /// (possibly slow) comparison with the destination finishes.
    /// `stop` true ends the walk and throws CancellationError: a half-walked tree is no size at all.
    public static func size(of source: String, excluded: Set<String> = [], patterns: [String] = [], stop: (() -> Bool)? = nil, pause: (() -> Bool)? = nil) throws -> Survey {
        var s = Survey()
        var src = Survey.sourceScanner(source, excluded: excluded)
        src.patterns = patterns + Options.alwaysLeftOut
        src.shouldStop = stop
        src.shouldPause = pause
        let entries = try src.scan(source).entries
        if stop?() == true { throw CancellationError() }
        for e in entries where e.kind == .file { s.files += 1; s.bytes += e.size }
        s.compared = false
        return s
    }

    /// One walk of the source serves both: `onSize` gets the size as soon as the source is
    /// walked, before the (possibly slow) destination walk; `onCount` the files found so far.
    public static func of(source: String, destination: String, excluded: Set<String> = [], patterns: [String] = [], stop: (() -> Bool)? = nil, pause: (() -> Bool)? = nil,
                          onSize: ((Survey) -> Void)? = nil, onCount: ((Int) -> Void)? = nil,
                          onListing: (([Entry], [String]) -> Void)? = nil) throws -> Survey {
        var s = Survey()
        var src = Survey.sourceScanner(source, excluded: excluded)
        src.patterns = patterns + Options.alwaysLeftOut
        src.shouldStop = stop
        src.shouldPause = pause
        src.onCount = onCount
        let (entries, _) = try src.scan(source)
        let unreadable = src.unreadable
        if stop?() == true { throw CancellationError() }
        for e in entries where e.kind == .file { s.files += 1; s.bytes += e.size }
        if let onSize { var size = s; size.compared = false; onSize(size) }
        onListing?(entries, src.unreadable)
        s.destinationExists = FileManager.default.fileExists(atPath: destination)
        guard s.destinationExists else {
            let files = entries.filter { $0.kind == .file || $0.kind == .symlink }, bigFile = Options().bigFile   // what Compare copies
            s.toCopy = files.count; s.bytesToCopy = s.bytes
            s.smallToCopy = files.filter { $0.size < bigFile }.count
            s.bigBytesToCopy = files.filter { $0.size >= bigFile }.reduce(0) { $0 + $1.size }
            return s
        }
        var dst = TreeScanner(skipRootNames: [Names.past, Names.state])
        for name in Names.legacyPasts {   // as the run: see Engine.run
            if entries.contains(where: { $0.path == name }) {
                dst.excluded.formUnion(Past.versionNames(in: destination + "/" + name).map { name + "/" + $0 })
            } else { dst.skipRootNames.insert(name) }
        }
        dst.patterns = patterns + Options.alwaysLeftOut
        dst.skipAppleDouble = (try? Drive.of(path: destination)).map { Engine.fat.contains($0.fileSystem) } ?? false
        dst.shouldStop = stop
        dst.shouldPause = pause
        let (dEntries, _) = try dst.scan(destination)
        if stop?() == true { throw CancellationError() }
        let window = (try? Drive.of(path: source).mtimeWindow(with: Drive.of(path: destination))) ?? 1
        // A source folder that could not be read is unknown, not gone, as in the run (without this
        // the row showed "small changes not backed up yet" for good: deletions it would never make).
        let c = Compare.changes(source: entries, destination: dEntries, mtimeWindow: window, unreadable: unreadable)
        s.toCopy = c.copy.count
        s.bytesToCopy = c.bytes
        s.toRetire = c.retire.count
        if c.copy.count <= Survey.pendingLimit { for e in c.copy { s.pending[e.path] = e.mtime } }
        let bigFile = Options().bigFile
        s.smallToCopy = c.copy.filter { $0.size < bigFile }.count
        s.bigBytesToCopy = c.copy.filter { $0.size >= bigFile }.reduce(0) { $0 + $1.size }
        return s
    }
}
