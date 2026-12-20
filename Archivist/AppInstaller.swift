import Foundation
import AppKit
import ArchivistCore

enum AppInstaller {
    static var installed: URL { Bundle.main.bundleURL }

    static func stage(from sourceApp: URL) async -> String? {
        let installed = installed
        var isDir: ObjCBool = false
        guard sourceApp.pathExtension == "app",
              FileManager.default.fileExists(atPath: sourceApp.path, isDirectory: &isDir), isDir.boolValue
        else { return "The update didn't unpack to Archivist.app." }
        let staged = AppSwap.stagedURL(for: installed)
        let bundleId = Bundle.main.bundleIdentifier ?? "com.houseofhelios.archivist"

        return await Task.detached {
            try? FileManager.default.removeItem(at: staged)
            guard run("/usr/bin/ditto", [sourceApp.path, staged.path]).ok else {
                try? FileManager.default.removeItem(at: staged)
                return "Couldn't copy the update."
            }
            let check = run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "-R", requirement(of: installed, id: bundleId), staged.path])
            guard check.ok else {
                try? FileManager.default.removeItem(at: staged)
                return "The update didn't check out (its signature), so it wasn't installed."
            }
            return nil
        }.value
    }

    @MainActor
    static let busy = "A backup is running — install the update when it's done."
    static func finish() -> String? {
        let installed = installed
        let staged = AppSwap.stagedURL(for: installed)
        guard !AppDelegate.store.anyRunning else { return busy }
        guard FileManager.default.fileExists(atPath: staged.path) else { return "The update isn't ready yet." }
        let bundleId = Bundle.main.bundleIdentifier ?? "com.houseofhelios.archivist"
        guard run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "-R", requirement(of: installed, id: bundleId), staged.path]).ok,
              let stagedInfo = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist")),
              let stagedVersion = stagedInfo["CFBundleShortVersionString"] as? String,
              let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              UpdateChecker.isNewer(stagedVersion, than: current)
        else {
            try? FileManager.default.removeItem(at: staged)
            return "The update didn't check out, so it wasn't installed."
        }
        guard !AppDelegate.store.anyRunning else { return busy }
        do { try AppSwap.swap(installed: installed, staged: staged) } catch {
            return "Couldn't swap in the update — Archivist is unchanged."
        }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", installed.path]
        do { try relaunch.run() } catch {
            return "Update installed — open Archivist again to finish."
        }
        NSApp.terminate(nil)
        return nil
    }

    nonisolated static func requirement(of app: URL, id: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["-d", "-r-", app.path]
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        try? p.run()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        if let line = text.split(separator: "\n").first(where: { $0.hasPrefix("designated => ") }),
           line.contains("certificate") {
            return "=" + line.dropFirst("designated => ".count)
        }
        return "=identifier \"\(id)\""
    }

    nonisolated private static func run(_ tool: String, _ args: [String],
                                        limit: TimeInterval = 120) -> (ok: Bool, why: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do { try p.run() } catch { return (false, "couldn't start \(tool): \(error.localizedDescription)") }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: timer)
        let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        timer.cancel()
        if p.terminationStatus == 0 { return (true, "") }
        if p.terminationReason == .uncaughtSignal { return (false, "stopped after \(Int(limit))s") }
        let last = text.split(separator: "\n").last.map(String.init) ?? ""
        return (false, last.isEmpty ? "exit \(p.terminationStatus)" : last)
    }
}
