import Foundation

public struct UpdateInfo: Sendable, Codable, Equatable, Identifiable {
    public let version: String
    public let notes: String?
    public let file: String?
    public let history: [UpdateNote]?
    public let sha256: String?
    public let signature: String?
    public var id: String { version }
    public init(version: String, notes: String? = nil, file: String? = nil, history: [UpdateNote]? = nil,
                sha256: String? = nil, signature: String? = nil) {
        self.version = version; self.notes = notes; self.file = file; self.history = history
        self.sha256 = sha256; self.signature = signature
    }

    public func changes(since current: String) -> [UpdateNote] {
        let newer = (history ?? []).filter { UpdateChecker.isNewer($0.version, than: current) }
        if !newer.isEmpty { return newer }
        return [UpdateNote(version: version, notes: notes ?? "")]
    }
}

public struct UpdateNote: Sendable, Codable, Equatable, Identifiable {
    public let version: String
    public let notes: String
    public var id: String { version }
    public init(version: String, notes: String) { self.version = version; self.notes = notes }
}

public enum UpdateChecker {
    public enum Status: Sendable, Equatable {
        case available(UpdateInfo)
        case upToDate(current: String, published: String?)
        case unreadableFeed(path: String)
        case offline(why: String)

        public var update: UpdateInfo? {
            if case .available(let info) = self { return info }
            return nil
        }

        public var isFailure: Bool {
            switch self {
            case .available, .upToDate: return false
            default: return true
            }
        }
    }

    public static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
