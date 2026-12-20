import XCTest
@testable import ArchivistCore

final class DriveMemoryTests: XCTestCase {
    func testARememberedRunPredictsTheSameRun() {
        var m = DriveMemory(name: "test-disk")
        let run = DriveMemory.Run(smallFiles: 100_000, bigMB: 4_000, looking: 60, small: 100_000.0 / 40, big: 4_000.0 / 5, finishing: 70, lookedFiles: 100_000)
        m.add(run)
        let total = run.looking + run.small + run.big + run.finishing
        let guess = m.estimate(smallFiles: 100_000, bigMB: 4_000, lookedFiles: 100_000, defaults: (1.0 / 40, 1.0 / 20))
        XCTAssertEqual(guess, total, accuracy: total * 0.02)
    }

    func testANothingChangedRunCostsItsLook() {
        var m = DriveMemory(name: "test-nas")
        m.add(.init(smallFiles: 300, bigMB: 0, looking: 120, small: 3, big: 0, finishing: 1, lookedFiles: 100_000))
        let guess = m.estimate(smallFiles: 0, bigMB: 0, lookedFiles: 100_000, defaults: (1.0 / 40, 1.0 / 20))
        XCTAssertEqual(guess, 120, accuracy: 3)
        XCTAssertEqual(m.lookingPerFile!, 120.0 / 100_000, accuracy: 1e-9)
    }

    func testRecentRunsCountMost() {
        var m = DriveMemory(name: "d")
        m.add(.init(smallFiles: 1000, bigMB: 0, looking: 0, small: 100, big: 0, finishing: 0))
        m.add(.init(smallFiles: 1000, bigMB: 0, looking: 0, small: 20, big: 0, finishing: 0))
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
