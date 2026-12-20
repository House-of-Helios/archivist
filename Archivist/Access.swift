import Foundation
import Observation

@MainActor @Observable
final class Access {
    static let shared = Access()
    private(set) var waiting: Set<String> = []
    private var pending: Set<String> = []
    private var answered: Set<String> = []

    nonisolated static func place(_ path: String) -> String {
        let c = (path as NSString).pathComponents
        return c.count >= 3 && c[1] == "Volumes" ? "/Volumes/" + c[2] : path
    }
    nonisolated static let patience: Double = 5

    func touch(_ paths: [String]) {
        for p in paths where !pending.contains(p) && !answered.contains(Access.place(p)) {
            pending.insert(p)
            let started = Date()
            Thread.detachNewThread {
                let answered = Access.firstEntry(p)
                let took = Date().timeIntervalSince(started)
                DispatchQueue.main.async {
                    Access.shared.pending.remove(p)
                    if answered { Access.shared.answered.insert(Access.place(p)) }
                    if Access.shared.waiting.remove(p) != nil {
                        DevLog.write(String(format: "access: %@ answered after %.0f s", p, took))
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Access.patience) {
                guard Access.shared.pending.contains(p) else { return }
                Access.shared.waiting.insert(p)
                DevLog.write("access: \(p) still waiting after \(Int(Access.patience)) s (permission popup?)")
            }
        }
    }

    func answered(_ paths: [String]) {
        for p in paths { answered.insert(Access.place(p)) }
        waiting = waiting.filter { !answered.contains(Access.place($0)) }
    }

    func isWaiting(_ path: String) -> Bool { waiting.contains(path) }
    func anyWaiting(_ paths: [String]) -> Bool { paths.contains { waiting.contains($0) } }

    nonisolated static func firstEntry(_ path: String) -> Bool {
        guard let d = opendir(path) else { return errno == EACCES || errno == EPERM }
        _ = readdir(d)
        closedir(d)
        return true
    }

    static let message = "Waiting for your OK: System Settings › Privacy & Security › Files & Folders › Archivist"
}
