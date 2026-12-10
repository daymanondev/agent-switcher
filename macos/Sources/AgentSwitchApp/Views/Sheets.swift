import SwiftUI
import AgentSwitchCore

struct SaveActiveSheet: View {
    @ObservedObject var viewModel: SwitcherViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var alias: String = ""
    @State private var overwrite: Bool = false
    @State private var localError: String?
    @State private var isSubmitting: Bool = false

    private var validationError: String? {
        guard !alias.isEmpty else { return nil }
        do {
            _ = try AliasValidator.validate(alias)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Active \(viewModel.selectedProvider.displayName) Session")
                .font(.system(size: 14, weight: .semibold))

            if let session = viewModel.currentActiveSession {
                HStack(spacing: 6) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .foregroundStyle(.green)
                    Text(session.email ?? "Signed-in session detected")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No active \(viewModel.selectedProvider.cliName) session detected yet. Sign in first or use Add Account.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Profile Alias")
                    .font(.system(size: 11.5, weight: .medium))
                TextField("e.g. work, personal, pro1", text: $alias)
                    .textFieldStyle(.roundedBorder)
                if let validationError {
                    Text(validationError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }

            Toggle("Overwrite if alias already exists", isOn: $overwrite)
                .font(.system(size: 12))

            if let localError {
                Text(localError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Profile") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(alias.trimmingCharacters(in: .whitespaces).isEmpty || validationError != nil || isSubmitting)
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private func submit() {
        isSubmitting = true
        localError = nil
        Task {
            do {
                try await viewModel.saveActiveProfile(alias: alias, force: overwrite)
                dismiss()
            } catch {
                localError = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}

struct AddAccountSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case browserOAuth = "Browser Sign-In"
        case apiKey = "API Key"
        var id: String { rawValue }
    }

    @ObservedObject var viewModel: SwitcherViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var alias: String = ""
    @State private var mode: Mode = .browserOAuth
    @State private var apiKey: String = ""
    @State private var overwrite: Bool = false
    @State private var localError: String?
    @State private var isWaitingForBrowser: Bool = false

    private var validationError: String? {
        guard !alias.isEmpty else { return nil }
        do {
            _ = try AliasValidator.validate(alias)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add \(viewModel.selectedProvider.displayName) Account")
                .font(.system(size: 14, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("Profile Alias")
                    .font(.system(size: 11.5, weight: .medium))
                TextField("e.g. work, pro2, backup", text: $alias)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isWaitingForBrowser)
                if let validationError {
                    Text(validationError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }

            if viewModel.currentProvider.supportsAPIKey {
                Picker("Method", selection: $mode) {
                    ForEach(Mode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isWaitingForBrowser)
            }

            if mode == .apiKey && viewModel.currentProvider.supportsAPIKey {
                VStack(alignment: .leading, spacing: 6) {
                    Text("OpenAI API Key")
                        .font(.system(size: 11.5, weight: .medium))
                    SecureField("sk-...", text: $apiKey)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                Text("Opens your default browser to authenticate without touching your currently active \(viewModel.selectedProvider.cliName) session.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Overwrite if alias already exists", isOn: $overwrite)
                .font(.system(size: 12))
                .disabled(isWaitingForBrowser)

            if isWaitingForBrowser {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for browser sign-in to complete…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            if let localError {
                Text(localError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    if isWaitingForBrowser {
                        viewModel.cancelPendingAddAccount()
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(mode == .apiKey && viewModel.currentProvider.supportsAPIKey ? "Save Key" : "Continue in Browser") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitDisabled)
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    private var isSubmitDisabled: Bool {
        if isWaitingForBrowser { return true }
        if alias.trimmingCharacters(in: .whitespaces).isEmpty || validationError != nil { return true }
        if mode == .apiKey && viewModel.currentProvider.supportsAPIKey {
            return apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    private func submit() {
        localError = nil
        isWaitingForBrowser = true
        let method: AddAccountMethod = (mode == .apiKey && viewModel.currentProvider.supportsAPIKey)
            ? .apiKey(apiKey)
            : .browserOAuth

        Task {
            do {
                try await viewModel.addAccount(alias: alias, method: method, force: overwrite)
                dismiss()
            } catch AgentSwitchError.oauthCancelled {
                localError = nil
            } catch {
                localError = error.localizedDescription
            }
            isWaitingForBrowser = false
        }
    }
}

struct RenameProfileSheet: View {
    @ObservedObject var viewModel: SwitcherViewModel
    let profile: AccountProfileSummary
    @Environment(\.dismiss) private var dismiss

    @State private var newAlias: String
    @State private var localError: String?
    @State private var isSubmitting: Bool = false

    init(viewModel: SwitcherViewModel, profile: AccountProfileSummary) {
        self.viewModel = viewModel
        self.profile = profile
        self._newAlias = State(initialValue: profile.alias)
    }

    private var validationError: String? {
        guard !newAlias.isEmpty else { return nil }
        do {
            _ = try AliasValidator.validate(newAlias)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \"\(profile.alias)\"")
                .font(.system(size: 14, weight: .semibold))

            TextField("New alias", text: $newAlias)
                .textFieldStyle(.roundedBorder)

            if let validationError {
                Text(validationError)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            if let localError {
                Text(localError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(newAlias.trimmingCharacters(in: .whitespaces).isEmpty || validationError != nil || isSubmitting)
            }
        }
        .padding(18)
        .frame(width: 320)
    }

    private func submit() {
        isSubmitting = true
        localError = nil
        Task {
            do {
                try await viewModel.renameProfile(providerID: profile.provider, from: profile.alias, to: newAlias)
                dismiss()
            } catch {
                localError = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}
