import AppKit
import ArchivistCore
import ServiceManagement
import SwiftUI

/// Closing the window keeps Archivist running, so schedules still fire: the Dock icon goes and
/// 🗃️ sits in the menu bar until the window opens again. Someone who chose "Quit" gets a plain
/// quit instead. The one place that decides: `closed(_:)`.
@Observable
final class Background {
    static let shared = Background()
    /// The menu bar icon shows only while the window is closed.
    var menuShown = false
    /// Set while Archivist quits: the window closing on its way out is not someone pressing X.
    var quitting = false

    /// "" = not asked yet (counts as keep), "keep", "quit". Written by Settings and the one question.
    static let key = "whenClosed"
    static var quits: Bool { UserDefaults.standard.string(forKey: key) == "quit" }

    @MainActor func opened() {
        menuShown = false
        NSApp.setActivationPolicy(.regular)
    }

    @MainActor func closed(_ store: JobStore) {
        // After the close finishes: a dialog inside the window's teardown ran mid-update.
        DispatchQueue.main.async { self.decide(store) }
    }

    @MainActor private func decide(_ store: JobStore) {
        guard !quitting, !menuShown else { return }
        let d = UserDefaults.standard
        // Asked once, the first time the window closes while a backup has a schedule.
        if (d.string(forKey: Self.key) ?? "").isEmpty, store.jobs.contains(where: { $0.schedule != .byHand }) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Keep Archivist running?"
            alert.informativeText = "Scheduled backups only run while Archivist is open. It waits in the menu bar."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Quit")
            d.set(alert.runModal() == .alertFirstButtonReturn ? "keep" : "quit", forKey: Self.key)
        }
        DevLog.write("window closed: \(Self.quits ? "quitting" : "menu bar")")
        // A running backup asks before quitting (applicationShouldTerminate); kept, it waits in the menu bar.
        if Self.quits { NSApp.terminate(nil); if quitting { return } }   // still here and not quitting: a backup is running and was kept
        menuShown = true
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Open at login: the app itself in macOS's login items (never a separate helper: macOS kills a
/// helper of an app without an Apple team ID, see Scheduler).
enum LoginItem {
    static var on: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { DevLog.write("login item: \(error.localizedDescription)") }
    }
}

/// 🗃️ in the menu bar, with the running backup's percent beside it.
struct MenuBarLabel: View {
    let store: JobStore
    static let icon: NSImage = {
        let i = (NSImage(named: "card_file_box")?.copy() as? NSImage) ?? NSImage()
        i.size = NSSize(width: 18, height: 18)
        i.isTemplate = false   // the Fluent colours, like every other icon in the app
        return i
    }()

    var body: some View {
        let pct = store.runners.values.filter(\.running).map { Int($0.steadyFraction(at: Date()) * 100) }.max()
        Image(nsImage: Self.icon)
        if let pct { Text("\(pct)%") }
    }
}

/// Each backup on one line (running, waiting its turn, or its schedule), then Open and Quit.
struct MenuBarMenu: View {
    let store: JobStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ForEach(store.jobs) { job in Text(job.title + "  ·  " + state(job)) }
        Divider()
        Button("Open Archivist") {
            Background.shared.opened()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit Archivist") { NSApp.terminate(nil) }
    }

    private func state(_ job: Job) -> String {
        if let r = store.runners[job.id], r.running { return "backing up  ·  \(Int(r.steadyFraction(at: Date()) * 100))%" }
        if store.queued.contains(job.id) { return "waiting its turn" }
        if let why = store.waitingForPower[job.id] { return why }
        return job.schedule == .byHand ? "Manually" : job.schedule.short
    }
}
