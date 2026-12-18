#if os(macOS)
import Darwin
import Foundation
import UsageKit

public protocol TelemetryPublisher: Sendable {
    func publish(_ envelope: SyncedSnapshotEnvelope) async throws
}

enum PrivateFileWriter {
    static func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Set permissions before writing any bytes and replace the destination in one rename.
        let temporary = parent.appendingPathComponent(".ammo-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

public struct LocalFileSnapshotPublisher: TelemetryPublisher {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func publish(_ envelope: SyncedSnapshotEnvelope) async throws {
        let data = try SyncedSnapshotEnvelope.encode(envelope)
        try PrivateFileWriter.write(data, to: url)
    }
}

#if canImport(CloudKit)
import CloudKit
import Security

public struct CloudKitSnapshotPublisher: TelemetryPublisher {
    public enum Failure: Error { case missingEntitlement, invalidProvider, saveFailed }

    public init() {}

    public func publish(_ envelope: SyncedSnapshotEnvelope) async throws {
        guard envelope.provider == .antigravity else { throw Failure.invalidProvider }
        let data = try SyncedSnapshotEnvelope.encode(envelope)
        let identifier = "iCloud.com.brandon.ammo"
        // CKContainer can raise an Objective-C exception for an unsigned SwiftPM binary.
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers.contains(identifier),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String],
              services.contains("CloudKit")
        else { throw Failure.missingEntitlement }

        let database = CKContainer(identifier: identifier).privateCloudDatabase
        let id = CKRecord.ID(recordName: "antigravity-\(envelope.accountDigest ?? "default")")
        let record = CKRecord(recordType: "SyncedAccountSnapshot", recordID: id)
        record["schemaVersion"] = envelope.schemaVersion
        record["provider"] = envelope.provider.rawValue
        record["accountDigest"] = envelope.accountDigest
        record["source"] = envelope.source.rawValue
        record["exportedAt"] = envelope.exportedAt
        record["payloadJSON"] = String(decoding: data, as: UTF8.self)
        let operation = CKModifyRecordsOperation(recordsToSave: [record])
        operation.savePolicy = .allKeys
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            operation.modifyRecordsResultBlock = { result in
                continuation.resume(with: result.mapError { _ in Failure.saveFailed })
            }
            database.add(operation)
        }
    }
}
#endif
#endif
