import Foundation
import Testing
import UsageKit

@Suite("Antigravity telemetry")
struct AntigravityTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    @Test func fixtureLiveUsage() throws {
        let result = try AntigravityCLIParser.parseCLIUsageReport(fixture("antigravity-usage-live"), fetchedAt: now)
        #expect(result.provider == .antigravity)
        #expect(result.plan == nil)
        #expect(result.fetchedAt == now)
        #expect(result.bankedResets == nil && result.onDemand == nil && result.isFreeTier == nil)
        let windows = result.windows
        try #require(windows.map(\.label) == ["Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly"])
        #expect(windows.map(\.kind) == [.session, .weekly, .session, .weekly])
        #expect(abs(windows[0].usedPercent - 76.8839135766) < 0.000001)
        #expect(abs(windows[1].usedPercent - 19.9709773064) < 0.000001)
        #expect(abs(windows[2].usedPercent - 46.4721739292) < 0.000001)
        #expect(abs(windows[3].usedPercent - 23.2360899448) < 0.000001)
        #expect(windows[0].resetsAt == (try? Date("2026-12-18T20:31:17Z", strategy: .iso8601)))
        #expect(windows[1].resetsAt == (try? Date("2026-12-25T15:31:17Z", strategy: .iso8601)))
        #expect(windows[2].resetsAt == (try? Date("2026-12-18T23:45:39Z", strategy: .iso8601)))
        #expect(windows[3].resetsAt == (try? Date("2026-12-25T18:45:39Z", strategy: .iso8601)))
        #expect(windows.allSatisfy { $0.isBlockedByParentWindow == nil })
    }

    @Test func fixtureWeeklyExhaustedBlocksSessionWithoutDisabledFlag() throws {
        let result = try AntigravityCLIParser.parseCLIUsageReport(fixture("antigravity-weekly-exhausted"), fetchedAt: now)
        let windows = result.windows
        try #require(windows.map(\.label) == ["Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly"])
        #expect(windows[0].isBlockedByParentWindow == true)
        #expect(abs(windows[0].usedPercent - 48) < 0.000001)
        #expect(windows[1].usedPercent == 100)
        #expect(windows[1].isBlockedByParentWindow == nil)
        #expect(windows[2].isBlockedByParentWindow == nil)
        #expect(windows[3].isBlockedByParentWindow == nil)
    }

    @Test func fixtureMissingFractionDropsUnavailableBuckets() throws {
        let result = try AntigravityCLIParser.parseCLIUsageReport(fixture("antigravity-missing-fraction"), fetchedAt: now)
        let windows = result.windows
        try #require(windows.map(\.label) == ["Gemini weekly", "Claude/GPT 5-hour"])
        #expect(windows.map(\.kind) == [.weekly, .session])
        #expect(abs(windows[0].usedPercent - 20) < 0.000001)
        #expect(abs(windows[1].usedPercent - 50) < 0.000001)
        #expect(windows[0].resetsAt == (try? Date("2026-12-25T15:31:17Z", strategy: .iso8601)))
        #expect(windows[1].resetsAt == (try? Date("2026-12-18T23:45:39Z", strategy: .iso8601)))
    }

    @Test func fixtureWorkspaceInfoThrowsQuotaNotReported() throws {
        let data = try fixture("antigravity-workspace-info")
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(data, fetchedAt: now)
            Issue.record("Expected quotaNotReported")
        } catch UsageError.quotaNotReported {
            return
        }
    }

    @Test func fixtureAPIKeyErrorThrowsNotAuthenticated() throws {
        let data = try fixture("antigravity-api-key-error")
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(data, fetchedAt: now)
            Issue.record("Expected notAuthenticated")
        } catch UsageError.notAuthenticated(let detail) {
            #expect(!detail.contains("@"))
            #expect(!detail.contains("GEMINI_API_KEY"))
        }
    }

    @Test func fixtureStatusLine() throws {
        let reading = try AntigravityCLIParser.parseStatusLinePayload(fixture("antigravity-statusline"), fetchedAt: now)
        #expect(reading.accountIdentity == nil)
        #expect(reading.snapshot.plan == "Google AI Pro")
        let windows = reading.snapshot.windows
        try #require(windows.map(\.label) == ["Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly"])
        #expect(abs(windows[0].usedPercent - 77) < 0.000001)
        #expect(windows[0].resetsAt == now.addingTimeInterval(3120))
        #expect(abs(windows[1].usedPercent - 20) < 0.000001)
        #expect(windows[1].resetsAt == (try? Date("2026-12-25T15:31:17Z", strategy: .iso8601)))
        #expect(abs(windows[2].usedPercent - 46) < 0.000001)
        #expect(abs(windows[3].usedPercent - 23) < 0.000001)
    }

    @Test func fourWindows() throws {
        let data = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
            {"id":"3p-5h","window":"5h","remaining_fraction":1}]},
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8380241394042969,"reset_time":"2026-12-25T15:31:17Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.4120098650455475,"reset_time":"2026-12-18T20:31:17Z"}]}
        ]}}}
        """.utf8)
        let result = try AntigravityCLIParser.parseCLIUsageReport(data, plan: "pro", fetchedAt: now)
        #expect(result.plan == "pro" && result.fetchedAt == now)
        let windows = result.windows
        try #require(windows.map(\.label) == ["Gemini 5-hour", "Gemini weekly", "Claude/GPT 5-hour", "Claude/GPT weekly"])
        #expect(windows.map(\.kind) == [.session, .weekly, .session, .weekly])
        #expect(abs(windows[0].usedPercent - 58.7990135) < 0.000001)
        #expect(abs(windows[1].usedPercent - 16.1975861) < 0.000001)
        #expect(windows[0].resetsAt == (try? Date("2026-12-18T20:31:17Z", strategy: .iso8601)))
        #expect(windows.suffix(2).allSatisfy { $0.resetsAt == nil && $0.usedPercent == 0 })
    }

    @Test func directAndAliases() throws {
        let data = Data("""
        {"status":"SUCCESS","groups":[{"displayName":"Future","buckets":[
          {"display_name":"Daily","remainingFraction":0.5},
          {"bucketId":"new-weekly","remainingFraction":0},
          {"bucket_id":"new-5h","remainingFraction":0.75,"disabled":true,"resetTime":"2026-12-18T20:31:17.500Z"},
          {"name":"Unavailable","disabled":true}]}]}
        """.utf8)
        let windows = try AntigravityCLIParser.parseCLIUsageReport(data).windows
        try #require(windows.map(\.label) == ["Future 5-hour", "Future weekly", "Future Daily"])
        #expect(windows[0].isBlockedByParentWindow == true)
        #expect(windows[0].usedPercent == 25 && windows[0].resetsAt != nil)
        #expect(windows[1].isBlockedByParentWindow == nil)
    }

    @Test func weeklyBlockThresholdAndDisabled() throws {
        let atThreshold = Data("""
        {"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.00001},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}
        """.utf8)
        #expect(try AntigravityCLIParser.parseCLIUsageReport(atThreshold).windows[0].isBlockedByParentWindow == true)

        let aboveThreshold = Data("""
        {"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.00002},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}
        """.utf8)
        #expect(try AntigravityCLIParser.parseCLIUsageReport(aboveThreshold).windows[0].isBlockedByParentWindow == nil)

        let disabledWeekly = Data("""
        {"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"disabled":true},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}
        """.utf8)
        #expect(try AntigravityCLIParser.parseCLIUsageReport(disabledWeekly).windows[0].isBlockedByParentWindow == true)
    }

    @Test(arguments: ["-0.01", "1.01", "NaN", "\"Infinity\"", "true", "null"])
    func invalidFractions(_ value: String) {
        expectMalformed(#"{"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":\#(value)}]}]}"#)
    }

    @Test func explicitNullWithValidSiblingFailsMalformed() {
        expectMalformed("""
        {"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8},
          {"id":"gemini-5h","window":"5h","remaining_fraction":null}
        ]}]}
        """)
        let statusLine = Data("""
        {"quota":{"gemini-weekly":{"remaining_fraction":0.8},"gemini-5h":{"remaining_fraction":null}}}
        """.utf8)
        do {
            _ = try AntigravityCLIParser.parseStatusLinePayload(statusLine)
            Issue.record("Accepted explicit null in statusLine")
        } catch UsageError.malformedResponse {
            return
        } catch {
            Issue.record("Unexpected error category")
        }
    }

    @Test func unavailableAndQuotaNotReported() {
        expectQuotaNotReported(#"{"status":"SUCCESS","groups":[{"name":"Workspace","description":"No limits"}]}"#)
        expectQuotaNotReported(#"{"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_amount":20}]}]}"#)
        expectQuotaNotReported(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Workspace","buckets":[]}]}}}"#)
        expectMalformed(#"{"status":"SUCCESS","command":{"name":"other","data":{"groups":[]}}}"#)
        expectMalformed(#"{"status":"SUCCESS"}"#)
        expectMalformed(#"{"status":"SUCCESS","command":{"name":"usage"}}"#)
        do {
            _ = try AntigravityCLIParser.parseStatusLinePayload(Data(#"{"quota":{"gemini-5h":{}}}"#.utf8))
            Issue.record("Expected quotaNotReported for all-omitted statusLine")
        } catch UsageError.quotaNotReported {} catch {
            Issue.record("Unexpected error category")
        }
        do {
            _ = try AntigravityCLIParser.parseStatusLinePayload(Data(#"{"quota":{}}"#.utf8))
            Issue.record("Expected quotaNotReported for empty statusLine quota")
        } catch UsageError.quotaNotReported {} catch {
            Issue.record("Unexpected error category")
        }
        #expect(throws: UsageError.self) {
            try AntigravityCLIParser.parseStatusLinePayload(Data(#"{"plan_tier":"Google AI Pro"}"#.utf8))
        }
    }

    private func expectMalformed(_ json: String) {
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(Data(json.utf8))
            Issue.record("Accepted invalid quota")
        } catch UsageError.malformedResponse {
            return
        } catch {
            Issue.record("Unexpected error category")
        }
    }

    private func expectQuotaNotReported(_ json: String) {
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(Data(json.utf8))
            Issue.record("Expected quotaNotReported")
        } catch UsageError.quotaNotReported {
            return
        } catch {
            Issue.record("Unexpected error category")
        }
    }

    @Test func tolerantIDsAndUnrecognizedWindows() throws {
        let data = Data("""
        {"quota":{"GEMINI_5_HOUR":{"remaining_fraction":1},"third-party-weekly":{"remaining_fraction":1}}}
        """.utf8)
        let hook = try AntigravityCLIParser.parseStatusLinePayload(data)
        #expect(hook.accountIdentity == nil)
        #expect(hook.snapshot.windows.map(\.label) == ["Gemini 5-hour", "Claude/GPT weekly"])
        let report = Data("""
        {"status":"SUCCESS","groups":[{"name":"Future","buckets":[
          {"window":"15h","name":"Long","remaining_fraction":0.5},
          {"window":"biweekly","name":"Fortnight","remaining_fraction":1}
        ]}]}
        """.utf8)
        let windows = try AntigravityCLIParser.parseCLIUsageReport(report).windows
        #expect(windows.map(\.label) == ["Future Fortnight", "Future Long"])
        #expect(windows.allSatisfy { $0.kind == .unknown })
    }

    @Test func emptyStringFallbacksAndDedupeFirstWins() throws {
        let emptyFallbacks = Data("""
        {"status":"SUCCESS","groups":[{"displayName":"","name":"","buckets":[
          {"id":"gemini-5h","window":"","displayName":"","name":"","remaining_fraction":0.25},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.9}
        ]}]}
        """.utf8)
        let windows = try AntigravityCLIParser.parseCLIUsageReport(emptyFallbacks).windows
        try #require(windows.count == 1)
        #expect(windows[0].label == "Gemini 5-hour")
        #expect(windows[0].kind == .session)
        #expect(windows[0].usedPercent == 75)

        let statusLineDupes = Data("""
        {"quota":{
          "GEMINI_5_HOUR":{"remaining_fraction":0.2},
          "gemini-5h":{"remaining_fraction":0.9}
        }}
        """.utf8)
        let hookWindows = try AntigravityCLIParser.parseStatusLinePayload(statusLineDupes).snapshot.windows
        try #require(hookWindows.count == 1)
        #expect(hookWindows[0].label == "Gemini 5-hour")
        #expect(abs(hookWindows[0].usedPercent - 80) < 0.000001)
    }

    @Test func rejectEmailInDisplayFields() {
        let data = Data(#"{"plan_tier":"a@example.invalid","quota":{"gemini-5h":{"remaining_fraction":1}}}"#.utf8)
        #expect(throws: UsageError.self) { try AntigravityCLIParser.parseStatusLinePayload(data) }
        expectMalformed(#"{"status":"SUCCESS","groups":[{"name":"a@example.invalid","buckets":[{"window":"5h","remaining_fraction":1}]}]}"#)
    }

    @Test func successIgnoresAuthPhrasesInResponseText() throws {
        let data = Data("""
        {"status":"SUCCESS","response":"Sign in to manage billing or set GEMINI_API_KEY later.",
         "command":{"name":"usage","data":{"groups":[
           {"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.6}]}
         ]}}}
        """.utf8)
        let snapshot = try AntigravityCLIParser.parseCLIUsageReport(data, fetchedAt: now)
        try #require(snapshot.windows.count == 1)
        #expect(abs(snapshot.windows[0].usedPercent - 40) < 0.000001)
    }

    @Test func missingOrNonSuccessStatusEntersErrorPath() {
        expectMalformed(#"{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}"#)
        expectMalformed(#"{"status":"ERROR","command":{"data":{"message":"temporary service error"}}}"#)
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(
                Data(#"{"command":{"data":{"error":{"code":"UNAUTHENTICATED","message":"Please sign in"}}}}"#.utf8)
            )
            Issue.record("Expected notAuthenticated")
        } catch UsageError.notAuthenticated(let detail) {
            #expect(!detail.contains("@"))
        } catch {
            Issue.record("Unexpected error category")
        }
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(
                Data(#"{"status":"ERROR","command":{"error":{"message":"Login required"}}}"#.utf8)
            )
            Issue.record("Expected notAuthenticated")
        } catch UsageError.notAuthenticated {} catch {
            Issue.record("Unexpected error category")
        }
    }

    @Test(arguments: ["GEMINI_API_KEY unsupported", "Signed out", "Please sign in", "NOT_AUTHENTICATED"])
    func auth(_ reason: String) throws {
        let data = Data(#"{"status":"ERROR","response":"\#(reason) private@example.test"}"#.utf8)
        do {
            _ = try AntigravityCLIParser.parseCLIUsageReport(data)
            Issue.record("Accepted failed command")
        } catch UsageError.notAuthenticated(let detail) {
            #expect(!detail.contains("@"))
        }
    }

    @Test func hookToleratesUnknownKeysAndEnvelopeOmitsLabel() throws {
        let data = Data("""
        {"plan_tier":"Google AI Pro","email":"  Private@Example.test ",
         "unknown_string":"ignored","unknown_nested":{"a":[1,true,null]},
         "quota":{
          "3p-weekly":{"remaining_fraction":0.4},
          "gemini-weekly":{"disabled":true},
          "gemini-5h":{"remaining_fraction":0.5,"reset_in_seconds":90,"disabled":true},
          "3p-5h":{"remainingFraction":1,"resetTime":"2026-12-18T20:31:17Z","resetInSeconds":30,"disabled":true}
        }}
        """.utf8)
        let hook = try AntigravityCLIParser.parseStatusLinePayload(data, fetchedAt: now)
        let digest = AccountIdentity.digest(provider: .antigravity, subject: "private@example.test")
        #expect(hook.accountIdentity?.subjectDigest == digest)
        #expect(hook.snapshot.plan == "Google AI Pro")
        let windows = hook.snapshot.windows
        try #require(windows.map(\.label) == ["Gemini 5-hour", "Claude/GPT 5-hour", "Claude/GPT weekly"])
        #expect(windows[0].isBlockedByParentWindow == true && windows[0].resetsAt == now.addingTimeInterval(90))
        #expect(windows[1].isBlockedByParentWindow == nil)
        #expect(windows[1].resetsAt == (try? Date("2026-12-18T20:31:17Z", strategy: .iso8601)))
        let envelope = SyncedSnapshotEnvelope(provider: .antigravity, accountDigest: digest,
                                              source: .statusLine, snapshot: hook.snapshot, exportedAt: now)
        let encoded = try SyncedSnapshotEnvelope.encode(envelope)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(json.keys) == ["schemaVersion", "provider", "accountDigest", "source", "snapshot", "exportedAt"])
        #expect(!String(decoding: encoded, as: UTF8.self).contains("@"))
        #expect(try SyncedSnapshotEnvelope.decode(from: encoded) == envelope)
        #expect(AccountIdentity.prehashed(provider: .antigravity, digest: digest) == hook.accountIdentity)
        for invalid in [digest.uppercased(), digest + "a", String(digest.dropLast()), String(repeating: "g", count: 64)] {
            #expect(AccountIdentity.prehashed(provider: .antigravity, digest: invalid) == nil)
        }
    }

    @Test func invalidEnvelope() throws {
        let validSnapshot = UsageSnapshot(provider: .antigravity, plan: nil, windows: [])
        let codexSnapshot = UsageSnapshot(provider: .codex, plan: nil, windows: [])
        let unsafePlan = UsageSnapshot(provider: .antigravity, plan: "user@example.test", windows: [])
        let unsafeWindow = UsageSnapshot(provider: .antigravity, plan: nil, windows: [
            LimitWindow(kind: .session, label: "Bad\nLabel", usedPercent: 10, resetsAt: nil)
        ])
        let withBanked = UsageSnapshot(provider: .antigravity, plan: nil, windows: [], bankedResets: BankedResets(count: 1))
        let withFreeTier = UsageSnapshot(provider: .antigravity, plan: nil, windows: [], isFreeTier: true)
        let withOnDemand = UsageSnapshot(provider: .antigravity, plan: nil, windows: [], onDemand: [])

        let invalid: [SyncedSnapshotEnvelope] = [
            SyncedSnapshotEnvelope(schemaVersion: 2, provider: .antigravity, source: .cliUsage, snapshot: validSnapshot),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .codex, source: .cliUsage, snapshot: validSnapshot),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .codex, source: .cliUsage, snapshot: codexSnapshot),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, accountDigest: "bad", source: .cliUsage, snapshot: validSnapshot),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, source: .cliUsage, snapshot: unsafePlan),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, source: .cliUsage, snapshot: unsafeWindow),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, source: .cliUsage, snapshot: withBanked),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, source: .cliUsage, snapshot: withFreeTier),
            SyncedSnapshotEnvelope(schemaVersion: 1, provider: .antigravity, source: .cliUsage, snapshot: withOnDemand),
        ]
        for envelope in invalid {
            let data = try UsageCacheCodec.encode(envelope)
            #expect(throws: UsageError.self) { try SyncedSnapshotEnvelope.decode(from: data) }
            #expect(throws: UsageError.self) { try SyncedSnapshotEnvelope.encode(envelope) }
        }
    }

    @Test func legacyWindowAndSupportedProviders() throws {
        let data = Data(#"{"kind":"weekly","label":"Weekly","usedPercent":50}"#.utf8)
        let window = try UsageCacheCodec.decode(LimitWindow.self, from: data)
        #expect(window.isBlockedByParentWindow == nil)
        #expect(try UsageCacheCodec.encode(window) == data)
        #expect(ProviderID.supported.contains(.antigravity))
    }
}
