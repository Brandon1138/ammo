#if os(macOS)
import Foundation
import UsageKit

/// Persists only the last-seen prehashed Antigravity `accountDigest` so `refresh`
/// (`cliUsage`) shares the same CloudKit record ID as `statusline` (D4).
public struct AccountDigestStore: Sendable {
    public static var defaultURL: URL {
        defaultURL(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    public static func defaultURL(home: URL) -> URL {
        home.appendingPathComponent(".cache/ammo-companion/account-digest.json")
    }

    private struct StoredDigest: Codable {
        let accountDigest: String
    }

    public let url: URL

    public init(url: URL = Self.defaultURL) {
        self.url = url
    }

    public func load() -> String? {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let data = try? Data(contentsOf: url),
              let stored = try? UsageCacheCodec.decode(StoredDigest.self, from: data),
              AccountIdentity.prehashed(provider: .antigravity, digest: stored.accountDigest) != nil
        else { return nil }
        return stored.accountDigest
    }

    public func save(_ digest: String) throws {
        guard AccountIdentity.prehashed(provider: .antigravity, digest: digest) != nil else {
            throw UsageError.malformedResponse("Invalid account digest")
        }
        let data = try UsageCacheCodec.encode(StoredDigest(accountDigest: digest))
        try PrivateFileWriter.write(data, to: url)
    }
}
#endif
