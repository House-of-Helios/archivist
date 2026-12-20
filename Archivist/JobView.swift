import AppKit
import ArchivistCore
import os
import ServiceManagement
import SwiftUI

struct JobView: View {
    @Environment(JobStore.self) private var envStore
    var storeOverride: JobStore? = nil
    var store: JobStore { storeOverride ?? envStore }
    let jobID: Job.ID
    var runnerOverride: Runner? = nil
    var runner: Runner { runnerOverride ?? store.runner(for: jobID) }
    var interrupted: Bool { store.interrupted[job.id] ?? false }
    var measuring: Bool { store.measuringJobs.contains(job.id) }
    var permissionPaths: [String] { job.sources.map(\.readPath) + [job.destination].compactMap { $0 } }
    var counted: [Source.ID: Int] { store.counted }
    var presetDestinationState: DestinationState? = nil
    var destinationState: DestinationState { presetDestinationState ?? job.destination.flatMap { store.destinationStates[$0] } ?? .present }
    enum DestinationState { case present, folderMissing, driveMissing }
    var presetDrives: [String: Drive]? = nil
    var drives: [String: Drive] { presetDrives ?? store.drives }
    var presetSurveys: [Source.ID: Survey]? = nil
    var surveys: [Source.ID: Survey] { presetSurveys ?? store.surveys }
    var presetSpace: (free: Int64, total: Int64)? = nil
    var space: (free: Int64, total: Int64)? { preset ? presetSpace : job.destination.flatMap { store.spaces[$0] } }
    var preset = false

    var job: Job { store.jobs.first { $0.id == jobID } ?? Job(title: "") }
    func edit(_ change: (inout Job) -> Void) {
        var j = job
        change(&j)
        store.update(j)
    }

    @State private var showingSettings = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                SourcesPane(view: self).frame(minHeight: 0)
                DestinationPane(view: self)
                    .frame(width: 280)
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
                    
            }
            BottomBar(view: self)
        }
        .background(Palette.ground)
        .overlay {
            if showingSettings {
                GeometryReader { g in
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture { showingSettings = false }
                        SettingsSheet(view: self, close: { showingSettings = false })
                            .frame(width: SettingsSheet.width)
                            .frame(height: min(700, g.size.height - 32))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .shadow(color: .black.opacity(0.25), radius: 20, y: 6)
                    }
                    .frame(width: g.size.width, height: g.size.height)
                }
                .transition(.opacity)
            }
        }

        .animation(.easeOut(duration: 0.15), value: showingSettings)
        .onReceive(NotificationCenter.default.publisher(for: .showSettings)) { _ in showingSettings = true }
        .onExitCommand { showingSettings = false }
        .onChange(of: refreshKey, initial: true) { kick(resume: true) }
        .task(id: job.destination) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !preset, let d = job.destination, !runner.running else { continue }
                let before = destinationState
                let now = await store.checkDestination(d)
                if now != before && now == .present { kick(force: true) }
            }
        }
        .task(id: job.id) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                guard !Task.isCancelled, !preset, !runner.running, store.walks[job.id] == nil,
                      job.sources.contains(where: { store.stale(job, $0) }) else { continue }
                kick()
            }
        }
        .task(id: store.changed.contains(job.id)) {
            guard store.changed.contains(job.id), !preset else { return }
            let wait = max(0, 120 - Date().timeIntervalSince(store.localCheck[job.id] ?? .distantPast))
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            guard !Task.isCancelled, !runner.running else { return }
            store.changed.remove(job.id)
            store.localCheck[job.id] = Date()
            kick(force: true, localOnly: true)
        }

    }


    private var refreshKey: String {
        job.sources.map { "\($0.path)|\($0.skip)|\($0.namesLeftOut)" }.joined() + (job.destination ?? "") + (job.lastResult ?? "") + "\(runner.running)"
    }


    nonisolated static func where_(_ d: String) async -> DestinationState {
        await Task.detached { () -> DestinationState in
            if FileManager.default.fileExists(atPath: d) { return .present }
            let comps = (d as NSString).pathComponents
            if comps.count > 2, comps[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + comps[2]) { return .driveMissing }
            return .folderMissing
        }.value
    }

    var sortedSources: [Source] {
        let j = job
        return j.sources.enumerated().sorted { a, b in
            if a.element.skip != b.element.skip { return !a.element.skip }
            let x = surveys[a.element.id]?.bytes ?? -1, y = surveys[b.element.id]?.bytes ?? -1
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
    }


    func refresh(force: Bool = false, localOnly: Bool = false) async {
        store.measuringJobs.remove(job.id)
        guard !preset else { return }
        let j = job
        await refreshDestination()
        await lookForSources()
        guard !runner.running else { return }
        Access.shared.touch(j.sources.map(\.readPath) + [j.destination].compactMap { $0 })
        await lookForCutOff()
        let store = store, id = job.id
        let turn = store.walkTurn
        let pause: @Sendable () -> Bool = { turn.withLock { $0 } != id }
        guard !Task.isCancelled else { return }
        store.measuringJobs.insert(id)
        defer { if !Task.isCancelled { store.measuringJobs.remove(id) } }
        for s in j.sources {
            let t = Date()
            if store.missing.contains(s.id) { continue }
            if let known = store.survey(j, s), s.skip || (known.compared && !store.stale(j, s)), !force || (localOnly && !JobStore.isLocal(s.readPath)) { continue }
            if s.skip {
                if let size = await JobView.walk({ stop in try Survey.size(of: s.readPath, excluded: j.excluded(in: s), patterns: s.namesLeftOut, stop: stop, pause: pause) }) {
                    store.walked(j, s, size)
                }
            } else {
                let target = j.target(for: s) ?? "/nonexistent-archivist-destination"
                let full = await JobView.walk({ stop in
                    try Survey.of(source: s.readPath, destination: target, excluded: j.excluded(in: s), patterns: s.namesLeftOut, stop: stop, pause: pause,
                                  onSize: { size in DispatchQueue.main.async { if store.survey(j, s)?.compared != true { store.walked(j, s, size) } } },
                                  onCount: { n in DispatchQueue.main.async { store.counted[s.id] = n } },
                                  onListing: { entries, unreadable in
                                      let rules = JobStore.rules(j, s)
                                      DispatchQueue.main.async { store.listings[s.id] = (Date(), rules, entries, unreadable) } })
                })
                store.counted[s.id] = nil
                if let full {
                    store.walked(j, s, full)
                    DevLog.write(String(format: "counted: %@, %d files, %d to copy, %.1f s", s.name, full.files, full.toCopy, Date().timeIntervalSince(t)))
                }
            }
            if Task.isCancelled { return }
        }
        if !Task.isCancelled { store.walkedKey[id] = refreshKey; store.saveFolders() }
    }

    var needed: Int64 {
        if runner.running { let o = runner.overall; return max(0, o.bytesTotal - o.bytes) }
        let j = job
        return j.sources.filter { !$0.skip }.reduce(Int64(0)) { $0 + store.folder(j, $1).needed }
    }
    var clones: Bool {
        guard let dest = drive(job.destination) else { return false }
        let live = job.sources.filter { !$0.skip }
        return !live.isEmpty && live.allSatisfy { drive($0.readPath)?.canClone(to: dest) == true }
    }

    func refreshDestination() async {
        guard !preset, let d = job.destination else { return }
        await store.lookUp(d)
    }

    func lookForCutOff() async {
        let j = job, me = getpid()
        let busy = runner.running
        store.interrupted[j.id] = await Task.detached { () -> Bool in
            j.sources.contains { s in
                guard let t = j.target(for: s),
                      let text = try? String(contentsOfFile: t + "/.archivist/run.lock", encoding: .utf8),
                      let pid = text.split(separator: "\n").first.flatMap({ Int32($0.trimmingCharacters(in: .whitespaces)) }) else { return false }
                return pid == me ? !busy : kill(pid, 0) != 0 && errno != EPERM
            }
        }.value
    }

    func lookForSources() async {
        for s in job.sources {
            let path = s.readPath
            let there = await Task.detached { FileManager.default.fileExists(atPath: path) }.value
            if there { store.missing.remove(s.id) } else { store.missing.insert(s.id) }
        }
    }

    func kick(resume: Bool = false, force: Bool = false, localOnly: Bool = false) {
        let key = refreshKey, id = job.id, store = store
        let known = job.sources.allSatisfy { s in store.survey(job, s).map { s.skip || ($0.compared && !store.stale(job, s)) } ?? false }
        if resume, store.walks[id]?.key == key || store.walkedKey[id] == key || known {
            Task { await refreshDestination(); await lookForSources(); await lookForCutOff() }
            return
        }
        store.walks[id]?.task.cancel()
        let token = UUID()
        let task = Task { await refresh(force: force, localOnly: localOnly); if store.walks[id]?.token == token { store.walks[id] = nil; store.scheduleWalks() } }
        store.walks[id] = (key, token, task)
        store.walkOrder.removeAll { $0 == id }; store.walkOrder.append(id)
        store.scheduleWalks()
    }

    var measured: Bool {
        !measuring || job.sources.filter { !$0.skip }.allSatisfy { surveys[$0.id]?.compared == true }
    }

    nonisolated static func walk<T: Sendable>(_ body: @escaping @Sendable (@escaping () -> Bool) throws -> T) async -> T? {
        let stop = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { quiet(); return try? body { stop.withLock { $0 } } }.value
        } onCancel: { stop.withLock { $0 = true } }
    }

    func drive(_ path: String?) -> Drive? {
        guard let d = path.flatMap({ drives[$0] }) else { return nil }
        guard path == job.destination, let k = job.destinationKind else { return d }
        return Drive(mountPoint: d.mountPoint, fileSystem: d.fileSystem, device: d.device, kind: k, name: d.name)
    }
    func detectedKind(_ path: String?) -> DriveKind? { path.flatMap { drives[$0] }?.kind }


    func backUp() {
        Access.shared.touch(job.sources.filter { !$0.skip }.map(\.readPath) + [job.destination].compactMap { $0 })
        let live = job.sources.filter { !$0.skip }.compactMap { surveys[$0.id] }.filter(\.compared)
        store.start(job.id, planned: (live.reduce(0) { $0 + $1.toCopy }, live.reduce(0) { $0 + $1.bytesToCopy }))
    }

    func add(_ urls: [URL]) {
        edit { _ = $0.addSources(urls.map(\.path)) }
        Access.shared.touch(urls.map(\.path))
    }

    func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Back up here"
        if let current = job.destination { panel.directoryURL = URL(fileURLWithPath: current) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setDestination(url.path)
    }

    func setDestination(_ path: String) {
        Access.shared.touch([path])
        edit { j in
            j.destination = path
            j.lastGood = nil; j.lastBytes = nil
            if !j.lookChosen { let l = Contrast.look(for: path, pool: Job.icons); j.icon = l.icon; j.color = l.color }
        }
    }



    func update(_ s: Source, _ change: (inout Source) -> Void) {
        edit { j in if let i = j.sources.firstIndex(where: { $0.id == s.id }) { change(&j.sources[i]) } }
    }

}


enum Header { static let height: CGFloat = 40; static let below: CGFloat = 8 }

struct SourcesPane: View {
    let view: JobView
    @State private var over = false

    var body: some View {
        let job = view.job
        let live = job.sources.filter { !$0.skip }
        let total = live.compactMap { view.surveys[$0.id]?.bytes }.reduce(0, +)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("Sources").font(Typeface.title(24)).foregroundStyle(Palette.ink)
                AddButton(view: view).offset(y: 3)
                Spacer()
                let needed = view.runner.running ? 0 : view.needed
                if needed > 0 {
                    let free = view.clones ? .max : view.space?.free ?? .max
                    Text(needed <= free ? "This backup needs \(bytes(needed))" : "Needs \(bytes(needed)), \(bytes(needed - free)) more than is free")
                        .font(Typeface.text(13, needed <= free ? .regular : .semibold))
                        .foregroundStyle(needed <= free ? Palette.soft : Palette.warn)
                        .lineLimit(1)
                        .offset(y: 1.5)
                }
                if needed > 0 { Spacer() }
                if !job.sources.isEmpty {
                    let sized = !live.isEmpty && live.allSatisfy { view.surveys[$0.id] != nil }
                    (Text("\(live.count) \(live.count == 1 ? "item" : "items")" + (sized ? ", " : ""))
                     + Text(sized ? bytes(total) : "").fontWeight(.semibold).foregroundColor(Palette.ink))
                        .font(Typeface.text(13)).foregroundStyle(Palette.soft)
                        .offset(y: 1.5)
                }
            }
            .frame(height: 30)
            .padding(.horizontal, 28)
            .frame(height: Header.height, alignment: .bottom).padding(.bottom, Header.below)

            if job.sources.isEmpty {
                DropHint(text: "Drop folders or a drive here", action: view.chooseFolders)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ThinScroll {
                    VStack(spacing: 0) {
                        ForEach(view.sortedSources) { s in
                            SourceRow(view: view, source: s).frame(height: SourceRow.height - 1)
                            Rectangle().fill(Palette.rule).frame(height: 1).padding(.leading, 76)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.accent.opacity(over ? 0.8 : 0), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])).padding(8))
        .dropDestination(for: URL.self) { urls, _ in
            let dirs = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            guard !dirs.isEmpty else { return false }
            view.add(dirs)
            return true
        } isTargeted: { over = $0 }
    }
}

struct SourceRow: View {
    static let height: CGFloat = 64
    let view: JobView
    let source: Source
    @State private var finderIcon: NSImage?
    @MainActor static var finderIcons: [String: NSImage] = [:]

    var body: some View {
        let s = source
        HStack(spacing: 14) {
            Group {
                if s.hasCustomIcon, let finderIcon = finderIcon ?? SourceRow.finderIcons[s.path] {
                    Image(nsImage: finderIcon).resizable().interpolation(.high).frame(width: 40, height: 40)
                } else {
                    Badge(icon: s.isDrive ? driveSymbol(view.drive(s.readPath)) : s.icon, hex: s.color, size: 38)
                }
            }
                .overlay(alignment: .bottomTrailing) {
                    if !s.isDrive, view.drive(s.readPath)?.kind == .network {
                        Emoji(name: "globe_with_meridians", size: 14).padding(2).background(Circle().fill(Palette.raised))
                            .offset(x: 5, y: 3)
                    }
                }
                .opacity(s.skip ? 0.4 : 1)
                .background(Splash(hex: s.color, addedAt: s.addedAt))
                .task(id: s.path) {
                    guard s.hasCustomIcon, SourceRow.finderIcons[s.path] == nil else { return }
                    let path = s.path
                    let icon = await Task.detached { NSWorkspace.shared.icon(forFile: path) }.value
                    SourceRow.finderIcons[path] = icon
                    finderIcon = icon
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(s.name).font(Typeface.text(15, .semibold)).foregroundStyle(Palette.ink.opacity(s.skip ? 0.5 : 1))
                HStack(spacing: 5) {
                    Text(status).font(Typeface.text(12.5)).foregroundStyle(statusColor).lineLimit(1)
                    if !folder.groups.isEmpty { InfoDot(title: folder.needed > 0 ? "\(bytes(folder.needed)) waits for the next backup. Everything else is backed up." : "Everything else is backed up.", groups: folder.groups) }
                }
            }
            Spacer(minLength: 8)
            let mode = s.skip ? 1 : s.skipJunk ? 0 : 2
            Menu {
                Button { view.update(s) { $0.skip = false; $0.skipJunk = false; $0.leftOut = [] } } label: {
                    Text("Include") + Text(mode == 2 ? "  ✓" : "")
                }
                Button { view.update(s) { $0.skip = true; $0.leftOut = [] } } label: {
                    Text("Exclude") + Text(mode == 1 ? "  ✓" : "")
                }
                Button { view.update(s) { $0.skip = false; $0.skipJunk = true; $0.leftOut = [] } } label: {
                    Text("Skip junk") + Text(mode == 0 ? "  ✓" : "")
                }
            } label: {
                Text(mode == 1 ? "Exclude" : mode == 0 ? "Skip junk" : "Include").font(Typeface.text(12.5))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .tint(Palette.soft)
            .help("Junk files: caches, temp files, and build folders that rebuild from the code beside them")
            .allowsHitTesting(!view.runner.running)
            Button { view.edit { $0.sources.removeAll { $0.id == s.id } } } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 17))
            }
            .buttonStyle(.plain).foregroundStyle(Palette.soft)
            .help("Remove \(s.name) from Sources")
            .allowsHitTesting(!view.runner.running)
        }
        .padding(.horizontal, 28).padding(.vertical, 12)
        .help(s.path)
    }

    private var survey: Survey? { view.surveys[source.id] }

    private var folder: FolderView { view.store.folder(view.job, source) }
    private var status: String { SourceRow.words(view.job, source, store: view.store) }

    @MainActor static func words(_ job: Job, _ source: Source, store: JobStore) -> String {
        if Access.shared.isWaiting(source.readPath) { return "Waiting for your OK" }
        let survey = store.survey(job, source)
        if source.skip { return survey.map { "\(bytes($0.bytes)), excluded" } ?? "Excluded" }
        if store.missing.contains(source.id) { return "Folder not found" }
        guard let v = survey else { return store.counted[source.id].map { "Calculating… \($0.formatted()) files" } ?? "Calculating…" }
        let size = bytes(v.bytes)
        if !v.compared { return "\(size), calculating…" }
        let folder = store.folder(job, source)
        if folder.current { return "\(size), current" }
        if !v.destinationExists || v.bytesToCopy >= v.bytes { return "\(size), not backed up yet" }
        return v.bytesToCopy > 0 ? "\(size), \(bytes(v.bytesToCopy)) not backed up yet" : "\(size), small changes not backed up yet"
    }

    private var statusColor: Color {
        if Access.shared.isWaiting(source.readPath) { return Palette.warn }
        if view.store.missing.contains(source.id) { return Palette.warn }
        guard let v = survey, v.compared, !source.skip else { return Palette.soft }
        return folder.current ? Palette.good : Palette.due
    }

}

struct DropHint: View {
    var icon = "outbox_tray"
    let text: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Emoji(name: icon, size: 40)
                Text(text).font(Typeface.text(14, .medium)).foregroundStyle(Palette.soft)
                Text("or click to choose").font(Typeface.text(12)).foregroundStyle(Palette.soft.opacity(0.8))
            }
            .padding(28)
            .background(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.rule, style: StrokeStyle(lineWidth: 2, dash: [7, 6])))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}


struct DestinationPane: View {
    let view: JobView

    private func scheduleWords(_ job: Job) -> String {
        let why = view.store.waitingForPower[job.id].map { ", " + $0 } ?? ""
        return "Schedule: " + job.schedule.short + why
    }
    @State private var over = false
    @State private var height: CGFloat = 600
    private var compact: Bool { height < 380 }

    var body: some View {
        let job = view.job
        let d = view.drive(job.destination)
        let needed = view.clones ? 0 : view.needed
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Text("Destination").font(Typeface.title(24)).foregroundStyle(Palette.ink)
                HStack {
                    Spacer()
                    Button { NotificationCenter.default.post(name: .showSettings, object: nil) } label: { Emoji(name: "gear", size: 20) }
                        .buttonStyle(.plain).help("Settings: name, picture, schedule, drive type, delete")
                        .offset(y: 3)
                }
            }
            .frame(height: 30)
            .frame(height: Header.height, alignment: .bottom).padding(.bottom, Header.below)

            if let path = job.destination, view.destinationState != .present {
                Missing(view: view, path: path)
            } else if let path = job.destination {
                VStack(spacing: 8) {
                    Badge(icon: job.icon, hex: job.color, size: compact ? 44 : 66)
                        .overlay(alignment: .bottomTrailing) {
                            if let d {
                                Emoji(name: driveSymbol(d), size: 14).padding(2).background(Circle().fill(Palette.raised))
                                    .overlay(alignment: .trailing) {
                                        Text(kindName(d)).font(Typeface.text(12.5)).foregroundStyle(Palette.soft)
                                            .fixedSize().alignmentGuide(.trailing) { t in t[.leading] - 4 }
                                    }
                                    .offset(x: 8, y: 4)
                            }
                        }
                    Text(location(path, d)).font(Typeface.text(15, .semibold)).foregroundStyle(Palette.ink)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    if let d, !compact { Text(fileSystemName(d) + (job.destinationKind == nil ? "" : ", set by hand")).font(Typeface.text(12)).foregroundStyle(Palette.soft) }
                }
                .frame(maxWidth: .infinity)

                if let space = view.space { SpaceBar(free: space.free, total: space.total, needed: needed, hex: job.color).padding(.top, compact ? 8 : 14) }

                Button("Change location", action: view.chooseDestination).buttonStyle(QuietButton())
                    .overlay(alignment: .trailing) {
                        Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(QuietButton()).help("Open in Finder")
                            .fixedSize().alignmentGuide(.trailing) { d in d[.leading] - 8 }
                    }
                    .frame(maxWidth: .infinity).padding(.top, compact ? 8 : 12)
                .allowsHitTesting(!view.runner.running)

                Spacer(minLength: 8)

                Group {
                    if view.runner.running {
                        Button(view.runner.stopping ? "Stopping…" : "Stop") { view.runner.stop() }.buttonStyle(QuietButton())
                            .disabled(view.runner.stopping)
                    } else {
                        Button("Start backup", action: view.backUp).buttonStyle(PrimaryButton()).disabled(!job.ready || view.destinationState != .present)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .frame(maxWidth: .infinity)

                Spacer(minLength: 8)
                if view.interrupted && !view.runner.running {
                    Text("The last backup was cut off. Start it again to finish; nothing half-copied is kept.")
                        .font(Typeface.text(11.5, .semibold)).foregroundStyle(Palette.warn)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                }
                Button { NotificationCenter.default.post(name: .showSettings, object: nil) } label: {
                    HStack(spacing: 5) {
                        Emoji(name: "spiral_calendar", size: 13)
                        Text(scheduleWords(job))
                            .font(Typeface.text(12)).foregroundStyle(Palette.soft).lineLimit(1)
                    }
                }
                .buttonStyle(.plain).frame(maxWidth: .infinity).padding(.top, 8)
                Text("Last backup: " + (job.lastGood.map(lastWords) ?? "—"))
                    .font(Typeface.text(12)).foregroundStyle(Palette.soft).frame(maxWidth: .infinity).padding(.top, 3)
            } else {
                DropHint(icon: job.icon, text: "Drop the destination folder here", action: view.chooseDestination)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 18)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(GeometryReader { g in Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { _, h in height = h } })
        .background(Palette.raised)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.accent.opacity(over ? 0.8 : 0), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])).padding(8))
        .dropDestination(for: URL.self) { urls, _ in
            guard let dir = urls.first(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }),
                  !view.runner.running else { return false }
            view.setDestination(dir.path)
            return true
        } isTargeted: { over = $0 }
    }

    private func lastWords(_ when: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: when)
    }

    private func location(_ path: String, _ d: Drive?) -> String {
        guard let d else { return (path as NSString).lastPathComponent }
        guard path != d.mountPoint else { return d.name }
        let root = d.mountPoint == "/System/Volumes/Data" && !path.hasPrefix(d.mountPoint + "/") ? "" : d.mountPoint
        let inside = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : (path as NSString).lastPathComponent
        let parts = inside.split(separator: "/").map(String.init)
        return ([d.name] + (parts.count > 2 ? [parts[0], "…", parts.last!] : parts)).joined(separator: " / ")
    }
}

struct Missing: View {
    let view: JobView
    let path: String
    var body: some View {
        let comps = (path as NSString).pathComponents
        let drive = comps.count > 2 && comps[1] == "Volumes" ? comps[2] : "This Mac"
        let folder = (path as NSString).lastPathComponent
        VStack(spacing: 12) {
            Badge(icon: view.job.icon, hex: view.job.color, size: 66).opacity(0.5)
            Text(view.destinationState == .driveMissing ? "\(drive) isn't connected" : "\(folder) not found on \(drive)")
                .font(Typeface.text(15, .semibold)).foregroundStyle(Palette.warn).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if view.destinationState == .folderMissing {
                Button("Create it again") {
                    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                    view.kick(force: true)
                }.buttonStyle(PrimaryButton())
            }
            Button("Change location", action: view.chooseDestination).buttonStyle(QuietButton())
        }
        .frame(maxWidth: .infinity).padding(.top, 10)
    }
}


struct SpaceBar: View {
    let free: Int64
    let total: Int64
    let needed: Int64
    var hex = Nippon.colors[4].hex

    var body: some View {
        let used = Double(total - free) / Double(max(total, 1))
        let after = min(1, used + Double(needed) / Double(max(total, 1)))
        VStack(alignment: .center, spacing: 6) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rule)
                    Capsule().fill(Nippon.color(hex)).frame(width: g.size.width * after)
                    Capsule().fill(Nippon.soft(hex)).frame(width: g.size.width * used)
                }
            }
            .frame(height: 8)
            Text("\(bytes(free)) free of \(bytes(total))").font(Typeface.text(12)).foregroundStyle(Palette.soft)
        }
    }
}


struct BottomBar: View {
    let view: JobView
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let job = view.job
        let known = job.sources.filter { !$0.skip }.allSatisfy { view.surveys[$0.id] != nil }
        let chunks = known ? view.sortedSources.filter { !$0.skip }.reversed().map { s -> (s: Source, b: Double) in
            (s, Double(max(view.surveys[s.id]?.bytes ?? 1, 1)))
        } : []
        let total = max(chunks.reduce(0.0) { $0 + $1.b }, 1)
        TimelineView(.periodic(from: .now, by: view.runner.running && view.runner.remaining(at: .now) == nil ? 0.25 : 1)) { tl in
            let r = view.runner
            let estimating = r.running && !r.finishing && r.remaining(at: tl.date) == nil
            GeometryReader { g in
                let w = g.size.width - Double(3 * max(chunks.count - 1, 0))
                let floorW = 4.0, spare = max(0, w - floorW * Double(chunks.count))
                let widths = Dictionary(uniqueKeysWithValues: chunks.map { ($0.s.id, floorW + spare * $0.b / total) })
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .leading) {
                        if chunks.isEmpty { Rectangle().fill(Palette.rule) }
                        HStack(spacing: 3) {
                            ForEach(chunks, id: \.s.id) { c in
                                Rectangle().fill(scheme == .dark ? Nippon.color(c.s.color).opacity(0.18) : Nippon.soft(c.s.color, white: 0.25).opacity(0.5))
                                    .frame(width: widths[c.s.id] ?? 4)
                            }
                        }
                        if r.running && !estimating {
                            HStack(spacing: 3) {
                                ForEach(chunks, id: \.s.id) { c in
                                    let f: Double = r.doneSources.contains(c.s.id) ? 1
                                        : r.currentSourceID != c.s.id ? 0 : r.sourceFraction
                                    Rectangle().fill(scheme == .dark ? Nippon.soft(c.s.color, white: 0.3) : Nippon.color(c.s.color))
                                        .frame(width: (widths[c.s.id] ?? 4) * min(max(f, 0), 1))
                                        .frame(width: widths[c.s.id] ?? 4, alignment: .leading)
                                        .animation(.linear(duration: 1), value: f)
                                }
                            }
                        }
                        if estimating {
                            let breath = 0.5 + 0.5 * sin(tl.date.timeIntervalSinceReferenceDate * 2.2)
                            HStack(spacing: 3) {
                                ForEach(chunks, id: \.s.id) { c in
                                    Rectangle().fill(scheme == .light ? Nippon.color(c.s.color).opacity(0.35 + 0.45 * breath)
                                                                      : Nippon.soft(c.s.color, white: 0.3).opacity(0.25 + 0.3 * breath))
                                        .frame(width: widths[c.s.id] ?? 4)
                                }
                            }
                            .animation(.easeInOut(duration: 0.5), value: breath)
                        }
                    }
                    .frame(height: 28)
                    .clipped()
                    ZStack {
                    if r.running, !r.finishing, let pace = r.pace {
                        let (icon, word) = pace >= 0.7 ? ("rocket", "Fast") : pace >= 0.4 ? ("horse", "Good")
                                         : pace >= 0.15 ? ("turtle", "Slow") : ("snail", "Very slow")
                        HStack(spacing: 8) {
                            ZStack(alignment: .leading) {
                                Capsule().fill(Palette.rule)
                                Capsule().fill(Palette.accent).frame(width: 70 * pace)
                            }
                            .frame(width: 70, height: 5)
                            .animation(.easeInOut(duration: 1), value: pace)
                            Text("Drive speed").font(Typeface.text(12)).foregroundStyle(Palette.soft)
                            Spacer()
                            Text(word).font(Typeface.text(12)).foregroundStyle(pace >= 0.4 ? Palette.soft : Palette.warn)
                            Emoji(name: icon, size: 14)
                        }
                    }
                    if r.running && !r.stopping {
                        let left = r.remaining(at: tl.date)
                        let pct = Int(r.steadyFraction(at: tl.date) * 100)
                        let done = r.finishing || pct >= 100
                        HStack(spacing: 0) {
                            Text(done || estimating ? "" : "~\(Runner.clock(left ?? 0)) left  //  ").frame(maxWidth: .infinity, alignment: .trailing)
                            Text(Access.shared.anyWaiting(view.permissionPaths) ? "Waiting for your OK" : done ? "Finishing…"
                                 : estimating ? (r.progress.stage == .looking && r.progress.looked > 0 ? "Looking at \(r.progress.looked.formatted()) files…" : "Calculating…")
                                 : "\(pct)% done").fontWeight(.semibold).fixedSize()
                            Text("  //  \(Runner.clock(r.elapsed)) elapsed").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(Typeface.number(12.5)).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 150)
                    } else {
                        Text(r.stopping ? "Stopping…"
                             : !(job.ready && view.destinationState == .present) ? " "
                             : Access.shared.anyWaiting(view.permissionPaths) ? Access.message
                             : view.measured ? "Ready to start" : "Calculating…")
                            .font(Typeface.text(12))
                            .foregroundStyle(r.running ? Palette.ink : Palette.soft)
                            .frame(maxWidth: .infinity)
                    }
                    }
                    .frame(height: 27)
                }
            }
        }
        .frame(height: 28 + 27)
        .padding(.horizontal, 16).padding(.top, 10)
        .background(Palette.ground)
        .overlay(alignment: .top) { Rectangle().fill(Palette.rule).frame(height: 1) }
    }
}

struct AddButton: View {
    let view: JobView
    @State private var open = false
    var body: some View {
        Button { open = true } label: { Image(systemName: "plus.circle.fill").font(.system(size: 18)).foregroundStyle(Palette.accent) }
            .buttonStyle(.plain).help("Add a drive or folders")
            .allowsHitTesting(!view.runner.running)
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("A whole drive").font(Typeface.text(12, .medium)).foregroundStyle(Palette.soft).padding(.bottom, 2)
                    ForEach(Volumes.mounted()) { v in
                        Button { open = false; view.add([URL(fileURLWithPath: v.path)]) } label: {
                            HStack(spacing: 8) { Emoji(name: v.path == "/" ? "laptop" : "gem_stone", size: 18); Text(v.name) }
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.vertical, 4)
                    }
                    Divider().padding(.vertical, 6)
                    Button { open = false; view.chooseFolders() } label: {
                        HStack(spacing: 8) { Emoji(name: "file_folder", size: 18); Text("Choose folders…") }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .font(Typeface.text(13)).foregroundStyle(Palette.ink)
                .padding(16).frame(width: 240)
            }
    }
}


func driveSymbol(_ d: Drive?) -> String {
    switch d?.kind {
    case .ssd?: return d?.mountPoint == "/" || d?.mountPoint == "/System/Volumes/Data" ? "laptop" : "gem_stone"
    case .spinning?, .unknown?: return "optical_disk"
    case .network?: return "globe_with_meridians"
    case nil: return "gem_stone"
    }
}

func kindName(_ d: Drive) -> String {
    switch d.kind {
    case .ssd: return "Solid state"
    case .spinning: return "Spinning disk"
    case .unknown: return "Unknown"
    case .network: return "Network drive"
    }
}

func fileSystemName(_ d: Drive) -> String {
    ["apfs": "APFS", "hfs": "Mac OS Extended", "exfat": "exFAT", "msdos": "FAT", "smbfs": "SMB"][d.fileSystem] ?? d.fileSystem
}

func quiet() {
    setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_UTILITY)
}

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

enum FolderWatch {
    final class Box { let c: AsyncStream<Void>.Continuation; init(_ c: AsyncStream<Void>.Continuation) { self.c = c } }

    static func changes(of paths: [String]) -> AsyncStream<Void> {
        AsyncStream { continuation in
            guard !paths.isEmpty else { continuation.finish(); return }
            let box = Unmanaged.passRetained(Box(continuation))
            var ctx = FSEventStreamContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
                Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue().c.yield()
            }
            guard let stream = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                                   1.5, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else {
                box.release(); continuation.finish(); return
            }
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
            continuation.onTermination = { _ in
                FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); box.release()
            }
        }
    }
}

struct SettingsSheet: View {
    static let left: CGFloat = 168, right: CGFloat = 146
    static let width: CGFloat = 26 + left + 32 + right + 26
    let view: JobView
    var close: () -> Void = {}
    @Environment(JobStore.self) private var store
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(Background.key) private var whenClosed = ""
    @State private var openAtLogin = LoginItem.on
    @State private var name = ""
    @State private var confirmDelete = false

    var body: some View {
        let job = view.job
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Badge(icon: job.icon, hex: job.color, size: 56)
                    TextField("Name this backup", text: $name)
                        .textFieldStyle(.plain).font(Typeface.title(24)).foregroundStyle(Palette.ink)
                        .onSubmit(saveName)
                    Button { saveName(); close() } label: { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)) }
                        .buttonStyle(.plain).foregroundStyle(Palette.soft).help("Close")
                }

                Grid(alignment: .topLeading, horizontalSpacing: 32, verticalSpacing: 24) {
                    GridRow {
                    centred("Icon") {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6, alignment: .leading), count: 4),
                                  alignment: .leading, spacing: 6) {
                            ForEach(Job.icons, id: \.self) { n in
                                Button { view.edit { $0.icon = n; $0.lookChosen = true } } label: {
                                    Emoji(name: n, size: 21).frame(width: 32, height: 32)
                                        .background(Circle().strokeBorder(n == job.icon ? Palette.ink : .clear, lineWidth: 2))
                                }.buttonStyle(.plain)
                            }
                        }
                        .fixedSize()
                    }
                    .frame(width: Self.left, alignment: .leading)
                    centred("Background") {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6, alignment: .leading), count: 4),
                                  alignment: .leading, spacing: 6) {
                            ForEach(Nippon.colors, id: \.hex) { c in
                                Button { view.edit { $0.color = c.hex; $0.lookChosen = true } } label: {
                                    Circle().fill(Nippon.color(c.hex)).frame(width: 26, height: 26).frame(width: 32, height: 32)
                                        .overlay(Circle().strokeBorder(c.hex == job.color ? Palette.ink : .clear, lineWidth: 2))
                                }.buttonStyle(.plain).help(c.name)
                            }
                        }
                        .fixedSize()
                    }
                    .frame(width: Self.right, alignment: .leading)
                    }
                    GridRow {
                    VStack(alignment: .leading, spacing: 22) {
                        section("Earlier versions") {
                            Toggle("Keep deleted files", isOn: Binding(get: { job.keepDeleted }, set: { v in view.edit { $0.keepDeleted = v } }))
                            Toggle("Keep earlier versions", isOn: Binding(get: { job.keepChanged }, set: { v in view.edit { $0.keepChanged = v } }))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Remove after").foregroundStyle(Palette.soft)
                                Menu {
                                    ForEach([(30, "30 days"), (90, "90 days"), (365, "1 year"), (0, "Never")], id: \.0) { days, words in
                                        Button(words) { view.edit { $0.keepDays = days == 0 ? nil : days } }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text([30: "30 days", 90: "90 days", 365: "1 year"][job.keepDays ?? 0] ?? "Never")
                                            .foregroundStyle(Palette.ink)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.soft)
                                    }
                                    .padding(.horizontal, 8).frame(width: 84, height: 22)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Palette.rule.opacity(0.6)))
                                }
                                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            }
                            .padding(.leading, 20).padding(.top, -2)
                            Toggle(isOn: Binding(get: { job.makeRoom }, set: { v in view.edit { $0.makeRoom = v } })) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Make room when full")
                                    Text("Oldest first").font(Typeface.text(11.5)).foregroundStyle(Palette.soft)
                                }
                            }
                        }
                        section("Destination drive type") {
                            Picker("", selection: Binding(get: { job.destinationKind?.rawValue ?? "auto" },
                                                          set: { v in view.edit { $0.destinationKind = DriveKind(rawValue: v) } })) {
                                Text("Automatic" + (view.detectedKind(job.destination).map { ": \(words($0))" } ?? "")).tag("auto")
                                Text("Solid state (SSD)").tag(DriveKind.ssd.rawValue)
                                Text("Spinning disk").tag(DriveKind.spinning.rawValue)
                            }
                            .pickerStyle(.radioGroup).labelsHidden()
                        }
                    }
                    .frame(width: Self.left, alignment: .leading)
                    VStack(alignment: .leading, spacing: 22) {
                        section("Schedule") { ScheduleChooser(view: view) }
                        section("Threads") {
                            Picker("", selection: Binding(get: { job.threads ?? 0 }, set: { v in view.edit { $0.threads = v == 0 ? nil : v } })) {
                                Text("Automatic").tag(0)
                                ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0)").tag($0) }
                            }
                            .labelsHidden().fixedSize()
                        }
                    }
                    .frame(width: Self.right, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 8) {
                    Text("Appearance").font(Typeface.text(13, .semibold)).foregroundStyle(Palette.soft)
                    PillChoice(options: [("system", "Follow the Mac"), ("light", "Light"), ("dark", "Dark")], choice: $appearance)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 8) {
                    Text("When the window closes").font(Typeface.text(13, .semibold)).foregroundStyle(Palette.soft)
                    PillChoice(options: [("keep", "Keep running for schedules"), ("quit", "Quit")],
                               choice: Binding(get: { whenClosed == "quit" ? "quit" : "keep" }, set: { whenClosed = $0 }))
                    Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: { LoginItem.set($0); openAtLogin = LoginItem.on }))
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)

                Permissions()

                if let dest = job.destination {
                    DriveMemoryReset(path: dest, running: view.runner.running)
                }

                Divider()
                HStack {
                    Button("Delete this backup…", role: .destructive) { confirmDelete = true }
                        .disabled(view.runner.running)
                        .foregroundStyle(Palette.warn)
                    Spacer()
                    Button("Save") { saveName(); close() }.buttonStyle(PrimaryButton()).keyboardShortcut(.defaultAction)
                }
            }
            .padding(26)
        }
        .background(Palette.ground)
        .onAppear { name = job.title }
        .alert("Delete “\(job.title)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { close(); store.remove(job.id) }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("Only this backup's setup is removed. The copies it already made stay on the destination drive.")
        }
    }

    private func saveName() {
        let t = name.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { view.edit { $0.title = t } }
    }

    @ViewBuilder private func centred<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .center, spacing: 8) {
            Text(title).font(Typeface.text(13, .semibold)).foregroundStyle(Palette.ink)
            content()
        }
        .fixedSize()
    }

    @ViewBuilder private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Typeface.text(13, .semibold)).foregroundStyle(Palette.ink)
            content()
        }
    }

    private func words(_ k: DriveKind) -> String {
        switch k { case .ssd: return "solid state"; case .spinning: return "spinning"; case .unknown: return "probably spinning"; case .network: return "network" }
    }
}

struct Splash: View {
    let hex: String
    let addedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false
    @State private var shown = false
    private let blobs: [(angle: Double, size: CGFloat, reach: CGFloat)] =
        [(0, 12, 34), (55, 8, 30), (110, 14, 38), (170, 9, 28), (225, 13, 36), (290, 7, 26), (330, 10, 32)]

    var body: some View {
        ZStack {
            if shown {
                Circle().fill(Nippon.soft(hex, white: 0.2)).frame(width: out ? 70 : 30, height: out ? 70 : 30).opacity(out ? 0 : 0.8)
                ForEach(blobs.indices, id: \.self) { i in
                    let b = blobs[i]
                    Circle().fill(Nippon.soft(hex, white: 0.1))
                        .frame(width: b.size, height: b.size)
                        .offset(x: out ? cos(b.angle * .pi / 180) * b.reach : 0, y: out ? sin(b.angle * .pi / 180) * b.reach : 0)
                        .scaleEffect(out ? 0.3 : 1)
                        .opacity(out ? 0 : 1)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion, let t = addedAt, Date().timeIntervalSince(t) < 2 else { return }
            shown = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { withAnimation(.easeOut(duration: 0.75)) { out = true } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { shown = false }
        }
    }
}

struct ThinScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 1
    @State private var visible = false
    @State private var hide: DispatchWorkItem?

    var body: some View {
        GeometryReader { outer in
            ScrollView {
                content
                    .background(GeometryReader { g in
                        Color.clear.preference(key: ScrollBox.self, value: [g.frame(in: .named("thin")).minY, g.size.height])
                    })
            }
            .scrollIndicators(.never)
            .coordinateSpace(name: "thin")
            .onPreferenceChange(ScrollBox.self) { v in
                guard v.count == 2 else { return }
                let moved = abs(-v[0] - offset) > 0.5
                offset = -v[0]; contentHeight = max(v[1], 1)
                if moved || contentHeight > outer.size.height { flash() }
            }
            .overlay(alignment: .topTrailing) {
                let view = outer.size.height
                if contentHeight > view + 1 {
                    let length = max(28, view * view / contentHeight)
                    let travel = view - length
                    let y = travel * min(1, max(0, offset / (contentHeight - view)))
                    Capsule().fill(Palette.soft.opacity(0.55))
                        .frame(width: 4, height: length)
                        .offset(x: -4, y: y)
                        .opacity(visible ? 1 : 0)
                        .animation(.easeOut(duration: 0.25), value: visible)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func flash() {
        visible = true
        hide?.cancel()
        let w = DispatchWorkItem { visible = false }
        hide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}

struct ScrollBox: PreferenceKey {
    static var defaultValue: [CGFloat] = []
    static func reduce(value: inout [CGFloat], nextValue: () -> [CGFloat]) { let n = nextValue(); if !n.isEmpty { value = n } }
}

struct ScheduleChooser: View {
    let view: JobView

    var body: some View {
        let s = view.job.schedule
        VStack(alignment: .leading, spacing: 6) {
            option("Manually", on: s == .byHand) { .byHand }
            option("When connected", on: s == .whenConnected) { .whenConnected }
            Spacer().frame(height: 6)
            option("Once an hour", on: { if case .hourly = s { return true }; return false }()) { .hourly(minute: 0) }
            if case let .hourly(m) = s {
                HStack(spacing: 6) {
                    Text("at minute").foregroundStyle(Palette.soft)
                    Picker("", selection: Binding(get: { m }, set: { v in view.edit { $0.schedule = .hourly(minute: v) } })) {
                        ForEach(Array(stride(from: 0, to: 60, by: 5)), id: \.self) { Text(String(format: ":%02d", $0)).tag($0) }
                    }.labelsHidden().fixedSize()
                }.padding(.leading, 22)
            }
            option("Once a day", on: { if case .daily = s { return true }; return false }()) { .daily(hour: 14, minute: 0) }
            if case let .daily(h, m) = s {
                HStack(spacing: 6) {
                    Text("at").foregroundStyle(Palette.soft)
                    time(h, m) { nh, nm in .daily(hour: nh, minute: nm) }
                }.padding(.leading, 22)
            }
            option("Once a week", on: { if case .weekly = s { return true }; return false }()) { .weekly(weekday: 2, hour: 14, minute: 0) }
            if case let .weekly(d, h, m) = s {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("on").foregroundStyle(Palette.soft).frame(width: 16, alignment: .leading)
                        Picker("", selection: Binding(get: { d }, set: { v in view.edit { $0.schedule = .weekly(weekday: v, hour: h, minute: m) } })) {
                            ForEach(1...7, id: \.self) { Text(Calendar.current.shortWeekdaySymbols[$0 - 1]).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    HStack(spacing: 6) {
                        Text("at").foregroundStyle(Palette.soft).frame(width: 16, alignment: .leading)
                        time(h, m) { nh, nm in .weekly(weekday: d, hour: nh, minute: nm) }
                    }
                }.padding(.leading, 22)
            }
            if s != .byHand {
                Toggle("Run on battery", isOn: Binding(get: { view.job.onBattery }, set: { v in view.edit { $0.onBattery = v } }))
                    .padding(.top, 6)
            }
        }
        .font(Typeface.text(13))
    }

    private func option(_ title: String, on: Bool, _ make: @escaping () -> Schedule) -> some View {
        Button { if !on { view.edit { $0.schedule = make() } } } label: {
            HStack(spacing: 8) {
                Circle().strokeBorder(on ? Palette.accent : Palette.soft, lineWidth: on ? 5 : 1.5).frame(width: 15, height: 15)
                Text(title).foregroundStyle(Palette.ink)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func time(_ h: Int, _ m: Int, _ make: @escaping (Int, Int) -> Schedule) -> some View {
        DatePicker("", selection: Binding(
            get: { Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date() },
            set: { d in
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                view.edit { $0.schedule = make(c.hour ?? h, c.minute ?? m) }
            }), displayedComponents: .hourAndMinute)
        .labelsHidden().datePickerStyle(.stepperField).fixedSize()
    }
}

struct PillChoice: View {
    let options: [(tag: String, words: String)]
    @Binding var choice: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.tag) { tag, words in
                Button { choice = tag } label: {
                    Text(words).font(Typeface.text(13, choice == tag ? .semibold : .regular))
                        .foregroundStyle(choice == tag ? (scheme == .dark ? Color.white : Color.black) : Palette.ink)
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        .background(Capsule().fill(choice == tag ? Palette.accent : .clear))
                        .contentShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Palette.rule.opacity(0.6)))
    }
}

extension Notification.Name {
    static let showSettings = Notification.Name("ArchivistShowSettings")
}

struct InfoDot: View {
    let title: String
    let groups: [FileGroup]
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "info.circle").font(.system(size: 12)) }
            .buttonStyle(.plain).foregroundStyle(Palette.soft)
            .help(groups.map(\.sentence).joined(separator: " "))
            .sheet(isPresented: $open) { InfoCard(title: title, groups: groups, onDone: { open = false }) }
    }
}

struct FileGroup: Identifiable {
    var id: String { sentence }
    let sentence: String
    let paths: [String]
}

struct InfoCard: View {
    let title: String
    let groups: [FileGroup]
    var note: String? = nil
    var onDone: (() -> Void)? = nil
    @State var showFiles = false

    static func groups(live: [String], unreadable: [String], changed: [String] = [], changedCount: Int = 0, deleted: Int = 0) -> [FileGroup] {
        var g: [FileGroup] = []
        if !live.isEmpty {
            g.append(FileGroup(sentence: live.count == 1 ? "1 file was open and changed during the backup. It will be copied next time."
                                                         : "\(live.count) files were open and changed during the backup. They will be copied next time.",
                               paths: live))
        }
        let n = max(changedCount, changed.count)
        if n > 0 {
            g.append(FileGroup(sentence: n == 1 ? "1 file changed since the last backup. It will be copied next time."
                                                : "\(n.formatted()) files changed since the last backup. They will be copied next time.",
                               paths: changed))
        }
        if deleted > 0 {
            g.append(FileGroup(sentence: deleted == 1 ? "1 file was deleted since the last backup. Its copy moves to the archive next time."
                                                      : "\(deleted.formatted()) files were deleted since the last backup. Their copies move to the archive next time.",
                               paths: []))
        }
        if !unreadable.isEmpty {
            g.append(FileGroup(sentence: (unreadable.count == 1 ? "1 file couldn't be read, so it was skipped." : "\(unreadable.count) files couldn't be read, so they were skipped.")
                               + " Usually a file another app keeps locked, or a shortcut that points nowhere.", paths: unreadable))
        }
        return g
    }

    var body: some View {
        let all = groups.flatMap(\.paths)
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(Typeface.text(13.5, .semibold))
            ForEach(groups) { Text($0.sentence) }
            if let note { Text(note).foregroundStyle(Palette.soft) }
            if !all.isEmpty {
                Button(showFiles ? "Hide files" : "Show files") { withAnimation(.easeInOut(duration: 0.2)) { showFiles.toggle() } }
                    .buttonStyle(.plain).foregroundStyle(Palette.accent).font(Typeface.text(12.5, .semibold))
                if showFiles {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(groups.filter { !$0.paths.isEmpty }) { group in
                                if groups.filter({ !$0.paths.isEmpty }).count > 1 {
                                    Text(group.sentence.components(separatedBy: ". ").first ?? "").font(Typeface.text(11, .semibold)).foregroundStyle(Palette.soft)
                                }
                                ForEach(group.paths.sorted(), id: \.self) { path in
                                    let folder = (path as NSString).deletingLastPathComponent
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text((path as NSString).lastPathComponent.replacingOccurrences(of: "\r", with: "")).font(Typeface.text(12.5, .semibold))
                                        Text(folder.isEmpty ? "in the top folder" : "in " + folder)
                                            .font(Typeface.text(11)).foregroundStyle(Palette.soft)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
            if let onDone {
                HStack { Spacer(); Button("Done", action: onDone).buttonStyle(QuietButton()).keyboardShortcut(.defaultAction) }
            }
        }
        .font(Typeface.text(12.5)).foregroundStyle(Palette.ink)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340, alignment: .leading).padding(16)
        .background(Palette.raised)
    }
}

enum ProblemWords {
    static func groups(_ problems: [String]) -> (groups: [FileGroup], other: [String]) {
        var icons: [String] = [], details: [String] = [], gone: [String] = [], refused: [String] = [], clash: [String] = [], other: [String] = []
        for p in problems {
            if let r = p.range(of: ": its com.apple.ResourceFork") { icons.append(String(p[..<r.lowerBound])) }
            else if let r = p.range(of: ": its ") , p.contains("attribute could not be copied") { details.append(String(p[..<r.lowerBound])) }
            else if p.hasPrefix("copy "), let r = p.range(of: ": ", options: .backwards) {
                let path = String(p[p.index(p.startIndex, offsetBy: 5)..<r.lowerBound]), why = p[r.upperBound...]
                if why.contains("No such file") { gone.append(path) } else { refused.append(path) }
            }
            else if let r = p.range(of: ": the destination can't tell it from") { clash.append(String(p[..<r.lowerBound])) }
            else { other.append(p) }
        }
        var g: [FileGroup] = []
        func add(_ paths: [String], _ one: String, _ many: String) {
            guard !paths.isEmpty else { return }
            g.append(FileGroup(sentence: paths.count == 1 ? one : many.replacingOccurrences(of: "N", with: "\(paths.count)"), paths: paths))
        }
        add(icons, "1 file's custom icon or Finder data couldn't be copied; the file itself is backed up.",
                   "N files' custom icons or Finder data couldn't be copied; the files themselves are backed up.")
        add(details, "1 file is backed up without some of its hidden details.", "N files are backed up without some of their hidden details.")
        add(gone, "1 file was deleted by another app while the backup ran.", "N files were deleted by other apps while the backup ran.")
        add(refused, "1 file couldn't be copied. Usually a file macOS protects, one another app keeps locked, or a shortcut that points nowhere.",
                     "N files couldn't be copied. Usually files macOS protects, ones other apps keep locked, or shortcuts that point nowhere.")
        add(clash, "1 file has the same name as another but for capital letters, which the destination can't tell apart; it was left out.",
                   "N files have the same name as others but for capital letters, which the destination can't tell apart; they were left out.")
        return (g, other)
    }
}

struct Permissions: View {
    @State private var fullDisk = Permissions.hasFullDiskAccess()

    static func hasFullDiskAccess() -> Bool {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { close(fd); return true }
        return false
    }

    private func row(_ title: String, _ detail: String, state: Bool?, pane: String) -> some View {
        HStack(spacing: 10) {
            if let state {
                Circle().fill(state ? Palette.good : Palette.soft.opacity(0.5)).frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Typeface.text(13, .semibold)).foregroundStyle(Palette.ink)
                Text(detail).font(Typeface.text(11.5)).foregroundStyle(Palette.soft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Open") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!) }
                .buttonStyle(QuietButton())
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Permissions").font(Typeface.text(13, .semibold)).foregroundStyle(Palette.soft).frame(maxWidth: .infinity)
            row("Files & Folders", "Shared folders, external drives, Desktop and Documents", state: nil, pane: "Privacy_FilesAndFolders")
            row("Full Disk Access", fullDisk ? "On: whole drives and your home folder" : "Off: needed for whole drives and your home folder",
                state: fullDisk, pane: "Privacy_AllFiles")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fullDisk = Permissions.hasFullDiskAccess()
        }
    }
}

struct DriveMemoryReset: View {
    let path: String
    let running: Bool
    @State private var runs = 0
    @State private var confirm = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Time estimates").font(Typeface.text(13, .semibold)).foregroundStyle(Palette.ink)
                Text(runs == 0 ? "Learned from this drive's backups. None yet."
                     : "Learned from this drive's last \(runs) \(runs == 1 ? "backup" : "backups").")
                    .font(Typeface.text(11.5)).foregroundStyle(Palette.soft)
            }
            Spacer()
            Button("Start fresh") { confirm = true }.buttonStyle(QuietButton()).disabled(running || runs == 0)
        }
        .onAppear { runs = DriveMemories.load()[DriveMemories.key(for: path)]?.runs.count ?? 0 }
        .alert("Forget this drive's past backups?", isPresented: $confirm) {
            Button("Start fresh", role: .destructive) { DriveMemories.forget(path); runs = 0 }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("Time estimates are learned again from the next backup. Nothing on the drive changes.")
        }
    }
}
