import Foundation
import Testing
import UsageKit
@testable import Ammo

@MainActor
@Suite("Antigravity CloudKit surface", .serialized)
struct AntigravitySurfaceTests {
    private let validDigest = String(repeating: "a", count: 64)
    private let secondDigest = String(repeating: "b", count: 64)
    private let now = Date(timeIntervalSince1970: 1_797_600_000)

    // MARK: - Envelope decoding & validation (D3)

    @Test("Decodes payloadJSON without label and preserves blocked state")
    func decodesMinimalEnvelopeWithoutLabel() throws {
        let json = envelopeJSON(
            accountDigest: validDigest,
            source: "cliUsage",
            exportedAt: "2026-12-18T19:00:00Z",
            fetchedAt: "2026-12-18T18:59:00Z",
            windows: [
                windowJSON(kind: "session", label: "Gemini 5-hour", usedPercent: 48,
                           resetsAt: "2026-12-18T23:00:00Z", isBlockedByParentWindow: true),
                windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 100,
                           resetsAt: "2026-12-22T00:00:00Z"),
                windowJSON(kind: "session", label: "Claude/GPT 5-hour", usedPercent: 40,
                           resetsAt: "2026-12-18T23:45:39Z"),
                windowJSON(kind: "weekly", label: "Claude/GPT weekly", usedPercent: 25,
                           resetsAt: "2026-12-25T18:45:39Z"),
            ])
        let record = AntigravitySyncRecord(
            recordName: "antigravity-\(validDigest)",
            payloadJSON: json)

        let envelope = try AntigravitySyncClient.decodeEnvelope(from: record)

        #expect(envelope.schemaVersion == 1)
        #expect(envelope.provider == .antigravity)
        #expect(envelope.accountDigest == validDigest)
        #expect(envelope.source == .cliUsage)
        #expect(envelope.snapshot.windows.map(\.label) == [
            "Gemini 5-hour",
            "Gemini weekly",
            "Claude/GPT 5-hour",
            "Claude/GPT weekly",
        ])
        #expect(envelope.snapshot.windows.first?.isBlockedByParentWindow == true)
        #expect(envelope.snapshot.windows.last?.isBlockedByParentWindow == nil)
    }

    @Test("Validates CloudKit record names and digest consistency")
    func validatesRecordNames() throws {
        #expect(AntigravitySyncClient.isValidRecordName("antigravity-default"))
        #expect(AntigravitySyncClient.isValidRecordName("antigravity-\(validDigest)"))
        #expect(!AntigravitySyncClient.isValidRecordName("antigravity-short"))
        #expect(!AntigravitySyncClient.isValidRecordName("antigravity-\(String(repeating: "A", count: 64))"))
        #expect(!AntigravitySyncClient.isValidRecordName("codex-\(validDigest)"))
        #expect(!AntigravitySyncClient.isValidRecordName("other"))

        let mismatched = AntigravitySyncRecord(
            recordName: "antigravity-\(secondDigest)",
            payloadJSON: envelopeJSON(accountDigest: validDigest))
        #expect(throws: AntigravitySyncError.invalidPayload) {
            try AntigravitySyncClient.decodeEnvelope(from: mismatched)
        }
    }

    @Test("Rejects non-Antigravity provider, unsafe text, invalid percentages, and empty windows")
    func rejectsInvalidEnvelopes() throws {
        let wrongProvider = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(provider: "claude", snapshotProvider: "claude"))
        #expect(throws: AntigravitySyncError.invalidPayload) {
            try AntigravitySyncClient.decodeEnvelope(from: wrongProvider)
        }

        let emailInPlan = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(plan: "user@example.com"))
        #expect(throws: AntigravitySyncError.invalidPayload) {
            try AntigravitySyncClient.decodeEnvelope(from: emailInPlan)
        }

        let outOfRange = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(windows: [
                windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 101, resetsAt: nil),
            ]))
        #expect(throws: AntigravitySyncError.invalidPayload) {
            try AntigravitySyncClient.decodeEnvelope(from: outOfRange)
        }

        let emptyWindows = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(windows: []))
        #expect(throws: AntigravitySyncError.quotaNotReported) {
            try AntigravitySyncClient.decodeEnvelope(from: emptyWindows)
        }
    }

    // MARK: - D4 merge

    @Test("Selects newest exportedAt across default and digest records, skipping corrupt entries")
    func selectsNewestEnvelopeAcrossRecords() throws {
        let older = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(
                source: "cliUsage",
                exportedAt: "2026-12-18T18:00:00Z",
                fetchedAt: "2026-12-18T17:59:00Z",
                windows: [
                    windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 20, resetsAt: nil),
                ]))
        let newer = AntigravitySyncRecord(
            recordName: "antigravity-\(validDigest)",
            payloadJSON: envelopeJSON(
                accountDigest: validDigest,
                source: "statusLine",
                exportedAt: "2026-12-18T19:00:00Z",
                fetchedAt: "2026-12-18T18:55:00Z",
                windows: [
                    windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 35, resetsAt: nil),
                ]))
        let corrupt = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: "{not json")

        let selected = try AntigravitySyncClient.selectNewestEnvelope(
            from: [older, corrupt, newer])
        #expect(selected.source == .statusLine)
        #expect(selected.accountDigest == validDigest)
        #expect(selected.snapshot.windows.first?.usedPercent == 35)
    }

    @Test("Empty record list maps to noSyncedSnapshot and all-empty-windows maps to quotaNotReported")
    func mergeFailurePrecedence() {
        #expect(throws: AntigravitySyncError.noSyncedSnapshot) {
            try AntigravitySyncClient.selectNewestEnvelope(from: [])
        }
        let emptyQuota = AntigravitySyncRecord(
            recordName: "antigravity-default",
            payloadJSON: envelopeJSON(windows: []))
        #expect(throws: AntigravitySyncError.quotaNotReported) {
            try AntigravitySyncClient.selectNewestEnvelope(from: [emptyQuota])
        }
        #expect(AntigravitySyncError.quotaNotReported.usageFailureKind == .unavailable)
    }

    // MARK: - Coordinator & SharedStore integration

    @Test("Coordinator syncs Antigravity from CloudKit without Keychain and refuses older snapshots")
    func coordinatorSyncsAndKeepsNewerSnapshot() async throws {
        let account = StoredAccount(provider: .antigravity, label: "Antigravity")
        try SharedStore.insert(AccountState(account: account))
        defer {
            RefreshLedgerStore.remove(accountID: account.id)
            try? SharedStore.remove(id: account.id)
        }

        let record = AntigravitySyncRecord(
            recordName: "antigravity-\(validDigest)",
            payloadJSON: envelopeJSON(
                accountDigest: validDigest,
                source: "cliUsage",
                exportedAt: "2026-12-18T19:00:00Z",
                fetchedAt: "2026-12-18T18:59:00Z",
                windows: [
                    windowJSON(kind: "session", label: "Gemini 5-hour", usedPercent: 77, resetsAt: "2026-12-18T20:31:17Z"),
                    windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 20, resetsAt: "2026-12-25T15:31:17Z"),
                ]))
        let fetcher = StubAntigravityFetcher(result: .success([record]))

        let outcome = await UsageRefreshCoordinator.executeAntigravity(
            account: account,
            reason: .manual,
            fetcher: fetcher)
        guard case .refreshed(let refreshedID) = outcome else {
            Issue.record("Expected refreshed outcome, got \(String(describing: outcome))")
            return
        }
        #expect(refreshedID == account.id)

        let stored = try #require(SharedStore.load().first { $0.id == account.id })
        #expect(stored.account.identity == AccountIdentity.prehashed(provider: .antigravity, digest: validDigest))
        #expect(stored.snapshot?.windows.map(\.label) == ["Gemini 5-hour", "Gemini weekly"])
        #expect(KeychainStore.load(for: account.id) == nil)

        // Older snapshot must not overwrite newer cached snapshot.
        let olderEnvelope = try AntigravitySyncClient.decodeEnvelope(
            from: AntigravitySyncRecord(
                recordName: "antigravity-default",
                payloadJSON: envelopeJSON(
                    exportedAt: "2026-12-18T17:00:00Z",
                    fetchedAt: "2026-12-18T16:59:00Z",
                    windows: [
                        windowJSON(kind: "weekly", label: "Gemini weekly", usedPercent: 5, resetsAt: nil),
                    ])))
        let commitResult = try SharedStore.commitSyncedSnapshot(olderEnvelope, for: account.id)
        guard case .keptNewer(let existing) = commitResult else {
            Issue.record("Expected keptNewer result")
            return
        }
        #expect(existing.windows.first?.usedPercent == 77)
    }

    @Test("Coordinator persists quotaNotReported as .unavailable without touching Keychain")
    func coordinatorHandlesQuotaNotReported() async throws {
        let account = StoredAccount(provider: .antigravity, label: "Antigravity")
        try SharedStore.insert(AccountState(account: account))
        defer {
            RefreshLedgerStore.remove(accountID: account.id)
            try? SharedStore.remove(id: account.id)
        }

        let fetcher = StubAntigravityFetcher(result: .success([
            AntigravitySyncRecord(recordName: "antigravity-default", payloadJSON: envelopeJSON(windows: [])),
        ]))
        let outcome = await UsageRefreshCoordinator.executeAntigravity(
            account: account,
            reason: .manual,
            fetcher: fetcher)
        guard case .failed(_, _, _, let didPersist) = outcome else {
            Issue.record("Expected failed outcome")
            return
        }
        #expect(didPersist)

        let stored = try #require(SharedStore.load().first { $0.id == account.id })
        #expect(stored.activeFailure == .unavailable)
        #expect(stored.widgetAvailabilityText == "Antigravity doesn't report quota for this account.")
        #expect(KeychainStore.load(for: account.id) == nil)
    }

    // MARK: - D6 XL board ordering

    @Test("XL board takes top four providers in user account order when Antigravity is configured")
    func xlBoardRespectsTopFourOrderWithAntigravity() {
        let codex = sampleState(for: .codex, id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let claude = sampleState(for: .claude, id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        let cursor = sampleState(for: .cursor, id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!)
        let openRouter = sampleState(for: .openRouter, id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!)
        let antigravity = sampleState(for: .antigravity, id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!)

        // Unplaced default ranking keeps the original four ahead of Antigravity.
        let unplaced = WidgetProviderPanels.slots(
            states: [codex, claude, cursor, openRouter, antigravity],
            order: .empty)
        #expect(unplaced.map(\.provider) == [.codex, .claude, .cursor, .openRouter])

        // Placing Antigravity first puts it on the board and omits the fifth provider.
        let placed = WidgetProviderPanels.slots(
            states: [codex, claude, cursor, openRouter, antigravity],
            order: AccountOrder(ids: [antigravity.id, claude.id, codex.id, cursor.id, openRouter.id]))
        #expect(placed.map(\.provider) == [.antigravity, .claude, .codex, .cursor])
    }

    // MARK: - D7 copy

    @Test("Antigravity unavailable copy matches D7 and disables immediate retry")
    func d7CopyMatchesContract() {
        let notice = AntigravityCopy.refreshNotice(for: .unavailable, diagnostic: nil)
        #expect(notice?.message == "Antigravity doesn't report quota for this account.")
        #expect(notice?.canRetry == false)

        let waiting = AccountState(
            account: StoredAccount(provider: .antigravity, label: "Antigravity"),
            snapshot: nil,
            lastError: AntigravitySyncClient.noSnapshotDiagnostic,
            lastFailure: .serviceUnavailable,
            updatedAt: nil)
        #expect(waiting.widgetAvailabilityText == AntigravityCopy.waitingForSync)
        #expect(waiting.widgetCompactAvailabilityText == "Waiting")
    }

    // MARK: - Build 20 cache migration

    @Test("Build 20 cached AccountState JSON still decodes cleanly")
    func build20CacheDecodes() throws {
        let build20JSON = """
        [
          {
            "account": {
              "id": "11111111-1111-1111-1111-111111111111",
              "label": "Codex",
              "provider": "codex",
              "tokensImported": false
            },
            "snapshot": {
              "fetchedAt": "2026-12-01T12:00:00Z",
              "provider": "codex",
              "windows": [
                {
                  "kind": "weekly",
                  "label": "Weekly",
                  "resetsAt": "2026-12-08T12:00:00Z",
                  "usedPercent": 42
                }
              ]
            },
            "updatedAt": "2026-12-01T12:00:00Z"
          }
        ]
        """
        let decoded = try UsageCacheCodec.decode([AccountState].self, from: Data(build20JSON.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].account.provider == .codex)
        #expect(decoded[0].snapshot?.windows.first?.usedPercent == 42)
    }

    // MARK: - Helpers

    private func sampleState(for provider: ProviderID, id: UUID) -> AccountState {
        AccountState(
            account: StoredAccount(id: id, provider: provider, label: provider.displayName),
            snapshot: UsageSnapshot(
                provider: provider,
                plan: nil,
                windows: [
                    LimitWindow(kind: .weekly, label: "Weekly", usedPercent: 30, resetsAt: now.addingTimeInterval(86_400)),
                ],
                fetchedAt: now),
            lastError: nil,
            updatedAt: now)
    }

    private func windowJSON(
        kind: String,
        label: String,
        usedPercent: Double,
        resetsAt: String?,
        isBlockedByParentWindow: Bool? = nil
    ) -> String {
        var fields = [
            "\"kind\":\"\(kind)\"",
            "\"label\":\"\(label)\"",
            "\"usedPercent\":\(usedPercent)",
        ]
        if let resetsAt {
            fields.append("\"resetsAt\":\"\(resetsAt)\"")
        }
        if let isBlockedByParentWindow {
            fields.append("\"isBlockedByParentWindow\":\(isBlockedByParentWindow)")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private func envelopeJSON(
        schemaVersion: Int = 1,
        provider: String = "antigravity",
        snapshotProvider: String = "antigravity",
        accountDigest: String? = nil,
        source: String = "cliUsage",
        plan: String? = nil,
        exportedAt: String = "2026-12-18T19:00:00Z",
        fetchedAt: String = "2026-12-18T18:59:00Z",
        windows: [String]? = nil
    ) -> String {
        let resolvedWindows = windows ?? [
            windowJSON(kind: "session", label: "Gemini 5-hour", usedPercent: 50, resetsAt: "2026-12-18T23:00:00Z"),
        ]
        var snapshotFields = [
            "\"fetchedAt\":\"\(fetchedAt)\"",
            "\"provider\":\"\(snapshotProvider)\"",
            "\"windows\":[\(resolvedWindows.joined(separator: ","))]",
        ]
        if let plan {
            snapshotFields.append("\"plan\":\"\(plan)\"")
        }
        var fields = [
            "\"exportedAt\":\"\(exportedAt)\"",
            "\"provider\":\"\(provider)\"",
            "\"schemaVersion\":\(schemaVersion)",
            "\"snapshot\":{\(snapshotFields.joined(separator: ","))}",
            "\"source\":\"\(source)\"",
        ]
        if let accountDigest {
            fields.append("\"accountDigest\":\"\(accountDigest)\"")
        }
        return "{\(fields.joined(separator: ","))}"
    }
}

private struct StubAntigravityFetcher: AntigravityCloudKitFetching {
    let result: Result<[AntigravitySyncRecord], any Error>

    func fetchRecords() async throws -> [AntigravitySyncRecord] {
        try result.get()
    }
}
