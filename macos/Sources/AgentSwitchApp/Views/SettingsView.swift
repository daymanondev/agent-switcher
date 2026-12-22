import SwiftUI
import AgentSwitchCore

public struct SettingsView: View {
    @ObservedObject var viewModel: SwitcherViewModel
    @ObservedObject var hotkeyManager: GlobalHotkeyManager
    @ObservedObject var launchAtLoginManager: LaunchAtLoginManager
    let onQuit: () -> Void

    @State private var renameTarget: AccountProfileSummary?

    public init(
        viewModel: SwitcherViewModel,
        hotkeyManager: GlobalHotkeyManager,
        launchAtLoginManager: LaunchAtLoginManager,
        onQuit: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.hotkeyManager = hotkeyManager
        self.launchAtLoginManager = launchAtLoginManager
        self.onQuit = onQuit
    }

    public var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            accountsTab
                .tabItem {
                    Label("Accounts", systemImage: "person.2")
                }

            diagnosticsTab
                .tabItem {
                    Label("Diagnostics", systemImage: "wrench.and.screwdriver")
                }
        }
        .frame(width: 500, height: 380)
        .onAppear {
            launchAtLoginManager.refreshStatus()
            Task {
                await viewModel.refreshAllProvidersMetadataOnly()
            }
        }
        .sheet(item: $renameTarget) { profile in
            RenameProfileSheet(viewModel: viewModel, profile: profile)
        }
    }

    private var generalTab: some View {
        Form {
            Section("Startup & Menu Bar") {
                Toggle("Launch Agent Switch at Login", isOn: Binding(
                    get: { launchAtLoginManager.isEnabled },
                    set: { launchAtLoginManager.setEnabled($0) }
                ))
                .disabled(!launchAtLoginManager.isRunningFromAppBundle)

                if let note = launchAtLoginManager.statusNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("Default Popover Tab", selection: $viewModel.defaultStartupProvider) {
                    ForEach(ProviderID.allCases) { pid in
                        Text(pid.displayName).tag(pid)
                    }
                }
            }

            Section("Global Hotkey") {
                Toggle("Enable Global Shortcut to Toggle Popover", isOn: $hotkeyManager.isEnabled)

                Picker("Shortcut", selection: $hotkeyManager.selectedPresetId) {
                    ForEach(HotkeyPreset.presets) { preset in
                        Text(preset.label).tag(preset.id)
                    }
                }
                .disabled(!hotkeyManager.isEnabled)
            }

            Section("Quota Polling") {
                Text("On-demand only: quotas refresh automatically when you open the Menu Bar popover or click Refresh.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Quit Agent Switch", role: .destructive) {
                        onQuit()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var accountsTab: some View {
        List {
            ForEach(ProviderID.allCases) { pid in
                Section(pid.displayName) {
                    let profiles = viewModel.profilesByProvider[pid] ?? []
                    if profiles.isEmpty {
                        Text("No saved \(pid.displayName) profiles")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(profiles) { profile in
                            HStack(spacing: 10) {
                                Image(systemName: profile.isActive ? "checkmark.circle.fill" : "person.circle")
                                    .foregroundStyle(profile.isActive ? .green : .secondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(profile.alias)
                                            .fontWeight(.medium)
                                        if let plan = profile.quota?.tierDisplayName ?? profile.planLabel {
                                            Text(plan)
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.secondary.opacity(0.15), in: Capsule())
                                        }
                                    }
                                    if let email = profile.email {
                                        Text(email)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                Button("Rename") {
                                    renameTarget = profile
                                }
                                .controlSize(.small)

                                Button("Delete", role: .destructive) {
                                    Task {
                                        await viewModel.deleteProfile(providerID: pid, alias: profile.alias)
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
    }

    private var diagnosticsTab: some View {
        let profilesDir = FileProfileStore.defaultBaseDirectoryURL()
        let agyBin = AntigravityOAuthService.findAgyBinaryPath() ?? "Not detected"
        let oauthConfig = AntigravityOAuthConfig.defaultOAuthConfigURL().path
        let agyFallback = AntigravityProvider.defaultFallbackFileURL().path
        let codexAuth = CodexProvider.defaultAuthFileURL().path
        let claudeMeta = ClaudeProvider.defaultClaudeJSONURL().path
        let geminiCreds = GeminiCLIProvider.defaultGeminiDirectoryURL().appendingPathComponent("oauth_creds.json").path
        let geminiScript = GeminiCLIOAuthService.findOAuth2ScriptURL()?.path ?? "Not detected"

        return Form {
            Section("Storage & Paths") {
                LabeledContent("Saved Profiles Directory") {
                    HStack(spacing: 8) {
                        Text(profilesDir.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Reveal in Finder") {
                            try? FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.activateFileViewerSelecting([profilesDir])
                        }
                        .controlSize(.small)
                    }
                }
                LabeledContent("Antigravity Active Slot", value: "\(AntigravityProvider.keychainService):\(AntigravityProvider.primaryAccount)")
                LabeledContent("Antigravity Fallback File", value: agyFallback)
                LabeledContent("Antigravity OAuth Cache", value: oauthConfig)
                LabeledContent("Detected `agy` Binary", value: agyBin)
                LabeledContent("Antigravity Usage Source", value: LocalAgyCLIUsageRunner.lastDiagnosticStatus)
                LabeledContent("Codex Active Auth File", value: codexAuth)
                LabeledContent("Claude Active Slot", value: ClaudeProvider.activeKeychainService)
                LabeledContent("Claude Metadata File", value: claudeMeta)
                LabeledContent("Gemini CLI Creds File", value: geminiCreds)
                LabeledContent("Detected Gemini CLI OAuth Script", value: geminiScript)
            }

            Section("About") {
                LabeledContent("Application", value: "Agent Switch")
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")
                LabeledContent("Profile Storage", value: "Local JSON files (0600, CLI & Paseo compatible)")
            }
        }
        .formStyle(.grouped)
    }
}
