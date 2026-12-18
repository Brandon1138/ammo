#if os(macOS)
import AmmoCompanionCore
import Foundation
import UsageKit

@main
struct Companion {
    static let help = """
    ammo-companion statusline [--dry-run] [--output <path>] [--label <name>] [--min-interval <seconds>] [--state-file <path>]
    ammo-companion refresh [--dry-run] [--output <path>] [--label <name>]
    ammo-companion setup-check

    statusline reads agy JSON from stdin. refresh runs agy usage --json once.
    Default destination is private CloudKit. --output writes a private local file instead.
    --dry-run prints normalized JSON without syncing or updating throttle state.
    Use a non-personal label. Set ANTIGRAVITY_CLI_PATH to override agy discovery.
    """

    enum Failure: Error { case arguments, settings }

    struct Options {
        var dryRun = false
        var output: URL?
        var state: URL?
        var interval: TimeInterval = 60
        var label = "Antigravity"

        init(_ arguments: ArraySlice<String>, hook: Bool) throws {
            var args = arguments.makeIterator()
            while let flag = args.next() {
                if flag == "--dry-run" { dryRun = true; continue }
                guard let value = args.next(), !value.isEmpty, !value.hasPrefix("--") else { throw Failure.arguments }
                switch flag {
                case "--output": output = URL(fileURLWithPath: value)
                case "--state-file" where hook: state = URL(fileURLWithPath: value)
                case "--min-interval" where hook:
                    guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else { throw Failure.arguments }
                    interval = seconds
                case "--label":
                    guard !value.contains("@"), value.rangeOfCharacter(from: .controlCharacters) == nil
                    else { throw Failure.arguments }
                    label = value
                default: throw Failure.arguments
                }
            }
        }
    }

    static func main() async {
        do { try await run() }
        catch {
            let message: String
            switch error {
            case Failure.arguments: message = help
            case Failure.settings: message = "Cannot inspect Antigravity settings."
            case CloudKitSnapshotPublisher.Failure.missingEntitlement:
                message = "CloudKit requires a signed companion with iCloud entitlements. Use --output or --dry-run locally."
            case let failure as AntigravityCLIRunner.Failure: message = "agy \(failure) (requires >= 1.5.22)"
            case let failure as UsageError: message = failure.description
            default: message = "Telemetry operation failed."
            }
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments.dropFirst()
        guard let command = args.first, command != "--help", command != "-h" else { print(help); return }
        if command == "setup-check", args.count == 1 {
            try await setup()
            return
        }
        let hook = command == "statusline"
        guard hook || command == "refresh" else { throw Failure.arguments }
        let options = try Options(args.dropFirst(), hook: hook)
        let snapshot: UsageSnapshot
        let digest: String?
        if hook {
            let reading = try AntigravityCLIParser.parseStatusLinePayload(FileHandle.standardInput.readDataToEndOfFile())
            snapshot = reading.snapshot
            digest = reading.accountIdentity?.subjectDigest
        } else {
            let data = try await AntigravityCLIRunner().usageReport()
            snapshot = try AntigravityCLIParser.parseCLIUsageReport(data)
            digest = nil
        }
        let envelope = SyncedSnapshotEnvelope(provider: .antigravity, accountDigest: digest,
                                              label: options.label, source: hook ? .statusLine : .cliUsage,
                                              snapshot: snapshot)
        if options.dryRun {
            print(String(decoding: try SyncedSnapshotEnvelope.encode(envelope), as: UTF8.self))
            if let output = options.output { try await LocalFileSnapshotPublisher(url: output).publish(envelope) }
            return
        }
        let publisher: any TelemetryPublisher
        if let output = options.output { publisher = LocalFileSnapshotPublisher(url: output) }
        else { publisher = CloudKitSnapshotPublisher() }

        if hook {
            let state = options.state ?? options.output?.appendingPathExtension("state.json")
            let throttle = state.map { StatusLineThrottle(stateFile: $0, minInterval: options.interval) }
                ?? StatusLineThrottle(minInterval: options.interval)
            try await throttle.publishIfNeeded(envelope, to: publisher)
        } else {
            try await publisher.publish(envelope)
        }
    }

    static func setup() async throws {
        let runner = AntigravityCLIRunner()
        let version = try await runner.checkVersion()
        print("agy \(version) meets the 1.5.22 minimum.")
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if FileManager.default.fileExists(atPath: path.path) {
            guard (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: path),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw Failure.settings }
            if let config = settings["statusLine"] as? [String: Any],
               let command = config["command"] as? String, !command.isEmpty {
                print(config["enabled"] as? Bool == false ? "statusLine is disabled." : "Existing statusLine command found.")
                return
            }
        }
        print("""
        Merge into ~/.gemini/antigravity-cli/settings.json with ammo-companion on PATH
        {
          "statusLine": {
            "type": "command",
            "command": "ammo-companion statusline",
            "stack_with_default": true
          }
        }
        """)
    }
}
#else
@main
struct Companion {
    static func main() { fatalError("ammo-companion can only run on macOS") }
}
#endif
