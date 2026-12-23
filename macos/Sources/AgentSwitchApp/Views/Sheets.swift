import SwiftUI
import AppKit
import UniformTypeIdentifiers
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

struct ExportProfileSheet: View {
    @ObservedObject var viewModel: SwitcherViewModel
    let profile: AccountProfileSummary
    let onRunModalPanel: (@escaping () -> Void) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var encryptWithPassphrase: Bool = true
    @State private var passphrase: String = ""
    @State private var confirmPassphrase: String = ""
    @State private var didCopy: Bool = false
    @State private var localError: String?

    private var passphraseMismatch: Bool {
        encryptWithPassphrase && !confirmPassphrase.isEmpty && passphrase != confirmPassphrase
    }

    private var isExportDisabled: Bool {
        if encryptWithPassphrase {
            return passphrase.isEmpty || passphrase != confirmPassphrase
        }
        return false
    }

    private var effectivePassphrase: String? {
        encryptWithPassphrase ? passphrase : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Export \"\(profile.alias)\" (\(profile.provider.displayName))")
                    .font(.system(size: 14, weight: .semibold))
                if let email = profile.email, !email.isEmpty {
                    Text(email)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Encrypt with passphrase (Recommended)", isOn: $encryptWithPassphrase)
                .font(.system(size: 12))

            if encryptWithPassphrase {
                VStack(alignment: .leading, spacing: 8) {
                    SecureField("Passphrase", text: $passphrase)
                        .textFieldStyle(.roundedBorder)
                    SecureField("Confirm passphrase", text: $confirmPassphrase)
                        .textFieldStyle(.roundedBorder)
                    if passphraseMismatch {
                        Text("Passphrases do not match.")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text("Unencrypted output contains raw access/refresh tokens or API keys. Anyone with this file or text can use this account.")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
            }

            if profile.provider == .codex || profile.provider == .claude {
                Text("Note: \(profile.provider.displayName) rotates refresh tokens. Using the same account on two Macs at the same time may sign out the other Mac.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let localError {
                Text(localError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button(didCopy ? "Copied" : "Copy Text") {
                    copyShareableText()
                }
                .buttonStyle(.bordered)
                .disabled(isExportDisabled || didCopy)

                Button("Save File…") {
                    saveToFile()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isExportDisabled)
            }
        }
        .padding(18)
        .frame(width: 370)
    }

    private func copyShareableText() {
        localError = nil
        do {
            let exported = try viewModel.exportProfile(
                providerID: profile.provider,
                alias: profile.alias,
                passphrase: effectivePassphrase
            )
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(exported.shareableText, forType: .string)
            viewModel.notifyCopiedExport(
                providerID: profile.provider,
                alias: profile.alias,
                encrypted: exported.isEncrypted
            )
            didCopy = true
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                didCopy = false
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    private func saveToFile() {
        localError = nil
        let suggestedName = "\(profile.provider.rawValue)-\(profile.alias).agyswitch.json"
        let passphraseToUse = effectivePassphrase

        onRunModalPanel {
            let panel = NSSavePanel()
            panel.title = "Export \(profile.provider.displayName) Credential"
            panel.nameFieldStringValue = suggestedName
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destinationURL = panel.url else {
                return
            }

            do {
                _ = try viewModel.exportProfileToFile(
                    providerID: profile.provider,
                    alias: profile.alias,
                    destinationURL: destinationURL,
                    passphrase: passphraseToUse
                )
                dismiss()
            } catch {
                localError = error.localizedDescription
            }
        }
    }
}

struct ImportProfileSheet: View {
    enum SourceMode: String, CaseIterable, Identifiable {
        case file = "From File"
        case text = "Paste Text"
        var id: String { rawValue }
    }

    @ObservedObject var viewModel: SwitcherViewModel
    let onRunModalPanel: (@escaping () -> Void) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var sourceMode: SourceMode = .file
    @State private var selectedFileURL: URL?
    @State private var selectedFileData: Data?
    @State private var pastedText: String = ""
    @State private var alias: String = ""
    @State private var userEditedAlias: Bool = false
    @State private var passphrase: String = ""
    @State private var overwrite: Bool = false
    @State private var detectedHeader: CredentialBundleHeader?
    @State private var previewMeta: DecodedCredentialBundle?
    @State private var localError: String?
    @State private var isSubmitting: Bool = false

    private var activeInputData: Data? {
        switch sourceMode {
        case .file:
            return selectedFileData
        case .text:
            let trimmed = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Data(trimmed.utf8)
        }
    }

    private var fileStemFallback: String? {
        guard sourceMode == .file, let url = selectedFileURL else { return nil }
        return CredentialBundleCodec.sanitizeAliasFallback(url.deletingPathExtension().lastPathComponent)
    }

    private var aliasValidationError: String? {
        guard !alias.isEmpty else { return nil }
        do {
            _ = try AliasValidator.validate(alias)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var isImportDisabled: Bool {
        if isSubmitting { return true }
        guard activeInputData != nil, let header = detectedHeader else { return true }
        if alias.trimmingCharacters(in: .whitespaces).isEmpty || aliasValidationError != nil {
            return true
        }
        if header.isEncrypted && passphrase.isEmpty {
            return true
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import Account Credential")
                .font(.system(size: 14, weight: .semibold))

            Picker("Source", selection: $sourceMode) {
                ForEach(SourceMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: sourceMode) { _, _ in
                inspectCurrentInput()
            }

            if sourceMode == .file {
                HStack(spacing: 8) {
                    Button("Choose File…") {
                        chooseFile()
                    }
                    .buttonStyle(.bordered)

                    if let url = selectedFileURL {
                        Text(url.lastPathComponent)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("No file selected")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Paste `agyswitch1:...` or JSON")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Paste from Clipboard") {
                            if let clip = NSPasteboard.general.string(forType: .string) {
                                pastedText = clip
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    TextEditor(text: $pastedText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(height: 84)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                        )
                        .onChange(of: pastedText) { _, _ in
                            inspectCurrentInput()
                        }
                }
            }

            if let header = detectedHeader {
                detectedBadge(header: header, preview: previewMeta)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Profile Alias")
                    .font(.system(size: 11.5, weight: .medium))
                TextField("e.g. work, personal, backup", text: Binding(
                    get: { alias },
                    set: { newValue in
                        userEditedAlias = true
                        alias = newValue
                    }
                ))
                .textFieldStyle(.roundedBorder)
                if let aliasValidationError {
                    Text(aliasValidationError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }

            if detectedHeader?.isEncrypted == true {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Passphrase")
                        .font(.system(size: 11.5, weight: .medium))
                    SecureField("Enter passphrase used during export", text: $passphrase)
                        .textFieldStyle(.roundedBorder)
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
                Button("Import Profile") {
                    submitImport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isImportDisabled)
            }
        }
        .padding(18)
        .frame(width: 390)
    }

    private func detectedBadge(header: CredentialBundleHeader, preview: DecodedCredentialBundle?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: header.provider.iconSystemName)
                .foregroundStyle(Color.accentColor)
                .font(.system(size: 13))

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(header.provider.displayName)
                        .font(.system(size: 12, weight: .semibold))
                    Label(
                        header.isEncrypted ? "Encrypted" : "Unencrypted",
                        systemImage: header.isEncrypted ? "lock.fill" : "lock.open"
                    )
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (header.isEncrypted ? Color.green : Color.orange).opacity(0.14),
                        in: Capsule()
                    )
                    .foregroundStyle(header.isEncrypted ? .green : .orange)
                }
                if let preview {
                    let detail = preview.email ?? preview.planLabel ?? preview.authMode
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if header.isRawProfileFallback {
                    Text("Raw provider JSON detected")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func chooseFile() {
        onRunModalPanel {
            let panel = NSOpenPanel()
            panel.title = "Choose Credential File to Import"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else {
                return
            }
            do {
                let data = try Data(contentsOf: url)
                selectedFileURL = url
                selectedFileData = data
                inspectCurrentInput()
            } catch {
                selectedFileURL = nil
                selectedFileData = nil
                detectedHeader = nil
                previewMeta = nil
                localError = "Failed to read file: \(error.localizedDescription)"
            }
        }
    }

    private func inspectCurrentInput() {
        localError = nil
        detectedHeader = nil
        previewMeta = nil

        guard let data = activeInputData else { return }
        do {
            let header = try viewModel.inspectImportData(data)
            detectedHeader = header

            if !header.isEncrypted {
                previewMeta = try? viewModel.previewImportData(data, passphrase: nil)
            }

            if !userEditedAlias {
                if let suggested = header.alias {
                    alias = suggested
                } else if let fallback = fileStemFallback {
                    alias = fallback
                }
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitImport() {
        guard let data = activeInputData else { return }
        isSubmitting = true
        localError = nil
        let passToUse = detectedHeader?.isEncrypted == true ? passphrase : nil
        let fallback = fileStemFallback

        Task {
            do {
                _ = try await viewModel.importCredentialData(
                    data,
                    passphrase: passToUse,
                    aliasOverride: alias,
                    force: overwrite,
                    suggestedAliasFallback: fallback
                )
                dismiss()
            } catch {
                localError = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}
