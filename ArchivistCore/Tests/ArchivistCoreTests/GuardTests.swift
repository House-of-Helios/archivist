import Darwin
import Foundation
import XCTest
@testable import ArchivistCore

/// A destination folder swapped for a link to somewhere else mid-run: no write, delete, move or
/// permission change may land there. A link that is itself a backed-up item still works.
final class GuardTests: XCTestCase {
    var base = "", real = "", elsewhere = "", swapped = ""
    let fm = FileManager.default

    override func setUpWithError() throws {
        base = testRoot + "/guard-" + UUID().uuidString.prefix(6)
        real = base + "/dst/real"; elsewhere = base + "/elsewhere"; swapped = base + "/dst/swapped"
        try fm.createDirectory(atPath: real, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: elsewhere + "/keep", withIntermediateDirectories: true)
        fm.createFile(atPath: elsewhere + "/keep/precious.txt", contents: Data("mine".utf8))
        fm.createFile(atPath: real + "/f.txt", contents: Data("backup".utf8))
        try fm.createSymbolicLink(atPath: swapped, withDestinationPath: elsewhere)   // the swapped-in folder
        try fm.createSymbolicLink(atPath: real + "/L", withDestinationPath: "anywhere")   // a backed-up link
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: base) }

    private var elsewhereUntouched: Bool {
        (try? fm.contentsOfDirectory(atPath: elsewhere)) == ["keep"]
            && (try? String(contentsOfFile: elsewhere + "/keep/precious.txt", encoding: .utf8)) == "mine"
    }

    func testNothingGoesThroughASwappedFolder() {
        XCTAssertLessThan(Guard.open(swapped + "/new.txt", O_WRONLY | O_CREAT | O_EXCL, 0o644), 0)
        XCTAssertNotEqual(Guard.unlink(swapped + "/keep/precious.txt"), 0)
        XCTAssertNotEqual(Guard.rename(real + "/f.txt", swapped + "/f.txt"), 0)
        XCTAssertNotEqual(Guard.link(real + "/f.txt", swapped + "/f2.txt"), 0)
        XCTAssertNotEqual(Guard.chmod(swapped + "/keep/precious.txt", 0o777), 0)
        XCTAssertNotEqual(Guard.chflags(swapped + "/keep/precious.txt", UInt32(UF_HIDDEN)), 0)
        XCTAssertNotEqual(Guard.copyMetadata(from: real + "/f.txt", to: swapped + "/keep/precious.txt", COPYFILE_METADATA), 0)
        XCTAssertNotEqual(Guard.removeTree(swapped + "/keep"), 0)
        XCTAssertNotEqual(Engine.moveExclusive(swapped + "/keep/precious.txt", real + "/stolen.txt"), 0)
        var st = stat()
        XCTAssertNotEqual(Guard.lstat(swapped + "/keep/precious.txt", &st), 0)
        XCTAssertNotEqual(Engine.writeSmall(from: real + "/f.txt", to: swapped + "/w.txt", exclusive: true), 0)
        var created = false
        XCTAssertNotEqual(Guard.copy(real + "/f.txt", to: swapped + "/c.txt", kind: .file, state: nil, flags: COPYFILE_DATA | COPYFILE_STAT, created: &created), 0)
        XCTAssertNotEqual(Guard.copy(real + "/f.txt", to: swapped + "/k.txt", kind: .file, state: nil, flags: COPYFILE_DATA | COPYFILE_CLONE, created: &created), 0)
        XCTAssertNotEqual(Guard.copy(real + "/L", to: swapped + "/L", kind: .symlink, state: nil, flags: COPYFILE_DATA, created: &created), 0)
        XCTAssertNotEqual(Guard.mkdir(swapped + "/made", 0o755), 0)
        XCTAssertThrowsError(try Guard.makeDirs(swapped + "/a/b"))
        XCTAssertTrue(elsewhereUntouched)
        XCTAssertEqual(fm.fileExists(atPath: real + "/f.txt"), true)
    }

    func testABackedUpLinkIsStillHandledItself() throws {
        var st = stat()
        XCTAssertEqual(Guard.lstat(real + "/L", &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(Guard.chmod(real + "/L", 0o700), 0)
        XCTAssertEqual(Guard.rename(real + "/L", real + "/L2"), 0)
        XCTAssertEqual(Guard.link(real + "/L2", real + "/L3"), 0)
        XCTAssertEqual(Guard.unlink(real + "/L3"), 0)
        XCTAssertEqual(Guard.removeTree(real + "/L2"), 0)
        XCTAssertFalse(fm.fileExists(atPath: real + "/L2"))
    }

    func testCopiesAndFoldersLandInTheRealFolder() throws {
        var created = false
        XCTAssertEqual(Guard.copy(real + "/f.txt", to: real + "/c.txt", kind: .file, state: nil, flags: COPYFILE_DATA | COPYFILE_STAT, created: &created), 0)
        XCTAssertEqual(try String(contentsOfFile: real + "/c.txt", encoding: .utf8), "backup")
        XCTAssertNotEqual(Guard.copy(real + "/f.txt", to: real + "/c.txt", kind: .file, state: nil, flags: COPYFILE_DATA, created: &created), 0, "never over a file")
        XCTAssertEqual(errno, EEXIST)
        XCTAssertFalse(created)
        XCTAssertEqual(Guard.copy(real + "/f.txt", to: real + "/k.txt", kind: .file, state: nil, flags: COPYFILE_DATA | COPYFILE_CLONE, created: &created), 0)
        XCTAssertEqual(Guard.copy(real + "/L", to: real + "/L9", kind: .symlink, state: nil, flags: COPYFILE_DATA | COPYFILE_STAT, created: &created), 0)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: real + "/L9"), "anywhere")
        try Guard.makeDirs(real + "/x/y/z")
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: real + "/x/y/z", isDirectory: &isDir) && isDir.boolValue)
    }

    /// A locked item its owner may not read (mode 000): its flags still come off and go on.
    func testLockFlagsOnAnUnreadableItem() throws {
        let p = real + "/locked.txt"
        fm.createFile(atPath: p, contents: Data("x".utf8))
        XCTAssertEqual(chmod(p, 0), 0)
        XCTAssertEqual(Guard.chflags(p, UInt32(UF_IMMUTABLE)), 0)
        var st = stat()
        XCTAssertEqual(Guard.lstat(p, &st), 0)
        XCTAssertEqual(st.st_flags & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE))
        XCTAssertEqual(Guard.chflags(p, 0), 0)
        XCTAssertEqual(Guard.chmod(p, 0o644), 0)
    }

    func testRemovingAFolderNeverFollowsALinkInside() throws {
        try fm.createDirectory(atPath: real + "/old/deeper", withIntermediateDirectories: true)
        fm.createFile(atPath: real + "/old/deeper/a.txt", contents: Data("a".utf8))
        try fm.createSymbolicLink(atPath: real + "/old/deeper/out", withDestinationPath: elsewhere)
        XCTAssertEqual(Guard.removeTree(real + "/old"), 0)
        XCTAssertFalse(fm.fileExists(atPath: real + "/old"))
        XCTAssertTrue(elsewhereUntouched)
        XCTAssertEqual(Guard.removeTree(real + "/old"), ENOENT)
    }

    func testMetadataGoesOnTheRealItem() throws {
        let past = Date(timeIntervalSince1970: 1_000_000_000)
        fm.createFile(atPath: base + "/src.txt", contents: Data("s".utf8))
        try fm.setAttributes([.modificationDate: past, .posixPermissions: 0o640], ofItemAtPath: base + "/src.txt")
        XCTAssertEqual(Guard.copyMetadata(from: base + "/src.txt", to: real + "/f.txt", COPYFILE_METADATA), 0)
        let a = try fm.attributesOfItem(atPath: real + "/f.txt")
        XCTAssertEqual(a[.modificationDate] as? Date, past)
        XCTAssertEqual((a[.posixPermissions] as? NSNumber)?.intValue, 0o640)
    }

    /// Pruning an archive whose path runs through a link above it (a destination chosen through
    /// a linked folder) still prunes: the root is resolved first, only what is below is guarded.
    func testPruneThroughALinkedRootStillPrunes() throws {
        let archive = real + "/_archive"
        for n in ["2020-01-01 000000", "2026-12-01 000000"] {
            try fm.createDirectory(atPath: archive + "/" + n + "/x", withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: base + "/linkedDst", withDestinationPath: real)
        let removed = Past.prune(base + "/linkedDst/_archive", keepDays: 30, minFree: 0, now: Date(), freeSpace: { _ in .max })
        XCTAssertEqual(removed.count, 1, "the 2020 folder goes, the newest stays")
    }
}
