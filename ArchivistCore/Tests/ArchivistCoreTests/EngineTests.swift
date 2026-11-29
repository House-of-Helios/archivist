import Darwin
import Foundation
import XCTest
@testable import ArchivistCore

/// Test trees live in _devdata/tests (gitignored).
let testRoot: String = {
    let here = URL(fileURLWithPath: #filePath)
    return here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("_devdata/tests").path
}()

final class EngineTests: XCTestCase {
    var src = "", dst = ""

    override func setUpWithError() throws {
        let base = testRoot + "/" + name.filter { $0.isLetter || $0.isNumber } + "-" + UUID().uuidString.prefix(6)
        src = base + "/src"
        dst = base + "/dst"
        try FileManager.default.createDirectory(atPath: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // The fixture's "deny delete" ACL would make the tree undeletable: strip ACLs first.
        let base = (src as NSString).deletingLastPathComponent
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/chmod")
        p.arguments = ["-RN", base]
        try? p.run(); p.waitUntilExit()
        try? FileManager.default.removeItem(atPath: base)
    }

    // MARK: fixture

    func write(_ rel: String, _ text: String, mtime: Double? = nil) {
        let p = src + "/" + rel
        try! FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! text.write(toFile: p, atomically: false, encoding: .utf8)
        if let mtime { setMtime(p, mtime) }
    }

    func setMtime(_ p: String, _ t: Double) {
        var times = [timespec(tv_sec: Int(t), tv_nsec: Int((t - floor(t)) * 1e9)),
                     timespec(tv_sec: Int(t), tv_nsec: Int((t - floor(t)) * 1e9))]
        XCTAssertEqual(utimensat(AT_FDCWD, p, &times, AT_SYMLINK_NOFOLLOW), 0)
    }

    func sh(_ args: String...) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        try! p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
    }

    /// A tree with every Mac file detail Archivist promises to keep.
    func buildFixture() {
        write("plain.txt", "hello")
        write("café ☀️ name with spaces.txt", "unicode")
        write("deep/" + (1...30).map { "d\($0)" }.joined(separator: "/") + "/bottom.txt", "deep")
        try! FileManager.default.createDirectory(atPath: src + "/empty", withIntermediateDirectories: true)

        write("xattr.txt", "x")
        XCTAssertEqual(setxattr(src + "/xattr.txt", "org.house.note", "warm", 4, 0, 0), 0)
        let fork = [UInt8](repeating: 7, count: 300)
        XCTAssertEqual(setxattr(src + "/xattr.txt", XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0), 0)

        write("acl.txt", "acl")
        sh("/bin/chmod", "+a", "everyone deny delete", src + "/acl.txt")

        write("hidden-flag.txt", "flag")
        XCTAssertEqual(chflags(src + "/hidden-flag.txt", UInt32(UF_HIDDEN)), 0)

        write("setuid-tool", "#!/bin/sh\n")
        XCTAssertEqual(chmod(src + "/setuid-tool", 0o4755), 0)

        write("links/a.txt", "linked")
        XCTAssertEqual(link(src + "/links/a.txt", src + "/links/b.txt"), 0)
        XCTAssertEqual(symlink("a.txt", src + "/links/sym"), 0)

        // Sparse: 1 MiB data, 64 MiB hole, 1 MiB data.
        let fd = open(src + "/sparse.img", O_CREAT | O_WRONLY, 0o644)
        let mb = [UInt8](repeating: 1, count: 1 << 20)
        _ = mb.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        lseek(fd, 65 << 20, SEEK_SET)
        _ = mb.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        close(fd)

        write("dated.txt", "old", mtime: 1_000_000_000.123456789)
        setMtime(src + "/deep", 1_100_000_000)
    }

    func backup(_ opts: Options = Options()) throws -> Report {
        var o = opts
        if o.lanes == nil { o.lanes = Lanes(small: 4, big: 2, together: true, diskOrder: false) }
        return try Engine(source: src, destination: dst, options: o).run()
    }

    // MARK: checks

    func xattrs(_ p: String) -> [String: [UInt8]] {
        let n = listxattr(p, nil, 0, XATTR_NOFOLLOW)
        guard n > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: n)
        listxattr(p, &names, n, XATTR_NOFOLLOW)
        var out: [String: [UInt8]] = [:]
        for name in names.split(separator: 0).map({ String(cString: Array($0) + [0]) }) {
            if name == "com.apple.provenance" { continue } // stamped by macOS on every write
            let size = getxattr(p, name, nil, 0, 0, XATTR_NOFOLLOW)
            var v = [UInt8](repeating: 0, count: max(size, 0))
            getxattr(p, name, &v, v.count, 0, XATTR_NOFOLLOW)
            out[name] = v
        }
        return out
    }

    func acl(_ p: String) -> String {
        guard let a = acl_get_link_np(p, ACL_TYPE_EXTENDED) else { return "" }
        defer { acl_free(UnsafeMutableRawPointer(a)) }
        guard let t = acl_to_text(a, nil) else { return "" }
        defer { acl_free(t) }
        // Drop the owner UUID column noise: keep the rule lines as written.
        return String(cString: t).split(separator: "\n").map { $0.split(separator: ":").suffix(3).joined(separator: ":") }.joined(separator: "\n")
    }

    func lst(_ p: String) -> stat { var s = stat(); XCTAssertEqual(lstat(p, &s), 0, p); return s }

    func assertSame(_ rel: String, file: StaticString = #filePath, line: UInt = #line) {
        let a = src + "/" + rel, b = dst + "/" + rel
        let sa = lst(a), sb = lst(b)
        XCTAssertEqual(sa.st_mode, sb.st_mode, "mode \(rel)", file: file, line: line)
        XCTAssertEqual(sa.st_flags, sb.st_flags, "flags \(rel)", file: file, line: line)
        if sa.st_mode & S_IFMT != S_IFDIR { // a folder's size is the file system's own bookkeeping
            XCTAssertEqual(sa.st_size, sb.st_size, "size \(rel)", file: file, line: line)
            XCTAssertEqual(sa.st_mtimespec.tv_sec, sb.st_mtimespec.tv_sec, "mtime \(rel)", file: file, line: line)
            XCTAssertEqual(sa.st_mtimespec.tv_nsec, sb.st_mtimespec.tv_nsec, "mtime ns \(rel)", file: file, line: line)
        }
        XCTAssertEqual(xattrs(a), xattrs(b), "xattrs \(rel)", file: file, line: line)
        XCTAssertEqual(acl(a), acl(b), "acl \(rel)", file: file, line: line)
        if sa.st_mode & S_IFMT == S_IFREG {
            XCTAssertEqual(FileManager.default.contents(atPath: a), FileManager.default.contents(atPath: b), "data \(rel)", file: file, line: line)
        }
    }

    func allPaths(_ root: String) -> Set<String> {
        Set(FileManager.default.enumerator(atPath: root)!.compactMap { $0 as? String }
            .filter { !$0.hasPrefix(Names.past) && !$0.hasPrefix(Names.state) })
    }

    // MARK: tests

    func testRoundTripKeepsEveryMacDetail() throws {
        buildFixture()
        // clone, copyfile, and the trimmed writer a network destination gets: each keeps every detail.
        for (clone, trimmed) in [(false, false), (true, false), (false, true)] {
            try? FileManager.default.removeItem(atPath: dst)
            try FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
            var o = Options()
            o.allowClone = clone
            o.trimmedWrites = trimmed
            let r = try backup(o)
            XCTAssertEqual(r.problems, [], "clone \(clone)")
            XCTAssertEqual(allPaths(src), allPaths(dst), "clone \(clone)")
            for rel in allPaths(src) { assertSame(rel) }

            // Hard links stay one file; symlinks stay links; holes stay holes.
            XCTAssertEqual(lst(dst + "/links/a.txt").st_ino, lst(dst + "/links/b.txt").st_ino, "hard link, clone \(clone)")
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: dst + "/links/sym")
            XCTAssertEqual(target, "a.txt")
            XCTAssertLessThan(Int64(lst(dst + "/sparse.img").st_blocks) * 512, 8 << 20, "sparse, clone \(clone)")
            // Folder dates survive the files written inside them.
            XCTAssertEqual(lst(dst + "/deep").st_mtimespec.tv_sec, 1_100_000_000)
        }
    }

    func testSecondRunWithNothingChangedCopiesNothing() throws {
        buildFixture()
        _ = try backup()
        let r = try backup()
        XCTAssertEqual(r.copied, 0)
        XCTAssertEqual(r.retired, 0)
        XCTAssertEqual(r.problems, [])
        XCTAssertNil(r.pastFolder)
    }

    func testChangedAndDeletedFilesMoveToPastNeverLost() throws {
        write("keep.txt", "same", mtime: 1_500_000_000)
        write("change.txt", "version one", mtime: 1_500_000_000)
        write("gone.txt", "bye", mtime: 1_500_000_000)
        write("gone-dir/inner.txt", "inner")
        _ = try backup()
        let keepInode = lst(dst + "/keep.txt").st_ino

        write("change.txt", "version two!", mtime: 1_600_000_000)
        unlink(src + "/gone.txt")
        try FileManager.default.removeItem(atPath: src + "/gone-dir")
        let r = try backup()

        XCTAssertEqual(r.copied, 1)
        XCTAssertEqual(r.retired, 3) // old change.txt, gone.txt, gone-dir
        XCTAssertEqual(try String(contentsOfFile: dst + "/change.txt", encoding: .utf8), "version two!")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/gone.txt"))
        let past = try XCTUnwrap(r.pastFolder)
        XCTAssertEqual(try String(contentsOfFile: past + "/change.txt", encoding: .utf8), "version one")
        XCTAssertEqual(try String(contentsOfFile: past + "/gone.txt", encoding: .utf8), "bye")
        XCTAssertEqual(try String(contentsOfFile: past + "/gone-dir/inner.txt", encoding: .utf8), "inner")
        XCTAssertEqual(lst(dst + "/keep.txt").st_ino, keepInode, "unchanged file untouched")
    }

    func testAFileThatBecomesAFolderKeepsTheOldFileInPast() throws {
        write("thing", "a file")
        _ = try backup()
        unlink(src + "/thing")
        write("thing/inside.txt", "now a folder")
        let r = try backup()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(try String(contentsOfFile: dst + "/thing/inside.txt", encoding: .utf8), "now a folder")
        XCTAssertEqual(try String(contentsOfFile: r.pastFolder! + "/thing", encoding: .utf8), "a file")
    }

    func testExcludedFoldersAreLeftOut() throws {
        write("keep/a.txt", "a")
        write("skip/b.txt", "b")
        write("keep/skip/c.txt", "c")
        var o = Options()
        o.excluded = ["skip"]
        _ = try backup(o)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/keep/a.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/keep/skip/c.txt"), "only the top-level path is excluded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/skip"))
    }

    func testLeftoverTempsAreRemovedAndADeadRunsLockIsTakenOver() throws {
        write("a.txt", "a")
        try FileManager.default.createDirectory(atPath: dst + "/" + Names.state, withIntermediateDirectories: true)
        try "999999\n".write(toFile: dst + "/" + Names.state + "/run.lock", atomically: false, encoding: .utf8)
        try "half".write(toFile: dst + "/" + Names.tempPrefix + "DEADBEEF", atomically: false, encoding: .utf8)
        let r = try backup()
        XCTAssertEqual(r.problems, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/" + Names.tempPrefix + "DEADBEEF"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/" + Names.state + "/run.lock"))
        XCTAssertEqual(r.retired, 0, "temps are not the person's files: never moved to _Archive")
    }

    func testALiveRunsLockRefuses() throws {
        write("a.txt", "a")
        try FileManager.default.createDirectory(atPath: dst + "/" + Names.state, withIntermediateDirectories: true)
        try "\(getppid())\n".write(toFile: dst + "/" + Names.state + "/run.lock", atomically: false, encoding: .utf8)   // another live process
        XCTAssertThrowsError(try backup())
    }

    func testRefusesADestinationInsideTheSource() throws {
        write("a.txt", "a")
        XCTAssertThrowsError(try Engine(source: src, destination: src + "/inner").run())
        XCTAssertThrowsError(try Engine(source: src, destination: (src as NSString).deletingLastPathComponent).run())
    }

    func testDryRunWritesNothing() throws {
        write("a.txt", "a")
        var o = Options()
        o.dryRun = true
        let r = try backup(o)
        XCTAssertEqual(r.copied, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst), [], "a dry run makes no state, no lock")
        _ = try backup()
        let before = try FileManager.default.subpathsOfDirectory(atPath: dst).sorted()
        _ = try backup(o)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: dst).sorted(), before)
    }

    func testUnreadableSourceFolderKeepsItsBackup() throws {
        write("locked/keep.txt", "k")
        write("open/a.txt", "a")
        _ = try backup()
        chmod(src + "/locked", 0)
        defer { chmod(src + "/locked", 0o755) }
        let r = try backup()
        XCTAssertFalse(r.problems.isEmpty, "the unreadable folder is reported")
        XCTAssertEqual(r.retired, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/locked/keep.txt"), "what can't be read is not treated as gone")
    }

    func testEmptySourceLeavesTheBackupAlone() throws {
        write("a.txt", "a")
        _ = try backup()
        try FileManager.default.removeItem(atPath: src + "/a.txt")
        XCTAssertThrowsError(try backup())
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/a.txt"))
    }

    func testOldVersionStaysWhenItCannotBeArchived() throws {
        write("a.txt", "one")
        _ = try backup()
        write("a.txt", "two", mtime: 2_000_000_000)
        FileManager.default.createFile(atPath: dst + "/" + Names.past, contents: Data())   // a file blocks the archive folder
        let r = try backup()
        XCTAssertFalse(r.problems.isEmpty)
        XCTAssertEqual(try String(contentsOfFile: dst + "/a.txt", encoding: .utf8), "one", "never replaced without its archive copy")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dst).filter { $0.hasPrefix(Names.tempPrefix) }, [])
    }

    func testReadOnlySourceFolderCanStillBeBackedUpAgain() throws {
        write("ro/a.txt", "a")
        chmod(src + "/ro", 0o555)
        defer { chmod(src + "/ro", 0o755); chmod(dst + "/ro", 0o755) }
        _ = try backup()                      // the backup's ro/ folder is now read-only too
        chmod(src + "/ro", 0o755); write("ro/b.txt", "b"); chmod(src + "/ro", 0o555)
        XCTAssertEqual(try backup().problems, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/ro/b.txt"))
    }

    func testDestinationInsideSourceIsRefusedByIdentity() throws {
        write("a.txt", "a")
        let link = testRoot + "/link-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: src)
        defer { try? FileManager.default.removeItem(atPath: link) }
        XCTAssertThrowsError(try Engine(source: src, destination: link + "/inside", options: Options()).run())
    }

    func testTheSourceIsNeverWritten() throws {
        buildFixture()
        let before = allPaths(src).map { rel -> String in
            let s = lst(src + "/" + rel)
            return "\(rel) \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec) \(s.st_size) \(s.st_ino)"
        }.sorted()
        _ = try backup()
        let after = allPaths(src).map { rel -> String in
            let s = lst(src + "/" + rel)
            return "\(rel) \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec) \(s.st_size) \(s.st_ino)"
        }.sorted()
        XCTAssertEqual(before, after)
    }

    func testScannerSeesWhatFileManagerSees() throws {
        buildFixture()
        var scanner = TreeScanner()
        let (entries, problems) = try scanner.scan(src)
        XCTAssertEqual(problems, [])
        XCTAssertEqual(Set(entries.map(\.path)), allPaths(src))
        let plain = try XCTUnwrap(entries.first { $0.path == "plain.txt" })
        XCTAssertEqual(plain.size, 5)
        XCTAssertEqual(plain.kind, .file)
        XCTAssertEqual(entries.first { $0.path == "links/a.txt" }?.links, 2)
        XCTAssertEqual(entries.first { $0.path == "dated.txt" }?.mtime ?? 0, 1_000_000_000.123456789, accuracy: 1e-6)
    }

    func testASymlinkAtTheDestinationIsNeverWrittenThrough() throws {
        write("docs/a.txt", "mine")
        let outside = (dst as NSString).deletingLastPathComponent + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        XCTAssertEqual(symlink(outside, dst + "/docs"), 0)
        let r = try backup()
        XCTAssertEqual(r.problems, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/a.txt"), "nothing lands outside the destination")
        XCTAssertEqual(try String(contentsOfFile: dst + "/docs/a.txt", encoding: .utf8), "mine")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: r.pastFolder! + "/docs"), outside)
    }

    func testPatternsLeaveNamesOutAnywhereAndNeverRetireThem() throws {
        write("a.txt", "a")
        write("deep/b.tmp", "b")
        write("node_modules/x.js", "x")
        try FileManager.default.createDirectory(atPath: dst + "/deep", withIntermediateDirectories: true)
        try "old".write(toFile: dst + "/deep/old.tmp", atomically: false, encoding: .utf8)
        var o = Options()
        o.patterns = ["*.tmp", "node_modules"]
        let r = try backup(o)
        XCTAssertEqual(r.problems, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/a.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/deep/b.tmp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/node_modules"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/deep/old.tmp"), "left-out names at the destination are not ours to move")
        XCTAssertEqual(r.retired, 0)
    }

    func testSurveyCountsWhatWouldBeCopied() throws {
        write("a.txt", "aaaa")
        write("b/c.txt", "cc")
        var s = try Survey.of(source: src, destination: dst + "/nothing-yet")
        XCTAssertEqual(s.files, 2); XCTAssertEqual(s.bytes, 6); XCTAssertFalse(s.destinationExists); XCTAssertEqual(s.bytesToCopy, 6)
        _ = try backup()
        s = try Survey.of(source: src, destination: dst)
        XCTAssertEqual(s.toCopy, 0)
        write("a.txt", "changed!", mtime: 1_700_000_000)
        s = try Survey.of(source: src, destination: dst)
        XCTAssertEqual(s.toCopy, 1)
    }

    func testWideScanListsTheSameTreeInTheSameOrder() throws {
        for i in 0..<30 { write("d\(i % 5)/e\(i % 3)/f\(i).txt", "x\(i)") }
        write("top.txt", "t")
        write("d1/node_modules/skip.js", "s")
        var one = TreeScanner(); one.width = 1; one.patterns = ["node_modules"]
        var wide = TreeScanner(); wide.width = 16; wide.patterns = ["node_modules"]
        let a = try one.scan(src), b = try wide.scan(src)
        XCTAssertEqual(a.entries, b.entries)
        XCTAssertEqual(a.entries.count, 1 + 5 + 15 + 30)
        XCTAssertFalse(b.entries.contains { $0.path.contains("node_modules") })
    }

    func testOneFileACLLookupMatchesTheScan() throws {
        write("plain.txt", "p")
        write("acl.txt", "a")
        sh("/bin/chmod", "+a", "everyone deny delete", src + "/acl.txt")
        XCTAssertTrue(TreeScanner.hasACL(src + "/acl.txt"))
        XCTAssertFalse(TreeScanner.hasACL(src + "/plain.txt"))
        var s = TreeScanner()
        let found = try s.scan(src).entries
        XCTAssertTrue(s.askedACL, "a local scan reads ACLs itself")
        XCTAssertEqual(found.first { $0.path == "acl.txt" }?.hasACL, true)
    }

    func testStoppedSurveyGivesNoNumber() {
        write("a.txt", "aaaa")
        XCTAssertThrowsError(try Survey.size(of: src, stop: { true }))
        XCTAssertThrowsError(try Survey.of(source: src, destination: dst, stop: { true }))
        XCTAssertEqual(try Survey.size(of: src, stop: { false }).bytes, 4)
    }

    func testModelNamesTellTheKindWhenTheCaseHidesIt() {
        XCTAssertEqual(Drive.kindFromModel(vendor: "WD", product: "My Passport 2629"), .spinning)
        XCTAssertEqual(Drive.kindFromModel(vendor: "WD", product: "My Passport SSD"), .ssd)
        XCTAssertEqual(Drive.kindFromModel(vendor: "Samsung", product: "PSSD T7"), .ssd)
        XCTAssertEqual(Drive.kindFromModel(vendor: "Seagate", product: "Expansion HDD"), .spinning)
        XCTAssertEqual(Drive.kindFromModel(vendor: "ASMedia", product: "ASM2362"), .unknown, "a bare bridge chip says nothing")
        XCTAssertEqual(Drive.kindFromModel(vendor: nil, product: nil), .unknown)
    }

    func testFinderViewFilesAreNeverCopiedOrRetired() throws {
        write("a.txt", "a")
        write(".DS_Store", "finder at the source")
        try "finder at the destination".write(toFile: dst + "/.DS_Store", atomically: false, encoding: .utf8)
        let r = try backup()
        XCTAssertEqual(r.retired, 0)
        XCTAssertEqual(try String(contentsOfFile: dst + "/.DS_Store", encoding: .utf8), "finder at the destination")
    }

    func testScheduleRules() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        func at(_ h: Int, _ m: Int, day: Int = 24) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: h, minute: m))! }
        let here = at(0, 0, day: 1)
        XCTAssertFalse(Schedule.hourly(minute: 15).isDue(now: at(12, 20), lastRun: nil, destinationSince: nil, calendar: cal), "no destination, no run")
        XCTAssertTrue(Schedule.hourly(minute: 15).isDue(now: at(12, 20), lastRun: at(11, 16), destinationSince: here, calendar: cal))
        XCTAssertFalse(Schedule.hourly(minute: 15).isDue(now: at(12, 20), lastRun: at(12, 16), destinationSince: here, calendar: cal))
        XCTAssertFalse(Schedule.hourly(minute: 15).isDue(now: at(12, 10), lastRun: at(11, 16), destinationSince: here, calendar: cal), "12:15 not reached yet")
        let daily = Schedule.daily(hour: 14, minute: 0)
        XCTAssertFalse(daily.isDue(now: at(13, 0), lastRun: at(14, 5, day: 23), destinationSince: here, calendar: cal))
        XCTAssertTrue(daily.isDue(now: at(14, 10), lastRun: at(14, 5, day: 23), destinationSince: here, calendar: cal))
        XCTAssertTrue(daily.isDue(now: at(9, 0), lastRun: at(14, 5, day: 22), destinationSince: here, calendar: cal), "slept through yesterday's time")
        XCTAssertFalse(daily.isDue(now: at(14, 20), lastRun: at(14, 15), destinationSince: here, calendar: cal))
        XCTAssertFalse(daily.isDue(now: at(22, 0), lastRun: nil, destinationSince: here, setAt: at(21, 59), calendar: cal), "chosen after today's time: waits for tomorrow")
        XCTAssertTrue(daily.isDue(now: at(14, 1, day: 25), lastRun: nil, destinationSince: here, setAt: at(21, 59), calendar: cal), "then runs at tomorrow's time")
        // 2026-11-24 is a Tuesday (weekday 3).
        let weekly = Schedule.weekly(weekday: 3, hour: 9, minute: 0)
        XCTAssertTrue(weekly.isDue(now: at(9, 30), lastRun: at(9, 5, day: 17), destinationSince: here, calendar: cal))
        XCTAssertFalse(weekly.isDue(now: at(8, 30), lastRun: at(9, 5, day: 17), destinationSince: here, calendar: cal), "this Tuesday's 9:00 not reached")
        XCTAssertFalse(weekly.isDue(now: at(9, 30), lastRun: at(9, 10), destinationSince: here, calendar: cal))
        XCTAssertTrue(Schedule.whenConnected.isDue(now: at(12, 0), lastRun: at(9, 0), destinationSince: at(11, 50), calendar: cal))
        XCTAssertFalse(Schedule.whenConnected.isDue(now: at(12, 0), lastRun: at(11, 55), destinationSince: at(11, 50), calendar: cal), "once per connection")
        XCTAssertFalse(Schedule.byHand.isDue(now: at(12, 0), lastRun: nil, destinationSince: here, calendar: cal))
    }

    func testAttributesCopiedInPiecesMatchTheOriginal() throws {
        write("Icon\r", "")
        write("copy", "")
        let fork = (0..<412_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }   // a custom folder icon's size
        let info = [UInt8](repeating: 7, count: 32)
        XCTAssertEqual(setxattr(src + "/Icon\r", XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, XATTR_NOFOLLOW), 0)
        XCTAssertEqual(setxattr(src + "/Icon\r", "com.apple.FinderInfo", info, info.count, 0, XATTR_NOFOLLOW), 0)
        XCTAssertEqual(Engine.copyAttributesInPieces(from: src + "/Icon\r", to: src + "/copy"), [])
        func read(_ name: String) -> [UInt8] {
            let n = getxattr(src + "/copy", name, nil, 0, 0, XATTR_NOFOLLOW)
            var b = [UInt8](repeating: 0, count: max(n, 0))
            _ = getxattr(src + "/copy", name, &b, b.count, 0, XATTR_NOFOLLOW)
            return b
        }
        XCTAssertEqual(read(XATTR_RESOURCEFORK_NAME), fork)
        // A fork of exactly two 64 KB pieces: nothing to fetch after the second.
        write("even", "")
        write("even-copy", "")
        let even = [UInt8](repeating: 9, count: 128 << 10)
        XCTAssertEqual(setxattr(src + "/even", XATTR_RESOURCEFORK_NAME, even, even.count, 0, XATTR_NOFOLLOW), 0)
        XCTAssertEqual(Engine.copyAttributesInPieces(from: src + "/even", to: src + "/even-copy"), [])
        XCTAssertEqual(getxattr(src + "/even-copy", XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW), even.count)
        XCTAssertEqual(read("com.apple.FinderInfo"), info)
    }

    func testAPersonsOwnPastAndArchiveFoldersAreBackedUp() throws {
        write("_Past/old-plan.md", "p")
        write("_Archive/notes.md", "a")
        write("now.md", "n")
        let r = try backup()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(try String(contentsOfFile: dst + "/_Past/old-plan.md", encoding: .utf8), "p")
        XCTAssertEqual(try String(contentsOfFile: dst + "/_Archive/notes.md", encoding: .utf8), "a")
        XCTAssertEqual(try backup().copied, 0, "the copies are compared, not copied again")
    }

    func testABackupCanBeBackedUpAgain() throws {
        write("a.txt", "a")
        _ = try backup()                                   // dst now has .archivist/ (and _Past/ after a change)
        write("a.txt", "changed", mtime: 1_700_000_000)
        _ = try backup()
        let second = (dst as NSString).deletingLastPathComponent + "/second"
        let r = try Engine(source: dst, destination: second).run()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(try String(contentsOfFile: second + "/a.txt", encoding: .utf8), "changed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second + "/" + Names.past + "/" + (try FileManager.default.contentsOfDirectory(atPath: dst + "/" + Names.past)).first! + "/a.txt"),
                       "the first backup's earlier versions are not copied into the second's")
    }

    func testStopCutsABigFileMidCopyAndLeavesNothingHalfDone() throws {
        let fd = open(src + "/big.bin", O_CREAT | O_WRONLY, 0o644)
        let chunk = (0..<(8 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 2654435761) }
        for _ in 0..<64 { _ = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } }   // 512 MiB
        close(fd)
        write("small.txt", "s")
        var o = Options(); o.allowClone = false; o.lanes = Lanes(small: 1, big: 1, together: false, diskOrder: false)
        let engine = Engine(source: src, destination: dst, options: o)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { engine.stop() }
        let t = Date()
        let r = try engine.run()
        XCTAssertTrue(r.stopped)
        XCTAssertLessThan(Date().timeIntervalSince(t), 5)
        let left = try FileManager.default.contentsOfDirectory(atPath: dst)
        XCTAssertFalse(left.contains { $0.hasPrefix(Names.tempPrefix) }, "no temp file left behind")
        if FileManager.default.fileExists(atPath: dst + "/big.bin") {
            XCTAssertEqual(lst(dst + "/big.bin").st_size, 512 << 20, "a big file there must be whole")
        }
    }

    func testOnePastPerBackupAndTheKeepSwitches() throws {
        write("keep.txt", "k", mtime: 1_500_000_000)
        write("change.txt", "one", mtime: 1_500_000_000)
        write("gone.txt", "bye", mtime: 1_500_000_000)
        _ = try backup()
        write("change.txt", "two", mtime: 1_600_000_000)
        unlink(src + "/gone.txt")
        let root = (dst as NSString).deletingLastPathComponent + "/pastroot"
        var o = Options(); o.pastRoot = root; o.pastSubfolder = "Music"; o.stamp = "2026-11-24 120000"
        let r = try backup(o)
        XCTAssertEqual(r.retired, 2)
        XCTAssertEqual(try String(contentsOfFile: root + "/2026-11-24 120000/Music/change.txt", encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOfFile: root + "/2026-11-24 120000/Music/gone.txt", encoding: .utf8), "bye")

        // Switches off: a mirror. Changed replaced in place, deleted removed.
        write("change.txt", "three", mtime: 1_700_000_000)
        unlink(src + "/keep.txt")
        var off = Options(); off.keepChanged = false; off.keepDeleted = false; off.pastRoot = root; off.stamp = "2026-11-25 120000"
        let r2 = try backup(off)
        XCTAssertEqual(r2.retired, 0)
        XCTAssertEqual(try String(contentsOfFile: dst + "/change.txt", encoding: .utf8), "three")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/keep.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/2026-11-25 120000"))
    }

    func testPruneByAgeAndSpaceNeverTheNewest() throws {
        let root = (dst as NSString).deletingLastPathComponent + "/prune"
        for n in ["2025-01-01 000000", "2026-06-01 000000", "2026-11-20 000000", "2026-11-24 000000"] {
            try FileManager.default.createDirectory(atPath: root + "/" + n, withIntermediateDirectories: true)
            try "x".write(toFile: root + "/" + n + "/f", atomically: false, encoding: .utf8)
        }
        let now = Past.stampFormat.date(from: "2026-11-24 120000")!
        var removed = Past.prune(root, keepDays: 90, minFree: 0, now: now)
        XCTAssertEqual(removed, ["2025-01-01 000000", "2026-06-01 000000"])
        var calls = 0
        removed = Past.prune(root, keepDays: nil, minFree: 100, now: now, freeSpace: { _ in calls += 1; return calls > 1 ? 1000 : 0 })
        XCTAssertEqual(removed, ["2026-11-20 000000"], "space guard: oldest first, newest kept")
        XCTAssertEqual(Past.prune(root, keepDays: 0, minFree: .max, now: now), [], "the newest is never removed")
        XCTAssertEqual(Past.list(root).map(\.files), [1])
    }

    func testCustomFolderIconsSurviveTheBackup() throws {
        write("Photos/a.jpg", "a")
        let iconFile = src + "/Photos/Icon\r"
        FileManager.default.createFile(atPath: iconFile, contents: Data())
        let fork = [UInt8](repeating: 9, count: 512)
        XCTAssertEqual(setxattr(iconFile, XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0), 0)
        var info = [UInt8](repeating: 0, count: 32); info[8] = 0x04   // kHasCustomIcon
        XCTAssertEqual(setxattr(src + "/Photos", XATTR_FINDERINFO_NAME, info, info.count, 0, 0), 0)
        XCTAssertEqual(try backup().problems, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/Photos/Icon\r"), "the icon file is copied")
        XCTAssertEqual(xattrs(dst + "/Photos/Icon\r")[XATTR_RESOURCEFORK_NAME], fork, "with the icon in its resource fork")
        XCTAssertEqual(xattrs(dst + "/Photos")[XATTR_FINDERINFO_NAME]?[8], 0x04, "and the folder still says it has a custom icon")
    }

    func testBuildOutputIsLeftOutOnlyBesideItsProjectFile() throws {
        write("rust/Cargo.toml", "x")
        write("rust/target/debug/big.bin", "b")
        write("essay/target/goal.txt", "keep")   // a folder named target that is someone's work
        var o = Options()
        o.patterns = ["target@Cargo.toml"]
        _ = try backup(o)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/rust/target"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/rust/Cargo.toml"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/essay/target/goal.txt"))
    }

    func testStopDuringTheScanWritesNothingAndArchivesNothing() throws {
        for i in 0..<50 { write("d\(i)/f.txt", "x") }
        _ = try backup()
        let e = Engine(source: src, destination: dst, options: Options())
        e.stop()   // stopped before the scan begins: the scan ends at once
        let r = try e.run()
        XCTAssertTrue(r.stopped)
        XCTAssertEqual(r.retired, 0, "a cut-short scan must not make the rest look deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/d49/f.txt"))
    }

    func testRelativePathsFinish() throws {
        write("a.txt", "a")
        let cwd = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(testRoot)
        defer { FileManager.default.changeCurrentDirectoryPath(cwd) }
        let rel = { (p: String) in String(p.dropFirst(testRoot.count + 1)) }
        let r = try Engine(source: rel(src), destination: rel(dst) + "/rel", options: Options()).run()   // looped forever before
        XCTAssertEqual(r.copied, 1)
    }

    func testWhatADeadRunWroteIsCopiedAgain() throws {
        write("a.txt", "good")
        write("b.txt", "good")
        _ = try backup()
        sleep(3)   // the dead run starts later than the good backup
        // A run that died: its lock is left, and it wrote a.txt half (right size and date, wrong bytes).
        try FileManager.default.createDirectory(atPath: dst + "/.archivist", withIntermediateDirectories: true)
        try "999999\n".write(toFile: dst + "/.archivist/run.lock", atomically: false, encoding: .utf8)
        let h = open(dst + "/a.txt", O_WRONLY); _ = "XXXX".withCString { Darwin.write(h, $0, 4) }; close(h)
        var t = [timespec](repeating: timespec(tv_sec: 1_000_000_000, tv_nsec: 0), count: 2)
        var st = stat(); lstat(src + "/a.txt", &st); t[0] = st.st_mtimespec; t[1] = st.st_mtimespec
        utimensat(AT_FDCWD, dst + "/a.txt", &t, AT_SYMLINK_NOFOLLOW)
        let r = try backup()
        XCTAssertEqual(try String(contentsOfFile: dst + "/a.txt", encoding: .utf8), "good", "the dead run's half file is copied again")
        XCTAssertEqual(r.copied, 1, "only what the dead run touched")
        XCTAssertEqual(r.retired, 0, "the dead run's own half file is not an earlier version")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst + "/.archivist"), "no empty state folder left behind")
    }

    func testALockLeftByThisProcessAfterAnUnplugIsTakenOver() throws {
        write("a.txt", "good")
        _ = try backup()
        // The drive vanished mid-run: the lock (naming this very process) could not be removed.
        try FileManager.default.createDirectory(atPath: dst + "/.archivist", withIntermediateDirectories: true)
        try "\(getpid())\n".write(toFile: dst + "/.archivist/run.lock", atomically: false, encoding: .utf8)
        XCTAssertNoThrow(try backup(), "not mistaken for a run still going")
    }

    func testLanesFollowTheMeasurements() {
        XCTAssertEqual(Lanes.choose(source: .ssd, destination: .ssd), Lanes(small: 8, big: 2, together: true, diskOrder: false))
        XCTAssertEqual(Lanes.choose(source: .spinning, destination: .ssd), Lanes(small: 1, big: 1, together: false, diskOrder: true))
        XCTAssertEqual(Lanes.choose(source: .unknown, destination: .ssd).diskOrder, true, "unknown is treated as spinning")
        XCTAssertEqual(Lanes.choose(source: .ssd, destination: .spinning), Lanes(small: 1, big: 1, together: false, diskOrder: false))
        XCTAssertEqual(Lanes.choose(source: .network, destination: .spinning).small, 64, "network rules over a disk behind it")
        XCTAssertEqual(Lanes.choose(source: .ssd, destination: .network).small, 64)
    }

    func testFolderDatesArriveForEveryFolder() throws {
        for a in 0..<6 { for b in 0..<6 { write("d\(a)/e\(b)/f.txt", "x") } }
        for a in 0..<6 {
            for b in 0..<6 { setMtime(src + "/d\(a)/e\(b)", 1_000_000_000 + Double(a * 10 + b)) }
            setMtime(src + "/d\(a)", 900_000_000 + Double(a))
        }
        var o = Options(); o.lanes = Lanes(small: 8, big: 1, together: true, diskOrder: false)
        _ = try backup(o)
        for a in 0..<6 {
            XCTAssertEqual(lst(dst + "/d\(a)").st_mtimespec.tv_sec, lst(src + "/d\(a)").st_mtimespec.tv_sec, "d\(a)")
            for b in 0..<6 {
                XCTAssertEqual(lst(dst + "/d\(a)/e\(b)").st_mtimespec.tv_sec, lst(src + "/d\(a)/e\(b)").st_mtimespec.tv_sec, "d\(a)/e\(b)")
            }
        }
    }

    func testSurveyNamesWhatIsLeftAndTheRunNamesWhatItCouldNotRead() throws {
        write("ok.txt", "a"); write("locked.txt", "b")
        chmod(src + "/locked.txt", 0)
        defer { chmod(src + "/locked.txt", 0o644) }
        let r = try backup()
        XCTAssertEqual(r.failed, ["locked.txt"])
        write("ok.txt", "changed", mtime: 2_000_000_000)
        let v = try Survey.of(source: src, destination: dst)
        XCTAssertEqual(Set(v.pending.keys), ["ok.txt", "locked.txt"])
        XCTAssertEqual(v.pending["ok.txt"] ?? 0, 2_000_000_000, accuracy: 0.001)
    }

    func testTheTrimmedWriterKeepsAReadOnlyFileReadOnly() throws {
        write("objects/ab/cdef", "git object", mtime: 1_400_000_000)
        chmod(src + "/objects/ab/cdef", 0o444)
        var o = Options(); o.trimmedWrites = true; o.allowClone = false
        let r = try backup(o)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(lst(dst + "/objects/ab/cdef").st_mode & 0o777, 0o444)
        assertSame("objects/ab/cdef")
        chmod(dst + "/objects/ab/cdef", 0o644)   // so the fixture can be cleaned
        chmod(src + "/objects/ab/cdef", 0o644)
    }

    /// The trimmed writer on a drive that keeps no attributes, flags or creation date (exFAT
    /// stands in for a NAS behind SMB): every file still arrives, with its data and dates.
    func testTheTrimmedWriterOnADriveWithoutAttributes() throws {
        let mnt = ProcessInfo.processInfo.environment["ARCHIVIST_EXFAT"] ?? ""
        try XCTSkipIf(mnt.isEmpty || !FileManager.default.fileExists(atPath: mnt), "set ARCHIVIST_EXFAT to a mounted exFAT volume")
        let out = mnt + "/trimmed-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: out) }
        write("tagged.txt", "with an attribute", mtime: 1_400_000_000)
        XCTAssertEqual(setxattr(src + "/tagged.txt", "com.apple.metadata:kMDItemWhereFroms", "x", 1, 0, 0), 0)
        write("hidden.txt", "hidden flag", mtime: 1_400_000_001)
        XCTAssertEqual(chflags(src + "/hidden.txt", UInt32(UF_HIDDEN)), 0)
        var o = Options(); o.trimmedWrites = true; o.allowClone = false
        let r = try Engine(source: src, destination: out, options: o).run()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.copied, 2)
        XCTAssertEqual(try String(contentsOfFile: out + "/tagged.txt", encoding: .utf8), "with an attribute")
        XCTAssertEqual(lst(out + "/hidden.txt").st_mtimespec.tv_sec, 1_400_000_001)
    }

    func testAnOldArchiveAtTheDestinationIsKeptEvenWhenTheSourceHasAFolderOfThatName() throws {
        write("_Past/mine.txt", "a person's own folder")
        write("a.txt", "a")
        let old = dst + "/_Past/2026-01-01 120000/gone.txt"
        try FileManager.default.createDirectory(atPath: (old as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "old version".write(toFile: old, atomically: true, encoding: .utf8)
        for pass in 1...2 {
            let r = try backup()
            XCTAssertEqual(r.retired, 0, "pass \(pass)")
            XCTAssertEqual(r.copied, pass == 1 ? 2 : 0, "pass \(pass)")
            XCTAssertEqual(try String(contentsOfFile: old, encoding: .utf8), "old version", "pass \(pass)")
            XCTAssertEqual(try String(contentsOfFile: dst + "/_Past/mine.txt", encoding: .utf8), "a person's own folder")
        }
        XCTAssertEqual(try Survey.of(source: src, destination: dst).toCopy, 0)
        XCTAssertEqual(Past.versionNames(in: dst + "/_Past"), ["2026-01-01 120000"])
    }

    func testWhetherAFailureWasTheSourcesOrTheDestinations() throws {
        write("fine.txt", "x")
        write("shut.txt", "y")
        chmod(src + "/shut.txt", 0)
        defer { chmod(src + "/shut.txt", 0o644) }
        XCTAssertFalse(Engine.cannotRead(src + "/fine.txt", kind: .file))
        XCTAssertTrue(Engine.cannotRead(src + "/shut.txt", kind: .file))
        XCTAssertTrue(Engine.cannotRead(src + "/missing.txt", kind: .file))
        symlink("fine.txt", src + "/link")
        XCTAssertFalse(Engine.cannotRead(src + "/link", kind: .symlink))
    }

    func testTheSurveyCountsWhatTheRunCopies() throws {
        try FileManager.default.createDirectory(atPath: src + "/" + Names.state, withIntermediateDirectories: true)
        write("_Past/old.txt", "an earlier version, kept by the run that made this source")
        write(Names.past + "/x.txt", "the same, newer name")
        write("a.txt", "a")
        let r = try backup()
        XCTAssertEqual(r.copied, 1)
        let v = try Survey.of(source: src, destination: dst)
        XCTAssertEqual(v.files, 1)
        XCTAssertEqual(v.toCopy, 0)
    }

    func testAnACLLookupThatCannotAnswerSaysYes() throws {
        XCTAssertFalse(TreeScanner.hasACL(src + "/nothing-here"))
        write("closed/inner.txt", "x")
        chmod(src + "/closed", 0)
        defer { chmod(src + "/closed", 0o755) }
        XCTAssertTrue(TreeScanner.hasACL(src + "/closed/inner.txt"))
    }

    func testASourceThatGoesAwayMidRunEndsTheRunWithOneMessage() throws {
        for i in 0..<40 { write("f\(i).txt", "x") }
        var o = Options(); o.lanes = Lanes(small: 4, big: 1, together: true, diskOrder: false); o.allowClone = false
        let engine = Engine(source: src, destination: dst, options: o)
        let here = src, away = src + "-away"
        engine.onProgress = { p in   // fires once the scan is done and copying begins: the drive "unplugs" there
            if p.stage == .copying, access(away, F_OK) != 0 { rename(here, away) }
        }
        defer { rename(away, src) }
        let r = try engine.run()
        XCTAssertTrue(r.stopped)
        XCTAssertTrue(r.sourceGone)
        XCTAssertEqual(r.problems.count, 1, "\(r.problems.prefix(3))")
        XCTAssertTrue(r.problems[0].contains("source was disconnected"))
    }

    func testAScanStopsWithinALevelAndCountsAsItGoes() throws {
        for d in 0..<300 { write("level/d\(d)/f.txt", "x") }   // one level of 300 folders
        var scanner = TreeScanner()
        scanner.width = 4
        let asked = NSLock(); var calls = 0
        scanner.shouldStop = { asked.lock(); defer { asked.unlock() }; calls += 1; return calls > 40 }
        var counts: [Int] = []
        let seen = NSLock()
        scanner.onCount = { n in seen.lock(); counts.append(n); seen.unlock() }
        let (entries, _) = try scanner.scan(src)
        XCTAssertLessThan(entries.filter { $0.kind == .file }.count, 300, "stopped partway through the level")
    }

    func testAPausedScanWaitsAndThenFinishesWithEverything() throws {
        for d in 0..<50 { write("p/d\(d)/f.txt", "x") }
        var scanner = TreeScanner()
        scanner.width = 2
        let gate = NSLock(); var paused = true
        scanner.shouldPause = { gate.lock(); defer { gate.unlock() }; return paused }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { gate.lock(); paused = false; gate.unlock() }
        let t = Date()
        let (entries, _) = try scanner.scan(src)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t), 0.4, "it waited while paused")
        XCTAssertEqual(entries.filter { $0.kind == .file }.count, 50, "and kept going to the end, nothing lost")
    }

    /// The counts close when every file is dealt with, failed ones and hard links included, so
    /// the window reaches 100% and "Finishing…" (a failed file used to hold it at 98% for good).
    func testTheCountsCloseAtFinishingWithFailuresAndHardLinks() throws {
        write("a.txt", String(repeating: "a", count: 1000))
        write("shut.txt", "b")
        chmod(src + "/shut.txt", 0)
        defer { chmod(src + "/shut.txt", 0o644) }
        link(src + "/a.txt", src + "/a-link.txt")
        var o = Options(); o.allowClone = false
        let engine = Engine(source: src, destination: dst, options: o)
        let seen = NSLock(); var last = ArchivistCore.Progress(); var stages: [ArchivistCore.Progress.Stage] = []
        engine.onProgress = { p in seen.lock(); last = p; if stages.last != p.stage { stages.append(p.stage) }; seen.unlock() }
        let r = try engine.run()
        XCTAssertEqual(r.failed, ["shut.txt"])
        XCTAssertEqual(stages.last, .finishing)
        XCTAssertEqual(last.filesDone, last.filesTotal)
        XCTAssertEqual(last.bytesDone, last.bytesTotal)
    }

    func testAHardLinkCountsItsBytesWhenLinked() throws {
        write("big.bin", String(repeating: "x", count: 5000))
        link(src + "/big.bin", src + "/big-2.bin")
        var o = Options(); o.allowClone = false
        let engine = Engine(source: src, destination: dst, options: o)
        let seen = NSLock(); var maxBefore: Int64 = 0
        engine.onProgress = { p in seen.lock(); if p.stage == .copying { maxBefore = max(maxBefore, p.bytesDone) }; seen.unlock() }
        _ = try engine.run()
        XCTAssertEqual(maxBefore, 10_000, "both names' bytes counted before finishing")
    }

    func testPruneNeverRemovesThisRunsFolderOrEmptiesHistoryWhenRoomDoesNotGrow() throws {
        let root = (dst as NSString).deletingLastPathComponent + "/prune2"
        for n in ["2020-01-01 090000", "2026-11-01 000000", "2026-11-20 000000"] {   // a wrong clock stamped the first
            try FileManager.default.createDirectory(atPath: root + "/" + n, withIntermediateDirectories: true)
        }
        let now = Past.stampFormat.date(from: "2026-11-24 120000")!
        XCTAssertEqual(Past.prune(root, keepDays: 365, minFree: 0, now: now, protect: ["2020-01-01 090000"]), [])
        // Free space that never rises (snapshots): one removal, then it stops.
        let removed = Past.prune(root, keepDays: nil, minFree: 100, now: now, protect: ["2020-01-01 090000"], freeSpace: { _ in 0 })
        XCTAssertEqual(removed, ["2026-11-01 000000"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/2026-11-20 000000"))
    }

    func testAnExcludedFolderKeepsItsOldBackupUntouched() throws {
        write("Photos/Raw/a.raw", "raw")
        write("Photos/b.jpg", "jpg")
        _ = try backup()
        var o = Options(); o.excluded = ["Photos/Raw"]
        let r = try backup(o)
        XCTAssertEqual(r.retired, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/Photos/Raw/a.raw"))
        o.keepDeleted = false
        _ = try backup(o)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/Photos/Raw/a.raw"), "not even in mirror mode")
    }

    func testMirrorModeRefusesToRemoveMostOfTheBackup() throws {
        for i in 0..<150 { write("f\(i).txt", "x") }
        _ = try backup()
        for i in 1..<150 { unlink(src + "/f\(i).txt") }
        var o = Options(); o.keepDeleted = false
        XCTAssertThrowsError(try backup(o))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst + "/f100.txt"))
    }

    func testADestinationThatLinksIntoTheSourceIsRefused() throws {
        write("inner/a.txt", "a")
        let link = (dst as NSString).deletingLastPathComponent + "/into-source"
        symlink(src + "/inner", link)
        defer { unlink(link) }
        XCTAssertThrowsError(try Engine(source: src, destination: link).run())
        XCTAssertThrowsError(try Engine(source: src, destination: link + "/deeper").run())
    }

    func testALockedFileAtTheDestinationIsStillArchivedWhenReplaced() throws {
        write("locked.txt", "v1", mtime: 1_500_000_000)
        _ = try backup()
        chflags(dst + "/locked.txt", UInt32(UF_IMMUTABLE))
        write("locked.txt", "v2", mtime: 1_600_000_000)
        let r = try backup()
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(try String(contentsOfFile: dst + "/locked.txt", encoding: .utf8), "v2")
        let past = try XCTUnwrap(r.pastFolder)
        XCTAssertEqual(try String(contentsOfFile: past + "/locked.txt", encoding: .utf8), "v1")
        chflags(past + "/locked.txt", 0)
    }

    func testALockFromAnotherMacIsRespected() throws {
        write("a.txt", "a")
        try FileManager.default.createDirectory(atPath: dst + "/" + Names.state, withIntermediateDirectories: true)
        try "99999\nsome-other-mac.local\n".write(toFile: dst + "/" + Names.state + "/run.lock", atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try backup())
        unlink(dst + "/" + Names.state + "/run.lock")
    }

    func testMoveExclusiveNeverReplaces() throws {
        write("a", "a"); write("b", "b")
        XCTAssertEqual(Engine.moveExclusive(src + "/a", src + "/b"), EEXIST)
        XCTAssertEqual(Engine.moveExclusive(src + "/a", src + "/c"), 0)
        XCTAssertEqual(try String(contentsOfFile: src + "/b", encoding: .utf8), "b")
    }

    /// A dead run's files stay suspect until a run finishes cleanly: a run that is itself
    /// stopped must not let the next one trust them.
    func testADeadRunsMarkOutlivesAStoppedRun() throws {
        for i in 0..<40 { write("f\(i).txt", "data \(i)") }
        _ = try backup()
        // A run that died: its lock is left, naming a pid that is gone.
        let state = dst + "/" + Names.state
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        try "99999\n\(Engine.machineName)\n".write(toFile: state + "/run.lock", atomically: true, encoding: .utf8)
        // The next run is stopped as soon as copying begins.
        var o = Options(); o.lanes = Lanes(small: 1, big: 1, together: false, diskOrder: false); o.allowClone = false
        let stopped = Engine(source: src, destination: dst, options: o)
        stopped.onProgress = { p in if p.stage == .copying { stopped.stop() } }
        let r1 = try stopped.run()
        XCTAssertTrue(r1.stopped)
        XCTAssertTrue(FileManager.default.fileExists(atPath: state + "/dirty-since"), "the mark is kept")
        // The run after recopies what the dead run may have written, then clears the mark.
        let r2 = try backup()
        XCTAssertGreaterThan(r2.copied, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state + "/dirty-since"))
    }

    /// A run given the window's listing copies exactly what a run that lists for itself would.
    func testARunFromTheWindowsListingCopiesTheSame() throws {
        buildFixture()
        var listing: ([Entry], [String])?
        _ = try Survey.of(source: src, destination: dst, onListing: { listing = ($0, $1) })
        var o = Options(); o.allowClone = false
        o.sourceListing = try XCTUnwrap(listing)
        let r = try backup(o)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(allPaths(src), allPaths(dst))
        for rel in allPaths(src) { assertSame(rel) }
        XCTAssertEqual(try backup().copied, 0, "and a run that lists for itself finds nothing left")
    }

    /// A folder's custom icon: the top folder's "has custom icon" flag arrives, and an Icon file
    /// that reached the backup without its picture is copied again on the next run.
    func testFolderIconsArriveAndAMissingIconPictureIsRepaired() throws {
        write("a.txt", "a")
        write("Icon\r", "")
        let fork = [UInt8](repeating: 5, count: 200_000)
        XCTAssertEqual(setxattr(src + "/Icon\r", XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, XATTR_NOFOLLOW), 0)
        var info = [UInt8](repeating: 0, count: 32); info[8] = 0x04   // kHasCustomIcon
        XCTAssertEqual(setxattr(src, "com.apple.FinderInfo", info, 32, 0, XATTR_NOFOLLOW), 0)
        var o = Options(); o.allowClone = false
        _ = try backup(o)
        XCTAssertEqual(getxattr(dst, "com.apple.FinderInfo", nil, 0, 0, XATTR_NOFOLLOW), 32, "the top folder's icon flag")
        XCTAssertEqual(getxattr(dst + "/Icon\r", XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW), fork.count)
        // A backup made when the picture failed to copy: same size and date, no fork.
        XCTAssertEqual(removexattr(dst + "/Icon\r", XATTR_RESOURCEFORK_NAME, XATTR_NOFOLLOW), 0)
        let r = try backup(o)
        XCTAssertEqual(r.copied, 1)
        XCTAssertEqual(getxattr(dst + "/Icon\r", XATTR_RESOURCEFORK_NAME, nil, 0, 0, XATTR_NOFOLLOW), fork.count, "repaired")
        XCTAssertEqual(try backup(o).copied, 0, "and left alone once whole")
    }

    /// A source folder that cannot be read is unknown to the window's check too, never "deleted":
    /// the row said "small changes not backed up yet" forever for deletions no run would make.
    func testTheSurveyTreatsAnUnreadableSourceFolderAsUnknown() throws {
        write("open/a.txt", "a")
        write("shut/b.txt", "b")
        _ = try backup()
        chmod(src + "/shut", 0)
        defer { chmod(src + "/shut", 0o755) }
        let v = try Survey.of(source: src, destination: dst)
        XCTAssertEqual(v.toRetire, 0)
        XCTAssertEqual(v.toCopy, 0)
    }
}
