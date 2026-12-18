#if os(macOS)
import AmmoCompanionCore
import Foundation
import UsageKit

@main
struct Companion {
    static func main() async {
        do {
            if let output = try await CompanionService.run(arguments: CommandLine.arguments.dropFirst()) {
                print(output)
            }
        } catch {
            let message: String
            switch error {
            case CompanionService.Failure.arguments: message = CompanionService.help
            case CompanionService.Failure.settings: message = "Cannot inspect Antigravity settings."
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
}
#else
@main
struct Companion {
    static func main() { fatalError("ammo-companion can only run on macOS") }
}
#endif
