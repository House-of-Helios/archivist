import CryptoKit
import Foundation

public struct ReleaseFeed: Sendable {
    public static let repo = "House-of-Helios/archivist"
    public static let publicKeyBase64 = "+g72pyPdYReL4lryg75P3FLCSPXuy5cYI85XQ70Doso="

    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 600
        return URLSession(configuration: c)
    }()

    public static let feedLimit = 256 << 10
    public static let zipLimit = 200 << 20

    public var feedURL: URL
    public var downloadBase: URL
    public var publicKey: Curve25519.Signing.PublicKey
    public var session: URLSession

    public init(feedURL: URL = URL(string: "https://github.com/\(repo)/releases/latest/download/appcast.json")!,
                downloadBase: URL = URL(string: "https://github.com/\(repo)/releases/download")!,
                publicKey: Curve25519.Signing.PublicKey = try! .init(rawRepresentation: Data(base64Encoded: publicKeyBase64)!),
                session: URLSession = ReleaseFeed.session) {
        self.feedURL = feedURL; self.downloadBase = downloadBase
        self.publicKey = publicKey; self.session = session
    }

    public func check(current: String) async -> UpdateChecker.Status {
        guard let (data, response) = try? await session.data(from: feedURL) else {
            return .offline(why: "Couldn't reach GitHub (\(Self.repo)).")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            return .offline(why: http.statusCode == 404
                ? "GitHub has no published release of \(Self.repo) yet (or the repository is private)."
                : "GitHub answered \(http.statusCode) for the update feed.")
        }
        guard data.count <= Self.feedLimit, let info = try? JSONDecoder().decode(UpdateInfo.self, from: data) else {
            return .unreadableFeed(path: feedURL.absoluteString)
        }
        return UpdateChecker.isNewer(info.version, than: current)
            ? .available(info) : .upToDate(current: current, published: info.version)
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unsigned, download(String), fingerprint, signature, unpack
        public var description: String {
            switch self {
            case .unsigned: return "The update carries no signature, so it wasn't installed."
            case .download(let why): return "Couldn't download the update: \(why)"
            case .fingerprint: return "The download didn't match its fingerprint, so it wasn't installed."
            case .signature: return "The update's signature didn't check out, so it wasn't installed."
            case .unpack: return "Couldn't unpack the update."
            }
        }
    }

    public func verifies(version: String, sha256: String, signature: String) -> Bool {
        guard let sig = Data(base64Encoded: signature),
              version.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil,
              sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return false }
        return publicKey.isValidSignature(sig, for: Data("archivist-update-v1\n\(version)\n\(sha256.lowercased())".utf8))
    }

    public func fetch(_ u: UpdateInfo, into workDir: URL) async throws -> URL {
        guard let sha = u.sha256?.lowercased(), let sig = u.signature else { throw Failure.unsigned }
        guard verifies(version: u.version, sha256: sha, signature: sig) else { throw Failure.signature }
        let name = "Archivist.zip"

        let fm = FileManager.default
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = downloadBase.appendingPathComponent("v\(u.version)").appendingPathComponent(name)
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw Failure.download("HTTP \(http.statusCode)") }
            if response.expectedContentLength > Int64(Self.zipLimit) { throw Failure.download("the file is too big") }
            data.reserveCapacity(max(0, Int(response.expectedContentLength)))
            for try await b in bytes {
                data.append(b)
                if data.count > Self.zipLimit { throw Failure.download("the file is too big") }
            }
        } catch let f as Failure { throw f } catch { throw Failure.download(error.localizedDescription) }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha else { throw Failure.fingerprint }
        let zip = workDir.appendingPathComponent(name)
        try data.write(to: zip)

        let out = workDir.appendingPathComponent("unpacked", isDirectory: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, out.path]
        try p.run(); p.waitUntilExit()
        try? fm.removeItem(at: zip)
        guard p.terminationStatus == 0 else { throw Failure.unpack }
        return out
    }
}
