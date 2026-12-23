import SwiftUI
import AgentSwitchCore

private enum PopoverSheet: Identifiable {
    case saveActive
    case addAccount
    case importProfile
    case rename(AccountProfileSummary)
    case exportProfile(AccountProfileSummary)

    var id: String {
        switch self {
        case .saveActive: return "saveActive"
        case .addAccount: return "addAccount"
        case .importProfile: return "importProfile"
        case .rename(let profile): return "rename-\(profile.id)"
        case .exportProfile(let profile): return "export-\(profile.id)"
        }
    }
}

public struct PopoverRootView: View {
    @ObservedObject var viewModel: SwitcherViewModel
    let onOpenSettings: () -> Void
    let onQuit: () -> Void
    let onRunModalPanel: (@escaping () -> Void) -> Void

    @State private var activeSheet: PopoverSheet?
    @State private var deleteCandidate: AccountProfileSummary?

    public init(
        viewModel: SwitcherViewModel,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        onRunModalPanel: @escaping (@escaping () -> Void) -> Void = { $0() }
    ) {
        self.viewModel = viewModel
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        self.onRunModalPanel = onRunModalPanel
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            providerTabs
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if let banner = viewModel.banner {
                bannerView(banner)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            if let errorMessage = viewModel.errorMessage {
                errorCallout(errorMessage)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            if let request = viewModel.pendingAddAccount {
                pendingSignInNotice(request)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            accountListSection
                .frame(minHeight: 160, maxHeight: 440)

            Divider()
            bottomActionBar
        }
        .frame(width: 440)
        .background(.regularMaterial)
        .onAppear {
            // A pending sign-in outlives the popover (the browser or chat app took focus); bring
            // its sheet back with the login link and the callback field.
            if activeSheet == nil, viewModel.pendingAddAccount != nil {
                activeSheet = .addAccount
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .saveActive:
                SaveActiveSheet(viewModel: viewModel)
            case .addAccount:
                AddAccountSheet(viewModel: viewModel)
            case .importProfile:
                ImportProfileSheet(viewModel: viewModel, onRunModalPanel: onRunModalPanel)
            case .rename(let profile):
                RenameProfileSheet(viewModel: viewModel, profile: profile)
            case .exportProfile(let profile):
                ExportProfileSheet(viewModel: viewModel, profile: profile, onRunModalPanel: onRunModalPanel)
            }
        }
        .confirmationDialog(
            "Delete Profile?",
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let candidate = deleteCandidate {
                Button("Delete \"\(candidate.alias)\"", role: .destructive) {
                    Task {
                        await viewModel.deleteProfile(providerID: candidate.provider, alias: candidate.alias)
                    }
                    deleteCandidate = nil
                }
            }
            Button("Cancel", role: .cancel) {
                deleteCandidate = nil
            }
        } message: {
            if let candidate = deleteCandidate {
                Text("This removes the saved \(candidate.provider.displayName) snapshot \"\(candidate.alias)\" from local storage.")
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Switch")
                    .font(.system(size: 13.5, weight: .semibold))
                if let active = viewModel.currentActiveSession {
                    let activeLabel = active.matchedAlias ?? active.email ?? "Signed in"
                    Text("Active: \(activeLabel)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("No active \(viewModel.selectedProvider.cliName) session")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if let refreshed = viewModel.currentLastRefreshed, !viewModel.isLoading {
                Text(refreshed, style: .time)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            Button {
                Task {
                    await viewModel.refreshCurrentProvider()
                }
            } label: {
                if viewModel.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .medium))
                }
            }
            .buttonStyle(.borderless)
            .help("Refresh quotas")
            .disabled(viewModel.isLoading)

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.borderless)
            .help("Open Settings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var providerTabs: some View {
        Picker("Provider", selection: $viewModel.selectedProvider) {
            ForEach(ProviderID.allCases) { provider in
                Label(provider.displayName, systemImage: provider.iconSystemName)
                    .tag(provider)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    private var accountListSection: some View {
        let profiles = viewModel.currentProfiles
        if viewModel.isLoading && profiles.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading \(viewModel.selectedProvider.displayName) accounts…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
        } else if profiles.isEmpty {
            emptyStateView
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(profiles) { profile in
                        AccountCardView(
                            profile: profile,
                            isBusy: viewModel.isPerformingAction,
                            onUse: {
                                Task {
                                    await viewModel.switchProfile(alias: profile.alias)
                                }
                            },
                            onExport: {
                                activeSheet = .exportProfile(profile)
                            },
                            onRename: {
                                activeSheet = .rename(profile)
                            },
                            onDelete: {
                                deleteCandidate = profile
                            }
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: viewModel.selectedProvider.iconSystemName)
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text("No saved \(viewModel.selectedProvider.displayName) profiles")
                .font(.system(size: 13, weight: .semibold))
            Text(
                viewModel.currentActiveSession != nil
                    ? "Your current session is ready to snapshot with Save Active, or add another account via browser."
                    : "Click Add Account to sign in via browser, or sign in via `\(viewModel.selectedProvider.cliName)` and click Save Active."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var bottomActionBar: some View {
        HStack(spacing: 6) {
            Button {
                Task {
                    await viewModel.switchToBest()
                }
            } label: {
                Label("Switch Best", systemImage: "wand.and.stars")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(viewModel.currentProfiles.isEmpty || viewModel.isPerformingAction || viewModel.isLoading)

            Spacer(minLength: 4)

            Button {
                activeSheet = .importProfile
            } label: {
                Label("Import", systemImage: "square.and.arrow.down.on.square")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isPerformingAction)

            Button {
                activeSheet = .saveActive
            } label: {
                Label("Save Active", systemImage: "square.and.arrow.down")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isPerformingAction)

            Button {
                activeSheet = .addAccount
            } label: {
                Label("Add", systemImage: "plus")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isPerformingAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func bannerView(_ banner: BannerNotification) -> some View {
        let color: Color = switch banner.kind {
        case .success: .green
        case .info: .blue
        case .error: .red
        }
        return HStack(spacing: 8) {
            Image(systemName: banner.kind == .success ? "checkmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(color)
                .font(.system(size: 13))
            Text(banner.message)
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                viewModel.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(color.opacity(0.28), lineWidth: 1)
        )
    }

    private func errorCallout(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12.5))
            Text(message)
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Shown while an add-account sign-in is pending and its sheet isn't on screen, so the flow
    /// can still be reopened or cancelled.
    private func pendingSignInNotice(_ request: AddAccountRequest) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Signing in to \(request.provider.displayName) as \"\(request.alias)\"…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button("Open") {
                // Clear first so a stale sheet value still triggers a fresh presentation.
                activeSheet = nil
                Task { @MainActor in activeSheet = .addAccount }
            }
            Button("Cancel") { viewModel.cancelPendingAddAccount() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct AccountCardView: View {
    let profile: AccountProfileSummary
    let isBusy: Bool
    let onUse: () -> Void
    let onExport: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(profile.isActive ? Color.green : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)

                Text(profile.alias)
                    .font(.system(size: 13, weight: .semibold))

                if let plan = profile.quota?.tierDisplayName ?? profile.planLabel {
                    Text(plan)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.secondary)
                }

                if profile.isActive {
                    Text("Active")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(.green)
                }

                Spacer()

                if profile.isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                } else {
                    Button("Use") {
                        onUse()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isBusy)
                }

                Menu {
                    if !profile.isActive {
                        Button("Switch to \(profile.alias)") { onUse() }
                        Divider()
                    }
                    Button("Export Credential…") { onExport() }
                    Button("Rename…") { onRename() }
                    Button("Delete", role: .destructive) { onDelete() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 20)
            }

            if let email = profile.email, !email.isEmpty {
                Text(email)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let quota = profile.quota {
                if let err = quota.errorMessage {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else if quota.isApiKey {
                    HStack {
                        Image(systemName: "key.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text("Pay-as-you-go API Key (no fixed quota windows)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 5) {
                        if let w5h = quota.primaryWindow {
                            QuotaBarRow(window: w5h)
                        }
                        if let wWeek = quota.secondaryWindow {
                            QuotaBarRow(window: wWeek)
                        }
                        ForEach(quota.extraWindows) { extra in
                            QuotaBarRow(window: extra)
                        }
                    }
                }
            } else {
                Text("Quota not loaded yet — click Refresh.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(profile.isActive ? Color.accentColor.opacity(0.06) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(profile.isActive ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct QuotaBarRow: View {
    let window: QuotaWindow

    private var barColor: Color {
        if window.disabled { return .secondary }
        if window.percentage >= 50 { return .green }
        if window.percentage >= 20 { return .orange }
        return .red
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack {
                Text(window.label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if window.disabled {
                    Text("Paused (weekly limit)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(window.percentage)% · \(window.humanCountdown)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(window.percentage < 20 ? .red : .secondary)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.09))
                    if !window.disabled {
                        Capsule()
                            .fill(barColor.opacity(0.85))
                            .frame(width: max(0, geo.size.width * CGFloat(window.remainingFraction)))
                    }
                }
            }
            .frame(height: 5)
        }
    }
}
