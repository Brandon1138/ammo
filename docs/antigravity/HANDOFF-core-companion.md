# Handoff: `ag-core-companion` (Wave 1 Track A)

**Branch:** `ag/core-companion` (based on `feat/antigravity-telemetry` @ `c3a151f`)  
**Scope:** `UsageKit`, `AmmoCompanionCore`, `AmmoCompanion`, `Tests/UsageKitTests`, `Tests/AmmoCompanionTests`  
**Out of scope / untouched:** `Apps/*` (Track B owns iOS), `Sources/UsageKit/Notifications/*`, `Sources/UsageKit/AccountIdentity.swift`, `Sources/AmmoHarness/Harness.swift`, `Package.swift`

---

## 1. Changes per Orchestrator Decision (D1–D9)

- **D1 (Weekly exhausted / disabled blocks sibling 5-hour bucket):**
  - `Sources/UsageKit/AntigravityCLIParser.swift`: removed the `entry.bucket.disabled == true` gate when computing `isBlockedByParentWindow` on `.session` windows.
  - A `.weekly` bucket in the same group with `remaining_fraction <= 0.00001` (checked directly against `remainingFraction` rather than floating-point `usedPercent`) or `disabled == true` marks the sibling `.session` bucket `isBlockedByParentWindow = true`.
- **D2 (Tolerant `statusLine` parsing; `UNVERIFIED-LIVE`):**
  - `Sources/UsageKit/AntigravityCLIParser.swift`: `Status` ignores unknown keys and accepts missing optional `email` / `plan_tier` (`planTier`). Raw `email` is trimmed, lowercased, and SHA-256 hashed into `AccountIdentity` only; never persisted or published.
  - **Open follow-up:** Live `statusLine` stdin payload remains `UNVERIFIED-LIVE` and must be captured and re-verified against `AntigravityCLIParser.Status`.
  - `Bucket.reset(at:)` also checks `seconds.isFinite && seconds > 0`.
- **D3 (Remove `label` from `SyncedSnapshotEnvelope`):**
  - `Sources/UsageKit/Models.swift`: removed `label` property and `label:` initializer parameter from `SyncedSnapshotEnvelope`. Kept `currentSchemaVersion = 1`.
  - Wire fields: `schemaVersion`, `provider`, `accountDigest` (omitted when `nil`), `source`, `snapshot`, `exportedAt`.
  - `SyncedSnapshotEnvelope.validate()` enforces `provider == .antigravity`, `schemaVersion == 1`, `provider == snapshot.provider`, valid 64-char lowercase hex `accountDigest` when present, safe text (no `@` or control chars) in `snapshot.plan` and `window.label`, and `bankedResets == nil`, `onDemand == nil`, `isFreeTier == nil`.
  - `Sources/AmmoCompanionCore/TelemetryPublisher.swift`: removed `record["label"] = envelope.label` from `CloudKitSnapshotPublisher`.
  - `Sources/AmmoCompanionCore/StatusLineThrottle.swift`: removed `last.label == next.label` comparison.
  - `Sources/AmmoCompanionCore/CompanionService.swift`: removed `--label` flag (now rejected as invalid arguments).
- **D4 (Cross-source `accountDigest` caching):**
  - Added `Sources/AmmoCompanionCore/AccountDigestStore.swift`: persists only `{"accountDigest":"<64 lowercase hex>"}` to `~/.cache/ammo-companion/account-digest.json` (0600, atomic temp+rename write in 0700 dir via shared `PrivateFileWriter`; symlinks rejected on load; validated via `AccountIdentity.prehashed`).
  - `statusline` (non-`--dry-run`, after `publishIfNeeded` succeeds or is throttled) saves non-nil `accountDigest`; omitted `email` preserves existing cached digest.
  - `refresh` loads cached `accountDigest` and attaches it to the `cliUsage` envelope (or leaves it `nil`, keeping CloudKit record ID `antigravity-default`).
- **D5 (Omitted vs explicit `null` `remaining_fraction`):**
  - `Sources/UsageKit/AntigravityCLIParser.swift`: custom `Bucket.init(from:)` distinguishes omitted key (`nil` -> bucket dropped) from explicit JSON `null` (`malformedResponse`, even when sibling buckets are valid).
  - Invalid values (negative, `> 1`, non-finite, wrong type) still fail as `malformedResponse`.
  - All buckets omitted (or empty bucket list) throws `UsageError.quotaNotReported`.
- **D6 (`ProviderID.supported`):**
  - `Sources/UsageKit/Models.swift`: added `.antigravity` to `ProviderID.supported` (`[.claude, .codex, .cursor, .openRouter, .antigravity]`).
  - `Tests/UsageKitTests/AntigravityTests.swift`: updated assertion to expect `.antigravity` in `ProviderID.supported`.
- **D7 (`UsageError.quotaNotReported`):**
  - `Sources/UsageKit/Models.swift`: added `UsageError.quotaNotReported(String)` with description `"Quota not reported: \(detail)"`.
  - `Sources/UsageKit/UsageFailure.swift`: mapped `.quotaNotReported` to existing `UsageFailureKind.unavailable` (no new kind).
- **D8 & D9 (Error envelopes, runner forwarding, findings #2, #3, #5, #6, #10):**
  - **#2 & D8:** `checkStatus` returns immediately when trimmed, lowercased `status == "success"` (does not scan `response` for auth phrases on `SUCCESS`).
  - **#3 & D8:** Missing or non-`SUCCESS` `status` enters the error path, inspects top-level and nested `command` / `command.error` / `command.data` / `command.data.error` fields for auth markers (`notAuthenticated` with sanitized message), and otherwise throws `malformedResponse`.
  - `parseCLIUsageReport` requires `command.data` when `command` is present (and `groups` when `command` is absent), preventing empty `{"status":"SUCCESS"}` from mapping to `quotaNotReported`.
  - **#5:** Added `nonEmpty(_:)` trimming helper so empty/whitespace `displayName`, `name`, `window`, `id`, and `key` fall back cleanly instead of bypassing `??`.
  - **#6:** Deduplicates emitted `windows` by `LimitWindow.id` (`"\(kind.rawValue):\(label)"`), first wins. `statusLine` sorts dictionary entries by key before mapping so first-wins deduplication is deterministic.
  - **#10 & D8:** `AntigravityCLIRunner` forwards parsed `UsageError`s (`.notAuthenticated`, `.malformedResponse`, `.quotaNotReported`) on non-zero exit when stdout parses as a JSON object (`[String: Any]`). Non-JSON output (or unexpected `SUCCESS` payload with non-zero exit) stays `Failure.commandFailed`.
  - **#7:** Accepted as-is (`cliUsage` leaves `plan == nil`).

## 2. CLI Subcommands (`ammo-companion`)

All four subcommands live in `Sources/AmmoCompanionCore/CompanionService.swift` with `Sources/AmmoCompanion/Companion.swift` as a thin `@main` wrapper. There is no unattended polling loop anywhere.

- `ammo-companion statusline [--dry-run] [--output <path>] [--min-interval <seconds>] [--state-file <path>] [--digest-file <path>]` — reads `agy` statusLine JSON from stdin, throttles publish, caches prehashed `accountDigest` (0600, non-dry-run only).
- `ammo-companion refresh [--dry-run] [--output <path>] [--digest-file <path>]` — runs `agy usage --json` once and attaches cached `accountDigest` if present.
- `ammo-companion status [--state-file <path>] [--digest-file <path>]` — read-only check of `agy --version`, last published timestamp/source/window count, and `accountDigest: cached|none` (does not invoke `agy usage --json`, does not print raw digest, does not sync or write).
- `ammo-companion setup-check` — checks `agy --version` and reports whether `~/.gemini/antigravity-cli/settings.json` configures `statusLine`.

## 3. Public API Changes Track B Depends On

1. **`SyncedSnapshotEnvelope` (`Sources/UsageKit/Models.swift`):**
   - `label` property and initializer parameter **removed**.
   - `init(schemaVersion: Int = 1, provider: ProviderID, accountDigest: String? = nil, source: SyncedSnapshotSource, snapshot: UsageSnapshot, exportedAt: Date = Date())`
   - Wire keys: `schemaVersion`, `provider`, `accountDigest?`, `source`, `snapshot`, `exportedAt`.
   - `encode` / `decode` reject `provider != .antigravity`, `schemaVersion != 1`, `provider != snapshot.provider`, malformed `accountDigest`, `@`/control chars in `plan`/`window.label`, and populated `bankedResets`/`onDemand`/`isFreeTier`.
2. **CloudKit record (`Sources/AmmoCompanionCore/TelemetryPublisher.swift`):**
   - `"label"` record field removed. Record fields: `schemaVersion`, `provider`, `accountDigest`, `source`, `exportedAt`, `payloadJSON`.
   - Record ID remains `"antigravity-\(accountDigest ?? "default")"`, now unified across `statusline` and `refresh` when a digest has been cached.
3. **`UsageError` (`Sources/UsageKit/Models.swift`) & `UsageFailureClassifier` (`Sources/UsageKit/UsageFailure.swift`):**
   - New case: `UsageError.quotaNotReported(String)` -> `UsageFailureKind.unavailable`.
   - Description: `"Quota not reported: <detail>"`.
4. **`ProviderID.supported` (`Sources/UsageKit/Models.swift`):**
   - Now `[.claude, .codex, .cursor, .openRouter, .antigravity]`.
   - Track B must update iOS tests pinning the old 4-element list (`MIK92Tests`, `MIK95Tests`, `DemoModeTests`).

## 4. Tests Added / Updated

- `Tests/UsageKitTests/AntigravityTests.swift`:
  - Fixture-driven tests for all 6 fixtures in `Tests/UsageKitTests/Fixtures/`: `antigravity-usage-live`, `antigravity-weekly-exhausted`, `antigravity-missing-fraction`, `antigravity-workspace-info`, `antigravity-api-key-error`, `antigravity-statusline`.
  - Updated existing synthetic `cliUsage` payloads with `"status":"SUCCESS"`, removed `label:` from `SyncedSnapshotEnvelope`, flipped `ProviderID.supported` assertion.
  - Added tests for weekly block threshold (`0.00001` vs `0.00002` and `disabled: true`), explicit `null` alongside valid sibling (`cliUsage` and `statusLine`), empty-string fallbacks, deterministic first-wins dedupe, `SUCCESS` ignoring auth phrases in `response`, missing/non-`SUCCESS` status error paths + nested `command`/`command.data` error inspection, tolerant unknown keys on `statusLine`, exact `SyncedSnapshotEnvelope` wire keys, and all new `validate()` rejections.
- `Tests/UsageKitTests/UsageFailureTests.swift`:
  - Verifies `UsageError.quotaNotReported` maps to `.unavailable` and checks its description.
- `Tests/AmmoCompanionTests/CompanionTests.swift`:
  - Removed `label:` from test helper, added `"status":"SUCCESS"` to `valid()` fake `agy`.
  - Added fake-`agy` subprocess tests verifying non-zero exit forwards `.notAuthenticated`, `.malformedResponse`, and `.quotaNotReported`, while plain-text non-zero and `SUCCESS`-with-nonzero collapse to `Failure.commandFailed`.
  - Added `AccountDigestStore` tests (0600 mode, digest-only JSON, rejects email, rejects symlink).
  - Added `CompanionService` tests covering `statusline` stdin (email hashing, unknown keys, `--dry-run`, digest retention when later payload omits email), `refresh` (once-only `agy usage --json` call counter, attaches cached digest, `nil` before caching, no `label` key), `status` (no `usage --json` call, no raw digest printed), `setup-check` (temp home dir), and invalid CLI flags (including rejecting `--label`).

## 5. Verification & Test Status

Attempted inside standard sandbox on 2026-12-18 (Xcode beta / `MacOSX27.0.sdk` / Swift 6.0):

- **`swift build`** — **Blocked by sandbox (exit 1)**; no workaround attempted.
  - Decisive error: `error opening '/var/folders/dn/ts3sd7810lb9wv8j58h_3qrh0000gn/C/clang/ModuleCache/Swift-1N7IVK1GTUY9E.swiftmodule' for output: ... Operation not permitted`
- **`swift test`** — **Blocked by sandbox (exit 1)**; no workaround attempted.
  - Same `ModuleCache` `Operation not permitted` error.

Orchestrator host gate required:
```sh
swift build
swift test
```

No real `agy` binary, network endpoint, or Google/Antigravity credential/config was accessed.

## 6. Deviations & Notes

1. **`SyncedSnapshotEnvelope.validate()` extra allowlist checks:** Beyond D3's explicit `provider == .antigravity`, `validate()` also enforces `isSafeText` on `snapshot.plan` and `window.label`, plus `bankedResets == nil`, `onDemand == nil`, and `isFreeTier == nil` (aligned with CONTRACT.md §4.6). Confirm Track B tests do not pass non-nil values for those three fields when constructing Antigravity envelopes.
2. **Runner non-zero JSON guard:** `AntigravityCLIRunner` parses and forwards `UsageError` on non-zero exit only when stdout parses as a JSON object (`[String: Any]`), keeping plain-text/empty non-zero output and unexpected `SUCCESS` payloads on non-zero exit as `Failure.commandFailed` (prevents raw stderr/stdout leakage and preserves existing `nonzero` expectation).
3. **`--digest-file` optional flag & `CompanionService` extraction:** Added optional `--digest-file <path>` on `statusline`, `refresh`, and `status` (defaults to `~/.cache/ammo-companion/account-digest.json`) and placed CLI orchestration in `AmmoCompanionCore/CompanionService.swift` so `AmmoCompanionTests` can test all subcommands offline without fragile binary-path discovery.
4. **D2 `statusLine` payload:** Remains `UNVERIFIED-LIVE` as required by the contract.
5. **`status` subcommand output:** Prints `accountDigest: cached` or `accountDigest: none` rather than printing the digest string itself.
