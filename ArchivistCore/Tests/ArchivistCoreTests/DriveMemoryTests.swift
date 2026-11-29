import XCTest
@testable import ArchivistCore

final class DriveMemoryTests: XCTestCase {
    /// Helios's 41-minute run, as a record: the next estimate for the same work comes out at its length.
    func testARememberedRunPredictsTheSameRun() {
        var m = DriveMemory(name: "Deep Time")
        let run = DriveMemory.Run(smallFiles: 99_344, bigMB: 4_400, looking: 60, small: 99_344.0 / 41, big: 4_400.0 / 6, finishing: 70, lookedFiles: 100_000)
        m.add(run)
        let total = run.looking + run.small + run.big + run.finishing
        let guess = m.estimate(smallFiles: 99_344, bigMB: 4_400, lookedFiles: 100_000, defaults: (1.0 / 40, 1.0 / 20))
        XCTAssertEqual(guess, total, accuracy: total * 0.02)
    }

    /// The Mini, 2026-11-29: nothing to copy, yet comparing 109,000 files over WiFi took about two
    /// minutes. Priced per file copied, that run was "nothing"; priced per file looked at, it is two minutes.
    func testANothingChangedRunCostsItsLook() {
        var m = DriveMemory(name: "Pylon")
        m.add(.init(smallFiles: 300, bigMB: 0, looking: 120, small: 3, big: 0, finishing: 1, lookedFiles: 109_000))
        let guess = m.estimate(smallFiles: 0, bigMB: 0, lookedFiles: 109_000, defaults: (1.0 / 40, 1.0 / 20))
        XCTAssertEqual(guess, 120, accuracy: 3)
        XCTAssertEqual(m.lookingPerFile!, 120.0 / 109_000, accuracy: 1e-9)
    }

    func testRecentRunsCountMost() {
        var m = DriveMemory(name: "d")
        m.add(.init(smallFiles: 1000, bigMB: 0, looking: 0, small: 100, big: 0, finishing: 0))   // 0.1 s/file, older
        m.add(.init(smallFiles: 1000, bigMB: 0, looking: 0, small: 20, big: 0, finishing: 0))    // 0.02 s/file, newest
        XCTAssertEqual(m.secondsPerSmallFile!, (0.02 * 1 + 0.1 * 0.5) / 1.5, accuracy: 1e-9)
    }

    func testTooLittleWorkTeachesNothingAndTheListIsBounded() {
        var m = DriveMemory(name: "d")
        m.add(.init(smallFiles: 5, bigMB: 3, looking: 1, small: 1, big: 1, finishing: 1))
        XCTAssertNil(m.secondsPerSmallFile)
        XCTAssertNil(m.secondsPerMB)
        for _ in 0..<50 { m.add(.init(smallFiles: 500, bigMB: 0, looking: 0, small: 5, big: 0, finishing: 0)) }
        XCTAssertEqual(m.runs.count, DriveMemory.limit)
    }
}
