import Foundation
import Observation
import ArchivistCore

@MainActor @Observable
final class Updater {
    static let shared = Updater()

    private(set) var progress: Double = 0
    private(set) var preparing: String?
    private(set) var ready: String?
    private(set) var installing: UpdateInfo?
    private(set) var problem: String?

    private var latest: UpdateInfo?

    static var isDev: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["ARCHIVIST_UPDATE_TEST"] == nil
        #else
        return false
        #endif
    }

    static func check(current: String) async -> UpdateChecker.Status {
        if isDev { return .upToDate(current: current, published: nil) }
        return await ReleaseFeed().check(current: current)
    }

    func prepare(_ u: UpdateInfo) {
        guard !Self.isDev else { return }
        latest = u
        if ready == u.version || preparing == u.version { return }
        guard preparing == nil else { return }
        preparing = u.version
        ready = nil
        progress = 0
        Task {
            var why: String?
            do {
                let dir = try await ReleaseFeed().fetch(u, into: JobStore.dataDirectory.appendingPathComponent("updates", isDirectory: true))
                why = await AppInstaller.stage(from: dir.appendingPathComponent("Archivist.app"))
            } catch { why = "\(error)" }
            preparing = nil
            if let why {
                problem = why
                if installing != nil { installing = nil }
                DevLog.write("update: \(why)")
                return
            }
            ready = u.version
            progress = 1
            if let l = latest, l.version != u.version { prepare(l) }
            else if installing != nil { finish() }
        }
    }

    func install(_ u: UpdateInfo) {
        guard !Self.isDev else { return }
        problem = nil
        installing = u
        if ready == u.version { finish() } else { prepare(u) }
    }

    private func finish() {
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if let why = AppInstaller.finish() {
                installing = nil
                if why != AppInstaller.busy { ready = nil }
                problem = why
                DevLog.write("update: \(why)")
            }
        }
    }

}
