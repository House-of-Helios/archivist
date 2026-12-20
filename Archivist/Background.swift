import AppKit
import ArchivistCore
import ServiceManagement
import SwiftUI

@Observable
final class Background {
    static let shared = Background()
    var menuShown = false
    var quitting = false

    static let key = "whenClosed"
    static var quits: Bool { UserDefaults.standard.string(forKey: key) == "quit" }

    @MainActor func opened() {
        menuShown = false
        NSApp.setActivationPolicy(.regular)
    }

    @MainActor func closed(_ store: JobStore) {
        DispatchQueue.main.async { self.decide(store) }
    }

    @MainActor private func decide(_ store: JobStore) {
        guard !quitting, !menuShown else { return }
        let d = UserDefaults.standard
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
        if Self.quits { NSApp.terminate(nil); if quitting { return } }
        menuShown = true
        NSApp.setActivationPolicy(.accessory)
    }
}

enum LoginItem {
    static var on: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { DevLog.write("login item: \(error.localizedDescription)") }
    }
}

struct MenuBarLabel: View {
    let store: JobStore
    static let icon: NSImage = {
        let i = (NSImage(named: "card_file_box")?.copy() as? NSImage) ?? NSImage()
        i.size = NSSize(width: 18, height: 18)
        i.isTemplate = false
        return i
    }()

    var body: some View {
        let pct = store.runners.values.filter(\.running).map { Int($0.steadyFraction(at: Date()) * 100) }.max()
        Image(nsImage: Self.icon)
        if let pct { Text("\(pct)%") }
    }
}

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
