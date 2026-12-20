import ArchivistCore
import Foundation
import Observation
import os

struct Source: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    var skip = false
    var leftOut: [String] = []
    var patterns: [String] = []
    var skipJunk = true
    var addedAt: Date?

    static let junk = ["Caches", ".cache", "*.tmp", "*.temp", "node_modules", "DerivedData", ".Trash", "*.swp",
                       ".build", "__pycache__", ".venv", ".next", ".turbo", ".vite", ".gradle", ".pytest_cache", ".mypy_cache",
                       "target@Cargo.toml", "build@CMakeLists.txt", "build@package.json", "build@build.gradle", "build@build.gradle.kts",
                       "dist@package.json", "dist@pyproject.toml", "dist@setup.py"]
    var namesLeftOut: [String] { patterns + (skipJunk ? Source.junk : []) }
    var icon = Source.icons.randomElement()!
    var color = Nippon.colors[0].hex

    static let icons = ["tulip", "sunflower", "herb", "four_leaf_clover", "maple_leaf", "cherry_blossom", "hibiscus",
                        "potted_plant", "cactus", "mushroom", "seedling", "leafy_green", "avocado", "lemon", "peach",
                        "watermelon", "carrot", "croissant", "strawberry", "grapes", "pineapple", "ear_of_corn", "mango",
                        "kiwi_fruit", "doughnut", "taco", "cherries", "hot_beverage"]

    init(path: String, leftOut: [String] = []) { self.path = path; self.leftOut = leftOut }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        skip = try c.decodeIfPresent(Bool.self, forKey: .skip) ?? false
        leftOut = try c.decodeIfPresent([String].self, forKey: .leftOut) ?? []
        patterns = try c.decodeIfPresent([String].self, forKey: .patterns) ?? []
        skipJunk = try c.decodeIfPresent(Bool.self, forKey: .skipJunk) ?? false
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt)
        let seed = Int(id.uuid.1)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? Source.icons[seed % Source.icons.count]
        color = Nippon.current(try c.decodeIfPresent(String.self, forKey: .color) ?? Nippon.colors[seed % Nippon.colors.count].hex)
    }

    var hasCustomIcon: Bool { facts.icon }
    var isDrive: Bool { facts.drive }

    private static let known = OSAllocatedUnfairLock(initialState: [String: (drive: Bool, icon: Bool)]())
    private var facts: (drive: Bool, icon: Bool) {
        if let f = Source.known.withLock({ $0[path] }) { return f }
        let drive = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
        let f = (drive: drive, icon: FileManager.default.fileExists(atPath: path + (drive ? "/.VolumeIcon.icns" : "/Icon\r")))
        if FileManager.default.fileExists(atPath: path) { Source.known.withLock { $0[path] = f } }
        return f
    }
    var name: String { isDrive ? Volumes.name(of: path) : (path as NSString).lastPathComponent }
    var readPath: String { Volumes.copyablePath(path) }
}

struct Job: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var sources: [Source] = []
    var destination: String?
    var lastResult: String?
    var lastState: String?
    var lastPast: String?
    var lastBytes: Int64?
    var lastGood: Date?
    var icon: String = Job.icons.randomElement()!
    var color: String = Nippon.colors.randomElement()!.hex
    var lookChosen = false
    var schedule: Schedule = .byHand { didSet { if schedule != oldValue { scheduleSet = Date() } } }
    var scheduleSet: Date?
    var destinationKind: DriveKind?
    var keepDeleted = true
    var keepChanged = true
    var keepDays: Int? = 365
    var threads: Int?
    var makeRoom = true
    var onBattery = false
    var pastRoot: String? { destination.map { $0 + "/" + Names.past } }
    var lastRun: Date?
    var destinationSince: Date?

    static let icons = ["fox", "owl", "dragon", "octopus", "turtle", "spouting_whale", "butterfly", "honeybee", "hedgehog",
                        "cat", "dog", "rabbit", "elephant", "koala", "penguin", "frog", "tiger", "lion", "unicorn", "dolphin",
                        "sloth", "otter", "flamingo", "parrot"]

    mutating func addSources(_ paths: [String]) -> [Source.ID] {
        var added: [Source.ID] = []
        for path in paths where !sources.contains(where: { $0.path == path }) {
            var src = Source(path: path)
            src.addedAt = Date()
            let l = Contrast.look(for: path, pool: Source.icons, notColor: sources.last?.color, notIcons: Set(sources.map(\.icon)))
            src.icon = l.icon; src.color = l.color
            sources.append(src)
            added.append(src.id)
        }
        return added
    }


    var ready: Bool { sources.contains { !$0.skip } && destination != nil }

    func target(for s: Source) -> String? { destination.map { $0 + "/" + folderName(for: s) } }
    func folderName(for s: Source) -> String {
        let same = sources.filter { !$0.skip && $0.name == s.name }
        guard same.count > 1, let i = same.firstIndex(where: { $0.id == s.id }), i > 0 else { return s.name }
        return "\(s.name) \(i + 1)"
    }

    func excluded(in s: Source) -> Set<String> {
        let root = (s.path as NSString).standardizingPath
        return Set(s.leftOut + sources.filter { $0.skip && $0.id != s.id }.compactMap { x in
            let p = (x.path as NSString).standardizingPath
            return p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : nil
        })
    }

    init(title: String) { self.title = title }

    private enum Old: String, CodingKey { case folders, wholeDrive, leftOut }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        destination = try c.decodeIfPresent(String.self, forKey: .destination)
        lastResult = try c.decodeIfPresent(String.self, forKey: .lastResult)
        lastState = try c.decodeIfPresent(String.self, forKey: .lastState)
        lastPast = try c.decodeIfPresent(String.self, forKey: .lastPast)
        lastBytes = try c.decodeIfPresent(Int64.self, forKey: .lastBytes)
        lastGood = try c.decodeIfPresent(Date.self, forKey: .lastGood)
        schedule = (try? c.decodeIfPresent(Schedule.self, forKey: .schedule)) ?? .byHand
        destinationKind = try c.decodeIfPresent(DriveKind.self, forKey: .destinationKind)
        keepDeleted = try c.decodeIfPresent(Bool.self, forKey: .keepDeleted) ?? true
        keepChanged = try c.decodeIfPresent(Bool.self, forKey: .keepChanged) ?? true
        keepDays = c.contains(.keepDays) ? try c.decodeIfPresent(Int.self, forKey: .keepDays) : 365
        makeRoom = try c.decodeIfPresent(Bool.self, forKey: .makeRoom) ?? true
        onBattery = try c.decodeIfPresent(Bool.self, forKey: .onBattery) ?? false
        threads = try c.decodeIfPresent(Int.self, forKey: .threads)
        lastRun = try c.decodeIfPresent(Date.self, forKey: .lastRun)
        if lastGood == nil, lastBytes != nil { lastGood = lastRun }
        destinationSince = try c.decodeIfPresent(Date.self, forKey: .destinationSince)
        scheduleSet = try c.decodeIfPresent(Date.self, forKey: .scheduleSet)
        let saved = try c.decodeIfPresent(String.self, forKey: .icon)
        icon = saved.flatMap { Job.icons.contains($0) || $0 == "snail" ? $0 : nil } ?? Job.icons[Int(id.uuid.0) % Job.icons.count]
        color = Nippon.current(try c.decodeIfPresent(String.self, forKey: .color) ?? Nippon.colors[Int(id.uuid.2) % Nippon.colors.count].hex)
        lookChosen = try c.decodeIfPresent(Bool.self, forKey: .lookChosen) ?? false
        if let new = try c.decodeIfPresent([Source].self, forKey: .sources) {
            sources = new
        } else {
            let o = try decoder.container(keyedBy: Old.self)
            if let drive = try o.decodeIfPresent(String.self, forKey: .wholeDrive) {
                sources = [Source(path: drive, leftOut: try o.decodeIfPresent([String].self, forKey: .leftOut) ?? [])]
            } else {
                sources = (try o.decodeIfPresent([String].self, forKey: .folders) ?? []).map { Source(path: $0) }
            }
        }
    }
}

@Observable
final class JobStore {
    var jobs: [Job] = []
    var runners: [Job.ID: Runner] = [:]
    var anyRunning: Bool { runners.values.contains { $0.running } }
    var folders: [Source.ID: FolderState] = [:]
    @ObservationIgnored var foldersFile = URL(fileURLWithPath: "/dev/null")
    @ObservationIgnored var listings: [Source.ID: (at: Date, rules: String, entries: [Entry], unreadable: [String])] = [:]
    static func rules(_ job: Job, _ s: Source) -> String {
        s.readPath + "|" + job.excluded(in: s).sorted().joined(separator: ",") + "|" + s.namesLeftOut.joined(separator: ",")
    }
    var drives: [String: Drive] = [:]
    var spaces: [String: (free: Int64, total: Int64)] = [:]
    var walks: [Job.ID: (key: String, token: UUID, task: Task<Void, Never>)] = [:]

    @MainActor func lookUpDrives() {
        for d in Set(jobs.compactMap(\.destination)) where !lookingUp.contains(d) {
            lookingUp.insert(d)
            Task { @MainActor in
                defer { self.lookingUp.remove(d) }
                await self.lookUp(d)
            }
        }
        for p in Set(jobs.flatMap { $0.sources.map(\.readPath) }) where drives[p] == nil && !lookingUp.contains(p) {
            lookingUp.insert(p)
            Task { @MainActor in
                defer { self.lookingUp.remove(p) }
                if let d = await Task.detached(operation: { try? Drive.of(path: p) }).value { self.drives[p] = d }
            }
        }
    }

    @MainActor @discardableResult func checkDestination(_ d: String) async -> JobView.DestinationState {
        let state = await JobView.where_(d)
        destinationStates[d] = state
        return state
    }
    @MainActor func lookUp(_ d: String) async {
        guard await checkDestination(d) == .present else { return }
        if drives[d] == nil, let dr = await Task.detached(operation: { try? Drive.of(path: d) }).value { drives[d] = dr }
        if let room = await Task.detached(operation: { () -> (Int64, Int64)? in
            let v = try? URL(fileURLWithPath: d).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
            guard let free = v?.volumeAvailableCapacity, let total = v?.volumeTotalCapacity else { return nil }
            return (Int64(free), Int64(total))
        }).value { spaces[d] = (free: room.0, total: room.1) }
    }
    @ObservationIgnored private var lookingUp: Set<String> = []
    var destinationStates: [String: JobView.DestinationState] = [:]
    var interrupted: [Job.ID: Bool] = [:]
    var queued: [Job.ID] = []
    var waitingForPower: [Job.ID: String] = [:]

    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var napGuard: NSObjectProtocol?
    var changed: Set<Job.ID> = []
    var missing: Set<Source.ID> = []
    @ObservationIgnored var localCheck: [Job.ID: Date] = [:]
    @ObservationIgnored private var watchers: [Job.ID: (paths: [String], task: Task<Void, Never>)] = [:]
    static func isLocal(_ path: String) -> Bool {
        var fs = statfs()
        return statfs(path, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) != 0
    }
    @MainActor func watchFolders() {
        let live = Set(jobs.map(\.id))
        for (id, w) in watchers where !live.contains(id) { w.task.cancel(); watchers[id] = nil }
        for j in jobs {
            let paths = j.sources.filter { !$0.skip }.map(\.readPath).filter(JobStore.isLocal)
            if watchers[j.id]?.paths == paths { continue }
            watchers[j.id]?.task.cancel()
            let id = j.id
            watchers[id] = (paths, Task { @MainActor in
                for await _ in FolderWatch.changes(of: paths) { self.changed.insert(id) }
            })
        }
    }

    @MainActor func startClock() {
        guard clock == nil else { return }
        napGuard = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Scheduled backups")
        clock = Task { @MainActor in
            while !Task.isCancelled {
                self.watchFolders()
                self.lookUpDrives()
                Scheduler.runDueInApp(self)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    var walkedKey: [Job.ID: String] = [:]
    var selectedJob: Job.ID? { didSet { scheduleWalks() } }
    var walkOrder: [Job.ID] = []
    let walkTurn = OSAllocatedUnfairLock<Job.ID?>(initialState: nil)
    func scheduleWalks() {
        walkOrder.removeAll { walks[$0] == nil }
        let turn = anyRunning ? nil : selectedJob.flatMap { walks[$0] != nil ? $0 : nil } ?? walkOrder.first
        walkTurn.withLock { $0 = turn }
    }
    var measuringJobs: Set<Job.ID> = []
    var counted: [Source.ID: Int] = [:]

    @MainActor func start(_ id: Job.ID, planned: (files: Int, bytes: Int64) = (0, 0)) {
        guard let job = jobs.first(where: { $0.id == id }), !runner(for: id).running else { return }
        let key = job.destination.map(Access.place)
        if let key, jobs.contains(where: { $0.id != id && runners[$0.id]?.running == true && $0.destination.map(Access.place) == key }) {
            if !queued.contains(id) { queued.append(id); DevLog.write("queued: \(job.title) waits for another backup to the same drive") }
            return
        }
        queued.removeAll { $0 == id }
        defer { scheduleWalks() }
        Access.shared.touch(job.sources.filter { !$0.skip }.map(\.readPath) + [job.destination].compactMap { $0 })
        var planned = planned
        if planned.files == 0 {
            let live = job.sources.filter { !$0.skip }.compactMap { surveys[$0.id] }.filter(\.compared)
            planned = (live.reduce(0) { $0 + $1.toCopy }, live.reduce(0) { $0 + $1.bytesToCopy })
        }
        var ordered = job
        ordered.sources = job.sources.enumerated().sorted { (a: (offset: Int, element: Source), b: (offset: Int, element: Source)) in
            let x = surveys[a.element.id]?.bytes ?? -1, y = surveys[b.element.id]?.bytes ?? -1
            return x != y ? x < y : a.offset < b.offset
        }.map { $0.element }
        let live = job.sources.filter { !$0.skip }.compactMap { surveys[$0.id] }.filter(\.compared)
        runner(for: id).plannedSmall = live.reduce(0) { $0 + $1.smallToCopy }
        runner(for: id).plannedBig = live.reduce(0) { $0 + $1.bigBytesToCopy }
        runner(for: id).plan = Dictionary(uniqueKeysWithValues: job.sources.filter { !$0.skip }.compactMap { s in
            surveys[s.id].flatMap { $0.compared ? (s.id, (files: $0.toCopy, bytes: $0.bytesToCopy)) : nil } })
        runner(for: id).listings = job.keepDeleted ? job.sources.reduce(into: [:]) { out, s in
            if let l = listings[s.id], Date().timeIntervalSince(l.at) < 600, l.rules == JobStore.rules(job, s) { out[s.id] = (l.entries, l.unreadable) }
        } : [:]
        let handed = runner(for: id).listings
        runner(for: id).looks = Dictionary(uniqueKeysWithValues: job.sources.filter { !$0.skip }.compactMap { s in surveys[s.id].map { v in
            (s.id, (handed[s.id] == nil ? v.files : 0) + (v.compared && v.destinationExists ? max(0, v.files - v.toCopy) : 0)) } })
        runner(for: id).start(ordered, planned: planned) { [weak self] summary, state, past, total in
            guard let self else { return }
            defer {
                self.scheduleWalks()
                if let next = self.queued.first(where: { q in !self.jobs.contains { $0.id != q && self.runners[$0.id]?.running == true && $0.destination.map(Access.place) == self.jobs.first(where: { $0.id == q })?.destination.map(Access.place) } }) {
                    self.start(next)
                }
            }
            guard let i = self.jobs.firstIndex(where: { $0.id == id }) else { return }
            var j = self.jobs[i]
            j.lastResult = summary; j.lastState = state; j.lastPast = past ?? j.lastPast
            for (sid, r) in self.runner(for: id).folderRuns { if let s = j.sources.first(where: { $0.id == sid }) { self.ran(j, s, r.run, after: r.after) } }
            DevLog.write("folders from the run: \(self.runner(for: id).folderRuns.count) of \(j.sources.filter { !$0.skip }.count)")
            self.saveFolders()
            if !(state.hasSuffix("disconnected") || self.runner(for: id).allFailed) { j.lastRun = Date() }
            if let p = self.runner(for: id).prune {
                let keepDays = j.keepDays, makeRoom = j.makeRoom
                Task.detached {
                    let removed = Past.prune(p.root, keepDays: keepDays, minFree: makeRoom ? Past.guardSpace(p.root) : 0, protect: [p.stamp])
                    if !removed.isEmpty { DevLog.write("earlier versions removed: \(removed.joined(separator: ", "))") }
                }
            }
            if self.runner(for: id).finished != nil { j.lastBytes = total; j.lastGood = j.lastRun }
            self.update(j)
        }
    }

    func runner(for id: Job.ID) -> Runner {
        if let r = runners[id] { return r }
        let r = Runner()
        runners[id] = r
        return r
    }
    let file: URL

    init(preview: [Job]) {
        jobs = preview
        file = URL(fileURLWithPath: "/dev/null")
    }

    static var dataDirectory: URL {
        if let p = ProcessInfo.processInfo.environment["ARCHIVIST_DATA_DIR"] { return URL(fileURLWithPath: p) }
        #if DEBUG
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("_devdata/app")
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Archivist")
        #endif
    }

    init() {
        let dir = JobStore.dataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("jobs.json")
        foldersFile = dir.appendingPathComponent("folders.json")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: foldersFile), let saved = try? dec.decode([String: FolderState].self, from: data) {
            for (k, v) in saved { if let id = UUID(uuidString: k) { folders[id] = v } }
        }
        jobs = Self.read(file) ?? []
        let old = dir.appendingPathComponent("surveys.json")
        if folders.isEmpty, let data = try? Data(contentsOf: old), let saved = try? JSONDecoder().decode([String: Survey].self, from: data) {
            struct OldJob: Decodable {
                let id: UUID; let lastStart: Date?; let lastGood: Date?; let lastRun: Date?
                let lastSkipped: [String: [String]]?; let lastInUse: [String: [String]]?; let lastProblems: [String: [String]]?
            }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            let oldJobs = (try? Data(contentsOf: file)).flatMap { try? dec.decode([OldJob].self, from: $0) } ?? []
            for j in jobs {
                let o = oldJobs.first { $0.id == j.id }
                for s in j.sources {
                    guard let v = saved[s.id.uuidString] else { continue }
                    if let o, let start = o.lastStart, let end = o.lastGood ?? o.lastRun, v.compared {
                        let k = s.id.uuidString
                        ran(j, s, FolderRun(start: start, end: end, unreadable: o.lastSkipped?[k] ?? [], inUse: o.lastInUse?[k] ?? [],
                                            problems: o.lastProblems?[k] ?? []), after: v)
                    } else { walked(j, s, v) }
                }
            }
            let when = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            for k in folders.keys where folders[k]?.run == nil { folders[k]?.compared = when }
            saveFolders()
            try? FileManager.default.removeItem(at: old)
            DevLog.write("folders: \(folders.count) carried over from surveys.json")
        }
        var fixed = false
        for i in jobs.indices {
            if !jobs[i].lookChosen, let d = jobs[i].destination {
                let l = Contrast.look(for: d, pool: Job.icons)
                if (jobs[i].icon, jobs[i].color) != (l.icon, l.color) { jobs[i].icon = l.icon; jobs[i].color = l.color; fixed = true }
            }
            var previous: String?
            var taken = Set<String>()
            for k in jobs[i].sources.indices {
                let l = Contrast.look(for: jobs[i].sources[k].path, pool: Source.icons, notColor: previous, notIcons: taken)
                taken.insert(l.icon)
                if (jobs[i].sources[k].icon, jobs[i].sources[k].color) != (l.icon, l.color) {
                    jobs[i].sources[k].icon = l.icon; jobs[i].sources[k].color = l.color; fixed = true
                }
                previous = l.color
            }
        }
        if fixed { save() }
    }

    static func read(_ file: URL) -> [Job]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        struct Lenient: Decodable { let job: Job?; init(from d: Decoder) throws { job = try? Job(from: d) } }
        guard let all = try? dec.decode([Lenient].self, from: data) else {
            try? FileManager.default.removeItem(at: file.appendingPathExtension("bad"))
            try? FileManager.default.copyItem(at: file, to: file.appendingPathExtension("bad"))
            return nil
        }
        let jobs = all.compactMap(\.job)
        if jobs.count < all.count { try? data.write(to: file.appendingPathExtension("bad"), options: .atomic) }
        return jobs
    }

    func save() {
        guard file.path != "/dev/null" else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(jobs) { try? data.write(to: file, options: .atomic) }
        Task { @MainActor in self.watchFolders(); self.lookUpDrives() }
    }

    @discardableResult
    func add() -> Job {
        var job = Job(title: "New backup")
        job.icon = Contrast.pick(from: Job.icons, on: job.color, avoid: Set(jobs.map(\.icon)))
        jobs.append(job)
        save()
        return job
    }

    func update(_ job: Job) {
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job; save() }
    }

    func remove(_ id: Job.ID) {
        runners[id]?.stop()
        walks[id]?.task.cancel()
        walks[id] = nil; walkedKey[id] = nil; measuringJobs.remove(id); changed.remove(id)
        watchers[id]?.task.cancel(); watchers[id] = nil; queued.removeAll { $0 == id }
        for s in jobs.first(where: { $0.id == id })?.sources ?? [] { folders[s.id] = nil; counted[s.id] = nil }
        jobs.removeAll { $0.id == id }
        scheduleWalks()
        save()
    }
}

enum Volumes {
    struct Volume: Identifiable, Hashable {
        var id: String { path }
        let path: String
        let name: String
    }

    static func mounted() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            let name = (try? url.resourceValues(forKeys: Set(keys)).volumeLocalizedName) ?? url.lastPathComponent
            if url.path.hasPrefix("/System/Volumes") && url.path != "/System/Volumes/Data" { return nil }
            return Volume(path: url.path, name: name)
        }
    }

    static func copyablePath(_ path: String) -> String { path == "/" ? "/System/Volumes/Data" : path }

    static func name(of path: String) -> String {
        mounted().first { $0.path == path }?.name ?? (path as NSString).lastPathComponent
    }
}

@Observable
final class Runner {
    var running = false
    var stopping = false
    var currentSource: String?
    var currentSourceID: Source.ID?
    @ObservationIgnored var prune: (root: String, stamp: String)?
    @ObservationIgnored var allFailed = false

    @ObservationIgnored var listings: [Source.ID: (entries: [Entry], unreadable: [String])] = [:]
    @ObservationIgnored var folderRuns: [Source.ID: (run: FolderRun, after: Survey)] = [:]
    var doneSources: Set<Source.ID> = []
    var plannedFiles = 0
    var plannedSmall = 0
    var doneSmall = 0
    var plannedBig: Int64 = 0
    var doneBig: Int64 = 0
    var doneFiles = 0
    var plannedBytes: Int64 = 0
    var doneBytes: Int64 = 0
    @ObservationIgnored var plan: [Source.ID: (files: Int, bytes: Int64)] = [:]
    @ObservationIgnored var looks: [Source.ID: Int] = [:]
    @ObservationIgnored private var order: [Source.ID] = []
    var overall: (files: Int, filesTotal: Int, bytes: Int64, bytesTotal: Int64) {
        let f = doneFiles + progress.filesDone, b = doneBytes + progress.bytesDone + progress.inFlight
        let looked = progress.stage != .looking
        var tf = doneFiles + (looked ? progress.filesTotal : 0), tb = doneBytes + (looked ? progress.bytesTotal : 0)
        for id in order where !doneSources.contains(id) && !(looked && id == currentSourceID) {
            tf += plan[id]?.files ?? 0; tb += plan[id]?.bytes ?? 0
        }
        return (f, max(tf, f), b, max(tb, b))
    }
    var finishing: Bool {
        running && progress.stage == .finishing && order.allSatisfy { doneSources.contains($0) || $0 == currentSourceID }
    }
    var progress = ArchivistCore.Progress()
    var bytesPerSecond: Double = 0
    var lanes: Lanes?
    var source: Drive?
    var destination: Drive?
    var problems: [String] = []
    private var engine: Engine?
    private var lastSample = (Date(), Int64(0), 0)
    var filesPerSecond: Double = 0
    var pace: Double?
    @ObservationIgnored private var paceKey = ""
    @ObservationIgnored private var paceStart = Date()

    func start(_ job: Job, planned: (files: Int, bytes: Int64) = (0, 0), done: @escaping (_ summary: String, _ state: String, _ past: String?, _ total: Int64) -> Void) {
        guard !running else { return }
        running = true
        finished = nil
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Backup")
        stopping = false
        stopRequested = false
        progress = .init()
        debugLeft = nil
        started = Date()
        shownFraction = 0
        problems = []
        bytesPerSecond = 0
        filesPerSecond = 0
        pace = nil
        paceStart = Date()
        driveKey = job.destination.map { DriveMemories.key(for: $0) } ?? ""
        paceKey = "pace:" + driveKey
        memory = DriveMemories.load()[driveKey] ?? DriveMemory(name: job.destination.map { DriveMemories.name(for: $0) } ?? "")
        perFile = memory.secondsPerSmallFile.flatMap { f in memory.secondsPerMB.map { min(max(f / $0 * 1e6, 4_000), 1_000_000) } } ?? 64_000
        perLook = perFile * min(max(memory.lookingPerFile.flatMap { l in memory.secondsPerSmallFile.map { l / $0 } } ?? DriveMemory.lookShare, 0.02), 5)
        let lookTotal = job.sources.filter { !$0.skip }.reduce(0) { $0 + (looks[$1.id] ?? 0) }
        phase = (0, 0, 0, 0); phaseTick = nil
        let plannedWork = Double(planned.bytes) + Double(planned.files) * perFile + Double(lookTotal) * perLook
        let pastSeconds = memory.runs.isEmpty ? 0 : memory.estimate(smallFiles: plannedSmall, bigMB: Double(plannedBig) / 1e6, lookedFiles: lookTotal, defaults: (1.0 / 40, 1.0 / 20))
        seedSpeed = plannedWork > 0 && pastSeconds > 0 ? plannedWork / pastSeconds : nil
        let runs = job.sources.filter { !$0.skip }.compactMap { s in job.target(for: s).map { (s, $0) } }
        order = runs.map(\.0.id)
        DevLog.write("backup start: \(job.title) -> \(job.destination ?? "?"), \(runs.count) sources, planned \(planned.files) files \(DevLog.mb(planned.bytes))")
        let backupStart = Date()
        let stamp: String = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmmss"; return f.string(from: Date()) }()
        plannedFiles = planned.files
        plannedBytes = planned.bytes
        doneFiles = 0
        doneSources = []
        currentSourceID = nil
        doneBytes = 0
        doneSmall = 0
        doneBig = 0
        Thread.detachNewThread { [self] in
            if let d = job.destination, let root = job.pastRoot {
                for old in Names.legacyPasts where !FileManager.default.fileExists(atPath: root) && !job.sources.contains(where: { job.folderName(for: $0) == old }) {
                    let legacy = d + "/" + old
                    if FileManager.default.fileExists(atPath: legacy) { _ = Engine.moveExclusive(legacy, root) }
                }
            }
            var copied = 0, unchanged = 0, retired = 0, lookedFiles = 0
            var bytes: Int64 = 0, total: Int64 = 0
            var past: String?
            var problems: [String] = []
            var folderResults: [Source.ID: (run: FolderRun, after: Survey)] = [:]
            var inUse = 0
            var stopped = false, failed = false, sourceGone = false
            func unplugged() -> Bool { job.destination.map { !FileManager.default.fileExists(atPath: $0) } ?? false }
            for (i, (source, dst)) in runs.enumerated() where !stopped && !self.stopRequested && !unplugged() {
                let src = source.readPath
                var opts = Options()
                opts.excluded = job.excluded(in: source)
                opts.patterns = source.namesLeftOut
                opts.destinationKind = job.destinationKind
                opts.threads = job.threads
                opts.finalFlush = i == runs.count - 1
                opts.keepDeleted = job.keepDeleted
                opts.keepChanged = job.keepChanged
                opts.pastRoot = job.pastRoot
                opts.pastSubfolder = job.folderName(for: source)
                opts.stamp = stamp
                if let l = listings[source.id] { opts.sourceListing = l; DevLog.write("source \(source.name): the window's listing, \(l.entries.count) entries") }
                DispatchQueue.main.async { self.currentSource = source.name; self.currentSourceID = source.id }
                let engine = Engine(source: src, destination: dst, options: opts)
                let srcDrive = try? Drive.of(path: src)
                let dstDrive = try? Drive.of(path: FileManager.default.fileExists(atPath: dst) ? dst : (dst as NSString).deletingLastPathComponent)
                DispatchQueue.main.async {
                    self.engine = engine
                    if self.stopRequested { engine.stop() }
                    self.source = srcDrive
                    self.destination = dstDrive
                    if let s = self.source, let d = self.destination { self.lanes = Lanes.choose(source: s.kind, destination: d.kind) }
                    self.lastSample = (Date(), self.overall.bytes, self.overall.files)
                    self.bytesPerSecond = 0; self.filesPerSecond = 0; self.pace = nil; self.paceStart = Date()
                }
                engine.onProgress = { p in DispatchQueue.main.async { self.tick(p); if p.stage == .copying { Access.shared.answered([src, dst]) } } }
                do {
                    DevLog.write("source start: \(source.name) (\(src)) -> \(dst)")
                    let sourceStart = Date()
                    let r = try engine.run()
                    let mbs = r.seconds > 0 ? Double(r.bytes) / r.seconds / 1e6 : 0
                    DevLog.write(String(format: "source done: %@ [%@ %@ -> %@ %@, lanes %d/%d%@] copied %d (%@), unchanged %d, retired %d, %.1f s, %.1f MB/s, %.0f files/s, problems %d%@",
                        source.name, r.source.kind.rawValue, r.source.fileSystem, r.destination.kind.rawValue, r.destination.fileSystem,
                        r.lanes.small, r.lanes.big, r.lanes.diskOrder ? " disk-order" : "", r.copied, DevLog.mb(r.bytes), r.unchanged, r.retired,
                        r.seconds, mbs, r.seconds > 0 ? Double(r.copied) / r.seconds : 0, r.problems.count, r.stopped ? " STOPPED" : ""))
                    for p in r.problems.prefix(20) { DevLog.write("  problem: \(p)") }
                    DispatchQueue.main.async {
                        self.doneSources.insert(source.id)
                        self.doneFiles += self.progress.filesTotal
                        self.doneBytes += self.progress.bytesTotal
                        self.doneSmall += self.progress.smallTotal
                        self.doneBig += self.progress.bigBytesTotal
                        self.progress = .init()
                        self.lastSample = (Date(), self.overall.bytes, self.overall.files)
                    }
                    copied += r.copied; unchanged += r.unchanged; retired += r.retired; bytes += r.bytes
                    total += r.sourceBytes
                    lookedFiles += r.destinationFiles + (opts.sourceListing == nil ? r.sourceFiles : 0)
                    past = job.pastRoot ?? past
                    problems += r.problems
                    if r.sourceGone { sourceGone = true; DevLog.write("source disconnected: \(source.name)") }
                    if !r.stopped && !r.sourceGone {
                        var v = Survey()
                        v.files = r.sourceFiles; v.bytes = r.sourceBytes
                        v.toCopy = r.leftover.count; v.bytesToCopy = r.leftoverBytes
                        v.smallToCopy = r.leftover.count; v.destinationExists = true; v.compared = true
                        if r.leftover.count <= Survey.pendingLimit { v.pending = r.leftover }
                        let run = FolderRun(start: sourceStart, end: Date(), unreadable: Array(r.failed.prefix(200)),
                                            inUse: Array(r.inUse.prefix(200)), problems: Array(r.problems.prefix(200)))
                        folderResults[source.id] = (run, v)
                    }
                    inUse += r.inUse.count
                    stopped = r.stopped
                } catch {
                    DispatchQueue.main.async { self.doneSources.insert(source.id); self.progress = .init() }
                    failed = true
                    problems.append("Folder \(source.name) not copied: \(error)")
                    DevLog.write("source failed: \(source.name): \(error)")
                }
            }
            let gone = unplugged()
            if gone {
                DevLog.write("destination disconnected: \(problems.count) problems after it went are left out")
                problems = ["The destination was disconnected partway. Start again when it is back."]
            }
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            var parts: [String] = []
            if gone { parts.append("Destination disconnected") }
            else if sourceGone { parts.append("Source disconnected") }
            else if stopped || self.stopRequested { parts.append("Stopped") }
            if copied > 0 || retired > 0 { parts.append("\(copied) copied (\(size)), \(unchanged) already there") }
            else if problems.isEmpty { parts.append("Nothing had changed") }
            else { parts.append("Nothing copied") }
            if retired > 0 { parts.append("\(retired) earlier versions kept") }
            if !problems.isEmpty && !gone && !sourceGone { parts.append("\(problems.count) not copied") }
            if inUse > 0 && !gone && !sourceGone { parts.append("\(inUse) in use, copied next time") }
            let summary = parts.joined(separator: ", ")
            DevLog.write(String(format: "backup end: %@ — %@ in %.1f s", job.title, summary, Date().timeIntervalSince(backupStart)))
            let pruneNow = job.pastRoot.flatMap { root in !stopped && !self.stopRequested && !gone ? (root: root, stamp: stamp) : nil }
            let everyFailed = failed && copied == 0 && unchanged == 0
            DispatchQueue.main.async {
                if !(stopped || self.stopRequested || gone || failed), !self.driveKey.isEmpty {
                    self.memory.add(.init(smallFiles: self.doneSmall, bigMB: Double(self.doneBig) / 1e6,
                                          looking: self.phase.looking, small: self.phase.small, big: self.phase.big, finishing: self.phase.finishing,
                                          lookedFiles: lookedFiles))
                    DriveMemories.save(self.memory, for: self.driveKey)
                    DevLog.write(String(format: "drive memory %@: looking %.0f s (%d files), small %.0f s (%d files), big %.0f s (%.0f MB), finishing %.0f s",
                                        self.memory.name, self.phase.looking, lookedFiles, self.phase.small, self.doneSmall, self.phase.big,
                                        Double(self.doneBig) / 1e6, self.phase.finishing))
                }
                ProcessInfo.processInfo.endActivity(awake)
                self.prune = pruneNow
                self.folderRuns = folderResults
                self.allFailed = everyFailed
                self.problems = problems
                self.finished = stopped || self.stopRequested || gone || failed ? nil : self.started
                self.running = false
                self.stopping = false
                self.engine = nil
                let state = gone ? "Destination disconnected"
                    : sourceGone ? "Source disconnected"
                    : stopped || self.stopRequested ? "Stopped partway"
                    : problems.isEmpty ? "Backed up"
                    : problems.count == 1 ? "Backed up, 1 file skipped" : "Backed up, \(problems.count) files skipped"
                done(summary, state, past, total)
            }
        }
    }

    func stop() {
        guard running, !stopping else { return }
        stopping = true
        stopRequested = true
        engine?.stop()
        DevLog.write("stop pressed")
    }
    @ObservationIgnored private var stopRequested = false

    @ObservationIgnored private var driveKey = ""
    @ObservationIgnored private var memory = DriveMemory(name: "")
    @ObservationIgnored private var phase = (looking: 0.0, small: 0.0, big: 0.0, finishing: 0.0)
    @ObservationIgnored private var phaseTick: (date: Date, small: Int, big: Int64)?
    @ObservationIgnored private var lastLog = Date.distantPast

    private var started = Date()
    var finished: Date?

    @ObservationIgnored private var debugLeft: TimeInterval?
    func debugAnchor(_ seconds: TimeInterval) { debugLeft = seconds; started = Date().addingTimeInterval(-160) }
    @ObservationIgnored private var seedSpeed: Double?

    func remaining(at now: Date) -> TimeInterval? {
        if let debugLeft { return debugLeft }
        let w = workDoneAndTotal
        guard w.total > 0 else { return nil }
        let e = now.timeIntervalSince(started), prior = seedSpeed == nil ? 0.0 : 30.0
        guard seedSpeed != nil || (e >= 8 && w.done > 0) else { return nil }
        let speed = (w.done + (seedSpeed ?? 0) * prior) / (e + prior)
        return speed > 0 ? max(0, w.total - w.done) / speed : nil
    }

    @ObservationIgnored private var shownFraction = 0.0
    func steadyFraction(at now: Date) -> Double {
        if finishing { shownFraction = 1; return 1 }
        let f = max(shownFraction, fraction(at: now))
        shownFraction = f
        return f
    }

    func fraction(at now: Date) -> Double {
        let w = workDoneAndTotal
        return w.total > 0 ? min(1, w.done / w.total) : 0
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(max(s, 1)) s" }
        if s < 3600 { return String(format: "%d:%02d", s / 60, s % 60) }
        return String(format: "%d h %02d min", s / 3600, (s % 3600) / 60)
    }
    var elapsed: TimeInterval { Date().timeIntervalSince(started) }

    @ObservationIgnored private(set) var perFile: Double = 64_000
    @ObservationIgnored private(set) var perLook: Double = 64_000 * DriveMemory.lookShare
    func work(files: Int, bytes: Int64) -> Double { Double(bytes) + Double(files) * perFile }
    var lookDoneAndTotal: (done: Int, total: Int) {
        var done = 0, total = 0
        for id in order {
            let n = looks[id] ?? 0
            total += n
            if doneSources.contains(id) { done += n }
            else if id == currentSourceID { done += progress.stage == .looking ? min(progress.looked + progress.lookedDestination, n) : n }
        }
        return (done, total)
    }
    var workDoneAndTotal: (done: Double, total: Double) {
        let o = overall, l = lookDoneAndTotal
        return (work(files: o.files, bytes: o.bytes) + Double(l.done) * perLook,
                work(files: o.filesTotal, bytes: o.bytesTotal) + Double(l.total) * perLook)
    }
    var sourceFraction: Double {
        let p = progress, id = currentSourceID
        let look = Double(id.flatMap { looks[$0] } ?? 0) * perLook
        let lookDone = p.stage == .looking ? min(Double(p.looked + p.lookedDestination) * perLook, look) : look
        let copy = p.stage == .looking ? id.flatMap { plan[$0] }.map { work(files: $0.files, bytes: $0.bytes) } ?? 0 : work(files: p.filesTotal, bytes: p.bytesTotal)
        let total = look + copy
        return total > 0 ? min(1, (lookDone + work(files: p.filesDone, bytes: p.bytesDone + p.inFlight)) / total) : 0
    }

    private func tick(_ p: ArchivistCore.Progress) {
        progress = p
        let now = Date(), small = doneSmall + p.smallDone, big = doneBig + p.bigBytesDone + p.inFlight
        if let t = phaseTick {
            let dt = now.timeIntervalSince(t.date)
            if p.stage == .looking || dt > 3 { phase.looking += dt }
            else if p.stage == .finishing { phase.finishing += dt }
            else if small > t.small && big == t.big { phase.small += dt }
            else if big > t.big && small == t.small { phase.big += dt }
            else { phase.small += dt / 2; phase.big += dt / 2 }
        }
        phaseTick = (now, small, big)
        if Date().timeIntervalSince(lastLog) >= 5 {
            lastLog = Date()
            let o = overall
            DevLog.write(String(format: "progress: %@ %d/%d files, %@ of %@, %.1f MB/s, left %@", currentSource ?? "?", o.files, o.filesTotal,
                                DevLog.mb(o.bytes), DevLog.mb(o.bytesTotal), bytesPerSecond / 1e6, remaining(at: Date()).map { String(format: "%.0f s", $0) } ?? "?"))
        }
        let b = overall.bytes
        let dt = Date().timeIntervalSince(lastSample.0)
        let f = overall.files
        if dt >= 0.5 {
            let bNow = Double(b - lastSample.1) / dt, fNow = Double(f - lastSample.2) / dt
            bytesPerSecond = bytesPerSecond == 0 ? bNow : bytesPerSecond * 0.85 + bNow * 0.15
            filesPerSecond = filesPerSecond == 0 ? fNow : filesPerSecond * 0.85 + fNow * 0.15
            lastSample = (Date(), b, f)
            let d = UserDefaults.standard
            let bestF = max(d.double(forKey: paceKey + ".f"), filesPerSecond), bestB = max(d.double(forKey: paceKey + ".b"), bytesPerSecond)
            if Date().timeIntervalSince(paceStart) > 15 {
                d.set(bestF, forKey: paceKey + ".f"); d.set(bestB, forKey: paceKey + ".b")
                pace = min(1, max(bestF > 0 ? filesPerSecond / bestF : 0, bestB > 0 ? bytesPerSecond / bestB : 0))
            }
        }
    }
}

extension Double { var nonZero: Double? { self > 0 ? self : nil } }

enum DriveMemories {
    static var file: URL { JobStore.dataDirectory.appendingPathComponent("drives.json") }

    static func key(for path: String) -> String {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" { url.deleteLastPathComponent() }
        let v = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])
        return v?.volumeUUIDString ?? v?.volumeName ?? ""
    }

    static func name(for path: String) -> String {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? url.lastPathComponent
    }

    static func load() -> [String: DriveMemory] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file)).flatMap { try? dec.decode([String: DriveMemory].self, from: $0) } ?? [:]
    }

    static func forget(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        var all = load()
        all[key(for: path)] = nil
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(all) { try? d.write(to: file, options: .atomic) }
        let pace = "pace:" + key(for: path)
        UserDefaults.standard.removeObject(forKey: pace + ".f"); UserDefaults.standard.removeObject(forKey: pace + ".b")
    }

    static func save(_ m: DriveMemory, for key: String) {
        var all = load()
        all[key] = m
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? enc.encode(all) { try? d.write(to: file, options: .atomic) }
    }
}
