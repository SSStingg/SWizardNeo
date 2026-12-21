import SwiftUI
import Localization
import Installer

/// 安装主按钮：大号显眼，颜色随模式（DBIbackend 绿 / FTP 橙）。
/// 安装 / 取消 / 重试同一套尺寸，两模式显示一致。
struct InstallButtonView: View {
    let state: InstallationCoordinator.State
    let isDisabled: Bool
    var accentColor: Color = SWTheme.accent
    let onInstall: () -> Void
    let onCancel: () -> Void
    var isCancelling: Bool = false

    var body: some View {
        switch state {
        case .idle:
            primaryButton(title: tr("开始安装"),
                          symbol: "arrow.down.circle.fill",
                          action: onInstall)

        case .connecting:
            HStack(spacing: 12) {
                busy(tr("连接中…"))
                cancelButton
            }

        case .connected:
            HStack(spacing: 12) {
                busy(tr("已连接，等待中…"))
                cancelButton
            }

        case .waitingForSwitch:
            HStack(spacing: 12) {
                busy(tr("在 Switch 上选择游戏"))
                cancelButton
            }

        case .transferring:
            HStack(spacing: 12) {
                busy(tr("安装中…"))
                cancelButton
            }

        case .finishingOnSwitch:
            HStack(spacing: 12) {
                busy(tr("数据已传完，等待 Switch 收尾…"))
                cancelButton
            }

        case .reconnecting(let attempt):
            HStack(spacing: 12) {
                busy(trf("重连中（{0}）…", attempt))
                    .foregroundStyle(.orange)
                cancelButton
            }

        case .complete:
            Label(tr("安装完成！"), systemImage: "checkmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SWTheme.modeGreen)
                .frame(minWidth: 200, minHeight: 46, alignment: .leading)

        case .error:
            primaryButton(title: tr("重试安装"),
                          symbol: "arrow.clockwise.circle.fill",
                          action: onInstall)
        }
    }

    /// 大号主按钮：宽 200、高 46、模式色填充加柔光，
    /// 禁用时降为灰色半透明，一眼能看出能不能点。
    private func primaryButton(title: String, symbol: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(minWidth: 200, minHeight: 46)
                .background(
                    isDisabled ? SWTheme.elevated : accentColor,
                    in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            isDisabled ? SWTheme.border
                                : accentColor.opacity(0.6),
                            lineWidth: 1)
                )
                .shadow(color: isDisabled ? .clear
                            : accentColor.opacity(0.45),
                        radius: 10, y: 3)
                .opacity(isDisabled ? 0.55 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: isDisabled)
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text(text)
                .font(.system(size: 16, weight: .medium))
                .lineLimit(2)
        }
        .frame(minHeight: 46)
    }

    private var cancelButton: some View {
        Button(isCancelling ? tr("正在取消…") : tr("取消"), action: onCancel)
            .disabled(isCancelling)
            .opacity(isCancelling ? 0.6 : 1)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(SWTheme.danger)
            .frame(minWidth: 96, minHeight: 46)
            .background(SWTheme.danger.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(SWTheme.danger.opacity(0.45),
                                  lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .buttonStyle(.plain)
            .fixedSize()
    }
}
