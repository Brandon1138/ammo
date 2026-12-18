import Foundation
import UsageKit

/// Everything in Shared/ is compiled into both the app and the widget extension.
/// Both processes may refresh usage, so mutations are coordinated with a file
/// lock and committed atomically.

enum AppGroup {
    static let id = "group.com.brandon.ammo"

    static var containerURL: URL {
        guard let url = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: id) else {
            // Previews can lack the entitlement, so keep the non-crashing
            // fallback while making the failure visible on a real device.
            AmmoLog.sharedStore.fault("App Group container unavailable; falling back to temporary storage")
            return FileManager.default.temporaryDirectory
        }
        return url
    }
}

/// One configured account. Tokens live in the Keychain, never in this struct.
struct StoredAccount: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var provider: ProviderID
    var label: String
    /// Tokens were pasted from a desktop CLI rather than issued to this device.
    /// Refreshing could rotate the CLI's refresh token and log it out, so
    /// refresh is forbidden for imported accounts.
    var tokensImported: Bool
    /// Natural key for the provider-side account behind this entry.
    ///
    /// `nil` for entries added before natural keys existed and for providers
    /// that expose no usable subject. It is only ever read to recognize a later
    /// sign-in as *this* account; `id` remains the sole identity every other
    /// store keys on.
    var identity: AccountIdentity?

    init(id: UUID = UUID(), provider: ProviderID, label: String,
         tokensImported: Bool = false, identity: AccountIdentity? = nil) {
        self.id = id
        self.provider = provider
        self.label = label
        self.tokensImported = tokensImported
        self.identity = identity
    }
}

/// An account plus its latest fetch outcome — the unit the widget renders.
struct AccountState: Codable, Identifiable, Sendable {
    var account: StoredAccount
    var snapshot: UsageSnapshot?
    /// Legacy raw descriptions, plus sanitized `malformedResponse` shape crumbs
    /// (plan key paths / truncated body) recorded alongside `lastFailure`.
    /// The UI still classifies from `lastFailure`; this string is export/debug.
    var lastError: String?
    var lastFailure: UsageFailureKind?
    var updatedAt: Date?

    var id: UUID { account.id }

    var activeFailure: UsageFailureKind? {
        if let lastFailure { return lastFailure }
        return lastError.map(UsageFailureClassifier.classifyLegacyDescription)
    }
}

/// Cache payload and diagnostic revision observed during one locked read.
struct SharedStoreSnapshot: Sendable {
    let states: [AccountState]
    let revision: SharedStoreRevision?
}

/// Raw disk pair used by the production decoder and focused lock tests.
struct SharedStoreDiskSnapshot: Sendable {
    let data: Data
    let revision: SharedStoreRevision?
}

enum SharedStore {
    static var fileURL: URL {
        AppGroup.containerURL.appendingPathComponent("usage-states.json")
    }

    private static var lock: SharedFileLock {
        SharedFileLock(url: AppGroup.containerURL.appendingPathComponent("usage-states.lock"))
    }

    static func load() -> [AccountState] {
        loadSnapshot().states
    }

    /// Account IDs trusted for security-sensitive export decisions.
    ///
    /// Widgets may render an atomic cache snapshot when tombstones are
    /// temporarily unreadable, but an export must never make that fail-open
    /// tradeoff. A nil result means the caller must not release any payload.
    static func loadAuthoritativeAccountIDs() -> Set<UUID>? {
        guard !DemoModeStore.isEnabled else { return [] }
        removeLegacyCodexBillingCache()
        do {
            let diskSnapshot = try readCacheSnapshot(
                fileURL: fileURL,
                revisionURL: SharedStoreRevisionStore.fileURL,
                lock: lock)
            let decoded = sanitize(
                try UsageCacheCodec.decode([AccountState].self, from: diskSnapshot.data))
            let deletedIDs = AccountDeletionStore.deletedIDs()
                ?? AccountDeletionStore.deletedIDs(timeout: 1)
            return authoritativeAccountIDs(decoded, deletedIDs: deletedIDs)
        } catch {
            AmmoLog.sharedStore.error(
                "Unable to establish authoritative live accounts for export: \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    static func authoritativeAccountIDs(
        _ states: [AccountState],
        deletedIDs: Set<UUID>?
    ) -> Set<UUID>? {
        guard let deletedIDs else {
            AmmoLog.sharedStore.error(
                "Refusing account export because tombstones are unavailable")
            return nil
        }
        return Set(states.lazy.filter { !deletedIDs.contains($0.id) }.map(\.id))
    }

    /// Reads cache bytes and their revision while holding the writer's lock.
    /// The decoded states may outlive the lock, but both source files always
    /// come from the same committed write.
    static func loadSnapshot() -> SharedStoreSnapshot {
        // Remove after the next App Store build.
        removeLegacyCodexSparkMarker()
        if DemoModeStore.isEnabled {
            return SharedStoreSnapshot(states: DemoData.states(), revision: nil)
        }
        removeLegacyCodexBillingCache()
        let startedAt = Date()
        do {
            let diskSnapshot = try readCacheSnapshot(
                fileURL: fileURL,
                revisionURL: SharedStoreRevisionStore.fileURL,
                lock: lock)
            let decoded = sanitize(
                try UsageCacheCodec.decode([AccountState].self, from: diskSnapshot.data))
            let states = removingDeleted(decoded)
            AmmoLog.sharedStore.info(
                """
                Loaded \(states.count, privacy: .public) account states \
                (\(diskSnapshot.data.count, privacy: .public) bytes, \
                \(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) ms, \
                \(diskSnapshot.revision?.logDescription ?? "rev=unknown", privacy: .public))
                """)
            return SharedStoreSnapshot(states: states, revision: diskSnapshot.revision)
        } catch CocoaError.fileReadNoSuchFile {
            AmmoLog.sharedStore.notice("No shared usage cache exists yet")
            return SharedStoreSnapshot(states: [], revision: nil)
        } catch {
            AmmoLog.sharedStore.error("Unable to load shared usage cache: \(String(describing: error), privacy: .private)")
            return SharedStoreSnapshot(states: [], revision: nil)
        }
    }

    private static func removeLegacyCodexSparkMarker() {
        let marker = AppGroup.containerURL.appendingPathComponent("codex-spark-metering-enabled")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        do {
            try FileManager.default.removeItem(at: marker)
        } catch {
            AmmoLog.sharedStore.error("Unable to remove retired Codex Spark marker: \(String(describing: error), privacy: .private)")
        }
    }

    static func readCacheSnapshot(
        fileURL: URL,
        revisionURL: URL,
        lock: SharedFileLock
    ) throws -> SharedStoreDiskSnapshot {
        do {
            return try lock.withLock {
                SharedStoreDiskSnapshot(
                    data: try Data(contentsOf: fileURL),
                    revision: SharedStoreRevisionStore.load(from: revisionURL))
            }
        } catch let lockError as SharedFileLock.LockError {
            // The cache file itself is atomically replaced, so contention must
            // not blank otherwise usable states. It does mean a writer can be
            // between replacing the cache and publishing the matching revision,
            // though, and two equal lock-free revision reads cannot detect that
            // gap. Preserve the bytes but make no diagnostic revision claim.
            AmmoLog.sharedStore.notice(
                "Cache lock unavailable (\(String(describing: lockError), privacy: .public)); rendering atomic cache with unknown revision")
            return SharedStoreDiskSnapshot(
                data: try Data(contentsOf: fileURL),
                revision: nil)
        }
    }

    /// Drops tombstoned accounts from a decoded cache.
    ///
    /// When the current tombstone set cannot be read, previously observed
    /// tombstones still filter the cache. Unknown IDs remain visible, preserving
    /// live cached accounts instead of blanking every widget during contention.
    /// Writers keep failing closed via `AccountDeletionStore.isDeleted`, so
    /// nothing is re-persisted for an account whose status is unknown.
    static func removingDeleted(
        _ states: [AccountState],
        deletedIDs: Set<UUID>? = AccountDeletionStore.deletedIDs()
            ?? AccountDeletionStore.deletedIDs(timeout: 1),
        knownDeletedIDs: Set<UUID> = AccountDeletionStore.lastKnownDeletedIDs
    ) -> [AccountState] {
        let effectiveDeletedIDs = knownDeletedIDs.union(deletedIDs ?? [])
        if deletedIDs == nil {
            AmmoLog.sharedStore.notice(
                "Tombstones unreadable; filtering \(effectiveDeletedIDs.count, privacy: .public) known deleted accounts")
        }
        return states.filter { !effectiveDeletedIDs.contains($0.id) }
    }

    static func insert(_ state: AccountState) throws {
        guard !AccountDeletionStore.isDeleted(state.id) else { throw CancellationError() }
        let revision = try mutate { states in
            guard !AccountDeletionStore.isDeleted(state.id) else { return }
            states.append(state)
        }
        WidgetInvalidator.shared.invalidate(reason: .accountAdded, revision: revision)
    }

    static func remove(id: UUID) throws {
        let revision = try mutate { states in
            states.removeAll { $0.account.id == id }
        }
        defer { WidgetInvalidator.shared.invalidate(reason: .accountRemoved, revision: revision) }
        do {
            try RawUsagePayloadStore.remove(accountID: id)
        } catch {
            AmmoLog.sharedStore.error("Unable to remove raw usage payloads: \(String(describing: error), privacy: .private)")
        }
        do {
            try UsageHistoryStore.remove(accountID: id)
        } catch {
            AmmoLog.sharedStore.error("Unable to remove usage history: \(String(describing: error), privacy: .private)")
        }
    }

    /// The single snapshot-acceptance seam. A later notification service should
    /// inspect `previousSnapshot` and `currentSnapshot` here before the new value
    /// replaces the old one, regardless of whether app or widget fetched.
    ///
    /// On-demand notification detection belongs at this seam too: compare stable
    /// `OnDemandUsage.id` values to detect the first paid spend after included
    /// quota is exhausted ("on-demand started"), low remaining balance, exhausted
    /// balance/cap, and provider replenishment or reset. Persist deduplicated
    /// events separately; notification authorization and delivery must not be
    /// coupled to accepting the snapshot.
    @discardableResult
    static func commit(snapshot: UsageSnapshot, for id: UUID) throws -> SnapshotTransition? {
        guard !AccountDeletionStore.isDeleted(id) else { return nil }
        var transition: SnapshotTransition?
        let revision = try mutate { states in
            guard !AccountDeletionStore.isDeleted(id) else { return }
            guard let index = states.firstIndex(where: { $0.account.id == id }) else { return }
            let previous = states[index].snapshot
            states[index].snapshot = snapshot
            states[index].lastError = nil
            states[index].lastFailure = nil
            states[index].updatedAt = snapshot.fetchedAt
            transition = SnapshotTransition(account: states[index].account,
                                            previousSnapshot: previous,
                                            currentSnapshot: snapshot)
        }
        if transition != nil, !AccountDeletionStore.isDeleted(id) {
            do {
                try UsageHistoryStore.record(snapshot: snapshot, for: id)
            } catch {
                AmmoLog.sharedStore.error("Unable to record usage history: \(String(describing: error), privacy: .private)")
            }
        }
        // Invalidation happens here rather than at the caller so no future write
        // path can commit a snapshot and forget to tell WidgetKit, and only once
        // the cache *and* the history the Activity widget reads are both on disk.
        WidgetInvalidator.shared.invalidate(reason: .cacheCommitted, revision: revision)
        return transition
    }

    enum SyncedCommitResult: Sendable {
        case committed(SnapshotTransition)
        case keptNewer(UsageSnapshot)
        case unavailable
    }

    /// Commits a CloudKit-synced Antigravity envelope atomically under the
    /// cache lock. Preserves the local account id, updates the hashed
    /// `AccountIdentity` digest when supplied, and refuses to overwrite a
    /// strictly newer cached snapshot.
    @discardableResult
    static func commitSyncedSnapshot(
        _ envelope: SyncedSnapshotEnvelope,
        for id: UUID
    ) throws -> SyncedCommitResult {
        guard !AccountDeletionStore.isDeleted(id) else { return .unavailable }
        var result: SyncedCommitResult = .unavailable
        var didMutate = false
        let revision = try mutate { states in
            guard !AccountDeletionStore.isDeleted(id) else { return }
            guard let index = states.firstIndex(where: { $0.account.id == id }) else { return }
            let incoming = envelope.snapshot
            let identity = envelope.accountDigest.flatMap {
                AccountIdentity.prehashed(provider: envelope.provider, digest: $0)
            }
            if let existing = states[index].snapshot, existing.fetchedAt > incoming.fetchedAt {
                if let identity, states[index].account.identity != identity {
                    states[index].account.identity = identity
                    didMutate = true
                }
                result = .keptNewer(existing)
                return
            }
            let previous = states[index].snapshot
            if let identity {
                states[index].account.identity = identity
            }
            states[index].snapshot = incoming
            states[index].lastError = nil
            states[index].lastFailure = nil
            states[index].updatedAt = incoming.fetchedAt
            didMutate = true
            result = .committed(SnapshotTransition(
                account: states[index].account,
                previousSnapshot: previous,
                currentSnapshot: incoming))
        }
        if case .committed(let transition) = result, !AccountDeletionStore.isDeleted(id) {
            do {
                try UsageHistoryStore.record(snapshot: transition.currentSnapshot, for: id)
            } catch {
                AmmoLog.sharedStore.error("Unable to record synced usage history: \(String(describing: error), privacy: .private)")
            }
        }
        if didMutate {
            WidgetInvalidator.shared.invalidate(reason: .cacheCommitted, revision: revision)
        }
        return result
    }

    /// Edits one stored account in place.
    ///
    /// The closure mutates the persisted value rather than replacing it, so
    /// every field this call site does not know about — including ordering
    /// metadata owned elsewhere — survives untouched. The account id is never
    /// among the things a caller can change, which is what keeps usage history
    /// and widget bindings attached across a credential replacement.
    @discardableResult
    static func updateAccount(
        id: UUID,
        clearingFailure: Bool = false,
        _ body: (inout StoredAccount) -> Void
    ) throws -> Bool {
        guard !AccountDeletionStore.isDeleted(id) else { return false }
        var didUpdate = false
        let revision = try mutate { states in
            guard !AccountDeletionStore.isDeleted(id) else { return }
            guard let index = states.firstIndex(where: { $0.account.id == id }) else { return }
            let preservedID = states[index].account.id
            body(&states[index].account)
            // Defensive: a closure that reassigns the whole struct would
            // otherwise be able to orphan history and widget bindings.
            precondition(states[index].account.id == preservedID,
                         "An account update must not change the account id")
            if clearingFailure {
                states[index].lastError = nil
                states[index].lastFailure = nil
            }
            didUpdate = true
        }
        if didUpdate {
            WidgetInvalidator.shared.invalidate(reason: .accountAdded, revision: revision)
        }
        return didUpdate
    }

    @discardableResult
    static func record(
        failure: UsageFailureKind,
        for id: UUID,
        diagnostic: String? = nil
    ) throws -> Bool {
        guard !AccountDeletionStore.isDeleted(id) else { return false }
        var didRecord = false
        let revision = try mutate { states in
            guard !AccountDeletionStore.isDeleted(id) else { return }
            guard let index = states.firstIndex(where: { $0.account.id == id }) else { return }
            states[index].lastError = diagnostic
            states[index].lastFailure = failure
            didRecord = true
        }
        if didRecord {
            WidgetInvalidator.shared.invalidate(reason: .cacheCommitted, revision: revision)
        }
        return didRecord
    }

    @discardableResult
    private static func mutate(_ body: (inout [AccountState]) -> Void) throws -> SharedStoreRevision? {
        try lock.withLock {
            var states = loadUnlocked()
            body(&states)
            return try saveUnlocked(states)
        }
    }

    private static func loadUnlocked() -> [AccountState] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return sanitize((try? UsageCacheCodec.decode([AccountState].self, from: data)) ?? [])
    }

    /// Commits `states` and publishes the revision describing them. The revision
    /// is written after the cache so a reader that sees revision N can rely on
    /// the bytes for N already being readable.
    private static func saveUnlocked(_ states: [AccountState]) throws -> SharedStoreRevision? {
        let startedAt = Date()
        let data = try UsageCacheCodec.encode(states)
        // Persist the high-water mark and invalidate the old descriptive marker
        // before replacing cache bytes. A suspension or termination in the
        // following gap therefore reads as rev=unknown, never as a stale
        // revision attached to newly committed states.
        SharedStoreRevisionStore.prepareForCacheWrite()
        try data.write(to: fileURL, options: .atomic)
        let revision = SharedStoreRevisionStore.record(states: states)
        AmmoLog.sharedStore.info(
            """
            Saved \(states.count, privacy: .public) account states \
            (\(data.count, privacy: .public) bytes, \
            \(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) ms, \
            \(revision?.logDescription ?? "rev=unwritten", privacy: .public))
            """)
        return revision
    }

    private static func sanitize(_ states: [AccountState]) -> [AccountState] {
        let cursorPayloads = Dictionary(
            RawUsagePayloadStore.load().filter { $0.provider == .cursor }.map {
                ($0.accountID, $0)
            }, uniquingKeysWith: { first, _ in first })
        return states.map { state in
            var state = state
            state.snapshot = state.snapshot.map {
                let sanitized = CodexProvider.removingUnverifiedBillingData(from: $0)
                guard let payload = cursorPayloads[state.id] else { return sanitized }
                return Self.recoverCursorWindows(
                    in: sanitized,
                    rawPayload: payload.body,
                    payloadFetchedAt: payload.fetchedAt)
            }
            return state
        }
    }

    /// The transport captures the body immediately before Cursor decoding
    /// creates the snapshot timestamp. A small one-way allowance lets
    /// pre-MIK-164 captures prove they belong to that snapshot while refusing
    /// bodies retained by an older or newer refresh.
    private static let cursorPayloadProvenanceAllowance: TimeInterval = 5

    /// MIK-159 recovers Cursor windows while fetching, but a widget can still
    /// hold a pre-recovery snapshot after an app update. The raw successful
    /// response is already retained for diagnostics/export; use it only to
    /// restore missing percentage windows, preserving every cached field and
    /// timestamp when parsing succeeds.
    static func recoverCursorWindows(
        in snapshot: UsageSnapshot,
        rawPayload: Data,
        payloadFetchedAt: Date
    ) -> UsageSnapshot {
        let captureLead = snapshot.fetchedAt.timeIntervalSince(payloadFetchedAt)
        guard snapshot.provider == .cursor,
              snapshot.windows.isEmpty,
              captureLead >= 0,
              captureLead <= cursorPayloadProvenanceAllowance,
              let recovered = try? CursorProvider.snapshot(
                  from: rawPayload,
                  fetchedAt: snapshot.fetchedAt),
              !recovered.windows.isEmpty
        else { return snapshot }

        return UsageSnapshot(provider: snapshot.provider,
                             plan: snapshot.plan ?? recovered.plan,
                             windows: recovered.windows,
                             bankedResets: snapshot.bankedResets,
                             onDemand: snapshot.onDemand ?? recovered.onDemand,
                             isFreeTier: snapshot.isFreeTier,
                             fetchedAt: snapshot.fetchedAt)
    }

    private static func removeLegacyCodexBillingCache() {
        let url = AppGroup.containerURL.appendingPathComponent("codex-billing-balances.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
            AmmoLog.sharedStore.notice("Removed legacy Codex web-billing cache")
        } catch {
            AmmoLog.sharedStore.error("Unable to remove legacy Codex web-billing cache")
        }
    }
}

struct SnapshotTransition: Sendable {
    let account: StoredAccount
    let previousSnapshot: UsageSnapshot?
    let currentSnapshot: UsageSnapshot
}

extension UsageSnapshot {
    /// The most-consumed window — what single-gauge surfaces display.
    var worstWindow: LimitWindow? {
        windows.max { $0.usedPercent < $1.usedPercent }
    }
}
