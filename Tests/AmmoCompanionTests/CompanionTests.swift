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
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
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
        let runner = try fake(#"echo '{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}'"#)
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

    @Test func nonzero() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try fake("echo private@example.test; exit 9", version: "1.5.22")
        await #expect(throws: Runner.Failure.commandFailed) { try await runner.usageReport() }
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
        return SyncedSnapshotEnvelope(provider: .antigravity, label: "Work", source: .statusLine,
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
}
#endif
