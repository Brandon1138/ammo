# Antigravity Telemetry Data Contract (Frozen for Wave 1)

**Status:** Frozen Wave 1 contract (Phase 0 / `ag-scout`)  
**Baseline commit:** `17b1dbf` (on top of `main` `346dd32`)  
**Live CLI capture:** `agy 1.6.0` (`agy usage --json`), verified 2026-12-18 (no PII present)  
**statusLine capture:** `UNVERIFIED-LIVE` (derived from `17b1dbf` and `ANTIGRAVITY_RESEARCH.md`)

This document freezes the data contract between `agy` (macOS CLI), `UsageKit` (`AntigravityCLIParser`, normalized models, `SyncedSnapshotEnvelope`), `ammo-companion`, and the Wave 1 iOS/sync implementation.

---

## 1. Fixtures

All fixtures live under `Tests/UsageKitTests/Fixtures/` and are bundled into `UsageKitTests` via `resources: [.copy("Fixtures")]` in `Package.swift`. None contain emails, tokens, or account identifiers.

| Fixture | Provenance | Purpose |
| --- | --- | --- |
| `antigravity-usage-live.json` | **LIVE-VERIFIED** (`agy 1.6.0` verbatim) | Primary `agy usage --json` capture: 2 groups, 4 buckets, `status: "SUCCESS"`. |
| `antigravity-weekly-exhausted.json` | **SYNTHETIC** | Weekly bucket at `remaining_fraction: 0.0`, 5h bucket at `0.52`, **no `disabled` field** (mirrors live `agy 1.6.0` field set). |
| `antigravity-missing-fraction.json` | **SYNTHETIC** | Mixed omitted `remaining_fraction` (`gemini-5h` and `3p-weekly` omitted; `gemini-weekly` and `3p-5h` present). |
| `antigravity-workspace-info.json` | **SYNTHETIC** | Informational-only Workspace response (`status: "SUCCESS"`, `groups: [{ "name": "Workspace", "buckets": [] }]`). |
| `antigravity-api-key-error.json` | **SYNTHETIC** | Non-`SUCCESS` error response when `GEMINI_API_KEY` is used (`status: "ERROR"`, nested `error.code`/`error.message`, auth text in `response`). |
| `antigravity-statusline.json` | **SYNTHETIC (`UNVERIFIED-LIVE`)** | Hook stdin shape inferred from `17b1dbf` (`AntigravityCLIParser.swift:44-59`). Deliberately omits `email`. |

---

## 2. Frozen Upstream Schemas

### 2.1 `agy usage --json` (`cliUsage`) — LIVE-VERIFIED (`agy 1.6.0`)

Path: `envelope -> command.data.groups[] -> buckets[]`

```jsonc
{
  "status": "SUCCESS",                   // string; non-"SUCCESS" is an error envelope
  "command": {
    "name": "usage",                     // must equal "usage" when command is present
    "data": {
      "description": "...",              // informational prose; ignored
      "groups": [
        {
          "name": "Gemini Models",       // or "Claude and GPT models"; optional displayName alias
          "description": "...",          // lists included models; MUST NOT become per-model bars
          "buckets": [
            {
              "id": "gemini-weekly",     // string; live IDs: gemini-weekly, gemini-5h, 3p-weekly, 3p-5h
              "name": "Weekly Limit Remaining",
              "description": "...",      // human prose; ignored
              "window": "weekly",        // "weekly" | "5h" | future unknown strings
              "remaining_fraction": 0.8002902269363403, // optional Double in [0, 1]
              "reset_time": "2026-12-25T15:31:17Z"      // optional ISO-8601 UTC timestamp
            }
          ]
        }
      ]
    }
  },
  "response": "...",                     // tab-separated CLI summary text; ignored for quota math
  "conversation_id": "",                 // ignored
  "duration_seconds": 0,                 // ignored
  "num_turns": 0,                        // ignored
  "usage": {                             // session token counters (all 0 in usage command); ignored
    "cache_read_tokens": 0,
    "input_tokens": 0,
    "output_tokens": 0,
    "thinking_tokens": 0,
    "total_tokens": 0
  }
}
```

Key observations from the live `agy 1.6.0` payload:
- No `plan` / `plan_tier` field is emitted by `agy usage --json`.
- No `disabled` field is emitted on normal buckets.
- No `reset_in_seconds` field is emitted; `reset_time` is RFC 3339 / ISO-8601 UTC (`Z`).
- `buckets[]` arrives in `[weekly, 5h]` order; Ammo normalizes output order to `[5-hour, weekly]`.
- `groups[].description` enumerates individual models (`Gemini Neon`, `Gemini Carbon`, `Gemini Helium`, `Gemini Hydrogen`, `Orchestrator (Neon)`, `Orchestrator (Carbon)`, `Claude Opus 5.5`, `Claude Sonnet 5.5`). All models inside a group share one pool and never get separate bars.
- Direct `{ "groups": [...] }` without `command` is also accepted by `17b1dbf` for synthetic/compat inputs (`AntigravityCLIParser.swift:92-94`).

### 2.2 `statusLine` stdin payload (`statusLine`) — `UNVERIFIED-LIVE`

No live `statusLine` payload was captured in Phase 0. The shape below is derived solely from `17b1dbf` (`Sources/UsageKit/AntigravityCLIParser.swift:44-59`) and `ANTIGRAVITY_RESEARCH.md` (which does not document a live `statusLine` schema either). **Wave 1 must treat this shape as provisional until captured live.**

```jsonc
{
  "plan_tier": "Google AI Pro",          // optional string (accepted as plan_tier or planTier)
  "email": "<omitted in fixtures>",      // optional string; trimmed, lowercased, SHA-256 hashed locally; NEVER persisted or synced raw
  "quota": {
    "gemini-weekly": {
      "remaining_fraction": 0.8,         // optional Double in [0, 1]
      "reset_time": "2026-12-25T15:31:17Z", // optional ISO-8601 (preferred over reset_in_seconds)
      "reset_in_seconds": 3120,          // optional positive Double relative to fetchedAt
      "disabled": false                  // optional Bool
    }
  }
}
```

---

## 3. Mapping to `UsageKit` Types

- `ProviderID.antigravity` (`rawValue: "antigravity"`, `displayName: "Antigravity"`).
  - Remains excluded from `ProviderID.supported` until Wave 1 finishes iOS ingestion/UI (`Sources/UsageKit/Models.swift:14`, asserted in `Tests/UsageKitTests/AntigravityTests.swift:148`, `Apps/iOS/AmmoTests/MIK92Tests.swift:14`, `MIK95Tests.swift:60-61`).
- `UsageSnapshot`:
  - `provider`: `.antigravity`
  - `plan`: caller-supplied `plan` for `cliUsage` (live payload emits none, so `nil`), or `plan_tier` for `statusLine`
  - `windows`: sorted `[LimitWindow]`
  - `bankedResets`: `nil`
  - `onDemand`: `nil`
  - `isFreeTier`: `nil`
  - `fetchedAt`: capture timestamp (`Date`)
- `LimitWindow`:
  - `usedPercent`: `min(100, max(0, (1 - remaining_fraction) * 100))` (reject non-finite or outside `0...1`)
  - `remainingPercent`: derived (`min(100, max(0, 100 - usedPercent))`)
  - `resetsAt`: parsed ISO-8601 `reset_time` (whole or fractional seconds), else `fetchedAt + reset_in_seconds` when `reset_in_seconds > 0`, else `nil`
  - `isBlockedByParentWindow`: `true` when blocked by exhausted/disabled weekly parent (see §4.1), else `nil`
  - `id`: `"\(kind.rawValue):\(label)"`

### Canonical Display Labels and Sort Order

| Upstream Group (`name` / `displayName`) | Normalized Group | Upstream `window` / `id` | `WindowKind` | Display Label | Sort Key |
| --- | --- | --- | --- | --- | --- |
| `Gemini Models` (`gemini`, `geminimodels`) | `Gemini` | `5h` / `gemini-5h` | `.session` | `Gemini 5-hour` | `(0, "Gemini", 0, "5-hour")` |
| `Gemini Models` (`gemini`, `geminimodels`) | `Gemini` | `weekly` / `gemini-weekly` | `.weekly` | `Gemini weekly` | `(0, "Gemini", 1, "weekly")` |
| `Claude and GPT models` (`3p`, `thirdparty`, `thirdpartymodels`, `claudegpt`, `claudegptmodels`, `claudeandgpt`, `claudeandgptmodels`) | `Claude/GPT` | `5h` / `3p-5h` | `.session` | `Claude/GPT 5-hour` | `(1, "Claude/GPT", 0, "5-hour")` |
| `Claude and GPT models` | `Claude/GPT` | `weekly` / `3p-weekly` | `.weekly` | `Claude/GPT weekly` | `(1, "Claude/GPT", 1, "weekly")` |
| Any other group | trimmed raw name | unknown window | `.unknown` | `<Group> <bucket title>` (or `<Group>` if equal) | `(2, raw, 2, title)` |

**Rule:** Never emit separate bars for individual models listed in `groups[].description` (e.g., Neon, Carbon, Helium, Hydrogen, Orchestrator, Opus, Sonnet).

### Live Fixture Expected Normalized Output (`antigravity-usage-live.json`)

| Order | `label` | `kind` | `remaining_fraction` | `usedPercent` | CLI `response` % | `resetsAt` (UTC) | `isBlockedByParentWindow` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0 | `Gemini 5-hour` | `.session` | `0.23116086423397064` | `76.8839135766` | `23%` left | `2026-12-18T20:31:17Z` | `nil` |
| 1 | `Gemini weekly` | `.weekly` | `0.8002902269363403` | `19.9709773064` | `80%` left | `2026-12-25T15:31:17Z` | `nil` |
| 2 | `Claude/GPT 5-hour` | `.session` | `0.5352782607078552` | `46.4721739292` | `54%` left | `2026-12-18T23:45:39Z` | `nil` |
| 3 | `Claude/GPT weekly` | `.weekly` | `0.7676391005516052` | `23.2360899448` | `77%` left | `2026-12-25T18:45:39Z` | `nil` |

---

## 4. Behavioral Rules and `17b1dbf` Coverage

### 4.1 Weekly-exhausted parent blocking (`isBlockedByParentWindow`)
- **Contract rule:** Within the same group, if the `.weekly` bucket is exhausted (`remaining_fraction <= 0.00001`, i.e., `usedPercent >= 99.999`) or `disabled == true`, the sibling `.session` (`5-hour`) bucket must be marked `isBlockedByParentWindow = true`, regardless of whether the CLI included a `disabled: true` flag on the 5-hour bucket.
- **`17b1dbf` status (MISMATCH):** `Sources/UsageKit/AntigravityCLIParser.swift:160-162` computes `blocked` correctly, but line `171` gates `parent` on `entry.bucket.disabled == true`. Because live `agy 1.6.0` payloads omit `disabled`, `antigravity-weekly-exhausted.json` will leave `Gemini 5-hour` with `isBlockedByParentWindow == nil`.
- **Wave 1 action:** Remove the mandatory `entry.bucket.disabled == true` gate at `Sources/UsageKit/AntigravityCLIParser.swift:171` (or confirm live how `agy` represents an exhausted weekly limit; if `5h` can still be unblocked when weekly is 0, revise both test and rule from live evidence).

### 4.2 Omitted `remaining_fraction` = unavailable (never 0% used)
- **Contract rule:** An omitted (or absent) `remaining_fraction` means the bucket is unavailable. It must **never** default to `0%` used or `100%` remaining. Explicitly present non-numeric, `null`, negative, `> 1`, or non-finite values fail as `UsageError.malformedResponse`.
  - Mixed payloads (some buckets have `remaining_fraction`, some omit it) keep only authoritative buckets in `windows` (or emit an explicit optional unavailability marker if `LimitWindow` is extended in Wave 1).
  - All-omitted payloads fail as unavailable/malformed rather than emitting zeroed windows.
- **`17b1dbf` status (PARTIAL):**
  - Correctly avoids converting omitted `remaining_fraction` to `0%` (`AntigravityCLIParser.swift:153-155, 168`).
  - Correctly rejects `-0.01`, `1.01`, `NaN`, `"Infinity"`, and `true` as `malformedResponse` (`AntigravityCLIParser.swift:61-66, 150-152`). Note that JSON `null` decodes to `nil` in Swift `Decodable`: `AntigravityTests.swift:46` passes for `"null"` only because the single-bucket payload yields an empty `windows` array (`line 175`), not because explicit `null` is rejected when a valid sibling bucket exists.
  - Because `LimitWindow.usedPercent` is non-optional `Double` (`Models.swift:41`), omitted buckets are silently dropped rather than shown as "Unavailable".
  - Subtle case: a weekly bucket with `disabled: true` and omitted `remaining_fraction` is still added to `blocked` (`AntigravityCLIParser.swift:161`) even though the weekly bucket itself is omitted from `windows`.
- **Wave 1 action:** Decide whether dropped buckets should be surfaced as "Unavailable" in UI (requires optional/state representation on `LimitWindow` or metadata on `UsageSnapshot`), and explicitly reject explicit JSON `null` for `remaining_fraction` even when sibling buckets are valid if strict schema validation is desired.

### 4.3 Workspace informational-only responses
- **Contract rule:** Workspace/organization responses that succeed without individual percentage quota buckets (e.g., `antigravity-workspace-info.json`) must never render `0%` used and must be distinguishable from corrupt JSON so UI can display an honest informational state (e.g., "Managed by Workspace; individual limits unavailable").
- **`17b1dbf` status (GAP):** `AntigravityCLIParser.swift:175` throws generic `UsageError.malformedResponse("Invalid or unavailable Antigravity quota")` (tested at `AntigravityTests.swift:51-55`).
- **Wave 1 action:** Add a dedicated `UsageError` case (or typed parser result) for informational/no-bucket Workspace responses, while keeping corrupt JSON under `malformedResponse`.

### 4.4 `GEMINI_API_KEY`, error, and non-`SUCCESS` responses
- **Contract rule:**
  - Any response with `status` present and case-insensitively `!= "success"` is a failure, never a valid snapshot.
  - Auth/mode errors (`GEMINI_API_KEY`, signed out, sign in, login required, unauthenticated, etc.) in `status`, `message`, `response`, `error` (string or object `code`/`message`), or nested `command.data` must throw `UsageError.notAuthenticated` with a sanitized message (never raw provider text or emails).
  - Non-auth non-`SUCCESS` responses should surface a distinct failure category (not conflated with `notAuthenticated` or corrupt JSON).
  - Do **not** scan free-form `response` text for auth phrases when `status == "SUCCESS"` (avoids false positives if informational text mentions "sign in" or "log in").
- **`17b1dbf` status (PARTIAL / MISMATCH):**
  - Handles top-level `GEMINI_API_KEY` and auth markers in `AntigravityCLIParser.swift:69-80` (passes `antigravity-api-key-error.json`).
  - Scans `root["response"]` unconditionally even when `status == "SUCCESS"` (`AntigravityCLIParser.swift:73`).
  - Does not inspect nested `command.data` or `command.error` for error metadata.
  - Allows omitted `status` field without error (`AntigravityCLIParser.swift:81`).
  - Maps non-auth non-`SUCCESS` statuses to generic `malformedResponse` (`AntigravityCLIParser.swift:81`).
  - `AntigravityCLIRunner.swift:113-121` only preserves `UsageError.notAuthenticated` on non-zero exit; other error JSON collapses to `Failure.commandFailed`.
- **Wave 1 action:** Gate `response` marker scanning on `status != "success"`, inspect `command.data` error fields, separate non-auth CLI failure from `malformedResponse`, and decide whether missing `status` should remain accepted for compat payloads.

### 4.5 Unknown extra groups and buckets (forward compatibility)
- **Contract rule:** Unknown top-level JSON fields, unknown `groups[]` entries, and unknown `buckets[]` window strings must never crash or break parsing of known groups/buckets. Unknown groups sort after `Gemini` and `Claude/GPT` alphabetically; unknown buckets use `WindowKind.unknown` and sort after `.session` and `.weekly`. Never silently collapse distinct durations (e.g., `15h`, `biweekly`) into `5-hour` or `weekly`.
- **`17b1dbf` status (IMPLEMENTED, minor edge cases):**
  - Extra JSON fields (`description`, `response`, `conversation_id`, `duration_seconds`, `num_turns`, `usage`) are ignored cleanly.
  - Word-boundary regexes prevent `15h`/`biweekly` from matching `5h`/`weekly` (`AntigravityCLIParser.swift:126-128`).
  - Minor edge cases:
    - `bucket.window == ""` (empty string) prevents fallback to `"\(id) \(title)"` (`AntigravityCLIParser.swift:128`).
    - `group.name == ""` (empty string) prevents fallback to `family` (`AntigravityCLIParser.swift:142`).
    - Duplicate `(kind, label)` buckets are not deduplicated, which can collide on `LimitWindow.id` (`Models.swift:46`).
    - `title` (`buckets[].name`) for unknown buckets uses full prose strings like `"Monthly Limit Remaining"` as `suffix` without trimming.

### 4.6 `SyncedSnapshotEnvelope` allowlist (what may leave the Mac)
- **Contract rule:** Only normalized usage data and non-PII metadata may leave the Mac:
  1. Normalized `UsageSnapshot` JSON (`provider`, optional `plan`, `windows[]` with `kind`, `label`, `usedPercent`, optional `resetsAt`, optional `isBlockedByParentWindow`, `fetchedAt`)
  2. Pre-hashed `AccountIdentity` digest (`accountDigest`, optional 64-char lowercase hex SHA-256 of `"ammo.account-identity.v1|antigravity|<trimmed-lowercased-subject>"`)
  3. Timestamp (`exportedAt`, ISO-8601 whole-second UTC via `UsageCacheCodec`)
  4. Source tag (`source`: `"statusLine"` | `"cliUsage"`)
  5. Envelope metadata strictly required for decoding (`schemaVersion: 1`, `provider: "antigravity"`)
  - **Nothing else** may leave the Mac: no raw email, no OAuth token, no raw `agy` stdout, no `conversation_id`, no `response` text, no local paths.
- **`17b1dbf` status (MISMATCH / EXTRA FIELD + VALIDATION GAPS):**
  - `SyncedSnapshotEnvelope` (`Sources/UsageKit/Models.swift:373-382`) currently includes an additional field **`label: String`** (default `"Antigravity"` in `Companion.swift:26`, also written as a top-level CloudKit field at `TelemetryPublisher.swift:59`). Even though `--label` rejects `@` and control characters (`Companion.swift:40`), a user could pass a personal name, and `label` is outside the strict minimal allowlist.
  - `SyncedSnapshotEnvelope.validate()` (`Models.swift:396-400`) does **not** validate `label`, `snapshot.plan`, or `window.label` for `@` or control characters, and does **not** restrict `provider` to `.antigravity` (only `CloudKitSnapshotPublisher.publish` checks `envelope.provider == .antigravity` at `TelemetryPublisher.swift:42`).
  - `UsageSnapshot.encode` (`Models.swift:281-292`) omits nil `bankedResets`, `resetCreditsAvailable`, `onDemand`, and `isFreeTier`, so Antigravity envelopes stay minimal in practice, though `validate()` does not explicitly reject unexpected populated `onDemand`/`bankedResets` fields if constructed by a caller.
  - `Companion.swift:82,86` sets `accountDigest = reading.accountIdentity?.subjectDigest` for `statusline` but `digest = nil` for `refresh` (`cliUsage`), causing CloudKit record IDs (`"antigravity-<digest>"` vs `"antigravity-default"` at `TelemetryPublisher.swift:54`) to diverge for the same account.
- **Wave 1 action:** Decide whether `label` stays on the Mac/iOS side or remains an explicitly approved non-PII envelope field; enforce `safe(_:)` in `SyncedSnapshotEnvelope.validate()`; unify `accountDigest` across `cliUsage` and `statusLine` if both sources publish for the same account.

---

## 5. Summary Matrix: `17b1dbf` vs Wave 1

| Rule | `17b1dbf` Status | Notes / Primary Reference |
| --- | --- | --- |
| Parse live `agy 1.6.0` envelope (`command.data.groups[].buckets[]`) | **Implemented** | Exact match on groups, IDs, windows, fractions, ISO-8601 `reset_time`, sort order (`AntigravityCLIParser.swift:84-177`). |
| Labels (`Gemini 5-hour`, `Gemini weekly`, `Claude/GPT 5-hour`, `Claude/GPT weekly`), no per-model bars | **Implemented** | `AntigravityCLIParser.swift:129-149`; ignores `groups[].description`. |
| Weekly-exhausted marks 5h `isBlockedByParentWindow = true` | **Mismatch** | Line `171` requires `entry.bucket.disabled == true`, absent in live `agy 1.6.0` payloads. |
| Omitted `remaining_fraction` = unavailable (never 0% used) | **Partial** | Drops omitted buckets instead of 0%; no distinct unavailable `LimitWindow` state; explicit `null` with valid sibling silently dropped. |
| Workspace informational-only response | **Gap** | Throws generic `UsageError.malformedResponse` (`AntigravityCLIParser.swift:175`). |
| `GEMINI_API_KEY` / auth error / non-`SUCCESS` | **Partial / Mismatch** | Top-level markers work; scans `response` on `SUCCESS`, ignores `command.data`, allows omitted `status`, conflates non-auth errors with `malformedResponse`. |
| Unknown extra groups/buckets (forward-compatible) | **Implemented** | Minor edge cases: empty `window`/`name`, duplicate `LimitWindow.id`, verbose `title` suffix. |
| `SyncedSnapshotEnvelope` egress allowlist | **Mismatch / Extra field** | Adds `label: String`; `validate()` skips `@`/control checks and `provider == .antigravity`; `cliUsage` always sends `accountDigest = nil`. |
| `statusLine` schema | **UNVERIFIED-LIVE** | Derived from `17b1dbf` only; no live capture yet. |

---

## 6. Parser Audit Findings (`17b1dbf` vs Live Payload)

1. `Sources/UsageKit/AntigravityCLIParser.swift:171` — Requires `entry.bucket.disabled == true` on the `.session` bucket before setting `isBlockedByParentWindow = true`. Live `agy 1.6.0` payloads omit `disabled`, so weekly exhaustion (`remaining_fraction: 0`) alone will not mark `Gemini 5-hour` blocked.
2. `Sources/UsageKit/AntigravityCLIParser.swift:73` — Scans `root["response"]` for auth markers even when `status == "SUCCESS"`, risking false `notAuthenticated` errors on informational text.
3. `Sources/UsageKit/AntigravityCLIParser.swift:71-81` — Does not check `command.data` or `command.error` for error metadata, allows omitted `status`, and maps non-auth non-`SUCCESS` envelopes to `malformedResponse`.
4. `Sources/UsageKit/AntigravityCLIParser.swift:168,175` — Drops buckets with omitted `remaining_fraction` (cannot represent unavailable windows because `LimitWindow.usedPercent` is non-optional at `Models.swift:41`), treats all-omitted and Workspace no-bucket responses identically as `malformedResponse`, and still counts a dropped `disabled: true` weekly bucket as blocking (`line 161`).
5. `Sources/UsageKit/AntigravityCLIParser.swift:128,142` — Uses `??` instead of empty-string fallback, so `window: ""` or `name: ""` bypasses fallback to `id`/`title`/`family`.
6. `Sources/UsageKit/AntigravityCLIParser.swift:166-174` — Does not deduplicate duplicate `(kind, label)` windows, which can collide on `LimitWindow.id` (`Models.swift:46`).
7. `Sources/UsageKit/AntigravityCLIParser.swift:84` — Live `agy usage --json` has no `plan` field, so `cliUsage` snapshots always have `plan == nil` unless passed externally.
8. `Sources/UsageKit/Models.swift:379` & `Sources/AmmoCompanionCore/TelemetryPublisher.swift:59` — `SyncedSnapshotEnvelope` includes `label: String` outside the strict `(UsageSnapshot, accountDigest, exportedAt, source)` allowlist, and `validate()` (`Models.swift:396-400`) does not enforce `safe(_:)` or `provider == .antigravity`.
9. `Sources/AmmoCompanion/Companion.swift:82,86` — `statusline` sets `accountDigest`, while `refresh` (`cliUsage`) always sets `nil`, creating two distinct CloudKit record IDs (`"antigravity-<digest>"` vs `"antigravity-default"` at `TelemetryPublisher.swift:54`).
10. `Sources/AmmoCompanionCore/AntigravityCLIRunner.swift:113-121` — Non-zero exit only forwards `UsageError.notAuthenticated`; other error JSON payloads collapse to `Failure.commandFailed`.

Live payload fields that **already match** `AntigravityCLIParser.swift` cleanly:
- `command.name == "usage"` and `command.data.groups[]`
- `Gemini Models` -> `Gemini`, `Claude and GPT models` -> `Claude/GPT`
- `gemini-weekly`, `gemini-5h`, `3p-weekly`, `3p-5h`
- `window` values `"weekly"` and `"5h"`
- `remaining_fraction` values and conversion `(1 - f) * 100`
- ISO-8601 `reset_time` UTC strings (`"2026-12-25T15:31:17Z"`, etc.)
- `status: "SUCCESS"`
- Group/bucket `description`, `response`, `conversation_id`, `duration_seconds`, `num_turns`, and `usage` ignored cleanly (no per-model bars created)

---

## 7. Baseline Build & Test Result

Both commands were attempted inside the standard sandbox on 2026-12-18 (SwiftPM 6.0 / Xcode beta `MacOSX27.0.sdk`):

- **`swift build`** — **Blocked by sandbox (exit 1)**; no workaround attempted.
  - Warnings: `/Users/brandon/Library/org.swift.swiftpm/configuration` and `/Users/brandon/Library/org.swift.swiftpm/security` not accessible or not writable.
  - Decisive error:
    ```text
    error: error opening '/var/folders/dn/ts3sd7810lb9wv8j58h_3qrh0000gn/C/clang/ModuleCache/Swift-1N7IVK1GTUY9E.swiftmodule' for output: /var/folders/dn/ts3sd7810lb9wv8j58h_3qrh0000gn/C/clang/ModuleCache/Swift-1N7IVK1GTUY9E.swiftmodule: Operation not permitted
    ```
- **`swift test`** — **Blocked by sandbox (exit 1)**; no workaround attempted.
  - Same `Operation not permitted` error writing Swift module cache in `/var/folders/dn/.../C/clang/ModuleCache/`.
- **Pass/fail counts:** Not executed (must be run by the orchestrator or outside sandbox in Wave 1).
- **Static JSON validation:** All 6 fixtures in `Tests/UsageKitTests/Fixtures/` validated via `python3` (`json.loads`, zero `@` characters, expected `usedPercent` values confirmed).

---

## 8. Open Questions Blocking Wave 1

1. **Exhausted weekly without `disabled`:** Does live `agy` emit `disabled: true` on `gemini-5h` / `3p-5h` when the weekly bucket hits `0.0`, or omit `disabled`? (Determines whether `AntigravityCLIParser.swift:171` drops the `disabled == true` check.)
2. **Live `statusLine` payload:** Capture one redacted live `statusLine` stdin payload to confirm or replace `AntigravityCLIParser.swift:44-59` (`plan_tier`, `quota` dict shape, `reset_in_seconds`, `email` presence).
3. **`label` in `SyncedSnapshotEnvelope`:** Should `label` stay in the CloudKit payload or move to local-only iOS account metadata so only `(UsageSnapshot, accountDigest, exportedAt, source)` leave the Mac?
4. **Cross-source `accountDigest`:** Should `ammo-companion refresh` (`cliUsage`) attach the last-seen `statusLine` digest (or stay `nil` / merge into one account record on iOS)? Right now they produce different CloudKit record IDs (`antigravity-<digest>` vs `antigravity-default`).
5. **Unavailable bucket representation:** When `remaining_fraction` is omitted on one bucket, is dropping that bucket from `UsageSnapshot.windows` sufficient, or should Wave 1 add an explicit unavailable marker on `LimitWindow`?
6. **`ProviderID.supported` & iOS board layout:** Multiple existing tests (`MIK92Tests.swift:14`, `MIK95Tests.swift:60-61`, `DemoModeTests.swift:14`, `AntigravityTests.swift:148`) pin `ProviderID.supported` to 4 providers. Wave 1 needs a decision on whether `.antigravity` joins `ProviderID.supported` and how `WidgetProviderPanels` renders a 5th provider.
7. **Workspace / informational-only UX:** Confirm the exact `agy` output on a Workspace account (live capture) and desired `UsageError` / UI copy.

---

## 9. Orchestrator Decisions (resolve §8, binding for Wave 1)

| # | Question | Decision | Owner |
| --- | --- | --- | --- |
| D1 | Exhausted weekly without `disabled` | Within a group, weekly `remaining_fraction <= 0.00001` **or** weekly `disabled == true` marks the sibling `.session` bucket `isBlockedByParentWindow = true`, regardless of any flag on the 5h bucket. Drop the `disabled == true` gate at `AntigravityCLIParser.swift:171`. | Track A |
| D2 | Live statusLine payload | Stays `UNVERIFIED-LIVE`. The parser must be tolerant (ignore unknown keys, accept missing optional fields). A raw email, if present, is hashed on the Mac into `AccountIdentity` and never persisted or published. The PR flags this as an open follow-up. | Track A |
| D3 | `label` in envelope | **Remove `label`** from `SyncedSnapshotEnvelope`. Keep `schemaVersion = 1` (never shipped). `validate()` must also enforce `provider == .antigravity`. iOS derives the display name locally. Wire fields: `schemaVersion, provider, accountDigest?, source, snapshot, exportedAt`. | Track A (iOS must never reference `label`) |
| D4 | Cross-source `accountDigest` | `ammo-companion` caches the last-seen statusLine `accountDigest` (digest only, companion-owned state file, 0600) and `refresh` attaches it. With no cached digest, the record ID stays `antigravity-default`. iOS v1 treats Antigravity as a single account: across Antigravity records, the newest `exportedAt` wins. | A (Mac), B (iOS merge) |
| D5 | Unavailable buckets | No `LimitWindow` schema change. Omitted `remaining_fraction` → bucket dropped from `windows`. Explicit `null`/invalid → `malformedResponse`. Every bucket omitted → `UsageError.quotaNotReported`. | Track A |
| D6 | `ProviderID.supported` / board | `.antigravity` **joins `ProviderID.supported`**. Track A updates `Models.swift` and the UsageKit tests (`AntigravityTests.swift:148`). Track B updates the iOS tests (`MIK92Tests`, `MIK95Tests`, `DemoModeTests`). The XL board shows the top 4 providers in the user's account order (locked decision 4). | A + B |
| D7 | Workspace / informational-only | Add `UsageError.quotaNotReported(String)`. `UsageFailureClassifier` maps it to the **existing** `UsageFailureKind.unavailable` (no new kind). iOS copy for Antigravity + `.unavailable`: "Antigravity doesn't report quota for this account." | A (error), B (copy) |
| D8 | Error envelopes | Missing or non-`SUCCESS` `status` → error path. Scan auth markers (`GEMINI_API_KEY`, sign-in text) only when status is not `SUCCESS`; on a match → `notAuthenticated`, otherwise → `malformedResponse`. `AntigravityCLIRunner` forwards parsed `UsageError`s from non-zero exits instead of collapsing them to `commandFailed`. | Track A |
| D9 | Other §6 findings | Fix #2, #3, #5 (empty-string fallback), #6 (dedupe `(kind,label)`, first wins), #10. #7 (no plan in cliUsage) is accepted as-is. | Track A |

Host baseline (orchestrator, outside sandbox, 2026-12-18 on `68a6725`): `swift test` **green**, 229 tests / 25 suites (UsageKit) + 9 tests (Offline companion).
