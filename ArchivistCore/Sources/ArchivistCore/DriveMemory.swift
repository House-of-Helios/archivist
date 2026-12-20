import Foundation

public struct DriveMemory: Codable, Sendable, Equatable {
    public struct Run: Codable, Sendable, Equatable {
        public var date: Date
        public var smallFiles: Int
        public var bigMB: Double
        public var looking: Double
        public var small: Double
        public var big: Double
        public var finishing: Double
        public var lookedFiles: Int?
        public init(date: Date = Date(), smallFiles: Int, bigMB: Double, looking: Double, small: Double, big: Double, finishing: Double, lookedFiles: Int? = nil) {
            self.date = date; self.smallFiles = smallFiles; self.bigMB = bigMB
            self.looking = looking; self.small = small; self.big = big; self.finishing = finishing; self.lookedFiles = lookedFiles
        }
    }

    public static let limit = 20
    public var name: String
    public var runs: [Run] = []

    public init(name: String) { self.name = name }

    public mutating func add(_ run: Run) {
        runs.append(run)
        if runs.count > Self.limit { runs.removeFirst(runs.count - Self.limit) }
    }

    private func weighted(_ value: (Run) -> Double?) -> Double? {
        var sum = 0.0, weight = 0.0, w = 1.0
        for r in runs.reversed() {
            if let v = value(r), v.isFinite, v > 0 { sum += v * w; weight += w }
            w *= 0.5
        }
        return weight > 0 ? sum / weight : nil
    }

    public var secondsPerSmallFile: Double? { weighted { $0.smallFiles >= 200 ? $0.small / Double($0.smallFiles) : nil } }
    public var secondsPerMB: Double? { weighted { $0.bigMB >= 100 ? $0.big / $0.bigMB : nil } }
    public var lookingPerFile: Double? { weighted { r in r.lookedFiles.flatMap { $0 >= 200 ? r.looking / Double($0) : nil } } }
    public static let lookShare = 0.35
    public var finishingPerFile: Double? { weighted { r in let n = r.smallFiles + max(1, Int(r.bigMB / 50)); return n >= 200 ? r.finishing / Double(n) : nil } }

    public func estimate(smallFiles: Int, bigMB: Double, lookedFiles: Int? = nil, defaults: (small: Double, mb: Double)) -> Double {
        let n = Double(smallFiles + max(1, Int(bigMB / 50)))
        return Double(smallFiles) * (secondsPerSmallFile ?? defaults.small)
             + bigMB * (secondsPerMB ?? defaults.mb)
             + Double(lookedFiles ?? 0) * (lookingPerFile ?? (secondsPerSmallFile ?? defaults.small) * Self.lookShare)
             + n * (finishingPerFile ?? 0)
    }
}
