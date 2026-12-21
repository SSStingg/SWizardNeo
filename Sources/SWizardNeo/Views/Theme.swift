import SwiftUI

/// SWizardNeo 深色主题令牌（Hallmark：所有颜色先声明为令牌，界面只引用令牌）。
/// 配色取自 PAPA 选定的参考图：深炭灰底、蓝灰卡片、蓝为选中信号，
/// 绿/橙只作模式区分。禁紫色渐变，选中靠边框与柔光不靠大面积填充。
enum SWTheme {
    /// 窗口底色：近黑的蓝炭灰。
    static let background = Color(red: 0.039, green: 0.055, blue: 0.086)
    /// 卡片/面板底色。
    static let panel = Color(red: 0.067, green: 0.090, blue: 0.141)
    /// 浮起一层的底色：输入框、工具栏按钮、弹窗。
    static let elevated = Color(red: 0.090, green: 0.118, blue: 0.180)
    /// 行悬停/隔行底纹。
    static let rowAlternate = Color.white.opacity(0.025)
    /// 卡片描边。
    static let border = Color(red: 0.137, green: 0.176, blue: 0.263)
    /// 主文字。
    static let textPrimary = Color(red: 0.929, green: 0.949, blue: 0.973)
    /// 次文字。
    static let textSecondary = Color(red: 0.580, green: 0.639, blue: 0.722)
    /// 弱文字：时间、占位。
    static let textTertiary = Color(red: 0.420, green: 0.478, blue: 0.569)
    /// 选中/主操作蓝。
    static let accent = Color(red: 0.184, green: 0.486, blue: 0.965)
    /// DBIbackend 绿。
    static let modeGreen = Color(red: 0.180, green: 0.800, blue: 0.443)
    /// FTP 橙。
    static let modeOrange = Color(red: 0.961, green: 0.620, blue: 0.043)
    /// Hekate USB 青（纯色区分，不用渐变）。
    static let modeCyan = Color(red: 0.106, green: 0.780, blue: 0.820)
    /// 危险红。
    static let danger = Color(red: 0.973, green: 0.443, blue: 0.443)
    /// 危险提示红底（配白字，深红保证对比度）。
    static let dangerBackground = Color(red: 0.72, green: 0.08, blue: 0.08)
    /// 警告黄。
    static let warning = Color(red: 0.984, green: 0.749, blue: 0.141)
    /// 文件夹图标的暖黄（参考图文件夹为黄色）。
    static let folder = Color(red: 0.980, green: 0.749, blue: 0.235)

    static let cardRadius: CGFloat = 14
    static let controlRadius: CGFloat = 9
}

/// 深色卡片：面板底 + 描边 + 圆角，选中时蓝边框加柔光（参考图模式卡）。
struct SWCardModifier: ViewModifier {
    var selected: Bool = false
    var selectedColor: Color = SWTheme.accent
    var radius: CGFloat = SWTheme.cardRadius

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius)
                    .fill(selected ? selectedColor.opacity(0.10) : SWTheme.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(selected ? selectedColor : SWTheme.border,
                                  lineWidth: selected ? 1.5 : 1)
            )
            .shadow(color: selected ? selectedColor.opacity(0.35) : .clear,
                    radius: selected ? 10 : 0)
    }
}

extension View {
    func swCard(selected: Bool = false,
                selectedColor: Color = SWTheme.accent,
                radius: CGFloat = SWTheme.cardRadius) -> some View {
        modifier(SWCardModifier(selected: selected,
                                selectedColor: selectedColor,
                                radius: radius))
    }
}

/// 标题区 LOGO：蓝红双 Joy-Con 手柄轮廓（与应用图标一致）。
struct JoyConLogoView: View {
    var body: some View {
        HStack(spacing: 4) {
            joyCon(color: Color(red: 0.05, green: 0.72, blue: 0.95),
                   stickOnTop: true)
            joyCon(color: Color(red: 0.98, green: 0.25, blue: 0.28),
                   stickOnTop: false)
        }
        .padding(7)
    }

    private func joyCon(color: Color, stickOnTop: Bool) -> some View {
        VStack(spacing: 3) {
            if stickOnTop {
                stick
                buttons
            } else {
                buttons
                stick
            }
        }
        .frame(width: 13, height: 30)
        .background(color, in: RoundedRectangle(cornerRadius: 6))
    }

    private var stick: some View {
        Circle()
            .fill(Color.black.opacity(0.55))
            .frame(width: 7, height: 7)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.5),
                                           lineWidth: 1))
    }

    private var buttons: some View {
        VStack(spacing: 1.5) {
            dot
            HStack(spacing: 3) { dot; dot }
            dot
        }
    }

    private var dot: some View {
        Circle().fill(Color.black.opacity(0.45))
            .frame(width: 3, height: 3)
    }
}
