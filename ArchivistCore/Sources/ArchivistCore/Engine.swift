import Darwin
import Foundation
import os

public struct Lanes: Sendable, Equatable {
    public var small: Int
    public var big: Int
    public var together: Bool
    public var diskOrder: Bool

    public init(small: Int, big: Int, together: Bool, diskOrder: Bool) {
        self.small = small; self.big = big; self.together = together; self.diskOrder = diskOrder
    }

    public static func choose(source: DriveKind, destination: DriveKind) -> Lanes {
        if source == .network || destination == .network {
            return Lanes(small: 64, big: 2, together: true, diskOrder: false)
        }
        if source.seeks {
            return Lanes(small: 1, big: 1, together: false, diskOrder: true)
        }
        if destination.seeks {
            return Lanes(small: 1, big: 1, together: false, diskOrder: false)
        }
        return Lanes(small: 8, big: 2, together: true, diskOrder: false)
    }
}

public struct Options: Sendable {
    public var excluded: Set<String> = []
    public var patterns: [String] = []
    public static let alwaysLeftOut = [".DS_Store"]
    public var dryRun = false
    public var sourceKind: DriveKind?
    public var destinationKind: DriveKind?
    public var lanes: Lanes?
    public var bigFile: Int64 = 8 << 20
    public var allowClone = true
    public var finalFlush = true
    public var threads: Int?
    public var bigFirst: Bool?
    public var barrier = false
    public var directNew = true
    public var callbackFrom: Int64 = 8 << 20
    public var trimmedWrites: Bool?
    public var sourceListing: (entries: [Entry], unreadable: [String])?
    public var keepDeleted = true
    public var keepChanged = true
    public var pastRoot: String?
    public var pastSubfolder: String?
    public var stamp: String?
    public init() {}
}

public struct Progress: Sendable {
    public enum Stage: Sendable { case looking, copying, finishing }
    public var stage: Stage = .looking
    public var filesDone = 0, filesTotal = 0
    public var looked = 0
    public var lookedDestination = 0
    public var bytesDone: Int64 = 0, bytesTotal: Int64 = 0
    public var smallDone = 0, smallTotal = 0
    public var bigBytesDone: Int64 = 0, bigBytesTotal: Int64 = 0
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
    public var failed: [String] = []
    public var inUse: [String] = []
    public var sourceFiles = 0
    public var destinationFiles = 0
    public var leftover: [String: Double] = [:]
    public var leftoverBytes: Int64 = 0
    public var seconds = 0.0
    public var pastFolder: String?
    public var stopped = false
    public var sourceGone = false
    public var sourceBytes: Int64 = 0
}

public enum Names {
    public static let past = "_📚archive"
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
    private var suspect = Set<String>()
    private var inFlight: [UnsafeRawPointer: Int64] = [:]
    private var lastInFlightReport = Date.distantPast
    private var busy: [Entry] = []
    private var retryingBusy = false
    public var onProgress: ((Progress) -> Void)?
    private var stopped = false

    public func stop() { lock.lock(); stopped = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    public init(source: String, destination: String, options: Options = Options()) {
        self.source = Engine.resolved(URL(fileURLWithPath: source).standardizedFileURL.path)
        self.destination = Engine.resolved(URL(fileURLWithPath: destination).standardizedFileURL.path)
        var options = options
        options.pastRoot = options.pastRoot.map(Engine.resolvedAbove)
        self.options = options
    }

    static func resolvedAbove(_ path: String) -> String {
        resolved((path as NSString).deletingLastPathComponent) + "/" + (path as NSString).lastPathComponent
    }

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


    public func run() throws -> Report {
        let start = Date()
        let src = try Drive.of(path: source, override: options.sourceKind)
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
        let lockFD: Int32 = options.dryRun ? -1 : try { try makeDirs(stateDir); return try takeRunLock(stateDir) }()
        defer { if lockFD >= 0 { releaseRunLock(lockFD, stateDir) } }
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

        let fat = Engine.fat
        var srcScanner = Survey.sourceScanner(source, excluded: options.excluded)
        srcScanner.patterns = options.patterns + Options.alwaysLeftOut
        var dstScanner = TreeScanner(skipRootNames: srcScanner.skipRootNames.union([Names.past, Names.state]))
        dstScanner.skipAppleDouble = fat.contains(dst.fileSystem)
        dstScanner.patterns = options.patterns + Options.alwaysLeftOut
        dstScanner.excluded = options.excluded

        srcScanner.shouldStop = { [unowned self] in self.isStopped }
        srcScanner.onCount = { [unowned self] n in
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
            sourceACLsScanned = false
        } else {
            (srcEntries, srcProblems) = try srcScanner.scan(source)
            srcUnreadable = srcScanner.unreadable
            sourceACLsScanned = srcScanner.askedACL
        }
        for name in Names.legacyPasts {
            if srcEntries.contains(where: { $0.path == name }) {
                dstScanner.excluded.formUnion(Past.versionNames(in: destination + "/" + name).map { name + "/" + $0 })
            } else { dstScanner.skipRootNames.insert(name) }
        }
        var (dstEntries, dstProblems) = FileManager.default.fileExists(atPath: destination) ? try dstScanner.scan(destination) : ([], [])
        let dstFileCount = dstEntries.reduce(0) { $0 + ($1.kind == .file ? 1 : 0) }
        problems += srcProblems
        problems += dstProblems
        if isStopped {
            var r = Report(source: src, destination: dst, lanes: lanes)
            r.problems = problems; r.stopped = true; r.seconds = Date().timeIntervalSince(start)
            return r
        }
        problems += srcScanner.otherVolumes.map { "\($0): another drive mounted here; not copied" }
        if srcEntries.isEmpty && !dstEntries.isEmpty {
            throw ArchivistError.refused("The source has no files; the backup was left alone.")
        }
        if source.hasPrefix("/Volumes/"), src.mountPoint == "/" || src.mountPoint == "/System/Volumes/Data",
           !dstEntries.isEmpty {
            throw ArchivistError.refused("The source's drive is not connected; the backup was left alone.")
        }
        func isTemp(_ path: String) -> Bool {
            (path as NSString).lastPathComponent.range(of: "^\\" + Names.tempPrefix + "[0-9A-F]{8}$", options: .regularExpression) != nil
        }
        if !options.dryRun { for e in dstEntries where isTemp(e.path) { Guard.unlink(destination + "/" + e.path) } }
        if let since = deadRunStarted {
            for e in dstEntries where e.kind == .file {
                var st = stat()
                if lstat(destination + "/" + e.path, &st) == 0 && Double(st.st_ctimespec.tv_sec) >= since { suspect.insert(e.path) }
            }
            dstEntries.removeAll { suspect.contains($0.path) }
        }
        dstEntries.removeAll { isTemp($0.path) }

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
        if !dstScanner.unreadable.isEmpty {
            func underUnreadable(_ p: String) -> Bool { dstScanner.unreadable.contains { p == $0 || p.hasPrefix($0 + "/") } }
            changes.copy.removeAll { underUnreadable($0.path) }
            changes.makeDirs.removeAll { underUnreadable($0.path) }
            changes.retire.removeAll { underUnreadable($0) }
        }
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

        let inSource = Set(srcEntries.map(\.path))
        let goneCount = changes.retire.filter { !inSource.contains($0) }.count
        if !options.keepDeleted, goneCount > 100, goneCount * 2 > dstEntries.count {
            throw ArchivistError.refused("More than half the backup would be removed (\(goneCount) items); nothing was changed. Check the source, or keep deleted files in Settings.")
        }
        for path in changes.retire where !isStopped { retire(path, gone: !inSource.contains(path)) }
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

        for dir in Set((changes.copy.map(\.path) + changes.retire).map { ($0 as NSString).deletingLastPathComponent }) {
            allowWriting(destination + "/" + dir)
        }
        newPaths = changes.new.subtracting(suspect)
        progress.filesTotal = changes.copy.count
        progress.bytesTotal = changes.bytes
        progress.stage = .copying
        onProgress?(progress)
        let cloneOK = options.allowClone && src.canClone(to: dst)
        trimmed = options.trimmedWrites ?? (dst.kind == .network)
        _ = Engine.fileLimitRaised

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

        if isStopped {
            fullSync(lockFD)
            report.copied = copied; report.bytes = copiedBytes; report.retired = retired
            report.problems = problems; report.failed = failed; report.inUse = inUse; report.seconds = Date().timeIntervalSince(start); report.stopped = true
            report.sourceGone = sourceGone
            report.pastFolder = retired > 0 ? pastFolder : nil
            return report
        }
        if !busy.isEmpty && !isStopped {
            retryingBusy = true
            runLane(busy, width: 1, cloneOK: cloneOK)
        }
        for (e, first) in linkLater { link(e, to: firstOfInode[e.inode] ?? first) }
        lock.lock()
        progress.filesDone = progress.filesTotal; progress.bytesDone = progress.bytesTotal
        progress.smallDone = progress.smallTotal; progress.bigBytesDone = progress.bigBytesTotal
        progress.inFlight = 0; progress.stage = .finishing
        let closed = progress
        lock.unlock()
        onProgress?(closed)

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
        if !isStopped && source != src.mountPoint,
           Guard.copyMetadata(from: source, to: destination, COPYFILE_METADATA) != 0 {
            note(ArchivistError.io("copyfile metadata", destination, errno))
        }
        if options.finalFlush || dst.fileSystem != "apfs" { fullSync(lockFD) } else { barrierSync(lockFD) }

        report.copied = copied
        report.bytes = copiedBytes
        report.retired = retired
        report.problems = problems
        report.failed = failed
        report.inUse = inUse
        report.seconds = Date().timeIntervalSince(start)
        report.stopped = isStopped
        if !isStopped && !sourceGone { Guard.unlink(dirtyMark) }
        report.sourceFiles = srcEntries.reduce(0) { $0 + ($1.kind == .file ? 1 : 0) }
        report.destinationFiles = dstFileCount
        let byPath = Dictionary(srcEntries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        for p in failed { if let e = byPath[p] { report.leftover[p] = e.mtime; report.leftoverBytes += e.size } }
        for p in inUse {
            var st = stat()
            let now = lstat(source + "/" + p, &st) == 0 ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : Date().timeIntervalSince1970
            report.leftover[p] = now; report.leftoverBytes += byPath[p]?.size ?? 0
        }
        report.pastFolder = retired > 0 ? pastFolder : nil
        return report
    }



    private var sourceACLsScanned = true

    static let machineName: String = {
        let key = "archivist.installID", d = UserDefaults.standard
        if let id = d.string(forKey: key) { return id }
        let id = UUID().uuidString
        d.set(id, forKey: key)
        return id
    }()
    static let fat: Set = ["exfat", "msdos"]
    private var trimmed = false
    private var sourceGone = false

    private func sourceVanished() -> Bool {
        guard access(source, F_OK) != 0 else { return false }
        lock.lock(); let first = !sourceGone; sourceGone = true; lock.unlock()
        if first { note(ArchivistError.refused("The source was disconnected partway. Start again when it is back.")) }
        stop()
        return true
    }

    static let fileLimitRaised: Bool = {
        var l = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &l) == 0 else { return false }
        l.rlim_cur = min(l.rlim_max, rlim_t(OPEN_MAX))
        return setrlimit(RLIMIT_NOFILE, &l) == 0
    }()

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

    static let umaskBits: mode_t = { let m = umask(0); umask(m); return m }()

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
        let b = Guard.open(t, O_WRONLY | O_CREAT | O_NOFOLLOW | (exclusive ? O_EXCL : O_TRUNC), (st.st_mode & 0o777) | S_IWUSR)
        guard b >= 0 else { return errno }
        created = true
        let r = fill(a, b, st)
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
                if fsetxattr(b, name, value, len, 0, 0) != 0, ![ENOTSUP, EPERM, EINVAL, ERANGE, E2BIG].contains(errno) { return errno }
            }
        }
        let flags = st.st_flags & UInt32(UF_NODUMP | UF_OPAQUE | UF_HIDDEN)
        if flags != 0 { _ = fchflags(b, flags) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_ACCTIME)
        var times = [st.st_birthtimespec, st.st_mtimespec, st.st_atimespec]
        if fsetattrlist(b, &list, &times, MemoryLayout<timespec>.stride * 3, 0) != 0 {
            var two = [st.st_atimespec, st.st_mtimespec]
            if futimens(b, &two) != 0 { return errno }
        }
        let mode = st.st_mode & 0o777
        if (mode & S_IWUSR == 0 || mode & umaskBits != 0), fchmod(b, mode) != 0 { return errno }
        return 0
    }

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

    static func copyResourceFork(from s: String, to t: String) -> String? {
        let name = XATTR_RESOURCEFORK_NAME
        var why: [String] = []
        for piece in [64 << 10, 16 << 10, 4 << 10] {
            removexattr(t, name, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)
            var buf = [UInt8](repeating: 0, count: piece), pos: UInt32 = 0, ok = true
            while true {
                let got = getxattr(s, name, &buf, piece, pos, XATTR_NOFOLLOW)
                if got < 0 { why.append("read \(piece / 1024) KB at \(pos): \(String(cString: strerror(errno)))"); ok = false; break }
                if got == 0 { break }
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

    struct Batch {
        var files: [(entry: Entry, temp: String, fd: Int32, finish: Bool)] = []
        var bytes: Int64 = 0
    }

    private func copyToTemp(_ e: Entry, cloneOK: Bool, into batch: inout Batch) {
        let s = source + "/" + e.path
        let target = destination + "/" + e.path
        let dir = (target as NSString).deletingLastPathComponent
        var flags = COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW
        flags |= cloneOK ? COPYFILE_CLONE : (e.size >= 1 << 20 ? COPYFILE_DATA_SPARSE : 0)

        var direct = options.directNew && newPaths.contains(e.path)
        var attributesInPieces = false
        for attempt in 1...4 {
            let temp = direct ? target : dir + "/" + Names.tempPrefix + UUID().uuidString.prefix(8)
            report(current: e.path)
            let state = copyfile_state_alloc()
            defer {
                lock.lock(); inFlight[UnsafeRawPointer(state!)] = nil; progress.inFlight = inFlight.values.reduce(0, +); lock.unlock()
                copyfile_state_free(state)
            }
            let me = Unmanaged.passUnretained(self).toOpaque()
            let cb: copyfile_callback_t = { what, stage, state, _, _, ctx in
                if stage == COPYFILE_ERR { return COPYFILE_QUIT }
                guard let ctx else { return COPYFILE_CONTINUE }
                let engine = Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue()
                if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS, let state {
                    var copied: off_t = 0
                    copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    engine.copying(Int64(copied), of: state)
                }
                return engine.isStopped ? COPYFILE_QUIT : COPYFILE_CONTINUE
            }
            if e.size >= options.callbackFrom {
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), me)
            }
            var bsize = UInt32(min(max(e.size, 4096), 1 << 20))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_BSIZE), &bsize)
            let copyFailed: Bool
            var created = true
            if trimmed && !cloneOK && e.kind == .file && e.size < options.bigFile && !attributesInPieces {
                let r = Engine.writeSmall(from: s, to: temp, exclusive: direct, created: &created)
                if r != 0 { errno = r }
                copyFailed = r != 0
            } else {
                copyFailed = Guard.copy(s, to: temp, kind: e.kind, state: state, flags: flags, created: &created) != 0
            }
            if copyFailed {
                let err = errno
                if direct && err == EEXIST { direct = false; continue }
                if !direct || created { Guard.unlink(temp) }
                if err == ERANGE && !attributesInPieces {
                    attributesInPieces = true
                    flags &= ~COPYFILE_XATTR
                    continue
                }
                if err == ENOSPC || err == EDQUOT {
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
            var after = stat()
            if lstat(s, &after) != 0 { Guard.unlink(temp); if !sourceVanished() { note(ArchivistError.io("lstat", s, errno)) }; return }
            let mtime = Double(after.st_mtimespec.tv_sec) + Double(after.st_mtimespec.tv_nsec) / 1e9
            if (e.kind == .file && after.st_size != e.size) || abs(mtime - e.mtime) > 0.000_001 {
                Guard.unlink(temp)
                if attempt == 4 {
                    lock.lock(); let later = !retryingBusy; if later { busy.append(e) }; lock.unlock()
                    if !later { inUse.append(e.path) }
                }
                continue
            }
            let locked = after.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) != 0
            if locked { Guard.chflags(temp, 0) }
            let hasACL = sourceACLsScanned ? e.hasACL : TreeScanner.hasACL(s)
            if hasACL { Guard.chmod(temp, 0o600) }
            let fd = e.kind == .symlink || batch.files.contains(where: { $0.fd >= 0 }) ? -1 : Guard.open(temp, O_RDONLY)
            let special = after.st_mode & (S_ISUID | S_ISGID | S_ISVTX) != 0
            batch.files.append((e, temp, fd, locked || hasACL || special))
            batch.bytes += e.size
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

    private func commit(_ batch: inout Batch) {
        guard !batch.files.isEmpty else { return }
        if options.barrier, let fd = batch.files.first(where: { $0.fd >= 0 })?.fd, fcntl(fd, F_BARRIERFSYNC) != 0 { fsync(fd) }
        for f in batch.files {
            if f.fd >= 0 { close(f.fd) }
            let target = destination + "/" + f.entry.path
            var st = stat()
            if f.temp != target, Guard.lstat(target, &st) == 0 && options.keepChanged && !suspect.contains(f.entry.path) && !retire(f.entry.path, gone: false) {
                Guard.unlink(f.temp)
                continue
            }
            if f.temp != target, Guard.rename(f.temp, target) != 0 {
                note(ArchivistError.io("rename", target, errno))
                Guard.unlink(f.temp)
                continue
            }
            if f.finish, Guard.copyMetadata(from: source + "/" + f.entry.path, to: target, COPYFILE_ACL | COPYFILE_STAT) != 0 {
                note(ArchivistError.io("copy ACL and flags", target, errno))
                Guard.chmod(target, 0o600)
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
            var b = Batch()
            copyToTemp(e, cloneOK: false, into: &b)
            commit(&b)
            return
        }
        var st = stat()
        if Guard.lstat(target, &st) == 0 && options.keepChanged && !suspect.contains(e.path) && !retire(e.path, gone: false) { Guard.unlink(temp); return }
        if Guard.rename(temp, target) != 0 { note(ArchivistError.io("rename", target, errno)); Guard.unlink(temp); return }
        lock.lock()
        copied += 1; progress.filesDone += 1; progress.bytesDone += e.size
        if e.size < options.bigFile { progress.smallDone += 1 } else { progress.bigBytesDone += e.size }
        let p = progress
        lock.unlock()
        onProgress?(p)
    }


    var pastFolder: String {
        (options.pastRoot ?? destination + "/" + Names.past) + "/" + stamp + (options.pastSubfolder.map { "/" + $0 } ?? "")
    }

    @discardableResult
    private func retire(_ path: String, gone: Bool) -> Bool {
        let from = destination + "/" + path
        if gone ? !options.keepDeleted : !options.keepChanged {
            let r = Guard.removeTree(from)
            if r != 0 && r != ENOENT { note(ArchivistError.io("remove", from, r)); return false }
            return true
        }
        guard access(destination, F_OK) == 0 else { return false }
        let to = pastFolder + "/" + path
        do { try makeDirs((to as NSString).deletingLastPathComponent) } catch { note(error); return false }
        var r = Engine.moveExclusive(from, to)
        if r == EPERM {
            var st = stat()
            if Guard.lstat(from, &st) == 0, st.st_flags != 0, Guard.chflags(from, 0) == 0 {
                r = Engine.moveExclusive(from, to)
                Guard.chflags(r == 0 ? to : from, st.st_flags)
            }
        }
        if r == EEXIST { r = Engine.moveExclusive(from, to + "~" + UUID().uuidString.prefix(8)) }
        if r == ENOENT { return true }
        guard r == 0 else { note(ArchivistError.io("move to \(Names.past)", from, r)); return false }
        lock.lock(); retired += 1; lock.unlock()
        return true
    }

    public static func moveExclusive(_ from: String, _ to: String) -> Int32 {
        if Guard.rename(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let e = errno
        guard e == ENOTSUP || e == EINVAL else { return e }
        var st = stat()
        if Guard.lstat(to, &st) == 0 { return EEXIST }
        return Guard.rename(from, to) == 0 ? 0 : errno
    }

    private func allowWriting(_ dir: String) {
        var st = stat()
        if Guard.lstat(dir, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_mode & S_IWUSR == 0 { Guard.chmod(dir, st.st_mode & 0o7777 | S_IWUSR) }
    }


    private func offset(_ e: Entry) -> Int64 {
        let fd = open(source + "/" + e.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return Int64.max }
        defer { close(fd) }
        var l2p = log2phys(l2p_flags: 0, l2p_contigbytes: 1, l2p_devoffset: 0)
        return fcntl(fd, F_LOG2PHYS_EXT, &l2p) == 0 ? l2p.l2p_devoffset : Int64.max
    }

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
        func inside(_ a: String, _ b: String) -> Bool {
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

    private static var held = Set<String>()
    private static let heldLock = NSLock()

    private func takeRunLock(_ stateDir: String) throws -> Int32 {
        let path = stateDir + "/run.lock"
        for _ in 0..<2 {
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
            if !linked && tfd >= 0 && linkErr != EEXIST {
                fd = Guard.open(path, O_CREAT | O_EXCL | O_RDWR, 0o644)
                if fd >= 0 {
                    let body = "\(getpid())\n\(Engine.machineName)\n"
                    _ = body.withCString { write(fd, $0, strlen($0)) }
                    linked = true
                }
            }
            if fd >= 0 {
                if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
                Self.heldLock.lock(); Self.held.insert(path); Self.heldLock.unlock()
                return fd
            }
            Self.heldLock.lock(); let ours = Self.held.contains(path); Self.heldLock.unlock()
            let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            if lines.count > 1, lines[1] != Engine.machineName {
                var lst = stat()
                let age = lstat(path, &lst) == 0 ? Date().timeIntervalSince1970 - Double(lst.st_mtimespec.tv_sec) : 0
                if age < 12 * 3600 { throw ArchivistError.refused("Archivist on another Mac is copying to this destination.") }
            } else if let pid = lines.first.flatMap({ Int32($0) }),
               pid == getpid() ? ours : (kill(pid, 0) == 0 || errno == EPERM) {
                throw ArchivistError.refused("Another Archivist run (pid \(pid)) is copying to this destination.")
            }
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
        unlinkat(AT_FDCWD, stateDir, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY)
    }

    private func barrierSync(_ fd: Int32) {
        if fcntl(fd, F_BARRIERFSYNC) != 0 { fsync(fd) }
    }

    private func fullSync(_ fd: Int32) {
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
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

public struct Survey: Sendable, Codable {
    public init() {}
    public var files = 0
    public var bytes: Int64 = 0
    public var toCopy = 0
    public var bytesToCopy: Int64 = 0
    public var smallToCopy = 0
    public var bigBytesToCopy: Int64 = 0
    public var destinationExists = false
    public var compared = true
    public var pending: [String: Double] = [:]
    public static let pendingLimit = 2000
    public var toRetire = 0

    static func sourceScanner(_ source: String, excluded: Set<String>) -> TreeScanner {
        let sourceIsBackup = FileManager.default.fileExists(atPath: source + "/" + Names.state)
        let drive = try? Drive.of(path: source)
        var src = TreeScanner(excluded: excluded,
                              skipRootNames: (drive?.mountPoint == source ? Drive.systemRootNames : []).union([Names.past, Names.state] + (sourceIsBackup ? Names.legacyPasts : [])))
        src.skipAppleDouble = drive.map { Engine.fat.contains($0.fileSystem) } ?? false
        return src
    }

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
            let files = entries.filter { $0.kind == .file || $0.kind == .symlink }, bigFile = Options().bigFile
            s.toCopy = files.count; s.bytesToCopy = s.bytes
            s.smallToCopy = files.filter { $0.size < bigFile }.count
            s.bigBytesToCopy = files.filter { $0.size >= bigFile }.reduce(0) { $0 + $1.size }
            return s
        }
        var dst = TreeScanner(skipRootNames: [Names.past, Names.state])
        for name in Names.legacyPasts {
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
