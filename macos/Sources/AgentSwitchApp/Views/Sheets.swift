import SwiftUI
import AppKit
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

    /// Where a browser sign-in happens: the default browser here, or a login link sent elsewhere.
    enum SignInTarget: String, CaseIterable, Identifiable {
        case thisMac = "This Mac"
        case remoteLink = "Remote Link"
        var id: String { rawValue }
    }

    @ObservedObject var viewModel: SwitcherViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var alias: String = ""
    @State private var mode: Mode = .browserOAuth
    @State private var signInTarget: SignInTarget = .thisMac
    @State private var apiKey: String = ""
    @State private var overwrite: Bool = false
    @State private var localError: String?
    @State private var callbackURL: String = ""
    @State private var isExchangingCallback: Bool = false
    @State private var didCopyLink: Bool = false
    @State private var didRestorePendingFlow: Bool = false

    /// True while an add-account flow is running, whether started here or restored on appear.
    private var isWaiting: Bool { viewModel.pendingAddAccount != nil }
    private var usesAPIKey: Bool { mode == .apiKey && viewModel.currentProvider.supportsAPIKey }
    private var isRemoteTarget: Bool { signInTarget == .remoteLink }
    private var displayedError: String? { localError ?? viewModel.addAccountError }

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
                    .disabled(isWaiting)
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
                .disabled(isWaiting)
            }

            if mode == .apiKey && viewModel.currentProvider.supportsAPIKey {
                VStack(alignment: .leading, spacing: 6) {
                    Text("OpenAI API Key")
                        .font(.system(size: 11.5, weight: .medium))
                    SecureField("sk-...", text: $apiKey)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Sign in on", selection: $signInTarget) {
                        ForEach(SignInTarget.allCases) { target in
                            Text(target.rawValue).tag(target)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isWaiting)

                    Text(
                        isRemoteTarget
                            ? "Creates a login link to send to whoever owns the account. No browser opens on this Mac; the account is saved here once they sign in."
                            : "Opens your default browser to authenticate without touching your currently active \(viewModel.selectedProvider.cliName) session."
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle("Overwrite if alias already exists", isOn: $overwrite)
                .font(.system(size: 12))
                .disabled(isWaiting)

            if isWaiting {
                if let pending = viewModel.pendingSignIn {
                    relaySignInPanel(pending)
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(isRemoteTarget ? "Waiting for the remote sign-in…" : "Waiting for browser sign-in to complete…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let displayedError {
                Text(displayedError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    if isWaiting {
                        viewModel.cancelPendingAddAccount()
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(primaryButtonTitle) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitDisabled)
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear(perform: restorePendingFlowIfAny)
        .onChange(of: viewModel.pendingAddAccount) { _, pending in
            guard pending == nil else { return }
            isExchangingCallback = false
            if viewModel.addAccountError == nil {
                dismiss()
            }
        }
    }

    private var primaryButtonTitle: String {
        if usesAPIKey { return "Save Key" }
        return isRemoteTarget ? "Create Login Link" : "Continue in Browser"
    }

    private var isSubmitDisabled: Bool {
        if isWaiting { return true }
        if alias.trimmingCharacters(in: .whitespaces).isEmpty || validationError != nil { return true }
        if usesAPIKey {
            return apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    private var isCallbackSubmitDisabled: Bool {
        callbackURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A pending flow outlives this sheet (the browser or chat app takes focus and the popover
    /// closes), so a reopened sheet picks the in-progress sign-in back up.
    private func restorePendingFlowIfAny() {
        guard !didRestorePendingFlow, let request = viewModel.pendingAddAccount else { return }
        didRestorePendingFlow = true
        alias = request.alias
        overwrite = request.force
        switch request.method {
        case .apiKey(let key):
            mode = .apiKey
            apiKey = key
        case .browserOAuth(let options):
            signInTarget = options.opensLocalBrowser ? .thisMac : .remoteLink
        }
    }

    private func submit() {
        localError = nil
        isExchangingCallback = false
        let method: AddAccountMethod = usesAPIKey
            ? .apiKey(apiKey)
            : .browserOAuth(isRemoteTarget ? .remote : .local)

        Task {
            await viewModel.addAccount(alias: alias, method: method, force: overwrite)
        }
    }

    /// Hands a pasted callback URL to the loopback server; the running flow exchanges the code.
    private func submitCallback(_ pending: PendingBrowserSignIn) {
        localError = nil
        do {
            try pending.submit(callbackURL: callbackURL)
            isExchangingCallback = true
        } catch {
            localError = error.localizedDescription
        }
    }

    private func copyLoginLink(_ pending: PendingBrowserSignIn) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pending.authorizationURL.absoluteString, forType: .string)
        didCopyLink = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            didCopyLink = false
        }
    }

    /// Link + paste field for signing in on another device: send the link, get the callback URL back.
    @ViewBuilder
    private func relaySignInPanel(_ pending: PendingBrowserSignIn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if isExchangingCallback || pending.isAnswered {
                        Text("Verifying sign-in and saving the account…")
                    } else {
                        Text("Waiting for sign-in… \(countdown(pending.timeRemaining)) left")
                    }
                }
                Spacer()
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)

            if !isExchangingCallback && !pending.isAnswered {
                Divider()

                Text(pending.opensLocalBrowser
                     ? "Signing in on another device? Send them this link:"
                     : "Send this link to the person who should sign in:")
                    .font(.system(size: 11.5, weight: .medium))

                HStack(spacing: 6) {
                    Text(pending.authorizationURL.absoluteString)
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button(didCopyLink ? "Copied" : "Copy Link") {
                        copyLoginLink(pending)
                    }
                    .disabled(didCopyLink)
                }

                Text("After they sign in, their browser lands on a page that can't load. Ask them to copy the full URL from the address bar and send it back.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    TextField("Paste that URL here", text: $callbackURL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submitCallback(pending) }
                    Button("Finish Sign-In") {
                        submitCallback(pending)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isCallbackSubmitDisabled)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
    }

    private func countdown(_ interval: TimeInterval) -> String {
        let total = Int(interval.rounded(.up))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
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
