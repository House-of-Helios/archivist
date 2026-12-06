import ArchivistCore
import Foundation
import IOKit.ps
import ServiceManagement

/// Why a scheduled run waits now, or nil: on wall power and not in Low Power Mode. Like Carbon
/// Copy Cloner, ChronoSync and Time Machine, schedules wait on battery unless a backup says otherwise.
enum Power {
    static var holdBack: String? {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return "waiting while Low Power Mode is on" }
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        if let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, source == kIOPMBatteryPowerKey {
            return "waiting for power"
        }
        return nil
    }
}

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
        let holdBack = Power.holdBack
        var waiting: [Job.ID: String] = [:]
        defer {
            if waiting != store.waitingForPower {
                for (id, why) in waiting where store.waitingForPower[id] == nil {
                    DevLog.write("schedule: \(store.jobs.first { $0.id == id }?.title ?? "?") \(why)")
                }
                store.waitingForPower = waiting
            }
        }
        for job in store.jobs {
            // The one presence check (the minute's look). Not looked at yet (the first tick at launch
            // runs before the look ends): unknown, so nothing changes: a "when connected" backup
            // must not fire at every launch because its drive seemed to vanish and come back.
            guard let d = job.destination, let state = store.destinationStates[d] else { continue }
            let since = state == .present ? (job.destinationSince ?? now) : nil
            if since != job.destinationSince, let i = store.jobs.firstIndex(where: { $0.id == job.id }) { store.jobs[i].destinationSince = since }
            // Already waiting its turn: the queue starts it, the clock need not ask again every minute.
            guard job.ready, !store.runner(for: job.id).running, !store.queued.contains(job.id),
                  job.schedule.isDue(now: now, lastRun: job.lastRun, destinationSince: since, setAt: job.scheduleSet) else { continue }
            if let why = holdBack, !job.onBattery { waiting[job.id] = why; continue }   // plugged in: the next minute starts it
            DevLog.write("schedule: starting \(job.title) (\(job.schedule.words))")
            store.start(job.id)
        }
    }

}
