import Foundation
import UsageKit

#if !AMMO_WIDGET_EXTENSION && canImport(CloudKit)
import CloudKit
#endif

/// Wire-level CloudKit contract shared with the macOS `ammo-companion`.
///
/// Only the main `Ammo` target fetches from CloudKit. `AmmoWidgets` stays
/// strictly cache-first and compiles without CloudKit fetching code.
enum AntigravityCloudKitSchema {
    static let containerIdentifier = "iCloud.com.brandon.ammo"
    static let recordType = "SyncedAccountSnapshot"
    static let defaultRecordName = "antigravity-default"
    static let digestRecordNamePrefix = "antigravity-"
    static let payloadField = "payloadJSON"
}

/// Minimal representation of one `SyncedAccountSnapshot` CloudKit record.
///
/// Only `recordName` and `payloadJSON` are carried across the sync boundary;
/// top-level CloudKit metadata fields are intentionally ignored so the signed
/// envelope JSON remains the single source of truth.
struct AntigravitySyncRecord: Sendable, Equatable {
    let recordName: String
    let payloadJSON: String
}

enum AntigravitySyncError: Error, UsageFailureRepresentable, Equatable, Sendable {
    case iCloudUnavailable
    case missingEntitlement
    case noSyncedSnapshot
    case quotaNotReported
    case invalidPayload
    case networkOffline
    case timedOut
    case rateLimited
    case cloudKitFailed

    var usageFailureKind: UsageFailureKind {
        switch self {
        case .iCloudUnavailable:
            .authentication
        case .missingEntitlement, .quotaNotReported:
            .unavailable
        case .noSyncedSnapshot, .cloudKitFailed:
            .serviceUnavailable
        case .invalidPayload:
            .invalidResponse
        case .networkOffline:
            .offline
        case .timedOut:
            .timedOut
        case .rateLimited:
            .rateLimited
        }
    }

    var persistedDiagnostic: String? {
        switch self {
        case .noSyncedSnapshot:
            AntigravitySyncClient.noSnapshotDiagnostic
        case .quotaNotReported:
            AntigravitySyncClient.quotaNotReportedDiagnostic
        case .iCloudUnavailable:
            AntigravitySyncClient.iCloudUnavailableDiagnostic
        case .missingEntitlement:
            AntigravitySyncClient.missingEntitlementDiagnostic
        case .invalidPayload, .networkOffline, .timedOut, .rateLimited, .cloudKitFailed:
            nil
        }
    }
}

protocol AntigravityCloudKitFetching: Sendable {
    func fetchRecords() async throws -> [AntigravitySyncRecord]
}

enum AntigravitySyncClient {
    static let noSnapshotDiagnostic = "antigravity_no_synced_snapshot"
    static let quotaNotReportedDiagnostic = "antigravity_quota_not_reported"
    static let iCloudUnavailableDiagnostic = "antigravity_icloud_unavailable"
    static let missingEntitlementDiagnostic = "antigravity_missing_entitlement"

    /// Validates that a CloudKit record name follows the frozen contract:
    /// `antigravity-default` or `antigravity-<64-char lowercase hex digest>`.
    static func isValidRecordName(_ recordName: String) -> Bool {
        if recordName == AntigravityCloudKitSchema.defaultRecordName {
            return true
        }
        guard recordName.hasPrefix(AntigravityCloudKitSchema.digestRecordNamePrefix) else {
            return false
        }
        let suffix = String(recordName.dropFirst(AntigravityCloudKitSchema.digestRecordNamePrefix.count))
        return AccountIdentity.prehashed(provider: .antigravity, digest: suffix) != nil
    }

    /// Decodes and validates a single record using `payloadJSON` exclusively.
    static func decodeEnvelope(from record: AntigravitySyncRecord) throws -> SyncedSnapshotEnvelope {
        guard isValidRecordName(record.recordName) else {
            throw AntigravitySyncError.invalidPayload
        }
        guard let data = record.payloadJSON.data(using: .utf8), !data.isEmpty else {
            throw AntigravitySyncError.invalidPayload
        }
        let envelope: SyncedSnapshotEnvelope
        do {
            envelope = try SyncedSnapshotEnvelope.decode(from: data)
        } catch {
            throw AntigravitySyncError.invalidPayload
        }
        try validate(envelope: envelope, recordName: record.recordName)
        return envelope
    }

    /// Defense-in-depth validation alongside `SyncedSnapshotEnvelope.decode(from:)`.
    static func validate(
        envelope: SyncedSnapshotEnvelope,
        recordName: String = AntigravityCloudKitSchema.defaultRecordName
    ) throws {
        guard envelope.schemaVersion == SyncedSnapshotEnvelope.currentSchemaVersion,
              envelope.provider == .antigravity,
              envelope.snapshot.provider == .antigravity
        else {
            throw AntigravitySyncError.invalidPayload
        }

        if let digest = envelope.accountDigest,
           AccountIdentity.prehashed(provider: .antigravity, digest: digest) == nil {
            throw AntigravitySyncError.invalidPayload
        }

        if recordName != AntigravityCloudKitSchema.defaultRecordName {
            guard recordName.hasPrefix(AntigravityCloudKitSchema.digestRecordNamePrefix) else {
                throw AntigravitySyncError.invalidPayload
            }
            let suffix = String(recordName.dropFirst(AntigravityCloudKitSchema.digestRecordNamePrefix.count))
            guard envelope.accountDigest == suffix else {
                throw AntigravitySyncError.invalidPayload
            }
        }

        if let plan = envelope.snapshot.plan, !isSafeText(plan) {
            throw AntigravitySyncError.invalidPayload
        }

        guard envelope.snapshot.onDemand?.isEmpty != false,
              envelope.snapshot.bankedResets == nil,
              envelope.snapshot.isFreeTier == nil
        else {
            throw AntigravitySyncError.invalidPayload
        }

        guard !envelope.snapshot.windows.isEmpty else {
            throw AntigravitySyncError.quotaNotReported
        }

        for window in envelope.snapshot.windows {
            guard !window.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  isSafeText(window.label),
                  window.usedPercent.isFinite,
                  (0...100).contains(window.usedPercent)
            else {
                throw AntigravitySyncError.invalidPayload
            }
        }
    }

    /// D4 single-account merge: across valid Antigravity records, the newest
    /// `exportedAt` wins. Invalid or unrecognized records are skipped unless
    /// no valid record exists.
    static func selectNewestEnvelope(
        from records: [AntigravitySyncRecord]
    ) throws -> SyncedSnapshotEnvelope {
        guard !records.isEmpty else {
            throw AntigravitySyncError.noSyncedSnapshot
        }

        var best: (recordName: String, envelope: SyncedSnapshotEnvelope)?
        var sawQuotaNotReported = false
        var sawInvalid = false

        for record in records {
            do {
                let envelope = try decodeEnvelope(from: record)
                if let current = best {
                    if isNewer(envelope, recordName: record.recordName,
                               than: current.envelope, recordName: current.recordName) {
                        best = (record.recordName, envelope)
                    }
                } else {
                    best = (record.recordName, envelope)
                }
            } catch AntigravitySyncError.quotaNotReported {
                sawQuotaNotReported = true
            } catch {
                sawInvalid = true
                AmmoLog.refresh.error("Skipped invalid Antigravity CloudKit record")
            }
        }

        if let best {
            return best.envelope
        }
        if sawQuotaNotReported {
            throw AntigravitySyncError.quotaNotReported
        }
        if sawInvalid {
            throw AntigravitySyncError.invalidPayload
        }
        throw AntigravitySyncError.noSyncedSnapshot
    }

    /// Fetches, validates, selects the newest Antigravity envelope, and commits
    /// it into the App Group `SharedStore` cache.
    @discardableResult
    static func fetchAndStore(
        accountID: UUID,
        fetcher: any AntigravityCloudKitFetching
    ) async throws -> SharedStore.SyncedCommitResult {
        let records = try await fetcher.fetchRecords()
        let envelope = try selectNewestEnvelope(from: records)
        return try SharedStore.commitSyncedSnapshot(envelope, for: accountID)
    }

    private static func isNewer(
        _ lhs: SyncedSnapshotEnvelope,
        recordName lhsName: String,
        than rhs: SyncedSnapshotEnvelope,
        recordName rhsName: String
    ) -> Bool {
        if lhs.exportedAt != rhs.exportedAt {
            return lhs.exportedAt > rhs.exportedAt
        }
        if lhs.snapshot.fetchedAt != rhs.snapshot.fetchedAt {
            return lhs.snapshot.fetchedAt > rhs.snapshot.fetchedAt
        }
        return lhsName < rhsName
    }

    private static func isSafeText(_ value: String) -> Bool {
        !value.contains("@") && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

#if !AMMO_WIDGET_EXTENSION && canImport(CloudKit)
struct CloudKitAntigravityFetcher: AntigravityCloudKitFetching {
    private static let maximumPages = 10

    func fetchRecords() async throws -> [AntigravitySyncRecord] {
        guard hasCloudKitEntitlement() else {
            throw AntigravitySyncError.missingEntitlement
        }

        let container = CKContainer(identifier: AntigravityCloudKitSchema.containerIdentifier)
        do {
            let status = try await container.accountStatus()
            guard status == .available else {
                throw AntigravitySyncError.iCloudUnavailable
            }

            let database = container.privateCloudDatabase
            let zoneID = CKRecordZone.default().zoneID
            let query = CKQuery(
                recordType: AntigravityCloudKitSchema.recordType,
                predicate: NSPredicate(value: true))
            let desiredKeys = [AntigravityCloudKitSchema.payloadField]

            var collected: [AntigravitySyncRecord] = []
            var page = try await database.records(
                matching: query,
                inZoneWith: zoneID,
                desiredKeys: desiredKeys)
            collect(page.matchResults, into: &collected)

            var pagesRead = 1
            while let cursor = page.queryCursor, pagesRead < Self.maximumPages {
                try Task.checkCancellation()
                page = try await database.records(
                    continuingMatchFrom: cursor,
                    desiredKeys: desiredKeys)
                collect(page.matchResults, into: &collected)
                pagesRead += 1
            }

            return collected
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AntigravitySyncError {
            throw error
        } catch let error as CKError {
            throw mapCloudKitError(error)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost,
                 .internationalRoamingOff, .dataNotAllowed:
                throw AntigravitySyncError.networkOffline
            case .timedOut:
                throw AntigravitySyncError.timedOut
            default:
                throw AntigravitySyncError.cloudKitFailed
            }
        } catch {
            throw AntigravitySyncError.cloudKitFailed
        }
    }

    private func collect(
        _ results: [(CKRecord.ID, Result<CKRecord, any Error>)],
        into collected: inout [AntigravitySyncRecord]
    ) {
        for (recordID, result) in results {
            guard case .success(let record) = result,
                  let payloadJSON = record[AntigravityCloudKitSchema.payloadField] as? String
            else { continue }
            collected.append(AntigravitySyncRecord(
                recordName: recordID.recordName,
                payloadJSON: payloadJSON))
        }
    }

    private func mapCloudKitError(_ error: CKError) -> any Error {
        switch error.code {
        case .operationCancelled:
            CancellationError()
        case .notAuthenticated, .permissionFailure:
            AntigravitySyncError.iCloudUnavailable
        case .networkUnavailable, .networkFailure:
            AntigravitySyncError.networkOffline
        case .requestRateLimited, .serviceUnavailable, .zoneBusy:
            AntigravitySyncError.rateLimited
        case .unknownItem:
            AntigravitySyncError.noSyncedSnapshot
        case .missingEntitlement:
            AntigravitySyncError.missingEntitlement
        default:
            AntigravitySyncError.cloudKitFailed
        }
    }

    private func hasCloudKitEntitlement() -> Bool {
        // Unsigned simulator/unit-test hosts lack iCloud entitlements; checking
        // avoids CKContainer raising an uncatchable Objective-C exception.
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            #if targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }
        guard let data = try? Data(contentsOf: url),
              let contents = String(data: data, encoding: .isoLatin1)
        else { return false }
        return contents.contains(AntigravityCloudKitSchema.containerIdentifier)
            && contents.contains("CloudKit")
    }
}
#endif
