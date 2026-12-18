#if os(macOS)
import Foundation
import UsageKit

public struct StatusLineThrottle: Sendable {
    public static var defaultStateFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/ammo-companion/statusline-state.json")
    }

    public let stateFile: URL
    private let minInterval: TimeInterval

    public init(stateFile: URL = Self.defaultStateFile,
                minInterval: TimeInterval = 60) {
        self.stateFile = stateFile
        self.minInterval = minInterval
    }

    /// The last successfully published envelope doubles as the baseline. Compare
    /// timestamps at the same whole-second resolution as UsageCacheCodec.
    public func shouldPublish(_ next: SyncedSnapshotEnvelope) -> Bool {
        guard let data = try? Data(contentsOf: stateFile),
              let last = try? SyncedSnapshotEnvelope.decode(from: data),
              last.provider == next.provider, last.accountDigest == next.accountDigest,
              last.source == next.source,
              last.snapshot.plan == next.snapshot.plan,
              last.snapshot.windows.count == next.snapshot.windows.count,
              next.exportedAt >= last.exportedAt,
              next.exportedAt.timeIntervalSince(last.exportedAt) < minInterval
        else { return true }

        for (old, new) in zip(last.snapshot.windows, next.snapshot.windows) {
            if old.id != new.id || abs(old.usedPercent - new.usedPercent) >= 0.5
                || old.isBlockedByParentWindow != new.isBlockedByParentWindow
                || old.resetsAt != new.resetsAt.map({ Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }) {
                return true
            }
        }
        return false
    }

    public func publishIfNeeded(_ envelope: SyncedSnapshotEnvelope, to publisher: any TelemetryPublisher) async throws {
        guard shouldPublish(envelope) else { return }
        try await publisher.publish(envelope)
        try await LocalFileSnapshotPublisher(url: stateFile).publish(envelope)
    }
}
#endif
