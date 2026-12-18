import Foundation

public struct AntigravityStatusLineReading: Sendable, Equatable {
    public let snapshot: UsageSnapshot
    public let accountIdentity: AccountIdentity?
}

public enum AntigravityCLIParser {
    private static let malformed = UsageError.malformedResponse("Invalid or unavailable Antigravity quota")

    private struct Report: Decodable {
        struct Command: Decodable {
            let name: String
            let data: Groups?
        }
        struct Groups: Decodable {
            let groups: [Group]?
        }
        let command: Command?
        let groups: [Group]?
    }

    private struct Group: Decodable {
        let name, displayName: String?
        let buckets: [Bucket]?
    }

    private struct Bucket: Decodable {
        let id, bucketId, window, name, displayName, resetTime: String?
        let remainingFraction, resetInSeconds: Double?
        let disabled: Bool?

        func reset(at date: Date) -> Date? {
            if let resetTime,
               let absolute = (try? Date(resetTime, strategy: .iso8601))
                ?? (try? Date(resetTime, strategy: .iso8601.time(includingFractionalSeconds: true))) {
                return absolute
            }
            guard let seconds = resetInSeconds, seconds > 0 else { return nil }
            return date.addingTimeInterval(seconds)
        }
    }

    private struct Status: Decodable {
        let quota: [String: Bucket]
        let planTier: String?
        let identity: AccountIdentity?

        enum CodingKeys: CodingKey { case quota, planTier, email }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let subject = try fields.decodeIfPresent(String.self, forKey: .email)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            identity = subject.isEmpty ? nil : AccountIdentity(provider: .antigravity, subject: subject)
            planTier = try fields.decodeIfPresent(String.self, forKey: .planTier)
            quota = try fields.decode([String: Bucket].self, forKey: .quota)
        }
    }

    private static func read<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(type, from: data) }
        catch { throw malformed }
    }

    // Inspect error metadata before decoding groups. Failed commands may have a different data shape.
    private static func checkStatus(_ data: Data) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw malformed }
        let status = (root["status"] as? String)?.lowercased()
        let error = root["error"] as? [String: Any]
        let messages = [status, root["message"] as? String, root["response"] as? String,
                        root["error"] as? String, error?["message"] as? String, error?["code"] as? String]
            .compactMap { $0?.lowercased().replacingOccurrences(of: #"[_-]+"#, with: " ", options: .regularExpression) }
        let markers = ["gemini api key", "signed out", "sign in", "not signed in", "not logged in",
                       "log in", "logged out", "please login", "login required", "unauthenticated", "not authenticated", "authentication required"]
        if messages.contains(where: { message in markers.contains(where: message.contains) }) {
            throw UsageError.notAuthenticated("Sign in to Antigravity CLI with a supported account")
        }
        if let status, status != "success" { throw malformed }
    }

    public static func parseCLIUsageReport(_ data: Data, plan: String? = nil,
                                           fetchedAt: Date = Date()) throws -> UsageSnapshot {
        try checkStatus(data)
        let report = try read(Report.self, from: data)
        let groups: [Group]?
        if let command = report.command {
            guard command.name == "usage" else { throw malformed }
            groups = command.data?.groups
        } else {
            groups = report.groups
        }
        var entries = [Entry]()
        for group in groups ?? [] {
            for bucket in group.buckets ?? [] {
                entries.append(try Entry(bucket, group: group.displayName ?? group.name))
            }
        }
        return try snapshot(entries, plan: plan, at: fetchedAt)
    }

    public static func parseStatusLinePayload(_ data: Data, fetchedAt: Date = Date()) throws -> AntigravityStatusLineReading {
        let status = try read(Status.self, from: data)
        let entries = try status.quota.map { try Entry($1, key: $0) }
        return try AntigravityStatusLineReading(snapshot: snapshot(entries, plan: status.planTier, at: fetchedAt),
                                                accountIdentity: status.identity)
    }

    private struct Entry {
        let bucket: Bucket
        let group: String
        let kind: WindowKind
        let suffix: String
        let used: Double?

        var order: Int { group == "Gemini" ? 0 : group == "Claude/GPT" ? 1 : 2 }
        var windowOrder: Int { kind == .session ? 0 : kind == .weekly ? 1 : 2 }

        init(_ bucket: Bucket, group name: String? = nil, key: String? = nil) throws {
            self.bucket = bucket
            let id = key ?? bucket.bucketId ?? bucket.id ?? ""
            let title = bucket.displayName ?? bucket.name ?? id
            // Match complete time units so future 15h and biweekly buckets keep their own labels.
            let short = #/(?i)(?:^|[^a-z0-9])(?:5|five)[ _-]?h(?:ours?)?(?:$|[^a-z0-9])/#
            let weekly = #/(?i)(?:^|[^a-z0-9])week(?:ly)?(?:$|[^a-z0-9])/#
            let window = bucket.window ?? "\(id) \(title)"
            if window.contains(short) {
                kind = .session
                suffix = "5-hour"
            } else if window.contains(weekly) {
                kind = .weekly
                suffix = "weekly"
            } else {
                kind = .unknown
                suffix = title
            }

            let family = id.replacing(short, with: " ").replacing(weekly, with: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
            let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? family
            let normalized = raw.lowercased().filter { $0.isLetter || $0.isNumber }
            switch normalized {
            case "gemini", "geminimodels": group = "Gemini"
            case "3p", "thirdparty", "thirdpartymodels", "claudegpt", "claudegptmodels",
                 "claudeandgpt", "claudeandgptmodels": group = "Claude/GPT"
            default: group = raw
            }
            if let fraction = bucket.remainingFraction {
                guard fraction.isFinite, (0...1).contains(fraction) else { throw malformed }
                used = min(100, max(0, (1 - fraction) * 100))
            } else {
                used = nil
            }
        }
    }

    private static func snapshot(_ entries: [Entry], plan: String?, at date: Date) throws -> UsageSnapshot {
        let blocked = Set(entries.filter {
            $0.kind == .weekly && ($0.bucket.disabled == true || ($0.used ?? 0) >= 99.999)
        }.map(\.group))
        let sorted = entries.sorted {
            ($0.order, $0.group, $0.windowOrder, $0.suffix) < ($1.order, $1.group, $1.windowOrder, $1.suffix)
        }
        var windows = [LimitWindow]()
        for entry in sorted {
            guard let used = entry.used else { continue }
            let label = entry.group == entry.suffix ? entry.group : "\(entry.group) \(entry.suffix)"
            guard !entry.group.isEmpty, !entry.suffix.isEmpty, safe(label) else { throw malformed }
            let parent = entry.kind == .session && entry.bucket.disabled == true && blocked.contains(entry.group)
            windows.append(LimitWindow(kind: entry.kind, label: label, usedPercent: used,
                                       resetsAt: entry.bucket.reset(at: date), isBlockedByParentWindow: parent ? true : nil))
        }
        guard !windows.isEmpty, plan.map(safe) ?? true else { throw malformed }
        return UsageSnapshot(provider: .antigravity, plan: plan, windows: windows, fetchedAt: date)
    }

    private static func safe(_ text: String) -> Bool {
        !text.contains("@") && text.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
