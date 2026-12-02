#if os(tvOS)
import SmartTubeIOSCore
import SwiftUI

// MARK: - TVRemoteAccessibilityID

enum TVRemoteAccessibilityID {
    static let settingsLinkRow = "settings.tvRemoteLink"
    static let enableToggle = "settings.tvRemote.enableToggle"
    static let statusRow = "settings.tvRemote.statusRow"
    static let pairingCode = "settings.tvRemote.pairingCode"
    static let refreshCodeButton = "settings.tvRemote.refreshCodeButton"
    static let unlinkButton = "settings.tvRemote.unlinkButton"
}

// MARK: - TVRemoteSettingsView
//
// 10-foot tvOS UI for YouTube's native "Link with TV code" (Lounge Screen)
// integration. Lets any native YouTube remote (YouTube mobile/web apps or
// compatible Lounge remotes) pair with this Apple TV, cast videos, control
// playback, and follow live playback progress.

public struct TVRemoteSettingsView: View {
    @Environment(SettingsStore.self) private var store
    @Environment(TVRemoteCoordinator.self) private var tvRemote
    @State private var showUnlinkConfirm = false

    public init() {}

    public var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Toggle("Enable TV Remote Control", isOn: $store.settings.tvRemoteEnabled)
                    .accessibilityIdentifier(TVRemoteAccessibilityID.enableToggle)

                LabeledContent("Screen Name", value: tvRemote.screenName)
                LabeledContent("Status") {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 12, height: 12)
                        Text(tvRemote.connectionState.label)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier(TVRemoteAccessibilityID.statusRow)
            } header: {
                Text("YouTube TV Remote")
            } footer: {
                Text(
                    "Connect this Apple TV using YouTube's native Link with TV code protocol. Watch history and progress are reported directly through YouTube."
                )
            }

            if store.settings.tvRemoteEnabled {
                pairingCodeSection
                connectedRemotesSection
                managementSection
            }
        }
        .navigationTitle("Link with TV Code")
        .task(id: store.settings.tvRemoteEnabled) {
            if store.settings.tvRemoteEnabled {
                await tvRemote.refreshPairingCode()
            }
        }
        .confirmationDialog(
            "Unlink All Devices?",
            isPresented: $showUnlinkConfirm,
            titleVisibility: .visible
        ) {
            Button("Unlink All Devices", role: .destructive) {
                Task { await tvRemote.unlinkAllDevices() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This generates a new TV screen ID and disconnects all previously paired remotes.")
        }
    }

    // MARK: - Pairing Code Section

    private var pairingCodeSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 20) {
                Text(
                    "Open YouTube on your phone, browser, or TV remote app, go to Settings → Watch on TV → Link with TV code, and enter:"
                )
                .font(.callout)
                .foregroundStyle(.secondary)

                if tvRemote.isFetchingCode && tvRemote.pairingCode == nil {
                    HStack(spacing: 14) {
                        ProgressView()
                        Text("Generating TV code…")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 16)
                } else if let code = tvRemote.pairingCode {
                    Text(code)
                        .font(.system(size: 52, weight: .bold, design: .monospaced))
                        .tracking(4)
                        .padding(.vertical, 20)
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .background(Color.secondary.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityIdentifier(TVRemoteAccessibilityID.pairingCode)
                }

                if let err = tvRemote.pairingError {
                    Label(err, systemImage: AppSymbol.warning)
                        .foregroundStyle(.red)
                }
            }
            .padding(.vertical, 8)

            Button {
                Task { await tvRemote.refreshPairingCode() }
            } label: {
                Label(
                    tvRemote.isFetchingCode ? "Generating New Code…" : "Generate New Code",
                    systemImage: AppSymbol.refresh
                )
            }
            .disabled(tvRemote.isFetchingCode)
            .accessibilityIdentifier(TVRemoteAccessibilityID.refreshCodeButton)
        } header: {
            Text("TV Pairing Code")
        }
    }

    // MARK: - Connected Remotes Section

    private var connectedRemotesSection: some View {
        Section("Connected Remotes") {
            if tvRemote.connectedRemotes.isEmpty {
                Text("No remotes currently connected")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tvRemote.connectedRemotes) { remote in
                    Label(remote.name, systemImage: AppSymbol.tvPlay)
                }
            }
        }
    }

    // MARK: - Management Section

    private var managementSection: some View {
        Section {
            Button("Unlink All Devices", role: .destructive) {
                showUnlinkConfirm = true
            }
            .accessibilityIdentifier(TVRemoteAccessibilityID.unlinkButton)
        }
    }

    private var statusColor: Color {
        switch tvRemote.connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .error: return .red
        case .disabled, .disconnected: return .secondary
        }
    }
}
#endif
