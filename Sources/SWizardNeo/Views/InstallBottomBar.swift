import SwiftUI
import Localization
import Installer

/// Bottom of the left panel: progress (own row), error detail, and the install controls.
struct InstallBottomBar: View {
    @Bindable var appState: AppState

    private var coordinator: InstallationCoordinator { appState.coordinator }

    /// USB modes require a connected device; Network mode doesn't.
    private var installRequiresDevice: Bool {
        switch coordinator.transportMode {
        case .dbiBackend, .mtp:
            return !appState.isDeviceConnected
        case .network, .hekateUSB:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if coordinator.state == .transferring
                || coordinator.state == .finishingOnSwitch {
                TransferProgressRow(progress: coordinator.progress)
            }

            if case .error(let message) = coordinator.state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(message)
            }

            HStack {
                InstallButtonView(
                    state: coordinator.state,
                    isDisabled: coordinator.progress.files.isEmpty || installRequiresDevice,
                    accentColor: coordinator.transportMode == .network
                        ? SWTheme.modeOrange : SWTheme.modeGreen,
                    onInstall: { appState.startInstallation() },
                    onCancel: { coordinator.cancel() },
                    isCancelling: coordinator.isCancelling
                )

                Spacer()

                if !coordinator.state.isBusy {
                    Text(appState.appVersionDisplay)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }

                if appState.canClearQueue {
                    Button(tr("清空队列")) {
                        coordinator.clearQueue()
                    }
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SWTheme.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(SWTheme.elevated,
                                in: RoundedRectangle(cornerRadius: 9))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(SWTheme.border, lineWidth: 1)
                    )
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
