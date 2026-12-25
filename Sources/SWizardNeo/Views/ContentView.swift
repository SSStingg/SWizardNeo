import AppKit
import SwiftUI
import Localization
import Installer

/// 窗口布局统一常量：所有模式/页面共用同一套最小尺寸，切换不跳变。
/// 默认宽幅 1280x820（参考图 16:10），三栏：侧边栏 256、日志约 300、中间弹性。
enum WindowLayout {
    static let defaultWidth: CGFloat = 1280
    static let defaultHeight: CGFloat = 820
    static let minWidth: CGFloat = 1100
    static let minHeight: CGFloat = 700
    static let mainPanelMinWidth: CGFloat = 780
    static let logPanelMinWidth: CGFloat = 280
    static let logPanelIdealWidth: CGFloat = 300
    static let fileSidebarWidth: CGFloat = 256
    static let fileListMinWidth: CGFloat = 484
}

struct ContentView: View {
    @Bindable var appState: AppState
    @State private var languageStore = LanguageStore.shared

    /// FTP 档案弹窗：保存当前地址 / 改名 / 删除确认，居中显示、反馈在弹窗内。
    private enum FTPProfileDialog: Equatable {
        case save
        case rename(FTPProfile)
        case delete(FTPProfile)
    }
    @State private var ftpProfileDialog: FTPProfileDialog?
    @State private var showDeviceInfoDetail = false
    @State private var showVersionDialog = false
    @State private var showInstalledGames = false
    @State private var ftpProfileNameDraft = ""
    @State private var ftpProfileDialogError: String?
    /// 顶部完整高内存模式提示的关闭状态在 AppState 级
    /// （本次关闭新窗口不重现、永久关闭走偏好），这里
    /// 只留弹窗开关。
    @State private var showTitleModeCloseDialog = false

    /// MTP 模式直接是文件管理（拖游戏包到 5/6 安装入口即可装），
    /// Hekate USB 是 SD 卡本地文件管理，DBIbackend / FTP 模式是安装页。
    private var isFileManagerPage: Bool {
        appState.coordinator.transportMode == .mtp
    }

    private var isHekateUSBPage: Bool {
        appState.coordinator.transportMode == .hekateUSB
    }

    var body: some View {
        VStack(spacing: 0) {
            appHeader
            if appState.coordinator.transportMode != .hekateUSB,
               !appState.titleModeBoxHiddenThisLaunch,
               !appState.titleModeBoxPermanentlyHidden {
                TitleModeBox {
                    showTitleModeCloseDialog = true
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            transportModeGuide
            transportModePicker
            if isFileManagerPage, appState.fileManager.isConnected {
                deviceInfoBar
            }
            HSplitView {
            mainPanel
                .frame(minWidth: WindowLayout.mainPanelMinWidth,
                       maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)

            rightPanel
                .frame(minWidth: WindowLayout.logPanelMinWidth,
                       idealWidth: WindowLayout.logPanelIdealWidth,
                       maxHeight: .infinity)
                .swCard()
                .padding(.trailing, 12)
                .padding(.bottom, 12)
            }
        }
        .font(.system(size: 15))
        // 不用 .id(语言) 整树重建：那会丢子视图 @State
        // （日志级别、滚动位置、HSplitView 分隔位置、
        // 输入框焦点等）。body 已读 languageStore.current
        // （@Observable），切换语言即失效重绘整棵视图树，
        // 各子视图 body 重跑、tr() 按新语言取文案，状态
        // 对象与 @State 原样保留。已生成的日志/横幅文案
        // 是状态里存的字符串，切换后不回译（与旧行为同）。
        .environment(\.layoutDirection,
                     languageStore.current.isRightToLeft ? .rightToLeft : .leftToRight)
        .background(SWTheme.background)
        .foregroundStyle(SWTheme.textPrimary)
        .tint(SWTheme.accent)
        .frame(minWidth: WindowLayout.minWidth, minHeight: WindowLayout.minHeight)
        .animation(.spring(response: 0.35, dampingFraction: 0.88),
                   value: isFileManagerPage)
        .animation(.spring(response: 0.35, dampingFraction: 0.88),
                   value: appState.coordinator.transportMode)
        .onAppear {
            appState.startMonitoring()
            // 启动静默查 GitHub 新版：有新版版本号旁出红色向上箭头，
            // 无网/无 Release 不打扰。
            appState.appUpdate.checkForUpdates()
        }
        .onChange(of: appState.appUpdate.updateError) { _, error in
            // 点箭头更新失败时把弹窗打开，错误在弹窗内显示。
            if error != nil { showVersionDialog = true }
        }
        .onChange(of: appState.coordinator.state) {
            appState.updateTransferFlag()
        }
        .onChange(of: appState.fileManager.isConnected) { _, connected in
            // 设备断开后详情弹窗立即关闭，不留旧设备数据在屏幕上
            if !connected {
                showDeviceInfoDetail = false
                showInstalledGames = false
            }
        }
        .overlay {
            if appState.pendingSwitch != nil {
                switchInterceptDialog
            }
        }
        .overlay {
            if let dialog = ftpProfileDialog {
                ftpProfileDialogView(dialog)
            }
        }
        .overlay {
            if appState.showFTPDisconnectConfirm {
                ftpDisconnectDialog
            }
        }
        .overlay {
            if showDeviceInfoDetail {
                deviceInfoDetailDialog
            }
        }
        .overlay {
            if showVersionDialog {
                versionDialog
            }
        }
        .overlay {
            if showTitleModeCloseDialog {
                titleModeCloseDialog
            }
        }
        .overlay {
            // 文件管理/一键升级弹窗挂主窗口层，居中于整个窗口，
            // 不在内容区（日志栏左侧）内居中偏左下。
            if isFileManagerPage {
                FileBrowserView(state: appState.fileManager).dialogOverlay
            } else if isHekateUSBPage {
                HekateBrowserView(state: appState.hekateUSB).dialogOverlay
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: showDeviceInfoDetail)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: showVersionDialog)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: appState.showFTPDisconnectConfirm)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: ftpProfileDialog == nil)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: appState.pendingSwitch == nil)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: showTitleModeCloseDialog)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: appState.titleModeBoxHiddenThisLaunch)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: appState.titleModeBoxPermanentlyHidden)
    }

    /// 传输中切换拦截：居中弹窗，确认才断开传输切换，取消留在原页。
    private var switchInterceptDialog: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Label(tr("正在传输"), systemImage: "arrow.up.arrow.down.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(appState.isSwitchingMode
                     ? tr("正在取消传输并等待收尾，马上切换…")
                     : tr("正在传输，切换会断开当前传输任务，确定切换吗？"))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(tr("取消")) { appState.cancelPendingSwitch() }
                        .disabled(appState.isSwitchingMode)
                    Button(appState.isSwitchingMode ? tr("正在切换…") : tr("确定切换"),
                           role: .destructive) {
                        appState.confirmPendingSwitch()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(appState.isSwitchingMode)
                }
            }
            .padding(20)
            .frame(width: 420)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    /// 传输中断开 FTP 拦截：居中弹窗，确认才断开传输。
    private var ftpDisconnectDialog: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Label(tr("正在传输"), systemImage: "arrow.up.arrow.down.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(tr("正在通过 FTP 传输，断开会中断当前传输任务，确定断开吗？"))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(tr("取消")) { appState.cancelDisconnectFTP() }
                    Button(tr("确定断开"), role: .destructive) {
                        appState.confirmDisconnectFTP()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(20)
            .frame(width: 420)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    /// 关闭顶部完整高内存模式提示：先再次说明为什么建议这样启动，
    /// 再让用户选本次关闭（下次还会显示）或永久关闭（以后不再显示）。
    private var titleModeCloseDialog: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    showTitleModeCloseDialog = false
                }
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    Label(dbiTitleModeTitle,
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        showTitleModeCloseDialog = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .help(Text(tr("关闭")))
                    .accessibilityLabel(Text(tr("关闭")))
                }
                Text(dbiTitleModeCloseWarning)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SWTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(dbiTitleModeTutorialBody)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 10))
                VStack(spacing: 10) {
                    Button {
                        appState.hideTitleModeBoxThisLaunch()
                        showTitleModeCloseDialog = false
                    } label: {
                        Text(dbiTitleModeCloseOnce)
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.large)
                    Button {
                        appState.hideTitleModeBoxPermanently()
                        showTitleModeCloseDialog = false
                    } label: {
                        Text(dbiTitleModeCloseForever)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(22)
            .frame(width: 540)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
        .onExitCommand {
            showTitleModeCloseDialog = false
        }
    }

    // MARK: - Main Panel

    private var mainPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isFileManagerPage {
                FileBrowserView(state: appState.fileManager)
                    .transition(.opacity)
            } else if isHekateUSBPage {
                HekateBrowserView(state: appState.hekateUSB)
                    .transition(.opacity)
            } else {
                installPanel
                    .swCard()
                    .padding(.leading, 12)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }

    private var installPanel: some View {
        VStack(alignment: .leading, spacing: 0) {

            ConnectionStatusView(
                isConnected: appState.isDeviceConnected,
                mode: appState.coordinator.transportMode
            )

            if appState.showInstallHelp {
                installHelpBanner
            }

            if appState.coordinator.transportMode == .network {
                ftpAddressField
            }

            if let notice = appState.installDropNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(notice)
                        .font(.system(size: 14))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        appState.installDropNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(SWTheme.warning.opacity(0.10))
            }

            Divider()

            // 拖放区与队列列表上下各占一半等高：DBIbackend / FTP
            // 两模式同一套布局，切换不跳变、上下协调。
            GeometryReader { geo in
                let spacing: CGFloat = 12
                let halfHeight = max((geo.size.height - spacing) / 2, 0)
                VStack(spacing: spacing) {
                    DropZoneView(onDiagnostic: { message in
                        appState.installDropNotice = message
                    }) { urls in
                        appState.handleInstallDrop(urls)
                    }
                    .frame(height: halfHeight)

                    queuePanel
                        .frame(height: halfHeight)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            InstallBottomBar(appState: appState)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
    }

    /// 安装队列面板：标题行（数量）+ 列表，卡片底与拖放区同宽同高。
    private var queuePanel: some View {
        let files = appState.coordinator.progress.files
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(SWTheme.accent)
                Text(tr("安装队列"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SWTheme.textPrimary)
                Text(files.isEmpty ? tr("暂无文件") : trf("共 {0} 个文件", files.count))
                    .font(.system(size: 13))
                    .foregroundStyle(SWTheme.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(SWTheme.border)

            FileListView(files: files)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(SWTheme.panel,
                    in: RoundedRectangle(cornerRadius: SWTheme.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: SWTheme.cardRadius)
                .strokeBorder(SWTheme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: SWTheme.cardRadius))
    }

    /// 右上角语言切换：跟随系统或手动选，切换即时生效。
    private var languageMenu: some View {
        Menu {
            Button {
                languageStore.selection = nil
            } label: {
                if languageStore.selection == nil {
                    Label(tr("跟随系统"), systemImage: "checkmark")
                } else {
                    Text(tr("跟随系统"))
                }
            }
            Divider()
            ForEach(AppLanguage.allCases, id: \.rawValue) { language in
                Button {
                    languageStore.selection = language
                } label: {
                    if languageStore.selection == language {
                        Label(language.nativeName, systemImage: "checkmark")
                    } else {
                        Text(language.nativeName)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                Text(languageStore.current.nativeName)
                    .font(.system(size: 14, weight: .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(SWTheme.panel, in: Capsule())
            .overlay(Capsule().strokeBorder(SWTheme.border, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(Text(tr("语言")))
    }

    /// 顶部标题区（参考图）：应用名 + 副标题，右侧连接状态。
    private var appHeader: some View {
        HStack(spacing: 12) {
            JoyConLogoView()
                .frame(width: 44, height: 44)
                .background(SWTheme.panel,
                            in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(SWTheme.border, lineWidth: 1))
            VStack(alignment: .leading, spacing: 2) {
                Text("SWizardNeo")
                    .font(.system(size: 22, weight: .bold))
                Text(tr("Nintendo Switch 游戏传输工具"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(SWTheme.textSecondary)
            }
            Spacer()
            versionControl
            HStack(spacing: 8) {
                Circle()
                    .fill(appState.isDeviceConnected ? SWTheme.modeGreen
                          : SWTheme.textTertiary)
                    .frame(width: 11, height: 11)
                    .shadow(color: (appState.isDeviceConnected
                                    ? SWTheme.modeGreen : .clear).opacity(0.7),
                            radius: 5)
                Text(appState.isDeviceConnected ? tr("已连接 Switch") : tr("等待 Switch"))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(appState.isDeviceConnected
                                     ? SWTheme.textPrimary
                                     : SWTheme.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(SWTheme.panel, in: Capsule())
            .overlay(Capsule().strokeBorder(SWTheme.border, lineWidth: 1))
            languageMenu
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }

    /// 顶部版本号（等待 Switch 左边）：点击弹版本信息；
    /// 有新版时旁边出现红色向上箭头，点击直接自动更新。
    private var versionControl: some View {
        HStack(spacing: 6) {
            Button {
                showVersionDialog = true
            } label: {
                Text(appState.appVersionDisplay)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SWTheme.textSecondary)
            }
            .buttonStyle(.plain)
            .help(Text(tr("版本信息")))
            if let available = appState.appUpdate.availableVersion {
                Button {
                    appState.appUpdate.performUpdate()
                } label: {
                    if appState.appUpdate.isUpdating {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                }
                .buttonStyle(.plain)
                .disabled(appState.appUpdate.isUpdating)
                .help(Text(trf("发现新版本 {0}，点击更新",
                               "v\(available.displayString)")))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SWTheme.panel, in: Capsule())
        .overlay(Capsule().strokeBorder(SWTheme.border, lineWidth: 1))
    }

    /// 版本信息弹窗：当前版本、GitHub 地址与一键打开；
    /// 有新版时可在此一键更新，进度与失败都在弹窗内显示。
    private var versionDialog: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    if !appState.appUpdate.isUpdating {
                        showVersionDialog = false
                    }
                }
            VStack(alignment: .leading, spacing: 14) {
                Label(tr("版本信息"), systemImage: "info.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                Text(trf("应用版本：{0}", appState.appVersionDisplay))
                    .font(.system(size: 15))
                Label(tr("本软件开源、免费。如您付费购买了本软件，请向卖家申请退款。"),
                      systemImage: "checkmark.seal.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(SWTheme.modeGreen.opacity(0.85),
                                in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("GitHub 地址"))
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                    Text(AppVersionInfo.githubURL.absoluteString)
                        .font(.system(size: 14))
                        .textSelection(.enabled)
                }
                if let available = appState.appUpdate.availableVersion {
                    Label(trf("有新版本 {0} 可用",
                              "v\(available.displayString)"),
                          systemImage: "arrow.up.circle.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.red)
                }
                if appState.appUpdate.isUpdating {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(appState.appUpdate.phase == .downloading
                             ? tr("正在下载更新…")
                             : tr("正在安装更新，完成后将自动重启…"))
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = appState.appUpdate.updateError {
                    Text(error)
                        .font(.system(size: 14))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(tr("打开 GitHub")) {
                        NSWorkspace.shared.open(AppVersionInfo.githubURL)
                    }
                    Spacer()
                    Button(tr("关闭")) {
                        showVersionDialog = false
                        appState.appUpdate.clearError()
                    }
                    .disabled(appState.appUpdate.isUpdating)
                    if appState.appUpdate.availableVersion != nil {
                        Button(tr("立即更新")) {
                            appState.appUpdate.performUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(appState.appUpdate.isUpdating)
                    }
                }
            }
            .padding(20)
            .frame(width: 440)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    // MARK: - Transport Mode Guide

    /// 顶部四模式卡片（参考图）：横排大卡，色标区分，选中发光边框，
    /// 点卡片切模式；下方分段控件保留，两处状态一致。
    private var transportModeGuide: some View {
        HStack(spacing: 10) {
            modeCard(mode: .mtp, color: SWTheme.accent,
                     symbol: "folder.fill",
                     text: tr("全功能，访问所有分区和文件夹"), tag: nil)
            modeCard(mode: .dbiBackend, color: SWTheme.modeGreen,
                     symbol: "cable.connector.horizontal",
                     text: tr("速度最快，USB 线连装游戏"), tag: "USB")
            modeCard(mode: .network, color: SWTheme.modeOrange,
                     symbol: "wifi",
                     text: tr("无线传输，不用连线"), tag: "Wi-Fi")
            modeCard(mode: .hekateUSB, color: SWTheme.modeCyan,
                     symbol: "externaldrive.fill",
                     text: tr("在 hekate 下连接，升级大气层整合包使用"), tag: "USB")
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .animation(.spring(response: 0.32, dampingFraction: 0.86),
                   value: appState.coordinator.transportMode)
    }

    private func modeCard(mode: InstallationCoordinator.TransportMode,
                          color: Color, symbol: String,
                          text: String, tag: String?) -> some View {
        let selected = appState.coordinator.transportMode == mode
        return Button {
            appState.setTransportMode(mode)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 48, height: 48)
                    .background(color.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(color.opacity(0.35), lineWidth: 1)
                    )
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(mode.displayName)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(SWTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if selected {
                            Text(tr("当前模式"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(color, in: Capsule())
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(color)
                        } else if let tag {
                            Text(tag)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SWTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(SWTheme.elevated, in: Capsule())
                        }
                    }
                    Text(text)
                        .font(.system(size: 13.5))
                        .foregroundStyle(SWTheme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: SWTheme.cardRadius))
        }
        .buttonStyle(.plain)
        .swCard(selected: selected, selectedColor: color)
        .disabled(appState.isTransferActive)
        .help(Text(trf("切换到 {0} 模式", mode.displayName)))
    }

    // MARK: - Transport Mode Picker

    private var transportModePicker: some View {
        Picker(tr("传输模式"), selection: Binding(
            get: { appState.coordinator.transportMode },
            set: { appState.setTransportMode($0) }
        )) {
            ForEach(InstallationCoordinator.TransportMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .font(.system(size: 15, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .disabled(appState.isTransferActive)
    }

    // MARK: - Switch 基本信息栏

    /// MTP 已连接时模式卡下方简洁信息栏：设备名称第一条，
    /// SD 卡与机身用量，点「详细信息」弹窗看全部。
    private var deviceInfoBar: some View {
        let manager = appState.fileManager
        return HStack(spacing: 18) {
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: 15))
                .foregroundStyle(SWTheme.accent)
            Text(SwitchDeviceNaming.displayName(info: manager.deviceInfo))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SWTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let sd = manager.sdCardStorage, sd.capacity > 0 {
                deviceInfoItem(tr("SD 卡"),
                               StorageUsageText.summary(capacity: sd.capacity,
                                                        freeSpace: sd.freeSpace))
            }
            if let nand = manager.nandUserStorage, nand.capacity > 0 {
                deviceInfoItem(tr("机身内存"),
                               StorageUsageText.summary(capacity: nand.capacity,
                                                        freeSpace: nand.freeSpace))
            }
            Spacer(minLength: 0)
            Button(tr("详细信息")) { showDeviceInfoDetail = true }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(SWTheme.panel,
                    in: RoundedRectangle(cornerRadius: SWTheme.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: SWTheme.controlRadius)
                .strokeBorder(SWTheme.border, lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .transition(.opacity)
    }

    private func deviceInfoItem(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(SWTheme.textTertiary)
            Text(value)
                .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                .foregroundStyle(SWTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    /// 设备详细信息弹窗：分组排版，全部能获取的都在这里。
    /// 大气层版本连接后异步获取；硬破芯片不在 MTP 协议里，如实标注。
    private var deviceInfoDetailDialog: some View {
        let manager = appState.fileManager
        let info = manager.deviceInfo
        let decoding = SwitchSerialDecoding.decode(
            serialNumber: info?.serialNumber ?? "")
        return ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { showDeviceInfoDetail = false }
            VStack(alignment: .leading, spacing: 16) {
                Label(SwitchDeviceNaming.displayName(info: info),
                      systemImage: "gamecontroller.fill")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(SWTheme.textPrimary)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        detailGroup(tr("设备"), rows: [
                            (tr("设备名称"), SwitchDeviceNaming.displayName(info: info)),
                            (tr("型号（原始）"), info?.model ?? ""),
                            (tr("制造商"), info?.manufacturer ?? ""),
                            (tr("固件 / 设备版本"), info?.deviceVersion ?? ""),
                            (tr("大气层版本"), manager.atmosphereVersion
                                .map { "AMS \($0)" }
                                ?? tr("无法获取（版本串与 SD 卡文件均未读到）")),
                            (tr("hekate 版本"), manager.hekateVersion
                                .map { "v\($0)" }
                                ?? tr("无法获取（bootloader/update.bin 未读到）")),
                            (tr("友好名"), info?.friendlyName ?? ""),
                        ])
                        detailGroup(tr("序列号解码（仅供参考）"), rows: [
                            (tr("序列号"), info?.serialNumber ?? ""),
                            (tr("机型"), decoding.modelName ?? tr("无法判定")),
                            (tr("销售地区"), decoding.regionName ?? tr("无法判定")),
                            (tr("生产年份"), tr("公开规则无法可靠判定")),
                        ])
                        detailGroup(tr("硬件规格"), rows: [
                            (tr("机身存储"), HardwareSpecs.internalStorageText(
                                userBytes: manager.nandUserStorage?.capacity ?? 0,
                                systemBytes: manager.storages
                                    .first { $0.kind == .nandSystem }?
                                    .capacity ?? 0)),
                            (tr("TF 卡"), HardwareSpecs.tfCardText(
                                partitionBytes: manager.sdCardStorage?
                                    .capacity ?? 0)),
                            (tr("运行内存"), HardwareSpecs.ramText),
                        ])
                        installedGamesGroup(manager)
                        detailGroup(tr("存档"), rows: [
                            (tr("存档数量"), manager.saveCount
                                .map { trf("{0} 个", $0) }
                                ?? tr("未开启或尚未读完")),
                        ])
                        detailGroup(tr("存储明细"), rows: manager.storages
                            .sortedForDisplay()
                            .filter { $0.capacity > 0 }
                            .map { storage in
                                (storage.displayTitle,
                                 StorageUsageText.summary(
                                    capacity: storage.capacity,
                                    freeSpace: storage.freeSpace))
                            })
                        detailGroup(tr("无法获取"), rows: [
                            (tr("硬破芯片"), tr("MTP 协议无法获取")),
                        ])
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 460)

                HStack {
                    Spacer()
                    Button(tr("关闭")) { showDeviceInfoDetail = false }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(22)
            .frame(width: 560)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    /// 已装游戏：数量 + 可展开滚动清单；4 号未开启提示开启方法。
    private func installedGamesGroup(_ manager: MTPFileManagerState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("已装游戏"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SWTheme.accent)
            if manager.installedGamesStorageMissing {
                Text(tr("4 号 Installed games 分区未开启。开启方法：改 SD 卡 ")
                     + tr("switch/DBI/dbi.config 的 [MTP Storages] 段，")
                     + tr("把 4: Installed games 改为 true，重启 DBI 后重连。"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(SWTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if manager.installedGamesLoadFailed {
                Text(tr("已装游戏清单读取失败，断开重连后再看。"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(SWTheme.textTertiary)
            } else if let games = manager.installedGames {
                DisclosureGroup(isExpanded: $showInstalledGames) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(games) { game in
                                HStack(spacing: 12) {
                                    Text(game.name)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(SWTheme.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Text(StorageUsageText.bytes(game.size))
                                        .font(.system(size: 13).monospacedDigit())
                                        .foregroundStyle(SWTheme.textTertiary)
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxHeight: 220)
                } label: {
                    Text(trf("共 {0} 个，点开看清单", games.count))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(SWTheme.textPrimary)
                }
            } else {
                Text(tr("正在读取…"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(SWTheme.textTertiary)
            }
        }
    }

    private func detailGroup(_ title: String,
                             rows: [(String, String)]) -> some View {
        let visible = rows.filter { !$0.1.isEmpty }
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SWTheme.accent)
            if visible.isEmpty {
                Text(tr("设备未报告"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(SWTheme.textTertiary)
            }
            ForEach(Array(visible.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 12) {
                    Text(row.0)
                        .font(.system(size: 13.5))
                        .foregroundStyle(SWTheme.textTertiary)
                        .frame(width: 140, alignment: .leading)
                    Text(row.1)
                        .font(.system(size: 13.5, weight: .medium)
                            .monospacedDigit())
                        .foregroundStyle(SWTheme.textPrimary)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Help Banner

    private var installHelpBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 4) {
                Text(tr("快速设置提示"))
                    .font(.system(size: 15, weight: .semibold))
                Text(appState.installHelpText)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button(tr("关闭")) {
                appState.dismissInstallHelp()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 14))
        }
        .padding(10)
    }

    private var ftpAddressField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "network")
                    .foregroundStyle(.blue)
                    .font(.system(size: 20))

                Text(tr("Switch FTP 地址"))
                    .font(.system(size: 15, weight: .semibold))
            }

            ftpProfileMenu

            HStack(spacing: 8) {
                GlowTextField(
                    placeholder: tr("输入 Switch IP（例如 192.168.1.100:5000）"),
                    text: Binding(
                        get: { appState.coordinator.ftpAddress },
                        set: {
                            appState.coordinator.ftpAddress = $0
                            appState.ftpAddressEdited()
                        }
                    ),
                    monospaced: true,
                    onSubmit: { appState.validateFTPAddress() })
                .disabled(appState.isFTPConnected || appState.isFTPProbing
                          || appState.coordinator.state.isBusy)

                if appState.isFTPConnected {
                    Button(appState.isFTPDisconnecting ? tr("正在断开…") : tr("断开"),
                           role: .destructive) {
                        appState.requestDisconnectFTP()
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isFTPDisconnecting)
                } else if appState.isFTPProbing {
                    Button(tr("取消连接")) {
                        appState.cancelFTPProbe()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(tr("连接")) {
                        appState.validateFTPAddress()
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.coordinator.state.isBusy
                        || appState.coordinator.ftpAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if appState.isFTPProbing {
                Label(tr("正在连接…首次连接会弹出本地网络权限，请点允许"), systemImage: "hourglass")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            } else if let error = appState.ftpValidationError {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(.red)
            } else if appState.isFTPConnected {
                Label(tr("已就绪，可通过 FTP 安装"), systemImage: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.green)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    // MARK: - FTP 设备档案

    /// 档案下拉：名称 + 地址一目了然，选中自动填地址；可保存/改名/删除。
    private var ftpProfileMenu: some View {
        Menu {
            if appState.ftpProfiles.isEmpty {
                Text(tr("还没有设备档案"))
            }
            ForEach(appState.ftpProfiles) { profile in
                Button {
                    appState.selectFTPProfile(profile)
                } label: {
                    if profile.id == appState.selectedFTPProfileID {
                        Label("\(profile.name) · \(profile.address)",
                              systemImage: "checkmark")
                    } else {
                        Text("\(profile.name) · \(profile.address)")
                    }
                }
            }
            Divider()
            Button(tr("保存当前地址为档案…")) {
                ftpProfileNameDraft = appState.selectedFTPProfile?.name ?? ""
                ftpProfileDialogError = nil
                ftpProfileDialog = .save
            }
            if let selected = appState.selectedFTPProfile {
                Button(trf("改名「{0}」…", selected.name)) {
                    ftpProfileNameDraft = selected.name
                    ftpProfileDialogError = nil
                    ftpProfileDialog = .rename(selected)
                }
                Button(trf("删除档案「{0}」", selected.name), role: .destructive) {
                    ftpProfileDialogError = nil
                    ftpProfileDialog = .delete(selected)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle")
                if let selected = appState.selectedFTPProfile {
                    Text("\(selected.name) · \(selected.address)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(tr("选择设备档案"))
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 15))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(appState.isFTPConnected || appState.isFTPProbing
                  || appState.coordinator.state.isBusy)
        .help(appState.isFTPConnected
              ? tr("已连接，断开后才能切换档案")
              : tr("多台 Switch 各存一个档案，下拉选中自动填地址"))
    }

    private func ftpProfileDialogView(_ dialog: FTPProfileDialog) -> some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                switch dialog {
                case .save:
                    Label(tr("保存设备档案"), systemImage: "bookmark.fill")
                        .font(.system(size: 17, weight: .semibold))
                    Text(trf("地址 {0} 保存为：", appState.coordinator.ftpAddress.trimmingCharacters(in: .whitespaces)))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                    ftpProfileNameField(placeholder: tr("设备名称（例如 SwitchOled）"))
                case .rename(let profile):
                    Label(tr("档案改名"), systemImage: "pencil")
                        .font(.system(size: 17, weight: .semibold))
                    Text(trf("{0} 的新名称：", profile.address))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                    ftpProfileNameField(placeholder: tr("设备名称（例如 SwitchOled）"))
                case .delete(let profile):
                    Label(tr("删除设备档案"), systemImage: "trash")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(trf("确定删除「{0} · {1}」吗？只删档案记录，不影响 Switch。", profile.name, profile.address))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = ftpProfileDialogError {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.red)
                }

                HStack {
                    Spacer()
                    Button(tr("取消")) { ftpProfileDialog = nil }
                    switch dialog {
                    case .save:
                        Button(tr("保存")) {
                            if let error = appState.saveCurrentFTPProfile(name: ftpProfileNameDraft) {
                                ftpProfileDialogError = error
                            } else {
                                ftpProfileDialog = nil
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    case .rename(let profile):
                        Button(tr("确定")) {
                            if let error = appState.renameFTPProfile(profile, to: ftpProfileNameDraft) {
                                ftpProfileDialogError = error
                            } else {
                                ftpProfileDialog = nil
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    case .delete(let profile):
                        Button(tr("删除"), role: .destructive) {
                            appState.deleteFTPProfile(profile)
                            ftpProfileDialog = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
            }
            .padding(20)
            .frame(width: 420)
            .background(SWTheme.elevated,
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    private func ftpProfileNameField(placeholder: String) -> some View {
        TextField(placeholder, text: $ftpProfileNameDraft)
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(SWTheme.panel,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(SWTheme.border, lineWidth: 1)
            )
            .onSubmit { submitFTPProfileDialog() }
    }

    private func submitFTPProfileDialog() {
        switch ftpProfileDialog {
        case .save:
            ftpProfileDialogError = appState.saveCurrentFTPProfile(name: ftpProfileNameDraft)
            if ftpProfileDialogError == nil { ftpProfileDialog = nil }
        case .rename(let profile):
            ftpProfileDialogError = appState.renameFTPProfile(profile, to: ftpProfileNameDraft)
            if ftpProfileDialogError == nil { ftpProfileDialog = nil }
        case .delete, nil:
            break
        }
    }

    // MARK: - Right Panel

    private var rightPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(tr("活动日志"))
                    .font(.system(size: 18, weight: .semibold))

                Spacer()

                Button {
                    appState.exportDiagnosticsLogs()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 14))
                }
                .buttonStyle(.borderless)
                .help(Text(tr("导出诊断日志文件")))

                Button {
                    appState.copyLogsToClipboard()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 14))
                }
                .buttonStyle(.borderless)
                .help(Text(tr("复制日志到剪贴板")))
                .disabled(appState.coordinator.logs.isEmpty)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            if let exportStatus = appState.diagnosticsExportStatusMessage {
                Text(exportStatus)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
            }

            Divider()

            LogView(entries: appState.coordinator.logs)
        }
    }
}


/// 顶部小框：大标题 + 小字教程，DBI 三模式常显。
/// Hekate 模式不显示（调用处控制）；点关闭先弹确认，可本次关闭或永久关闭。
private struct TitleModeBox: View {
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(dbiTitleModeTitle)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(SWTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(dbiTitleModeTutorialBody)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SWTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(dbiTitleModeTutorial))
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(Text(tr("关闭")))
            .accessibilityLabel(Text(tr("关闭")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.13),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.38), lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}
