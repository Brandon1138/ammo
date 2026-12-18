#if os(macOS)
import AmmoCompanionCore
import Foundation
import Testing
import UsageKit

@Suite("Offline companion")
struct CompanionTests {
    private typealias Runner = AntigravityCLIRunner
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var binary: URL { directory.appendingPathComponent("agy") }

    private func fake(_ body: String, version: String = "1.6.0", timeout: TimeInterval = 2) throws -> Runner {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        if [ "$*" = "--version" ]; then echo "agy v\(version)"; exit 0; fi
        [ "$*" = "usage --json" ] || exit 3
        [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = true ] || exit 4
        [ "$BROWSER" = /usr/bin/false ] || exit 5
        if read line; then exit 6; fi
        [ "$(/usr/bin/stat -f %Lp .)" = 700 ] || exit 7
        \(body)
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return Runner(environment: ["ANTIGRAVITY_CLI_PATH": binary.path], timeout: timeout)
    }

    @Test func valid() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake(#"echo '{"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}'"#)
        let data = try await runner.usageReport()
        #expect(try AntigravityCLIParser.parseCLIUsageReport(data).windows.first?.usedPercent == 50)
    }

    @Test func pathPrecedence() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try fake("exit 0")
        let path = ["PATH": directory.path]
        #expect(try Runner(environment: path, home: directory).executable().path == binary.path)
        var explicit = path
        explicit["ANTIGRAVITY_CLI_PATH"] = directory.appendingPathComponent("missing").path
        #expect(throws: Runner.Failure.missingExecutable) {
            try Runner(environment: explicit, home: directory).executable()
        }
    }

    @Test func versionGate() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("exit 1", version: "1.5.21")
        await #expect(throws: Runner.Failure.unsupportedVersion) { try await runner.usageReport() }
    }

    @Test func nonzeroPlainTextCollapsesToCommandFailed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("echo private@example.test; exit 9", version: "1.5.22")
        await #expect(throws: Runner.Failure.commandFailed) { try await runner.usageReport() }
    }

    @Test func nonzeroForwardsParsedUsageErrors() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let authRunner = try fake(#"echo '{"status":"ERROR","error":{"code":"GEMINI_API_KEY_UNSUPPORTED","message":"Sign in"}}'; exit 1"#)
        do {
            _ = try await authRunner.usageReport()
            Issue.record("Expected notAuthenticated")
        } catch UsageError.notAuthenticated {}

        let errorRunner = try fake(#"echo '{"status":"ERROR","error":{"code":"INTERNAL","message":"boom"}}'; exit 1"#)
        do {
            _ = try await errorRunner.usageReport()
            Issue.record("Expected malformedResponse")
        } catch UsageError.malformedResponse {}

        let workspaceRunner = try fake(#"echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Workspace","buckets":[]}]}}}'; exit 1"#)
        do {
            _ = try await workspaceRunner.usageReport()
            Issue.record("Expected quotaNotReported")
        } catch UsageError.quotaNotReported {}

        let successNonZero = try fake(#"echo '{"status":"SUCCESS","groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}'; exit 1"#)
        await #expect(throws: Runner.Failure.commandFailed) { try await successNonZero.usageReport() }
    }

    @Test func cap() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("exec /usr/bin/head -c 1048577 /dev/zero")
        await #expect(throws: Runner.Failure.outputTooLarge) { try await runner.usageReport() }
    }

    @Test func timeout() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("exec /bin/sleep 5", timeout: 0.3)
        await #expect(throws: Runner.Failure.timedOut) { try await runner.usageReport() }
    }

    @Test func cancellation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("echo $$ > \"$0.pid\"; exec /bin/sleep 5")
        let task = Task { try await runner.usageReport() }
        let marker = binary.appendingPathExtension("pid")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let pid = try #require(Int32(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .newlines)))
        #expect(kill(pid, 0) == -1)
    }

    private func sample(_ usage: Double, age: Double = 1, shift: Double = 0, blocked: Bool? = nil,
                        plan: String = "pro") -> SyncedSnapshotEnvelope {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let window = LimitWindow(kind: .session, label: "Gemini 5-hour", usedPercent: usage,
                                 resetsAt: start.addingTimeInterval(100 + shift), isBlockedByParentWindow: blocked)
        let snapshot = UsageSnapshot(provider: .antigravity, plan: plan, windows: [window], fetchedAt: start)
        return SyncedSnapshotEnvelope(provider: .antigravity, source: .statusLine,
                                      snapshot: snapshot, exportedAt: start.addingTimeInterval(age))
    }

    @Test func failedPublishLeavesRetryEligible() async throws {
        struct Offline: TelemetryPublisher {
            func publish(_ envelope: SyncedSnapshotEnvelope) async throws {
                throw URLError(.notConnectedToInternet)
            }
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let throttle = StatusLineThrottle(stateFile: directory.appendingPathComponent("state.json"))
        await #expect(throws: URLError.self) {
            try await throttle.publishIfNeeded(sample(50), to: Offline())
        }
        #expect(throttle.shouldPublish(sample(50)))
    }

    @Test func throttleAndFile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("state.json")
        let output = directory.appendingPathComponent("output.json")
        let publisher = LocalFileSnapshotPublisher(url: output)
        let throttle = StatusLineThrottle(stateFile: state)
        let first = sample(10, age: 0)
        try await throttle.publishIfNeeded(first, to: publisher)
        try await throttle.publishIfNeeded(sample(10.49), to: publisher)
        #expect(try SyncedSnapshotEnvelope.decode(from: Data(contentsOf: output)) == first)
        #expect(!throttle.shouldPublish(sample(10, age: 59)))
        #expect(throttle.shouldPublish(sample(10, age: 60)))
        #expect(throttle.shouldPublish(sample(10, blocked: true)))
        #expect(throttle.shouldPublish(sample(10, plan: "ultra")))
        let old = try FileHandle(forReadingFrom: output)
        defer { try? old.close() }
        for changed in [sample(10.5), sample(10.5, shift: 1)] {
            try await throttle.publishIfNeeded(changed, to: publisher)
            for url in [output, state] {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
                #expect(try SyncedSnapshotEnvelope.decode(from: Data(contentsOf: url)) == changed)
            }
        }
        #expect(try SyncedSnapshotEnvelope.decode(from: old.readDataToEndOfFile()) == first)
    }

    @Test func accountDigestStorePersistsDigestOnlyWith0600() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("account-digest.json")
        let store = AccountDigestStore(url: url)
        #expect(store.load() == nil)
        #expect(throws: UsageError.self) { try store.save("user@example.test") }
        let digest = AccountIdentity.digest(provider: .antigravity, subject: "user@example.test")
        try store.save(digest)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let raw = try Data(contentsOf: url)
        let json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(Set(json.keys) == ["accountDigest"])
        #expect(!String(decoding: raw, as: UTF8.self).contains("@"))
        #expect(store.load() == digest)

        let symlink = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        #expect(AccountDigestStore(url: symlink).load() == nil)
    }

    @Test func cliStatusLineCachesDigestAndRefreshAttachesItOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let countFile = directory.appendingPathComponent("usage-count")
        let runner = try fake("""
        echo x >> "\(countFile.path)"
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.25},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.0}]}]}}}'
        """)
        let output = directory.appendingPathComponent("out.json")
        let state = directory.appendingPathComponent("state.json")
        let digestFile = directory.appendingPathComponent("digest.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let refreshNoDigest = try await CompanionService.run(
            arguments: ["refresh", "--output", output.path, "--digest-file", digestFile.path],
            runner: runner,
            now: now
        )
        #expect(refreshNoDigest == nil)
        let firstRefresh = try SyncedSnapshotEnvelope.decode(from: Data(contentsOf: output))
        #expect(firstRefresh.accountDigest == nil)
        #expect(firstRefresh.source == .cliUsage)
        #expect(firstRefresh.snapshot.windows.first?.isBlockedByParentWindow == true)
        #expect(try String(contentsOf: countFile, encoding: .utf8).split(separator: "\n").count == 1)

        let stdinWithEmail = Data("""
        {"plan_tier":"Google AI Pro","email":" Person@Example.Test ","extra_field":true,
         "quota":{"gemini-5h":{"remaining_fraction":0.5,"reset_in_seconds":120}}}
        """.utf8)
        let dryRunOutput = try await CompanionService.run(
            arguments: ["statusline", "--dry-run", "--state-file", state.path, "--digest-file", digestFile.path],
            stdin: { stdinWithEmail },
            runner: runner,
            now: now
        )
        let dryRunJSON = try #require(dryRunOutput)
        #expect(!dryRunJSON.contains("@"))
        let dryRunObject = try #require(JSONSerialization.jsonObject(with: Data(dryRunJSON.utf8)) as? [String: Any])
        #expect(dryRunObject["label"] == nil)
        #expect(Set(dryRunObject.keys) == ["schemaVersion", "provider", "accountDigest", "source", "snapshot", "exportedAt"])
        #expect(!FileManager.default.fileExists(atPath: state.path))
        #expect(!FileManager.default.fileExists(atPath: digestFile.path))

        _ = try await CompanionService.run(
            arguments: ["statusline", "--output", output.path, "--state-file", state.path, "--digest-file", digestFile.path],
            stdin: { stdinWithEmail },
            runner: runner,
            now: now
        )
        let expectedDigest = AccountIdentity.digest(provider: .antigravity, subject: "person@example.test")
        let statusLineEnvelope = try SyncedSnapshotEnvelope.decode(from: Data(contentsOf: output))
        #expect(statusLineEnvelope.accountDigest == expectedDigest)
        #expect(statusLineEnvelope.source == .statusLine)
        #expect(AccountDigestStore(url: digestFile).load() == expectedDigest)

        let stdinNoEmail = Data(#"{"quota":{"gemini-5h":{"remaining_fraction":0.2}}}"#.utf8)
        _ = try await CompanionService.run(
            arguments: ["statusline", "--output", output.path, "--state-file", state.path, "--digest-file", digestFile.path],
            stdin: { stdinNoEmail },
            runner: runner,
            now: now.addingTimeInterval(5)
        )
        #expect(AccountDigestStore(url: digestFile).load() == expectedDigest)

        _ = try await CompanionService.run(
            arguments: ["refresh", "--output", output.path, "--digest-file", digestFile.path],
            runner: runner,
            now: now.addingTimeInterval(10)
        )
        let secondRefresh = try SyncedSnapshotEnvelope.decode(from: Data(contentsOf: output))
        #expect(secondRefresh.accountDigest == expectedDigest)
        #expect(secondRefresh.source == .cliUsage)
        #expect(try String(contentsOf: countFile, encoding: .utf8).split(separator: "\n").count == 2)
        let rawEnvelope = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
        #expect(rawEnvelope["label"] == nil)

        let statusOutput = try await CompanionService.run(
            arguments: ["status", "--state-file", state.path, "--digest-file", digestFile.path],
            runner: runner
        )
        let statusText = try #require(statusOutput)
        #expect(statusText.contains("agy: 1.6.0 (ready)"))
        #expect(statusText.contains("lastPublish:"))
        #expect(statusText.contains("source=statusLine"))
        #expect(statusText.contains("accountDigest: cached"))
        #expect(!statusText.contains(expectedDigest))
        #expect(try String(contentsOf: countFile, encoding: .utf8).split(separator: "\n").count == 2)
    }

    @Test func cliSetupCheckAndArgumentValidation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("exit 0")
        let settingsDir = directory.appendingPathComponent(".gemini/antigravity-cli")
        let missingOutput = try await CompanionService.run(
            arguments: ["setup-check"],
            runner: runner,
            home: directory
        )
        let missingText = try #require(missingOutput)
        #expect(missingText.contains("1.6.0"))
        #expect(missingText.contains("ammo-companion statusline"))

        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        try Data(#"{"statusLine":{"command":"ammo-companion statusline"}}"#.utf8)
            .write(to: settingsDir.appendingPathComponent("settings.json"))
        let foundOutput = try await CompanionService.run(
            arguments: ["setup-check"],
            runner: runner,
            home: directory
        )
        let foundText = try #require(foundOutput)
        #expect(foundText.contains("Existing statusLine command found."))

        for bad in [
            ["statusline", "--label", "Work"],
            ["refresh", "--label", "Work"],
            ["refresh", "--min-interval", "10"],
            ["status", "--output", "/tmp/out.json"],
            ["setup-check", "--extra"],
            ["unknown"],
        ] {
            await #expect(throws: CompanionService.Failure.arguments) {
                _ = try await CompanionService.run(arguments: bad[...], runner: runner, home: directory)
            }
        }
    }
}
#endif
