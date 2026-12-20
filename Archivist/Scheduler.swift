import ArchivistCore
import Foundation
import IOKit.ps
import ServiceManagement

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

enum Scheduler {
    static let plist = "com.houseofhelios.archivist.scheduler.plist"
    static var agent: SMAppService { SMAppService.agent(plistName: plist) }

    static func sync(_ jobs: [Job]) {
        if agent.status != .notRegistered { try? agent.unregister() }
    }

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
            guard let d = job.destination, let state = store.destinationStates[d] else { continue }
            let since = state == .present ? (job.destinationSince ?? now) : nil
            if since != job.destinationSince, let i = store.jobs.firstIndex(where: { $0.id == job.id }) { store.jobs[i].destinationSince = since }
            guard job.ready, !store.runner(for: job.id).running, !store.queued.contains(job.id),
                  job.schedule.isDue(now: now, lastRun: job.lastRun, destinationSince: since, setAt: job.scheduleSet) else { continue }
            if let why = holdBack, !job.onBattery { waiting[job.id] = why; continue }
            DevLog.write("schedule: starting \(job.title) (\(job.schedule.words))")
            store.start(job.id)
        }
    }

}
