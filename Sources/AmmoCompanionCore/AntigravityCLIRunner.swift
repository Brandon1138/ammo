#if os(macOS)
import Darwin
import Foundation
import UsageKit

public struct AntigravityCLIRunner: Sendable {
    public enum Failure: Error, Equatable {
        case missingExecutable, unsupportedVersion, launchFailed, timedOut, outputTooLarge, commandFailed
    }

    private let environment: [String: String]
    private let timeout: TimeInterval
    private let home: URL

    public init(environment: [String: String]? = nil, timeout: TimeInterval = 90,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let keys = ["PATH", "HOME", "USER", "LANG", "TMPDIR", "ANTIGRAVITY_CLI_PATH"]
        self.environment = environment ?? Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            getenv(key).map { (key, String(cString: $0)) }
        })
        self.timeout = timeout
        self.home = home
    }

    public func executable() throws -> URL {
        let candidates: [String]
        if let explicit = environment["ANTIGRAVITY_CLI_PATH"] {
            candidates = [explicit]
        } else {
            candidates = [home.appendingPathComponent(".local/bin/agy").path]
                + (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/agy" }
        }
        let manager = FileManager.default
        for path in candidates where !path.isEmpty {
            var directory: ObjCBool = false
            if manager.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
               manager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        throw Failure.missingExecutable
    }

    public func checkVersion() async throws -> String {
        try await version(of: executable())
    }

    private func version(of url: URL) async throws -> String {
        let output = try await execute(url, ["--version"])
        let text = String(decoding: output, as: UTF8.self)
        guard let match = text.firstMatch(of: /\bv?(\d+)\.(\d+)\.(\d+)(-[\w.-]+)?\b/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3),
              (major, minor, patch) > (1, 5, 22) || ((major, minor, patch) == (1, 5, 22) && match.4 == nil)
        else { throw Failure.unsupportedVersion }
        return "\(major).\(minor).\(patch)"
    }

    public func usageReport() async throws -> Data {
        let url = try executable()
        _ = try await version(of: url)
        return try await execute(url, ["usage", "--json"])
    }

    private func execute(_ url: URL, _ arguments: [String]) async throws -> Data {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw Failure.timedOut }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }

        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging([
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false"
        ]) { _, forced in forced }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw Failure.launchFailed }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        do { try process.run() } catch { throw Failure.launchFailed }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? reader.close()
        }

        // Drain as the child writes. Never block on EOF (a descendant can inherit the pipe).
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 1_048_576 else { throw Failure.outputTooLarge }
                output.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && !process.isRunning {
                break
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw Failure.commandFailed
            } else {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        guard process.terminationStatus == 0 else {
            if arguments.first == "usage",
               (try? JSONSerialization.jsonObject(with: output)) is [String: Any] {
                do { _ = try AntigravityCLIParser.parseCLIUsageReport(output) }
                catch let error as UsageError { throw error }
            }
            throw Failure.commandFailed
        }
        return output
    }
}
#endif
