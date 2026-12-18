import Foundation
import Testing
import UsageKit

@Suite("Antigravity telemetry")
struct AntigravityTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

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
        {"groups":[{"displayName":"Future","buckets":[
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

    @Test(arguments: ["-0.01", "1.01", "NaN", "\"Infinity\"", "true", "null"])
    func invalidFractions(_ value: String) {
        expectMalformed(#"{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":\#(value)}]}]}"#)
    }

    @Test func unavailable() {
        expectMalformed(#"{"groups":[{"name":"Workspace","description":"No limits"}]}"#)
        expectMalformed(#"{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_amount":20}]}]}"#)
        expectMalformed(#"{"command":{"name":"other","data":{"groups":[]}}}"#)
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

    @Test func tolerantIDsAndUnrecognizedWindows() throws {
        let data = Data("""
        {"quota":{"GEMINI_5_HOUR":{"remaining_fraction":1},"third-party-weekly":{"remaining_fraction":1}}}
        """.utf8)
        let hook = try AntigravityCLIParser.parseStatusLinePayload(data)
        #expect(hook.accountIdentity == nil)
        #expect(hook.snapshot.windows.map(\.label) == ["Gemini 5-hour", "Claude/GPT weekly"])
        let report = Data("""
        {"groups":[{"name":"Future","buckets":[
          {"window":"15h","name":"Long","remaining_fraction":0.5},
          {"window":"biweekly","name":"Fortnight","remaining_fraction":1}
        ]}]}
        """.utf8)
        let windows = try AntigravityCLIParser.parseCLIUsageReport(report).windows
        #expect(windows.map(\.label) == ["Future Fortnight", "Future Long"])
        #expect(windows.allSatisfy { $0.kind == .unknown })
    }

    @Test func rejectEmailInDisplayFields() {
        let data = Data(#"{"plan_tier":"a@example.invalid","quota":{"gemini-5h":{"remaining_fraction":1}}}"#.utf8)
        #expect(throws: UsageError.self) { try AntigravityCLIParser.parseStatusLinePayload(data) }
        expectMalformed(#"{"groups":[{"name":"a@example.invalid","buckets":[{"window":"5h","remaining_fraction":1}]}]}"#)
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

    @Test func hookAndEnvelope() throws {
        let data = Data("""
        {"plan_tier":"Google AI Pro","email":"  Private@Example.test ","quota":{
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
        let envelope = SyncedSnapshotEnvelope(provider: .antigravity, accountDigest: digest, label: "Work",
                                              source: .statusLine, snapshot: hook.snapshot, exportedAt: now)
        let encoded = try SyncedSnapshotEnvelope.encode(envelope)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("@"))
        #expect(try SyncedSnapshotEnvelope.decode(from: encoded) == envelope)
        #expect(AccountIdentity.prehashed(provider: .antigravity, digest: digest) == hook.accountIdentity)
        for invalid in [digest.uppercased(), digest + "a", String(digest.dropLast()), String(repeating: "g", count: 64)] {
            #expect(AccountIdentity.prehashed(provider: .antigravity, digest: invalid) == nil)
        }
    }

    @Test func invalidEnvelope() throws {
        let snapshot = UsageSnapshot(provider: .antigravity, plan: nil, windows: [])
        for (schema, provider, digest) in [(2, ProviderID.antigravity, nil as String?), (1, .codex, nil), (1, .antigravity, "bad")] {
            let envelope = SyncedSnapshotEnvelope(schemaVersion: schema, provider: provider, accountDigest: digest,
                                                  label: "Home", source: .cliUsage, snapshot: snapshot)
            let data = try UsageCacheCodec.encode(envelope)
            #expect(throws: UsageError.self) { try SyncedSnapshotEnvelope.decode(from: data) }
            #expect(throws: UsageError.self) { try SyncedSnapshotEnvelope.encode(envelope) }
        }
    }

    @Test func legacyWindow() throws {
        let data = Data(#"{"kind":"weekly","label":"Weekly","usedPercent":50}"#.utf8)
        let window = try UsageCacheCodec.decode(LimitWindow.self, from: data)
        #expect(window.isBlockedByParentWindow == nil)
        #expect(try UsageCacheCodec.encode(window) == data)
        #expect(!ProviderID.supported.contains(.antigravity))
    }
}
