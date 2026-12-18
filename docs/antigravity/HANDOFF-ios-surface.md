# Handoff: Track B (`ag-ios-surface`)

**Branch:** `ag/ios-surface` (based on `feat/antigravity-telemetry` @ `c3a151f`)  
**Worktree:** `/Users/brandon/code/personal/ammo-worktrees/ag-ios-surface`  
**Contract:** `docs/antigravity/CONTRACT.md` (frozen §9 decisions D1–D9)

## Changes

### Shared sync & presentation (`Apps/iOS/Shared/`)
- **`AntigravitySyncClient.swift` (new):**
  - Defines frozen CloudKit schema constants (`iCloud.com.brandon.ammo`, private DB, default zone, record type `SyncedAccountSnapshot`, record names `antigravity-<digest>` or `antigravity-default`, field `payloadJSON`).
  - Decodes `payloadJSON` exclusively via `SyncedSnapshotEnvelope.decode(from:)` — never reads top-level CloudKit metadata fields and never references `label` (D3).
  - Validates `schemaVersion == 1`, `provider == .antigravity`, `snapshot.provider == .antigravity`, record-name/digest consistency, safe non-PII text (no `@` or control characters), finite `usedPercent` in `0...100`, absent `onDemand`/`bankedResets`/`isFreeTier`, and non-empty `windows` (empty `windows` throws `AntigravitySyncError.quotaNotReported` -> `UsageFailureKind.unavailable`, D5/D7).
  - D4 single-account merge: selects the newest `exportedAt` across valid records (tie-breaking on `snapshot.fetchedAt` then `recordName`), skipping invalid/unknown-schema records unless no valid record exists.
  - Live `CloudKitAntigravityFetcher` is guarded behind `#if !AMMO_WIDGET_EXTENSION && canImport(CloudKit)` so `AmmoWidgets` never links or calls CloudKit.
- **`SharedStore.swift`:**
  - Added `SyncedCommitResult` and `commitSyncedSnapshot(_:for:)`: atomically commits synced envelopes under `SharedStore.lock`, updates `StoredAccount.identity` from `envelope.accountDigest` without changing `account.id`, refuses strictly older `fetchedAt` snapshots (`keptNewer`), records usage history, and invalidates widgets once.
  - Zero schema changes to `StoredAccount` or `AccountState`, preserving Build 20 cache migration.
- **`UsageRefreshCoordinator.swift`:**
  - Routes `account.provider == .antigravity` before `provider(for:)` and before `KeychainStore.load(for:)`.
  - Runs CloudKit fetch via `executeAntigravity(account:reason:fetcher:)` (injectable for tests), honoring `RefreshLedgerStore` 60-second floor, adaptive cadence, and failure backoff (429 lane for `.rateLimited`).
  - After `commitSyncedSnapshot`, re-validates against `transition.account` (or ID check for `keptNewer`) so updating `identity` never triggers `AccountRemovedError`.
  - Guarded with `#if !AMMO_WIDGET_EXTENSION`; widgets stay cache-first and never touch CloudKit.
- **`WidgetAccountPresentation.swift`:**
  - D6: `WidgetProviderPanels.allProviders` is `[.codex, .claude, .cursor, .openRouter, .antigravity]`; `boardLimit = 4`; `providers` stays `[.codex, .claude, .cursor, .openRouter]` when Antigravity is not configured. When Antigravity is configured, `slots(states:order:)` picks the top four distinct providers in user account order (filling any unconfigured slots from `allProviders`).
  - Added `AntigravityCopy` with exact D7 copy (`"Antigravity doesn't report quota for this account."`) plus distinct copy for waiting/iCloud-unavailable/missing-entitlement/blocked states.
  - Updated `widgetAvailabilityText` and `widgetCompactAvailabilityText` for Antigravity states.
- **`ProviderLogo.swift`:**
  - Kept monochrome SF Symbol fallback (`circle.dotted.and.circle`) for `.antigravity` with explicit `.symbolRenderingMode(.monochrome)` and updated comment (no third-party assets).
- **`DemoModeStore.swift`:**
  - Added Antigravity sample account with the four canonical windows (`Gemini 5-hour`, `Gemini weekly`, `Claude/GPT 5-hour`, `Claude/GPT weekly`) and `onDemand: nil`.

### App onboarding & UI (`Apps/iOS/Ammo/`)
- **`Onboarding/AntigravityOnboardingView.swift` (new):**
  - Guides Mac companion setup (`ammo-companion setup-check`, optional `statusLine` JSON hook for `~/.gemini/antigravity-cli/settings.json`, `ammo-companion refresh`) with copy buttons.
  - No Google OAuth, no API key input, no Keychain entry, no `AccountMutationStore.begin(.adding)` (so `recoverPending()` never rolls back a credential-less Antigravity account).
  - Enforces D4 single-account behavior by updating the existing Antigravity account in place if one already exists, then triggers `store.refresh(ids:reason:)`.
- **`Onboarding/ProviderSignInSheet.swift`:**
  - Routed `.antigravity` to `AntigravityOnboardingView(reconnecting:)`.
- **`UI/ContentView.swift`:**
  - Updated empty-state copy to mention Antigravity.
  - Added `BlockedUsageWindowRow` honoring `isBlockedByParentWindow == true` with `"Blocked"` / `"Blocked by weekly limit"` (never hides or fabricates per-model bars).
  - Shows `"Companion Setup"` instead of `"Sign In Again"` for Antigravity accounts.
  - Renders `AntigravityCopy.refreshNotice` via `InlineStatusNotice` for Antigravity `.unavailable` (D7 copy, no retry button), waiting, iCloud-unavailable, and missing-entitlement states; passes `reconnect: nil` to `RefreshIssueNotice` for Antigravity.
- **`UI/SettingsView.swift`:**
  - Added **Antigravity Sync** section showing sync status and opening `AntigravityOnboardingView`.
  - Updated `AmmoPrivacyDisclosure` (`localData`, `providerProcessing`, and `nonAffiliation` including Google) to disclose private CloudKit sync with zero Google tokens/emails/raw CLI output.

### Widgets (`Apps/iOS/AmmoWidgets/`)
- **`WidgetViews.swift`:**
  - Added `WidgetUsageWindowRow` honoring `isBlockedByParentWindow == true`.
  - `SmallAccountView`: keeps `ViewThatFits` branch outside the builder (so `EmptyView` never matches); tries 4, 3, then 2 windows for Antigravity.
  - `MediumAccountView`: renders `"Blocked"` headline when `hero.isBlockedByParentWindow == true`, and lists the remaining Antigravity windows in the right ledger so all four pools are visible.
  - `ProviderListView` & `MediumAccountsView`: display `"Blocked"` and dimmed bar when `worst.isBlockedByParentWindow == true`.
  - `LargeProviderSection` (used by Large & XL board): expands window budget to `max(windowLimit, 4)` for `.antigravity`, honoring `isBlockedByParentWindow` and never fabricating per-model bars.
- **`Timelines.swift`:**
  - Added `AccountState.antigravityPlaceholder` with the four canonical pools. Timeline providers remain strictly cache-first (zero CloudKit imports/calls).

### Project config, entitlements & docs
- **`Apps/iOS/project.yml` & `Apps/iOS/Ammo/Ammo.entitlements`:**
  - Bumped `MARKETING_VERSION` to `0.2.0`, `CURRENT_PROJECT_VERSION` to `21`.
  - Added `com.apple.developer.icloud-container-identifiers: [iCloud.com.brandon.ammo]` and `com.apple.developer.icloud-services: [CloudKit]` on `Ammo` target only.
  - Added `SWIFT_ACTIVE_COMPILATION_CONDITIONS: AMMO_WIDGET_EXTENSION` on `AmmoWidgets` target.
  - Preserved `DEVELOPMENT_TEAM: JN24JD42L3`, `keychain-access-groups: [$(AppIdentifierPrefix)com.brandon.ammo.shared]`, and `AmmoKeychainAccessGroup: $(AppIdentifierPrefix)com.brandon.ammo.shared` in both `Info.plist` files.
  - `AmmoWidgets/AmmoWidgets.entitlements` has **no** CloudKit entitlement.
  - Both `PrivacyInfo.xcprivacy` files left unchanged (`NSPrivacyAccessedAPICategoryUserDefaults` reason `1C8F.1`).
- **`SPEC.md`**, **`ANTIGRAVITY_RESEARCH.md`**, **`docs/privacy-policy.md`:**
  - Documented Mac companion + private CloudKit sync, wire allowlist (no `label`), D1–D7 behaviors, `statusLine` still `UNVERIFIED-LIVE`, Build 21 / 0.2.0, Google non-affiliation, and private DB data deletion.

### Tests (`Apps/iOS/AmmoTests/`)
- Updated **`MIK92Tests.swift`**, **`MIK95Tests.swift`**, **`DemoModeTests.swift`**, and **`AppStoreReadinessUXTests.swift`** for D6 (`.antigravity` in `ProviderID.supported`, `onDemand == nil` in demo mode, Google in `nonAffiliation`, 4-panel default vs 5 `allProviders`).
- Added **`AntigravitySurfaceTests.swift`** covering D3 envelope decoding without `label`, record name/digest validation, invalid payload rejection, D4 newest-`exportedAt` merge & corrupt-record skipping, `UsageRefreshCoordinator` CloudKit sync without Keychain + `keptNewer` + `.quotaNotReported`, D6 XL board top-4 ordering with Antigravity, D7 copy, and Build 20 cache migration decoding.

## Assumptions About Track A's API

1. `ProviderID.supported` will become `[.claude, .codex, .cursor, .openRouter, .antigravity]` (D6). Note: Track B tests assume `.antigravity` is appended at index 4 (matching `MIK92Tests.swift`).
2. `SyncedSnapshotEnvelope` will remove `label` while keeping `schemaVersion = 1`, `provider`, `accountDigest?`, `source` (`.statusLine`/`.cliUsage`), `snapshot`, `exportedAt`, and `static func decode(from: Data) throws -> Self` (D3). Neither production code nor tests reference `label`.
3. `CloudKitSnapshotPublisher` writes `SyncedAccountSnapshot` records in `iCloud.com.brandon.ammo` private DB default zone with recordName `antigravity-<digest>` or `antigravity-default` and field `payloadJSON` holding the encoded envelope. Querying uses `NSPredicate(value: true)` — confirm `recordName` (or `SyncedAccountSnapshot` record type) is queryable in the CloudKit schema for the container.
4. `UsageError.quotaNotReported(String)` maps to `UsageFailureKind.unavailable` in `UsageFailureClassifier` (D7). iOS never references `UsageError.quotaNotReported` directly, so there is no compile coupling before Track A merges.
5. `AccountState` and `StoredAccount` JSON formats remain backward compatible with Build 20 (`tokensImported`, optional `identity`).
6. `statusLine` payload shape remains `UNVERIFIED-LIVE` (D2); iOS is agnostic to it as long as Track A emits canonical `SyncedSnapshotEnvelope` JSON.

## Deviations & Ownership Notes

1. **`Apps/iOS/Shared/UsageComponents.swift` not edited (outside Track B ownership list):**
   - `UsageFailureKind.refreshMessage(providerName:hasCachedSnapshot:)` and `UsageWindowRow` remain unchanged in `UsageComponents.swift`.
   - Antigravity D7 copy (`"Antigravity doesn't report quota for this account."`) and `isBlockedByParentWindow` rendering are implemented via `AntigravityCopy` (`WidgetAccountPresentation.swift`), `BlockedUsageWindowRow` (`ContentView.swift`), and `WidgetUsageWindowRow` (`WidgetViews.swift`).
   - Follow-up candidate post-merge: fold `AntigravityCopy.refreshNotice` and blocked-row rendering into `UsageComponents.swift` so `HistoryView.swift` (also outside Track B ownership) gets the exact D7 copy and blocked badge too.
2. **`Apps/iOS/Ammo/Models/AccountStore.swift` not edited (outside Track B ownership list):**
   - `AntigravityOnboardingView` inserts directly into `SharedStore` (avoiding `KeychainStore` and `AccountMutationStore.begin(.adding)`), then calls `store.refresh(ids:reason:)` so `AccountStore.states` reloads from `SharedStore.load()`.
3. **CloudKit `CKQuery` index assumption:**
   - `CloudKitAntigravityFetcher` queries `SyncedAccountSnapshot` with `NSPredicate(value: true)` and `desiredKeys: ["payloadJSON"]`. If the container disables `recordName` queryability in Production, switch to explicit `CKFetchRecordsOperation` with known record IDs or enable queryable index on `recordName` in CloudKit Dashboard.

## Verification Status

- **`plutil -lint`** on both `Info.plist`s, both `.entitlements`, and both `PrivacyInfo.xcprivacy`: **OK**.
- **Hard-rule grep** (`cloudcode-pa`, `envelope.label`, `.label"` in new files): **clean** (only comment documenting prohibition in `AntigravityOnboardingView.swift:8`).
- **`cd Apps/iOS && xcodegen`**: **Succeeded** (generated `Apps/iOS/Ammo.xcodeproj`, gitignored). Verified `MARKETING_VERSION: 0.2.0`, `CURRENT_PROJECT_VERSION: 21`, CloudKit entitlements on `Ammo` only, `AmmoKeychainAccessGroup: $(AppIdentifierPrefix)com.brandon.ammo.shared` preserved in both `Info.plist`s.
- **`xcodebuild test -project Apps/iOS/Ammo.xcodeproj -scheme Ammo -destination "platform=iOS Simulator,name=iPhone 17 Pro"`**: **Blocked / canceled by sandbox environment** (`Tool execution was canceled`, twice; `xcodebuild -version` returned `Xcode 27.0 / Build 27A5218g`). No workaround attempted. Orchestrator must run host `xcodebuild test` after merging Track A (which supplies `ProviderID.supported` update and `SyncedSnapshotEnvelope` without `label`).
- **Pre-merge note:** `AntigravitySurfaceTests` intentionally encodes envelopes **without** `label` (matching Track A's D3 change), and `MIK92Tests`/`MIK95Tests`/`DemoModeTests` expect `.antigravity` in `ProviderID.supported` (Track A's D6 change), so running `AmmoTests` requires Track A merged first.

## Reconciliation Needed With Track A

1. Confirm `ProviderID.supported` order is exactly `[.claude, .codex, .cursor, .openRouter, .antigravity]`.
2. Confirm `SyncedSnapshotEnvelope` removes `label` completely and accepts `payloadJSON` matching `AntigravitySurfaceTests.envelopeJSON`.
3. Confirm `CloudKitSnapshotPublisher` sets `recordID` to `antigravity-<digest>` or `antigravity-default` in `iCloud.com.brandon.ammo` private DB default zone and populates `payloadJSON` with UTF-8 JSON from `SyncedSnapshotEnvelope.encode(_:)`.
4. Confirm `SyncedAccountSnapshot` has `recordName` queryable in CloudKit Dashboard (Dev + Production) before live device test.
5. Run host `cd Apps/iOS && xcodegen && xcodebuild test -project Ammo.xcodeproj -scheme Ammo -destination 'platform=iOS Simulator,name=iPhone 17 Pro'` and root `swift test` after merging Track A + Track B.
6. Optional post-merge cleanup: move `AntigravityCopy.refreshNotice` and `isBlockedByParentWindow` handling into `Apps/iOS/Shared/UsageComponents.swift` so `HistoryView.swift` matches `ContentView.swift` and `AmmoWidgets`.
