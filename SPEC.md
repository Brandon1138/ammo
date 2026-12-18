# AMMO — Build-It-Yourself Spec

**Ammo** is an iOS app + home-screen widgets that show how much included and
on-demand usage you have left across your AI coding subscriptions — Claude Code,
Codex, Cursor, OpenRouter, and Antigravity (via Mac companion + private CloudKit sync).

This document is the deliverable. It exists so that **you can rebuild Ammo yourself**
by handing this spec to a coding agent (Claude Code or similar), instead of granting a
stranger's app OAuth access to your accounts. Everything an implementation needs is
here: the provider contracts observed from authenticated clients, the auth flows, the architecture, and
instructions for re-deriving any contract that has drifted since this spec was written.

## Trust model (why DIY)

- **No server.** Direct providers talk from your device to Anthropic/OpenAI/Cursor/OpenRouter.
  Antigravity reads only from your own private CloudKit database (`iCloud.com.brandon.ammo`)
  populated by the macOS `ammo-companion`. Nothing is proxied, logged, or aggregated by Ammo.
- **Tokens never leave the device.** Credentials live in the iOS Keychain
  (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, non-synchronizable, excluded
  from backup migration, and never transferred to another device). Antigravity stores no
  Google OAuth credentials or tokens on iOS and never calls `cloudcode-pa.googleapis.com`.
- **Do not overstate credential scope.** Claude, Codex, and Cursor OAuth tokens can
  do more than read usage. OpenRouter uses an ordinary inference key because its
  current-key endpoint accepts that key; Ammo never asks for the more powerful
  Management key. The DIY boundary is that credentials stay in inspectable code
  on the device, not that every provider offers a usage-only permission.
- **You sign it.** Build with your own Apple Developer account. With a paid account
  the app is permanent; with a free account it must be re-signed every 7 days.

## Requirements

- Xcode 16+ / Swift 6 toolchain, iOS 18+ app target.
- An Apple Developer account (free works, with the 7-day re-sign caveat).
- Logged-in subscriptions to the providers you want to track.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) to
  generate the Xcode project from `project.yml` deterministically.

## Architecture

Three layers, strictly separated:

```
┌────────────────────────────────────────────────────┐
│  AmmoWidgets (WidgetKit extension)                 │
│  reads cached UsageSnapshots via App Group and may │
│  refresh through shared Keychain credentials       │
├────────────────────────────────────────────────────┤
│  Ammo (iOS app)                                    │
│  account onboarding (OAuth), Keychain storage,     │
│  fetch + token refresh, snapshot cache writes,     │
│  BGAppRefreshTask background updates               │
├────────────────────────────────────────────────────┤
│  UsageKit (platform-agnostic Swift package)        │
│  provider adapters, normalized models, OAuth       │
│  helpers; no UIKit/WidgetKit imports — reusable    │
│  for a macOS MenuBarExtra app later                │
└────────────────────────────────────────────────────┘
```

### UsageKit core types

```swift
enum ProviderID { case claude, codex, cursor, openRouter, antigravity }
enum WindowKind { case session, weekly, monthly, modelScoped, unknown }
enum OnDemandKind { case creditBalance, spendingLimit, personalAllocation,
                    teamBudget, pooledBudget }
enum OnDemandScope { case personal, team, organization }

struct LimitWindow { kind, label, usedPercent, resetsAt }   // normalized unit
struct OnDemandUsage { id, label, kind, scope, isEnabled, isUnlimited,
                       currencyCode, used, limit, remaining, usedPercent,
                       periodStart, resetsAt }
struct UsageSnapshot { provider, plan, windows: [LimitWindow],
                       resetCreditsAvailable, onDemand: [OnDemandUsage]?, fetchedAt }
struct OAuthTokens { accessToken, refreshToken?, expiresAt?, accountID? }

protocol UsageProvider {
    var id: ProviderID { get }
    func fetchUsage(tokens: OAuthTokens) async throws -> UsageSnapshot
    func refresh(tokens: OAuthTokens) async throws -> OAuthTokens
}
```

Adapters are stateless; credentials are passed per call. **Multi-account is therefore
free**: an account is `(provider, user-chosen label, Keychain-stored OAuthTokens)`,
and any number of accounts per provider reuse one adapter.

### Account identity

An account's locally minted `id` is permanent: usage history, the refresh ledger and
every Lock Screen widget binding key on it, so it must survive an expired provider
session. Two mechanisms keep it stable.

**Sign in again.** Every account entry offers it. It presents the provider's ordinary
onboarding view with `reconnecting` set, so there is no second auth path to maintain;
whatever that flow produces overwrites the Keychain item at the same account id and
edits the cached entry in place. Nothing durable is created or destroyed, so unlike
add and remove there is no cross-store transaction to journal.

**Natural identity.** Each entry also stores `AccountIdentity` — a SHA-256 digest of
the provider-side subject, domain-separated by provider. It is derived only from
material the provider's own auth response already carried: Codex's
`chatgpt_account_id` (id_token claim, also present in a pasted `auth.json`) and
Cursor's access-token `sub` user id. Claude's token exchange returns tokens only and
OpenRouter imports a key with no auth call, so both derive no key and keep the
original behavior of minting a fresh id per add. When a fresh login through the add
flow matches a stored key, that entry is updated in place — same id, new credential —
and the app says it reconnected an existing account. An absent key never matches, in
either direction; nothing is inferred from labels, plans or other unstable fields. The
digest is written only to the App Group cache and never leaves the device.

### Data flow

1. Foreground activation, pull-to-refresh, `BGAppRefreshTask`, account creation, and
   WidgetKit timeline requests all enter one `UsageRefreshCoordinator`.
2. A persistent per-account ledger in the App Group enforces a 60-second minimum
   between upstream requests across the app and widget processes. An in-flight lease
   plus an in-process task table coalesces races; failures use exponential backoff,
   with a longer starting backoff for HTTP 429.
   Raw transport/provider errors are written only to private system logs. Persisted
   state stores a stable failure category so the app can show concise timeout,
   offline, authentication, service, response, and rate-limit messages without
   exposing developer diagnostics or provider response bodies to users.
3. For each eligible account: refresh its token if `expiresAt` is near (persist
   rotation immediately), call `fetchUsage`, and atomically commit the normalized
   `UsageSnapshot` to the App Group. Credentials use a dedicated Keychain Sharing
   access group common to the app and widget, remain non-synchronizable, and never
   leave the device.
4. App-owned fetches call `WidgetCenter.shared.reloadAllTimelines()`. Widget-owned
   fetches return the newly committed snapshot in the timeline being generated.
5. Passive scheduling follows observed activity rather than remaining percentage.
   A changed snapshot enters a 5-minute active cadence; the first unchanged fetch
   cools to 15 minutes and the next unchanged fetch returns to 30 minutes, even if
   only 5% remains. A known reset can request an earlier refresh just after its
   boundary. Foreground/manual work may bypass the adaptive wait but still obeys
   the shared 60-second floor and provider backoff. These dates are hints; iOS
   controls actual background execution.
6. Countdown UI is derived from absolute `resetsAt` values, never cached strings.
   The foreground app recomputes once per minute; widget timelines preload local
   5/15/60-minute display entries through the eight-day horizon plus exact reset
   boundaries. These entries do no networking. An expired unconfirmed snapshot
   retains its meter and says `Reset due`; an untouched Claude session with no
   reset timestamp says `Not started`.

### Local usage history

Every successfully accepted snapshot also enters a local App Group history file.
History is downsampled to at most one observation per account every 15 minutes,
except that confirmed cycle changes are always retained. Samples expire after 90
days and are deleted with their account. No history leaves the device.

The app presents `Usage`, `On-demand`, and `History` as three native tabs. Included
rate-limit windows remain in Usage; monetary balances and spending controls remain
separate in On-demand and are never blended into a synthetic percentage. History is
scoped to one account and one provider limit at a time. Its 12-week activity grid sums positive,
reset-aware changes in `usedPercent` on the day Ammo first observed them; it does
not imply exact prompt, message, or token counts. The remaining-allowance chart uses
the original observations, marks confirmed rollovers, and breaks the line across
large observation gaps rather than interpolating missing data.

### Future reset notifications

All successful fetches commit through `SharedStore.commit(snapshot:for:)`, which
captures both the previous and current snapshot as a `SnapshotTransition` before the
old value is replaced. A later notification feature should attach its detector at
this single seam so app-owned and widget-owned refreshes behave identically.

The detector should create durable, deduplicated events for: a window's `resetsAt`
advancing with utilization falling (scheduled 5-hour, weekly, or Cursor allocation
rollover); a material utilization drop without a corresponding scheduled rollover
(provider/account-specific reset); an increase in Codex `resetCreditsAvailable` (a
newly banked usage reset); on-demand spend beginning after included usage is
exhausted; low remaining balance; an exhausted balance/cap; and provider
replenishment. `OnDemandUsage.id` is the stable comparison key. Notification
authorization and delivery remain separate from detection, allowing events to be
recorded even when notifications are disabled and delivered at most once if the
user enables them. The implementation comment at `SharedStore.commit` marks this
integration seam; notification delivery is outside the current on-demand scope.

---

## Provider contracts

> **Date-stamped:** the core endpoints and captured account fixtures were verified
> live on **2026-07-16**. The expanded on-demand shapes were rechecked on
> **2026-07-21** against the current maintained CodexBar parsers and tests; Cursor's
> authenticated live proof remains explicitly pending below. These are undocumented
> APIs and may drift. If a request fails or a field is missing, go to "Re-deriving
> the contracts" before changing code.

### Claude (Anthropic) — VERIFIED 2026-07-16

**Usage endpoint**

```
GET https://api.anthropic.com/api/oauth/usage?cedar_ember=1
Authorization: Bearer <access_token>          # sk-ant-oat01-…
anthropic-beta: oauth-2025-04-20
User-Agent: claude-cli/2.1.280 (external, cli)
x-app: cli
anthropic-client-platform: macos
```

Response (fields Ammo consumes):

```jsonc
{
  "five_hour":  { "utilization": 36.0, "resets_at": "2026-07-16T15:19:59.837992+00:00" },
  "seven_day":  { "utilization": 4.0,  "resets_at": "…" },
  "limits": [                              // ← normalized source of truth; prefer this
    { "kind": "session",       "percent": 36, "resets_at": "…", "scope": null },
    { "kind": "weekly_all",    "percent": 4,  "resets_at": "…", "scope": null },
    { "kind": "weekly_scoped", "percent": 7,  "resets_at": "…",
      "scope": { "model": { "display_name": "Fable" } } }       // per-model bucket
  ],
  "extra_usage": {
    "is_enabled": true,
    "monthly_limit": 2000,     // minor currency units ($20.00)
    "used_credits": 520,       // minor currency units ($5.20)
    "utilization": 26.0,
    "currency": "USD"
  }
}
```

Mapping: `limits[]` entries → `LimitWindow`s (`session`→Session, `weekly_all`→Weekly,
`weekly_scoped`→modelScoped labeled by `scope.model.display_name`). Fall back to
`five_hour`/`seven_day` buckets if `limits` is absent. Timestamps are ISO 8601 with
**6-digit fractional seconds** — `ISO8601DateFormatter` rejects these; trim to
milliseconds before parsing.

`extra_usage` maps to one personal `OnDemandUsage.spendingLimit`. Convert
`monthly_limit` and `used_credits` from minor to major currency units, retain the
provider-reported utilization, and preserve `is_enabled == false` as an explicit
disabled entry rather than treating the field as absent.

**Banked usage-limit resets — CLI 2.1.280 contract extracted 2026-09-24**

`cedar_ember` is optional or null. Its shape is:

```jsonc
{
  "eligible": true,
  "ineligible_reason": null,
  "at_limit": false,
  "exhausted": ["five_hour"],
  "grants": [{
    "id": "<grant id>", "label": "Banked reset", "resets_total": 2,
    "resets_left": 1, "starts_at": null, "ends_at": "2026-10-01T00:00:00Z",
    "clears": ["five_hour"], "paused": false, "usable_now": true,
    "use_requires_limit": true, "percent_used": {"five_hour": 100},
    "blocking": []
  }],
  "next_grant_id": null, "weekly_resets_at": null,
  "cooldown_until": null, "event_props": { "surface": "claude_code_cli" }
}
```

Fields may be absent. Limit keys: `five_hour`, `seven_day`,
`seven_day_overage_included`, `seven_day_opus`, `seven_day_sonnet`,
`seven_day_cowork`, `seven_day_omelette`, `seven_day_oauth_apps`.
`ineligible_reason` values declared by CLI 2.1.280: `config_off`, `tier`, `seat`, `mobile`,
`surface`, `cli_version`, `no_grant`, `tenure`, `other_experiment`,
`unavailable`, `unknown`; only `surface` was observed live. Malformed grants are
skipped. When eligible, sum `resets_left` from unpaused grants with
`resets_left > 0`; use those same grants for earliest non-null `ends_at` and
`usable_now`. Eligible with no such grants reports zero. ISO 8601 offsets
`+00:00` and `Z` both parse.

Server allowlists claude.ai and Claude Code CLI surfaces. Ammo's former headers
returned `eligible:false` with `ineligible_reason:"surface"` on the operator's
Max account. Operator approved the CLI surface headers above for the usage call
only. VERIFIED 2026-09-24 (`swift run ammo-harness --raw-claude`): with those
headers the same account answers `eligible: true`, `event_props.surface:
"claude_code_cli"`, and one grant (`<grant id>`, `resets_left`
1 of 1, `usable_now` true, `use_requires_limit` false, `ends_at`
2026-10-22T16:00Z, `clears` five_hour + seven_day + seven_day_overage_included).
The live grant also carried `arm: null` and `event_props.surface`, neither of
which the CLI schema declares; both are ignored. Do not send `skip_spend=1`:
it may null out `extra_usage`, which Ammo needs. `limits[]` may also contain
`group`, `is_active`, `severity`, and `scope.surface`; Ammo ignores them.
Claiming via `POST /api/organizations/{org}/reset_rate_limits` spends a grant
irreversibly. Claiming is out of scope; Ammo must never call that endpoint.

**Plan profile (best effort)**

```
GET https://api.anthropic.com/api/oauth/profile
Authorization: Bearer <access_token>
anthropic-beta: oauth-2025-04-20
```

Fetch this alongside usage so it adds no serial latency. Plan metadata is supplemental:
profile HTTP or decode failure must never fail the usage refresh. Prefer
`subscription_type`, then organization `organization_type`, then `rate_limit_tier` /
`seat_tier`; normalize only recognized Pro, Max, Team, Enterprise, and Ultra values.
The current Claude CLI exposes this profile surface, but it is undocumented and must
remain tolerant of missing or moved fields.

**OAuth (PKCE, public client — the same client the Claude Code CLI uses)**

- Client ID: `9d1c250a-e61b-44d9-88ed-5944d1962f5e` (public; PKCE, no secret)
- Scopes: `user:profile user:inference user:sessions:claude_code user:mcp_servers`
- Authorize (the `code=true` variant renders the auth code on a page for the user to
  copy — **no callback needed, ideal for iOS**):

```
https://claude.ai/oauth/authorize?code=true
  &client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e
  &response_type=code
  &redirect_uri=https://platform.claude.com/oauth/code/callback
  &scope=user:profile%20user:inference%20user:sessions:claude_code%20user:mcp_servers
  &code_challenge=<base64url(SHA256(verifier))>&code_challenge_method=S256
  &state=<base64url random>
```

- Token exchange: `POST https://platform.claude.com/v1/oauth/token`, form-encoded:
  `grant_type=authorization_code, code (strip any #fragment), redirect_uri, client_id,
  code_verifier, state`. Returns `access_token` (8 h lifetime, `expires_in: 28800`),
  `refresh_token` (`sk-ant-ort01-…`, ~19-day lifetime).
- Refresh: same endpoint, `grant_type=refresh_token, refresh_token, client_id`.
  *(Standard grant; refresh specifically not yet exercised live — verify on first
  implementation and update this line.)*

**Onboarding UX**: open the authorize URL in `ASWebAuthenticationSession` /
`SFSafariViewController`, user logs in, copies the displayed code, pastes it into
Ammo. The phone gets its **own token pair** — it never shares tokens with, nor can it
invalidate, a CLI login elsewhere.

### Codex (OpenAI) — VERIFIED 2026-07-21

**Usage endpoint**

```
GET https://chatgpt.com/backend-api/wham/usage
Authorization: Bearer <access_token>          # JWT from ChatGPT OAuth
ChatGPT-Account-Id: <account_id>
User-Agent: Ammo/0.1.0 (build 17)   # Ammo's own identity, see AmmoClientIdentity.swift
```

Response (fields Ammo consumes):

```jsonc
{
  "plan_type": "self_serve_business_usage_based",
  "rate_limit": {
    "primary_window":   { "used_percent": 5, "limit_window_seconds": 604800,
                          "reset_after_seconds": 590909, "reset_at": 1784797038 },
    "secondary_window": null
  },
  "credits": {
    "has_credits": true, "unlimited": false, "balance": null,
    "overage_limit_reached": false
  },
  "spend_control": {
    "individual_limit": {                  // enterprise/personal spend control
      "limit": 100, "used": 37.5, "remaining_percent": 62.5,
      "resets_at": 1784797038
    }
  },
  "rate_limit_reset_credits": { "available_count": 1 }   // "1 reset available"
}
```

Mapping: classify each non-null window **by `limit_window_seconds`, never by
position** — OpenAI removed the 5-hour Codex session limit, so plans currently expose
a weekly window only, and windows may reshuffle again (<24 h → Session, <8 d → Weekly,
else Monthly). `reset_at` is epoch seconds. Surface `available_count` as
"N resets available".

2026-09-24: Spark was retired 2026-09-14. Its bucket is no longer parsed from
`additional_rate_limits`; only primary and secondary `rate_limit` windows are used.

Map `self_serve_business_usage_based` to the user-facing badge **Business**; unknown
raw tags get word-wise formatting instead of exposing underscores. `credits` is a
provider-credit unit, not USD. For Business it is organization-scoped, and
`balance: null` means only that OAuth cannot read the amount—not that the balance is
zero. Decode `credits.overage_limit_reached`. Decode the current
`spend_control.individual_limit` nesting, while retaining the older top-level and
`rate_limit.individual_limit` fallbacks. Purchased usage credits and
`rate_limit_reset_credits` are different products and must never share a label or
normalized field.

**Workspace billing and credit provenance**

Codex OAuth and `wham/usage` are the only sources for values Ammo displays. Preserve
an exact balance when that response supplies one; when it reports `balance: null`,
render **Balance unavailable** without fabricating or enriching it. Snapshots written
before source attribution are treated as unverified and any exact Codex balance,
expiry, or local-currency conversion they contain is removed at load time.

`Update workspace balance` never embeds ChatGPT or reads its page, cookies, session,
account ID, DOM, or private endpoints. It offers a confirmation explaining that the
user must be a Workspace Owner, sign in to ChatGPT, and choose the correct workspace,
then opens `https://chatgpt.com/admin/billing` in the system browser. Because Ammo has
no external-purchase entitlement, this purchase-related call to action is enabled
only when StoreKit reports the `USA` storefront; non-US and unknown storefronts fail
closed. `View Codex usage` is a separate system-browser action to
`https://chatgpt.com/codex/settings/usage`.

**OAuth**

- Client ID: `app_EMoamEEZ73f0CkXaXp7hrann` (public, same as the Codex CLI)
- Login flow redirects to `http://localhost:1455/auth/callback` — there is **no
  code-paste variant**. Ammo's onboarding (chosen approach): start a loopback
  `NWListener` on port 1455 inside the app, open the auth URL in
  `ASWebAuthenticationSession`; when the provider redirects to localhost, the
  listener captures the code, completes PKCE exchange, and serves a tiny
  "return to Ammo" success page. Fallback onboarding: paste the `tokens` object from
  the desktop's `~/.codex/auth.json`.
- Token refresh: `POST https://auth.openai.com/oauth/token`, JSON body:
  `{"client_id": "app_EMoamEEZ73f0CkXaXp7hrann", "grant_type": "refresh_token",
  "refresh_token": "…", "scope": "openid profile email"}`.
- ⚠️ **Rotation caution:** refresh may rotate the refresh token. If tokens were
  *imported* from a desktop CLI, refreshing from the phone may invalidate the CLI's
  copy — this is why on-device login (own token pair) is the primary onboarding, and
  why the dev harness never calls refresh.

### Cursor — IMPLEMENTED 2026-07-17; LIVE-VERIFIED ON DEVICE

Cursor has no public individual-plan usage API. Ammo uses Cursor's first-party
PKCE browser login and reads the same usage summary Cursor's own web client
observes when authenticated, directly from the device. The full observed
contract and drift notes live in
[`CURSOR_RESEARCH.md`](CURSOR_RESEARCH.md).

```
GET https://cursor.com/api/usage-summary
Cookie: WorkosCursorSessionToken=<user_id>%3A%3A<access_token>
Accept: application/json
```

For included usage, `individualUsage.plan.autoPercentUsed` (the dashboard's current
"First-party models" lane) maps to a monthly **Cursor Models** window and
`apiPercentUsed` maps to a monthly **Other Models** window. Cursor Models is one
shared pool covering every Cursor-priced model (Grok, Composer, …); the models
inside it are not separately metered, so none of them gets its own bar. Other
Models is the third-party, API-priced pool (Claude, GPT, Gemini, …). Both use
`billingCycleEnd` as their reset. Percent fields are already percentages,
including fractional values below one; do not multiply by 100. Cursor exposes no
dollar or token denominator for either pool, and an absent percentage is
unavailable — never 0% used. Snapshots persisted under the pre-MIK-152 labels
("Composer", "API") are renamed on decode so window identity, and therefore
history continuity, survives the rename.

Cursor's monetary structures are all decoded independently and converted from cents
to major USD units:

- `individualUsage.onDemand` → personal on-demand spending limit.
- `individualUsage.overall` → enterprise/team member personal allocation.
- `teamUsage.onDemand` → team on-demand budget.
- `teamUsage.pooled` → shared organization pool.

Each present block remains a distinct `OnDemandUsage` entry, including an explicitly
disabled block. Do not collapse personal and shared money into one preferred balance.
`billingCycleStart` and `billingCycleEnd` provide the period boundaries. If an
enterprise payload contains monetary data but no included percentages, the
snapshot remains valid so its On-demand tab can still render.
An enabled block with omitted `used`/`limit`/`remaining` is **amount unavailable**,
not implicitly unlimited; only an explicit `isUnlimited` value can claim unlimited.

Onboarding opens `https://cursor.com/loginDeepControl` with a PKCE challenge and
UUID, then polls `https://api2.cursor.sh/auth/poll` until Cursor returns a token
pair. Refresh uses the current first-party `POST https://api2.cursor.sh/oauth/token`
refresh-token grant. The access-token JWT supplies both its expiry and the user id
needed to derive the web-session cookie.

### OpenRouter — DOCUMENTED CONTRACT VERIFIED 2026-08-17; LIVE DEVICE PROOF PENDING

Ammo stores an ordinary OpenRouter inference key in its existing Keychain item and
uses exactly one authenticated endpoint:

```
GET https://openrouter.ai/api/v1/key
Authorization: Bearer <ordinary inference API key>
Accept: application/json
```

`limit` and `limit_remaining` are USD key-budget values. The matching
`usage_daily`, `usage_weekly`, or `usage_monthly` value supplies active-period spend
when `limit_reset` names that cadence; otherwise total `usage` is used. BYOK spend is
included only when `include_byok_in_limit` is true. Daily boundaries are midnight
UTC, weekly boundaries are Monday 00:00 UTC, and monthly boundaries are the first
day 00:00 UTC. The aggregate fields are money, never synthetic `LimitWindow`s.

`is_free_tier` is read defensively and is not contract: `true` renders
`Free models: 50 req/day`, `false` renders `Free models: 1000 req/day`, and an
omitted flag renders no badge at all. A value of the wrong JSON type is also read as
unreported — an account never goes offline over a badge — while the key-class flags
stay strict and keep failing closed. It is a static entitlement — free-model
requests cost $0.00 and never move the monetary meters — so Ammo never derives a
remaining free-request count from it.

A missing `limit` is a valid no-limit key: Ammo persists the reported spend but no
remaining balance, credit substitute, percentage, or reset timestamp. Such a key also
keeps `usage_daily` as a separate amount-only pool ("Spend today") beside its
lifetime total. That pool carries no limit, no remaining balance, and no period
boundary — a rolling period would read as a usage change and refresh an idle key
every UTC midnight — and it is excluded from the On-demand list, whose rows describe
pools as capacity. A budgeted key does record the UTC start of the period it is
spending inside, so display surfaces name the cadence instead of inferring it. Imported keys
are non-refreshable. Management/provisioning keys are rejected when the API reports
them: `is_management_key` and `is_provisioning_key` are read as optional, so a key
whose class the API omits is accepted rather than failing the account. Only the
read-only current-key endpoint is ever called, so an unreported class cannot widen
what Ammo does with the key.

OpenRouter documents S256 PKCE at `https://openrouter.ai/auth` and code exchange at
`POST https://openrouter.ai/api/v1/auth/keys`, including localhost callbacks on any
port. Ammo intentionally ships API-key import until that callback, generated-key
limit behavior, exchange response, and `/api/v1/key` access are exercised end to end
on a physical iPhone. `/api/v1/credits`, `/api/v1/activity`, and key administration
require a Management key and are out of scope.

### Antigravity — `cliUsage` LIVE-VERIFIED 2026-12-18 (`agy 1.6.0`); `statusLine` `UNVERIFIED-LIVE`

Antigravity uses the Mac companion architecture (Option 2 in
[`ANTIGRAVITY_RESEARCH.md`](ANTIGRAVITY_RESEARCH.md)) under the frozen Wave 1 contract in
[`docs/antigravity/CONTRACT.md`](docs/antigravity/CONTRACT.md). iOS never performs Google
OAuth, stores no Google tokens, and makes no requests to `cloudcode-pa.googleapis.com`.

- **Mac companion (`ammo-companion`)**: `setup-check` validates `agy >= 1.5.22` and
  checks `~/.gemini/antigravity-cli/settings.json`; `statusline` parses stdin (shape
  remains `UNVERIFIED-LIVE`, hashing optional email locally into `AccountIdentity` and
  never syncing it raw); `refresh` runs `agy usage --json`.
- **CloudKit sync contract**: private database in container `iCloud.com.brandon.ammo`,
  default zone, record type `SyncedAccountSnapshot`, record name `antigravity-<digest>`
  or `antigravity-default`. `Ammo` holds the CloudKit entitlement; `AmmoWidgets` stays
  cache-first with no CloudKit entitlement.
- **Wire envelope (`SyncedSnapshotEnvelope`)**: `schemaVersion` (`1`), `provider`
  (`"antigravity"`), optional `accountDigest` (64-char lowercase hex SHA-256), `source`
  (`"statusLine"` | `"cliUsage"`), `snapshot` (`UsageSnapshot`), and `exportedAt`.
  There is no `label` field on the wire (display label stays local on iOS). iOS decodes
  `payloadJSON` exclusively via `SyncedSnapshotEnvelope.decode(from:)`.
- **Single-account merge (D4)**: v1 treats Antigravity as one account on iOS; across
  valid `SyncedAccountSnapshot` records, the newest `exportedAt` wins. Strictly older
  snapshots never regress the cached `UsageSnapshot`.
- **Normalized windows**: `Gemini 5-hour`, `Gemini weekly`, `Claude/GPT 5-hour`, and
  `Claude/GPT weekly`. Individual models listed in `groups[].description` never become
  separate bars.
- **Blocking & availability (D1/D5/D7)**: an exhausted (`remaining_fraction <= 0.00001`)
  or disabled weekly bucket marks its sibling 5-hour bucket `isBlockedByParentWindow = true`,
  rendered as **Blocked** rather than an active percentage. Omitted `remaining_fraction`
  is dropped (never defaulted to `0%`); explicit `null`/invalid fails as
  `malformedResponse`; all-omitted / Workspace info-only responses throw
  `UsageError.quotaNotReported`, mapped to `UsageFailureKind.unavailable` with copy:
  `"Antigravity doesn't report quota for this account."`
- **Provider list & XL board (D6)**: `.antigravity` is included in `ProviderID.supported`.
  The XL portrait board displays the top four providers in user account order (unchanged
  `[.codex, .claude, .cursor, .openRouter]` when Antigravity is not configured).

### Desktop credential locations (dev harness / macOS app)

- Claude Code: macOS Keychain, generic password item **`Claude Code-credentials`** —
  JSON with `.claudeAiOauth.{accessToken, refreshToken, expiresAt (ms epoch),
  refreshTokenExpiresAt, scopes, subscriptionType}`. Linux/fallback:
  `~/.claude/.credentials.json`.
- Codex: `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`) —
  `.tokens.{access_token, refresh_token, account_id}`, plus `last_refresh`.

---

## Known issues / deferred providers

- **Cursor contract stability** — the adapter, mapping, PKCE URL, polling, JWT
  derivation, and refresh decoding have offline coverage and the full flow has
  been live-verified on a physical device against a real Cursor account. Its
  individual usage endpoint remains unofficial and may still drift; see
  [`CURSOR_RESEARCH.md`](CURSOR_RESEARCH.md).
- **OpenRouter live proof** — API-key import and the documented `/api/v1/key`
  contract have deterministic coverage. A real ordinary key response and the
  documented PKCE localhost/code-exchange flow still require physical-iPhone
  validation before replacing import onboarding or claiming live support.
- **Antigravity** (Google; Gemini remains the model brand) — Wave 1 implemented via
  Mac companion (`ammo-companion`) + private CloudKit snapshot sync; see
  [`docs/antigravity/CONTRACT.md`](docs/antigravity/CONTRACT.md) and
  [`ANTIGRAVITY_RESEARCH.md`](ANTIGRAVITY_RESEARCH.md). The `agy usage --json`
  (`cliUsage`) contract was live-verified on `agy 1.6.0` (2026-12-18); the `statusLine`
  stdin schema remains `UNVERIFIED-LIVE` as an open follow-up. The upstream CLI
  contract is unofficial and may drift.
- **Claude refresh grant** — implemented per standard OAuth but not yet exercised
  live (see §Claude).
- **Codex token lifetime** — access-token JWT expiry not pinned down; the CLI
  refreshes when `last_refresh` > 8 days. Ammo refreshes reactively on HTTP 401.

## Re-deriving the contracts (when they drift)

These contracts were observed from each provider's own authenticated first-party
client — its CLI or web app — never from a developer-run collection service, and
cross-checked against actively maintained community references such as
[CodexBar](https://github.com/steipete/CodexBar) (MIT), which tracks these same
contracts. If a contract drifts, re-observe it the same way against your own
account and credentials, then update the contract section, the adapter, and the
test fixtures together, and re-date-stamp the section.

## iOS app (phase 3 — implemented)

Generated project: `cd Apps/iOS && xcodegen` → `Ammo.xcodeproj` (gitignored;
`project.yml` is the source of truth). Two targets, both depending on the local
`UsageKit` package:

- **Ammo** (app, `com.brandon.ammo`) — sources in `Apps/iOS/Ammo/` + `Shared/`.
- **AmmoWidgets** (widget extension, `com.brandon.ammo.widgets`) — sources in
  `Apps/iOS/AmmoWidgets/` + `Shared/`.

Both targets carry the App Group `group.com.brandon.ammo` and shared Keychain access
group `$(AppIdentifierPrefix)com.brandon.ammo.shared` (`JN24JD42L3.com.brandon.ammo.shared`).
Only the `Ammo` target carries CloudKit/iCloud entitlements (`iCloud.com.brandon.ammo`);
`AmmoWidgets` defines `AMMO_WIDGET_EXTENSION`, carries no CloudKit entitlement, and
remains strictly cache-first. Current release config: version `0.2.0` (Build `21`),
backward-compatible with Build `20` cached `[AccountState]` files. `Shared/` is compiled
into each target (not a framework): `SharedStore` (accounts + latest snapshots as
JSON in the App Group; both processes read and may update it under shared locks)
and the usage color/glyph styling. Widget timelines can contact providers through
`UsageRefreshCoordinator`; credentials remain in shared Keychain items and never
enter App Group files.

The app shell uses three tabs: **Usage** for included allowance, **On-demand** for
prepaid balances and personal/team/organization spend controls, and **History** for
local rate-limit observations. A compact row in each Usage account section links to
On-demand when that provider reports monetary capacity.

### Account order

The order accounts appear in belongs to the person, not to the cache.
`AccountOrderStore` keeps a list of account UUIDs in the App Group
(`account-order.json`, its own file so reordering never rewrites the account cache),
and `AccountOrder` is the value type that applies it. On-device only: nothing about
the order is synchronized anywhere.

- **Where it is set.** *Reorder Accounts* in an account section's overflow menu opens
  a drag-to-reorder list with edit mode pinned on. The Usage list draws one `Section`
  per account and a `List` reorders rows rather than sections, so the drag lives on a
  dedicated screen instead. A drag writes the whole visible list, so every account
  the person can see ends up with an explicit position.
- **How it is applied.** An explicit position is the primary sort key everywhere
  accounts are ranked — `WidgetAccountOrder.defaultOrder`, the app's own list, and
  `WidgetProviderPanels.slots`. Accounts with a position come first, in that order;
  accounts without one follow. The pre-existing heuristic (quota windows first,
  metered-only next, unavailable last, then provider rank, then label) survives only
  as the tiebreak *between* unplaced accounts, so an install that has never reordered
  behaves exactly as it did before.
- **Provider board slots.** Where several accounts share a provider, that provider's
  panel takes the person's top-ranked account of that provider; completeness of usage
  data decides only when they have placed none of them.
- **New accounts append.** An account with no stored position sorts after every
  placed one and is recorded at the end, never in the middle: adding an account
  cannot reshuffle positions that already exist. Removing one closes its gap.
- **Keyed to the account ID.** Positions reference `StoredAccount.id` and nothing
  else, so they survive app restarts, credential refreshes, and relabelling. An
  unreadable order file reads as "never ordered" and falls back to the heuristic
  rather than blanking a board.

### Storage & trust boundaries

- **Keychain** (`KeychainStore`, service `com.brandon.ammo.tokens`): one generic
  password item per account UUID, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
  (so background work can read after first unlock), non-synchronizable, excluded
  from backup migration, and shared with the widget extension through a dedicated
  Keychain Sharing access group.
- **`StoredAccount.tokensImported`**: set when tokens were pasted from a desktop
  CLI. The fetch pipeline **never calls refresh for imported accounts** (rotation
  could log the CLI out); on 401 it surfaces "re-import" instead.

### Fetch pipeline (`UsageRefreshCoordinator`)

Foreground, pull-to-refresh, widget timelines, and `BGAppRefreshTask` all use the
same cross-process claim. Per account: refresh if `expiresAt` is within 5 minutes
(persisting rotated tokens before the fetch can fail), `fetchUsage`, retry once
through refresh on 401, atomically commit `AccountState`, update adaptive activity
state, then request widget reloads after app-owned changes.

### Onboarding

- **Claude** (`ClaudeOnboardingView`): fresh `PKCE` per attempt →
  `ClaudeProvider.authorizationRequestURL` opened in `SFSafariViewController` →
  user copies the displayed code → `exchangeCode(_:verifier:state:)`. The phone
  gets its own token pair; no interaction with CLI logins.
- **Codex** (`CodexOnboardingView`): primary path `CodexAuthFlow` —
  `LoopbackServer` (NWListener, localhost:1455) captures the redirect during
  `ASWebAuthenticationSession` (started with a nil callback scheme; cancelled
  programmatically once the listener yields the code), state checked, then
  `CodexProvider.exchangeCode`; the ChatGPT account id is pulled from the JWT
  claims (`https://api.openai.com/auth` → `chatgpt_account_id`). Fallback:
  paste `~/.codex/auth.json` (whole file or its `tokens` object) → stored with
  `tokensImported = true`, never refreshed.

## Widget design (phase 3 — implemented)

- **Small widget** (`AmmoAccount`, systemSmall): one account — provider glyph +
  label, one bar per window ("% left" framing), and locally advancing reset
  countdowns. Untouched Claude sessions say `Not started`; unconfirmed elapsed
  resets say `Reset due` without changing the last provider-reported meter.
- **Accounts widget** (`AmmoAllAccounts`): systemSmall shows the first two configured
  accounts as compact cards; systemMedium shows the first four as rows; systemLarge
  shows full details for the first two. Each instance exposes ordered First–Fourth
  account slots. With no explicit configuration, accounts follow the order set in the
  app (see **Account order**); accounts the person never placed fall back to the older
  heuristic — quota windows first, metered-only next, unavailable last.
- **Accounts widget, systemExtraLargePortrait** (iPhone, iOS 27+): four stacked
  full-width panels showing the top four providers in user account order (unchanged
  Codex, Claude, Cursor, OpenRouter when Antigravity is not configured). Antigravity
  panels expand the window budget to four so Gemini 5-hour/weekly and Claude/GPT
  5-hour/weekly all remain visible without fabricating per-model bars. The family is
  one grid column wide and
  six rows tall (about one and a half `systemLarge` heights), so the panels split
  the height four ways and each stays as wide as a `systemMedium` widget; a 2×2
  grid at this aspect would halve the width the meters read at without buying back
  enough height. The ordered First–Fourth slots configure the small, medium, and large
  families; when Antigravity is configured, the board picks the top four providers from
  the app's account order (otherwise it keeps Codex, Claude, Cursor, OpenRouter in fixed
  order). Codex, Claude, and Cursor panels show up to
  `WidgetProviderPanels.boardWindowLimit` (three) of their own windows with the
  shared reset footer; OpenRouter shows its USD key meter
  (remaining against the budget with the period the spend belongs to, or
  `Pay-as-you-go` with spend to date and today's spend) plus its free-model request
  cap badge when `/api/v1/key` reported `is_free_tier`. A cached OpenRouter meter
  says so in the panel ("Update failed; showing cached data" / "Update is stale")
  rather than presenting stale money as current. A provider without a
  configured or selected account keeps its panel and says `Not configured`; a
  configured account with no meter states why (waiting, paused after a failure, or
  metered-only) and carries the same failure/staleness marker as the other
  families. Device family: Ammo is iPhone-only and stays that way —
  `TARGETED_DEVICE_FAMILY = 1` for the app, the widget extension, and the project
  base. The landscape `systemExtraLarge` family is therefore never declared: it is
  iPad and Mac only, so on an iPhone-only build it produced a family nothing could
  install. `WidgetProviderPanels.accountsFamilies` appends
  `systemExtraLargePortrait` behind `#available(iOS 27.0, *)` (the deployment
  target is iOS 18.0), and `WidgetProviderPanels.isProviderBoard(_:)` is the one
  place that gate is spelled for both the timeline provider and the view.
- **Lock-screen** (`AmmoAccount`, accessoryCircular): gauge of "% left" for the
  account's most-consumed window.
- **Activity widget** (`AmmoActivity`, systemSmall/systemMedium): a configurable
  account + limit heatmap. Small shows seven weeks; medium shows thirteen weeks
  beside the current remaining percentage. Tapping opens that exact limit in the
  app's History tab.
- Per-widget account choice through `AppIntentConfiguration`: `SelectAccountIntent`
  chooses one account, while `SelectAccountsIntent` stores the ordered multi-account
  slots. Both hydrate `AccountEntity` values from the App Group snapshot file.
- Timeline: local countdown entries plus an adaptive reload policy; timeline
  generation may fetch through the shared coordinator, and the app also forces a
  reload after every successful fetch.
- Color semantics: normal → tint, ≥75% used → amber, ≥90% → red. Dark mode via
  `containerBackground(.fill.tertiary, for: .widget)` — no hardcoded backgrounds.

## macOS (explicit non-goal for now)

`UsageKit` compiles for macOS unchanged. A later `MenuBarExtra` SwiftUI app can reuse
the desktop credential readers from the harness for zero-onboarding usage bars in the
menu bar. Nothing in the current codebase may import iOS-only frameworks into
UsageKit, precisely to keep this door open.

## Repository layout

```
ammo/
├── SPEC.md                    ← this file (the shareable deliverable)
├── Package.swift              ← UsageKit + ammo-harness (SwiftPM)
├── Sources/UsageKit/          ← models, adapters, OAuth helpers
├── Sources/AmmoHarness/       ← macOS CLI: proves adapters w/ real local creds
├── Tests/UsageKitTests/       ← decode + onboarding tests
└── Apps/iOS/
    ├── project.yml            ← XcodeGen manifest (source of truth; .xcodeproj gitignored)
    ├── Shared/                ← compiled into app AND widget: App Group store, styling
    ├── Ammo/                  ← app: onboarding, Keychain, fetch pipeline, BG refresh, UI
    └── AmmoWidgets/           ← widget extension: intents, timelines, widget views
```

## Build & verify

```sh
swift test                 # decode/mapping/onboarding tests over fixtures
swift run ammo-harness     # live check against your own logged-in CLIs (macOS)
cd Apps/iOS && xcodegen    # generate Ammo.xcodeproj, then:
xcodebuild -project Ammo.xcodeproj -scheme Ammo \
  -destination 'generic/platform=iOS Simulator' build
open Ammo.xcodeproj        # set your team under Signing & Capabilities, run on device
```

The harness intentionally **never refreshes tokens** (rotation could log out your
CLIs). If it reports an expired Claude token, run `claude` once and retry.
