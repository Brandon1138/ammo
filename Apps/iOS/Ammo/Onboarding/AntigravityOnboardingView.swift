import SwiftUI
import UIKit
import UsageKit

/// Mac companion onboarding for Antigravity.
///
/// iOS never performs Google OAuth, never stores Google tokens, and never calls
/// `cloudcode-pa.googleapis.com`. Usage arrives solely through the user's
/// private CloudKit database written by `ammo-companion` on macOS.
struct AntigravityOnboardingView: View {
    @Environment(AccountStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// Set when opened from an existing Antigravity account or Settings.
    var reconnecting: StoredAccount?

    @State private var label = ""
    @State private var isWorking = false
    @State private var notice: (title: String, message: String, systemImage: String)?
    @State private var copiedCommand: String?

    private static let setupCheckCommand = "ammo-companion setup-check"
    private static let refreshCommand = "ammo-companion refresh"
    private static let statusLineSnippet = """
    {
      "statusLine": {
        "type": "command",
        "command": "ammo-companion statusline",
        "stack_with_default": true
      }
    }
    """

    private var existingAccount: StoredAccount? {
        reconnecting ?? store.states.first { $0.account.provider == .antigravity }?.account
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Label") {
                    TextField("Antigravity", text: $label)
                        .autocorrectionDisabled()
                }

                Section {
                    Text("Antigravity usage is synced from your Mac through your private iCloud database. No Google sign-in or token is stored on this iPhone.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("How it works")
                }

                Section {
                    commandRow(
                        step: "1. Check agy & hook config",
                        command: Self.setupCheckCommand)
                    commandRow(
                        step: "2. Optional statusLine hook (~/.gemini/antigravity-cli/settings.json)",
                        command: Self.statusLineSnippet)
                    commandRow(
                        step: "3. Push a snapshot now",
                        command: Self.refreshCommand)
                } header: {
                    Text("Mac companion setup")
                } footer: {
                    Text("Sign into the same Apple Account on your Mac and iPhone. Only normalized quota percentages, reset times, optional plan label, timestamps, and a hashed account digest leave your Mac. No emails, OAuth tokens, or raw CLI output are synced.")
                }

                if let notice {
                    Section {
                        InlineStatusNotice(
                            title: notice.title,
                            message: notice.message,
                            systemImage: notice.systemImage)
                    }
                }

                Section {
                    Button {
                        Task { await saveAndSync() }
                    } label: {
                        HStack {
                            if isWorking {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(primaryButtonTitle)
                        }
                    }
                    .disabled(isWorking)
                }
            }
            .navigationTitle(existingAccount == nil ? "Add Antigravity" : "Antigravity Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                if label.isEmpty, let existingAccount {
                    label = existingAccount.label
                }
            }
        }
    }

    private var primaryButtonTitle: String {
        if isWorking { return "Syncing…" }
        return existingAccount == nil ? "Add & Sync from iCloud" : "Save & Sync Now"
    }

    private func commandRow(step: String, command: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(step)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(copiedCommand == command ? "Copied" : "Copy") {
                    UIPasteboard.general.string = command
                    copiedCommand = command
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            Text(command)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func saveAndSync() async {
        guard !isWorking else { return }
        isWorking = true
        notice = nil
        defer { isWorking = false }

        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmed.isEmpty ? ProviderID.antigravity.displayName : trimmed

        do {
            // D4: v1 treats Antigravity as one account, updating in place if
            // one already exists. No Keychain item or AccountMutationStore
            // entry is created because there are no iOS credentials to store.
            let targetID: UUID
            let reason: RefreshReason
            if let existing = existingAccount {
                _ = try SharedStore.updateAccount(id: existing.id) { stored in
                    stored.label = resolvedLabel
                }
                targetID = existing.id
                reason = .manual
            } else {
                let account = StoredAccount(
                    provider: .antigravity,
                    label: resolvedLabel,
                    tokensImported: false,
                    identity: nil)
                try SharedStore.insert(AccountState(account: account))
                targetID = account.id
                reason = .accountAdded
            }

            let outcomes = await store.refresh(ids: [targetID], reason: reason)
            if case .failed(_, _, _, _) = outcomes.first {
                let current = store.states.first { $0.id == targetID }
                if let failure = current?.activeFailure,
                   let info = AntigravityCopy.refreshNotice(for: failure, diagnostic: current?.lastError) {
                    notice = (info.title, info.message, info.systemImage)
                } else {
                    dismiss()
                }
                return
            }
            dismiss()
        } catch {
            AmmoLog.refresh.error("Antigravity setup failed: \(String(describing: error), privacy: .private)")
            notice = ("Couldn't save account", "Try again in a moment.", "exclamationmark.circle")
        }
    }
}
