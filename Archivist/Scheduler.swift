import ArchivistCore
import Foundation
import ServiceManagement

/// Scheduled backups run while Archivist is open (`runDueInApp`), through the same start as the
/// Start button, so their results read like any other. The window-closed helper (`--scheduled`,
/// a launchd agent) is retired: it wrote its own summary and is gone with it.
enum Scheduler {
    static let plist = "com.houseofhelios.archivist.scheduler.plist"
    static var agent: SMAppService { SMAppService.agent(plistName: plist) }

    /// The launchd agent is retired: macOS kills an SMAppService agent of an app signed without
    /// an Apple team ID at every start ("Launch Constraint Violation", even right after the same
    /// build registered it), and each kill shows "Archivist quit unexpectedly". Any registration
    /// an older build left is removed; schedules run while Archivist is open (`runDueInApp`).
    static func sync(_ jobs: [Job]) {
        if agent.status != .notRegistered { try? agent.unregister() }
    }

    /// The window's clock: every minute, start each backup whose time has come.
    @MainActor static func runDueInApp(_ store: JobStore) {
        let now = Date()
        for job in store.jobs {
            let present = job.destination.flatMap { store.present[$0] } ?? false   // from the minute's look, off the main thread
            let since = present ? (job.destinationSince ?? now) : nil
            if since != job.destinationSince, let i = store.jobs.firstIndex(where: { $0.id == job.id }) { store.jobs[i].destinationSince = since }
            guard job.ready, !store.runner(for: job.id).running,
                  job.schedule.isDue(now: now, lastRun: job.lastRun, destinationSince: since, setAt: job.scheduleSet) else { continue }
            DevLog.write("schedule: starting \(job.title) (\(job.schedule.words))")
            store.start(job.id)
        }
    }

}
