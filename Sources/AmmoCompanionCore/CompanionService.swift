#if os(macOS)
import Foundation
import UsageKit

public enum CompanionService {
    public static let help = """
    ammo-companion statusline [--dry-run] [--output <path>] [--min-interval <seconds>] [--state-file <path>] [--digest-file <path>]
    ammo-companion refresh [--dry-run] [--output <path>] [--digest-file <path>]
    ammo-companion status [--state-file <path>] [--digest-file <path>]
    ammo-companion setup-check

    statusline reads agy JSON from stdin. refresh runs agy usage --json once.
    status reports agy readiness and local companion state without calling agy usage or syncing.
    Default destination is private CloudKit. --output writes a private local file instead.
    --dry-run prints normalized JSON without syncing or updating state.
    Set ANTIGRAVITY_CLI_PATH to override agy discovery.
    """

    public enum Failure: Error, Equatable {
        case arguments
        case settings
    }

    public enum Mode: Sendable, Equatable {
        case statusLine
        case refresh
        case status
    }

    public struct Options: Sendable, Equatable {
        public var dryRun = false
        public var output: URL?
        public var state: URL?
        public var digest: URL?
        public var interval: TimeInterval = 60

        public init(_ arguments: ArraySlice<String>, mode: Mode) throws {
            var args = arguments.makeIterator()
            while let flag = args.next() {
                if flag == "--dry-run", mode == .statusLine || mode == .refresh {
                    dryRun = true
                    continue
                }
                guard let value = args.next(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw Failure.arguments
                }
                switch flag {
                case "--output" where mode == .statusLine || mode == .refresh:
                    output = URL(fileURLWithPath: value)
                case "--state-file" where mode == .statusLine || mode == .status:
                    state = URL(fileURLWithPath: value)
                case "--digest-file":
                    digest = URL(fileURLWithPath: value)
                case "--min-interval" where mode == .statusLine:
                    guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else {
                        throw Failure.arguments
                    }
                    interval = seconds
                default:
                    throw Failure.arguments
                }
            }
        }
    }

    /// Executes one companion subcommand and returns optional stdout lines.
    public static func run(
        arguments: ArraySlice<String>,
        stdin: @Sendable () -> Data = { FileHandle.standardInput.readDataToEndOfFile() },
        runner: AntigravityCLIRunner = AntigravityCLIRunner(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        publisherOverride: (any TelemetryPublisher)? = nil
    ) async throws -> String? {
        guard let command = arguments.first, command != "--help", command != "-h" else {
            return help
        }
        switch command {
        case "setup-check":
            guard arguments.count == 1 else { throw Failure.arguments }
            return try await setupCheck(runner: runner, home: home)
        case "status":
            let options = try Options(arguments.dropFirst(), mode: .status)
            return await status(options: options, runner: runner)
        case "statusline":
            let options = try Options(arguments.dropFirst(), mode: .statusLine)
            return try await statusLine(
                input: stdin(),
                options: options,
                now: now,
                publisherOverride: publisherOverride
            )
        case "refresh":
            let options = try Options(arguments.dropFirst(), mode: .refresh)
            return try await refresh(
                options: options,
                runner: runner,
                now: now,
                publisherOverride: publisherOverride
            )
        default:
            throw Failure.arguments
        }
    }

    public static func statusLine(
        input: Data,
        options: Options,
        now: Date = Date(),
        publisherOverride: (any TelemetryPublisher)? = nil
    ) async throws -> String? {
        let reading = try AntigravityCLIParser.parseStatusLinePayload(input, fetchedAt: now)
        let digest = reading.accountIdentity?.subjectDigest
        let envelope = SyncedSnapshotEnvelope(
            provider: .antigravity,
            accountDigest: digest,
            source: .statusLine,
            snapshot: reading.snapshot,
            exportedAt: now
        )
        if options.dryRun {
            let encoded = String(decoding: try SyncedSnapshotEnvelope.encode(envelope), as: UTF8.self)
            if let output = options.output {
                try await LocalFileSnapshotPublisher(url: output).publish(envelope)
            }
            return encoded
        }
        let publisher = publisherOverride ?? defaultPublisher(output: options.output)
        let state = options.state ?? options.output?.appendingPathExtension("state.json") ?? StatusLineThrottle.defaultStateFile
        let throttle = StatusLineThrottle(stateFile: state, minInterval: options.interval)
        try await throttle.publishIfNeeded(envelope, to: publisher)
        if let digest {
            let digestStore = AccountDigestStore(url: options.digest ?? AccountDigestStore.defaultURL)
            try digestStore.save(digest)
        }
        return nil
    }

    public static func refresh(
        options: Options,
        runner: AntigravityCLIRunner = AntigravityCLIRunner(),
        now: Date = Date(),
        publisherOverride: (any TelemetryPublisher)? = nil
    ) async throws -> String? {
        let data = try await runner.usageReport()
        let snapshot = try AntigravityCLIParser.parseCLIUsageReport(data, fetchedAt: now)
        let digestStore = AccountDigestStore(url: options.digest ?? AccountDigestStore.defaultURL)
        let digest = digestStore.load()
        let envelope = SyncedSnapshotEnvelope(
            provider: .antigravity,
            accountDigest: digest,
            source: .cliUsage,
            snapshot: snapshot,
            exportedAt: now
        )
        if options.dryRun {
            let encoded = String(decoding: try SyncedSnapshotEnvelope.encode(envelope), as: UTF8.self)
            if let output = options.output {
                try await LocalFileSnapshotPublisher(url: output).publish(envelope)
            }
            return encoded
        }
        let publisher = publisherOverride ?? defaultPublisher(output: options.output)
        try await publisher.publish(envelope)
        return nil
    }

    public static func status(
        options: Options,
        runner: AntigravityCLIRunner = AntigravityCLIRunner()
    ) async -> String {
        let agyLine: String
        do {
            let version = try await runner.checkVersion()
            agyLine = "agy: \(version) (ready)"
        } catch {
            agyLine = "agy: unavailable (\(error))"
        }

        let stateURL = options.state ?? StatusLineThrottle.defaultStateFile
        let lastPublishLine: String
        if !FileManager.default.fileExists(atPath: stateURL.path) {
            lastPublishLine = "lastPublish: none"
        } else if (try? stateURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: stateURL),
                  let last = try? SyncedSnapshotEnvelope.decode(from: data) {
            let formatter = ISO8601DateFormatter()
            let timestamp = formatter.string(from: last.exportedAt)
            lastPublishLine = "lastPublish: \(timestamp) source=\(last.source.rawValue) windows=\(last.snapshot.windows.count)"
        } else {
            lastPublishLine = "lastPublish: invalid"
        }

        let digestStore = AccountDigestStore(url: options.digest ?? AccountDigestStore.defaultURL)
        let digestLine = digestStore.load() == nil ? "accountDigest: none" : "accountDigest: cached"
        return [agyLine, lastPublishLine, digestLine].joined(separator: "\n")
    }

    public static func setupCheck(
        runner: AntigravityCLIRunner = AntigravityCLIRunner(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async throws -> String {
        let version = try await runner.checkVersion()
        var lines = ["agy \(version) meets the 1.5.22 minimum."]
        let path = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if FileManager.default.fileExists(atPath: path.path) {
            guard (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: path),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw Failure.settings }
            if let config = settings["statusLine"] as? [String: Any],
               let command = config["command"] as? String, !command.isEmpty {
                lines.append(config["enabled"] as? Bool == false ? "statusLine is disabled." : "Existing statusLine command found.")
                return lines.joined(separator: "\n")
            }
        }
        lines.append("""
        Merge into ~/.gemini/antigravity-cli/settings.json with ammo-companion on PATH
        {
          "statusLine": {
            "type": "command",
            "command": "ammo-companion statusline",
            "stack_with_default": true
          }
        }
        """)
        return lines.joined(separator: "\n")
    }

    private static func defaultPublisher(output: URL?) -> any TelemetryPublisher {
        if let output { return LocalFileSnapshotPublisher(url: output) }
        return CloudKitSnapshotPublisher()
    }
}
#endif
