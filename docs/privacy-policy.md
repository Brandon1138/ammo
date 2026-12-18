# Ammo Privacy Policy

Effective: December 18, 2026

Ammo is an independent iOS app for viewing usage limits from services you
already use. Ammo is not affiliated with, endorsed by, or sponsored by
Anthropic, OpenAI, Cursor/Anysphere, OpenRouter, or Google.

## Data handling

- Ammo has no developer-operated backend. Network requests go directly from
  your device to the provider you choose, or — for Antigravity — from the app
  to your own private iCloud (CloudKit) database.
- Provider credentials are stored in iOS Keychain items configured with
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. They do not synchronize
  through iCloud Keychain and do not migrate to another device from a backup.
- Account labels, usage snapshots, refresh scheduling data, and usage history
  are stored locally in Ammo's App Group container so its widgets can render.
- Ammo includes no analytics, advertising, attribution, crash-reporting, or
  telemetry SDK. Ammo does not sell or share personal data.
- Demo mode uses generated sample data, stores no provider credentials, and
  makes no network requests.

## Antigravity CloudKit sync

- Antigravity stores **no Google OAuth credentials or tokens on iOS** and makes
  no requests to Google endpoints from your iPhone.
- The optional macOS companion (`ammo-companion`) writes normalized quota
  snapshots to your **private** CloudKit database (`iCloud.com.brandon.ammo`,
  record type `SyncedAccountSnapshot`). Ammo's developer cannot read that
  database.
- Only normalized usage data leaves the Mac: `schemaVersion`, `provider`
  (`antigravity`), optional SHA-256 `accountDigest`, `source` (`statusLine` or
  `cliUsage`), `snapshot` (optional plan label, window labels, percentages,
  reset timestamps, blocked flag, `fetchedAt`), and `exportedAt`.
- Raw emails, OAuth tokens, refresh tokens, raw `agy` stdout/response text,
  conversation IDs, and local paths are never uploaded.
- `AmmoWidgets` has no CloudKit entitlement and reads only the local App Group
  cache populated by the main app.

## Deletion and retention

Removing an account inside Ammo deletes its Keychain credentials (when present)
and local usage records. Remove accounts before uninstalling if you want an
explicit Keychain deletion; iOS controls uninstall-time Keychain retention and
does not provide apps an uninstall callback. App Group files are managed by iOS
with the app and extension containers. For Antigravity, you can also stop
`ammo-companion` on your Mac and delete Ammo's iCloud data in system settings.

## Provider processing

When you refresh usage or sign in, the selected provider receives requests and
processes them under its own privacy policy. For Antigravity, your Mac's
existing `agy` CLI handles authentication with Google locally, and only
normalized snapshots travel through Apple's private iCloud database. Ammo
receives the data only on your device and does not transmit it to Ammo's
developer.

## Contact

Questions or deletion issues: <https://github.com/Brandon1138/ammo/issues>

Source: <https://github.com/Brandon1138/ammo>
