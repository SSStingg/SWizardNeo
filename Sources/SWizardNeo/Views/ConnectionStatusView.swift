import SwiftUI
import Localization
import Installer

struct ConnectionStatusView: View {
    let isConnected: Bool
    let mode: InstallationCoordinator.TransportMode

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isConnected ? SWTheme.modeGreen : SWTheme.danger)
                .frame(width: 10, height: 10)
                .shadow(color: (isConnected ? SWTheme.modeGreen
                                : SWTheme.danger).opacity(0.6), radius: 5)

            Text(statusText)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isConnected ? .primary : .secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var statusText: String {
        if isConnected {
            trf("Switch 已连接（{0}）", mode.displayName)
        } else {
            tr("等待 Switch…")
        }
    }
}
