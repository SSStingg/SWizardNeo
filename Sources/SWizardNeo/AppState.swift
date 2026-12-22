import Foundation
import Localization
import AppKit
import os
import Installer
import USBTransport
import NativeMTPTransport
import NetworkTransport
import DBIProtocol

protocol PreferencesStore {
    func bool(forKey defaultName: String) -> Bool
    func set(_ value: Bool, forKey defaultName: String)
    func string(forKey defaultName: String) -> String?
    func setString(_ value: String, forKey defaultName: String)
    func data(forKey defaultName: String) -> Data?
    func setData(_ value: Data, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension PreferencesStore {
    /// 默认实现只清字符串值；UserDefaults 有原生 removeObject，
    /// 会优先用它真正删键。测试替身可覆写做真删除。
    func removeObject(forKey defaultName: String) {
        setString("", forKey: defaultName)
    }
}

extension UserDefaults: PreferencesStore {
    func setString(_ value: String, forKey defaultName: String) {
        set(value, forKey: defaultName)
    }

    func setData(_ value: Data, forKey defaultName: String) {
        set(value, forKey: defaultName)
    }
}

/// FTP 设备档案：一台 Switch 一个名字 + 地址，下拉选择免重复输入。
struct FTPProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var address: String

    init(id: UUID = UUID(), name: String, address: String) {
        self.id = id
        self.name = name
        self.address = address
    }
}

/// Top-level observable state for the app.
@Observable
@MainActor
final class AppState {
    private static let installHelpDismissedKey = "swizard.installHelp.dismissed"
    private static let titleModeBoxPermanentlyHiddenKey =
        "swizard.titleModeBoxPermanentlyHidden"
    /// 旧版无前缀键，启动时读一次迁移到新键。
    private static let legacyTitleModeBoxPermanentlyHiddenKey =
        "titleModeBoxPermanentlyHidden"
    private static let lastFTPAddressKey = "swizard.ftp.lastAddress"
    private static let ftpProfilesKey = "swizard.ftp.profiles"
    private static let selectedFTPProfileKey = "swizard.ftp.selectedProfileID"
    /// 旧单地址迁移只跑一次的标记：档案系统一旦初始化
    /// （迁移完成/保存过/删空过）就置真，之后空档案列表
    /// 是用户本意，绝不拿旧地址把已删档案复活。
    private static let ftpProfilesMigrationDoneKey =
        "swizard.ftp.profilesMigrationDone"
    /// 档案数据解码失败时原始数据的备份键：原数据原样
    /// 另存这里（只保留最新一份，新的损坏数据覆盖旧
    /// 备份），档案键本身不覆盖，用户重新保存档案后
    /// 最新原始数据仍可从这里找回。
    private static let ftpProfilesCorruptBackupKey =
        "swizard.ftp.profilesCorruptBackup"

    /// FTP 设备档案列表与当前选中项（持久化，下次打开自动选中）。
    private(set) var ftpProfiles: [FTPProfile] = []
    private(set) var selectedFTPProfileID: UUID?

    var selectedFTPProfile: FTPProfile? {
        ftpProfiles.first { $0.id == selectedFTPProfileID }
    }

    let coordinator: InstallationCoordinator
    let fileManager: MTPFileManagerState
    let hekateUSB: HekateUSBState
    /// GitHub 新版检测与一键更新（启动时静默检查）。
    let appUpdate: AppUpdateState

    /// 传输中切换页面/模式被拦截时暂存的目标，弹窗确认后才执行。
    enum PendingSwitch: Equatable {
        case transportMode(InstallationCoordinator.TransportMode)
    }
    private(set) var pendingSwitch: PendingSwitch?
    /// 已确认切换、正在等当前任务收尾（弹窗按钮禁用，防重复确认）。
    private(set) var isSwitchingMode = false
    /// 模式切换 suspend/resume 串行代次：快速来回切时旧任务作废。
    private var modeTransitionGeneration = 0
    private var modeTransitionTask: Task<Void, Never>?
    /// 安装启动占位：suspend 等待期间双击不重复启动。
    private var isStartingInstallation = false
    let deviceMonitor: USBDeviceMonitor
    var isDeviceConnected = false
    var showInstallHelp: Bool
    /// 顶部完整高内存模式提示：本次关闭只藏到本次启动
    /// 结束。状态放 AppState 级，新开窗口不重现（放
    /// ContentView 的 @State 时每开一个窗口就回来）。
    private(set) var titleModeBoxHiddenThisLaunch = false
    /// 永久关闭（持久化，以后不再显示）。
    private(set) var titleModeBoxPermanentlyHidden = false
    var diagnosticsExportStatusMessage: String?
    /// 安装页拖放智能识别提示（错放文件指路/忽略汇总），
    /// 显示在拖放区上方横幅，用户可关，绝不无声失败。
    var installDropNotice: String?
    private var monitorTask: Task<Void, Never>?
    private let preferences: PreferencesStore
    private let ftpProbe: any FTPReachabilityProbing
    /// FTP 首次连接失败后的自动重试间隔（测试可注入零延迟）。
    private let ftpProbeRetryDelay: Duration
    /// 单次探测耗时达到此值按超时失败处理、不再重试
    /// （测试可注入小值）。探测本身上限 10 秒，快速
    /// 失败（拒绝连接等）远低于此。
    private let ftpProbeSlowFailureThreshold: TimeInterval
    private let appVersionProvider: any AppVersionProviding
    private let diagnosticsExportRunner: any DiagnosticsExportRunning

    /// Shared flag for device mutex — set by coordinator state changes.
    private let _isTransferActive = TransferActiveFlag()

    init(
        preferences: PreferencesStore = UserDefaults.standard,
        appVersionProvider: any AppVersionProviding = DefaultAppVersionProvider(),
        diagnosticsExportRunner: (any DiagnosticsExportRunning)? = nil,
        coordinator: InstallationCoordinator? = nil,
        fileDaemon: (any MTPFileDaemonProtocol)? = nil,
        ftpProbe: any FTPReachabilityProbing = NWFTPReachabilityProbe(),
        ftpProbeRetryDelay: Duration = .seconds(1.5),
        ftpProbeSlowFailureThreshold: TimeInterval = 9
    ) {
        let flag = _isTransferActive
        let resolvedCoordinator = coordinator ?? InstallationCoordinator()
        self.coordinator = resolvedCoordinator
        self.fileManager = MTPFileManagerState(
            daemon: fileDaemon ?? PrivilegedMTPDaemonClient(),
            preferences: preferences,
            logHandler: { message, level in
            Task { @MainActor in resolvedCoordinator.log(message, level: level) }
        })
        self.hekateUSB = HekateUSBState(
            preferences: preferences,
            logHandler: { message, level in
            Task { @MainActor in resolvedCoordinator.log(message, level: level) }
        })
        self.preferences = preferences
        self.ftpProbe = ftpProbe
        self.ftpProbeRetryDelay = ftpProbeRetryDelay
        self.ftpProbeSlowFailureThreshold = ftpProbeSlowFailureThreshold
        self.appVersionProvider = appVersionProvider
        self.appUpdate = AppUpdateState(
            currentVersion: SemanticVersion.parseLoose(
                appVersionProvider.displayVersion) ?? AppVersionInfo.semantic)
        if let diagnosticsExportRunner {
            self.diagnosticsExportRunner = diagnosticsExportRunner
        } else {
            self.diagnosticsExportRunner = DiagnosticsExportUseCase(
                formatter: PlainTextDiagnosticsFormatter(),
                exporter: SavePanelDiagnosticsExporter()
            )
        }
        self.deviceMonitor = USBDeviceMonitor { flag.value }
        self.showInstallHelp = !preferences.bool(forKey: Self.installHelpDismissedKey)
        // 永久关闭旧键迁移：旧键读一次，命中就写新键，
        // 之后只认新键。
        let permanentlyHidden = preferences.bool(
            forKey: Self.titleModeBoxPermanentlyHiddenKey)
        let legacyPermanentlyHidden = preferences.bool(
            forKey: Self.legacyTitleModeBoxPermanentlyHiddenKey)
        self.titleModeBoxPermanentlyHidden =
            permanentlyHidden || legacyPermanentlyHidden
        if legacyPermanentlyHidden, !permanentlyHidden {
            preferences.set(true,
                            forKey: Self.titleModeBoxPermanentlyHiddenKey)
        }

        // 恢复 FTP 设备档案；档案系统从未初始化时把旧的
        // 单地址迁移成一个档案（只迁移一次）。
        // 解码失败绝不当首次迁移：原始数据另存备份键，
        // 档案键原样保留不覆盖，列表暂空、地址仍按旧
        // 地址预填，用户重新保存档案后原始数据还在备份键。
        var ftpProfilesDecodeFailed = false
        var ftpProfilesKeyExisted = false
        if let data = preferences.data(forKey: Self.ftpProfilesKey) {
            ftpProfilesKeyExisted = true
            if let profiles = try? JSONDecoder().decode(
                [FTPProfile].self, from: data) {
                self.ftpProfiles = profiles
            } else {
                ftpProfilesDecodeFailed = true
                // 备份只保留最新一份：已有旧备份也覆盖为本次
                // 原始数据，免得找回的是早已过期的损坏数据。
                preferences.setData(
                    data, forKey: Self.ftpProfilesCorruptBackupKey)
                resolvedCoordinator.log(
                    tr("FTP 设备档案数据无法读取，已保留原始数据备份，未覆盖。当前档案列表为空，可重新保存档案。"),
                    level: .warning)
            }
        }
        if let selectedID = preferences.string(forKey: Self.selectedFTPProfileKey),
           let uuid = UUID(uuidString: selectedID),
           self.ftpProfiles.contains(where: { $0.id == uuid }) {
            self.selectedFTPProfileID = uuid
        }
        if ftpProfilesKeyExisted, !ftpProfilesDecodeFailed {
            // 档案键已存在（含空数组）说明档案系统早已
            // 初始化，空列表是用户删空的结果，不许迁移复活。
            preferences.set(true,
                            forKey: Self.ftpProfilesMigrationDoneKey)
        }
        if !ftpProfilesDecodeFailed,
           !ftpProfilesKeyExisted,
           !preferences.bool(forKey: Self.ftpProfilesMigrationDoneKey),
           self.ftpProfiles.isEmpty,
           let lastAddress = preferences.string(forKey: Self.lastFTPAddressKey),
           !lastAddress.trimmingCharacters(in: .whitespaces).isEmpty {
            let migrated = FTPProfile(name: "Switch", address: lastAddress)
            self.ftpProfiles = [migrated]
            self.selectedFTPProfileID = migrated.id
            persistFTPProfiles()
        }
        if let selected = self.selectedFTPProfile {
            self.coordinator.ftpAddress = selected.address
        } else if let lastAddress = preferences.string(forKey: Self.lastFTPAddressKey) {
            self.coordinator.ftpAddress = lastAddress
        }

        // 每次打开默认 MTP 模式，不恢复上次模式。
        self.coordinator.transportMode = .mtp

        // 更新与传输互斥：传输忙碌探针注入 AppUpdate，更新入口与
        // 重启前都查它；反向由 startInstallation 查 appUpdate.isUpdating。
        // hekate 不能只看 isTransferring：手动递归删除/新建/改名
        // 不占 transfer，升级/拷贝超时或取消后后台 worker 也还在
        // 删/拷（writeInFlight > 0），弹出中（isEjecting）同样
        // 不能重启更新。writeInFlight/isEjecting 本就是可读属性。
        appUpdate.isTransferBusy = { [weak self] in
            guard let self else { return false }
            return self.coordinator.state.isBusy
                || fileManager.isTransferring
                || hekateUSB.isTransferring
                || hekateUSB.writeInFlight > 0
                || hekateUSB.isEjecting
                || isStartingInstallation
                || isSwitchingMode
        }

        // FTP 取消/失败后失效已连接状态：取消已用 ABOR +
        // 强制重置连接通知 DBI 退出安装，但旧连接已断，
        // 解锁地址前仍须点连接探活确认就绪，不能留着假
        // 「已就绪」直接再传。
        wireNetworkTransferEndedCallback()
    }

    private func wireNetworkTransferEndedCallback() {
        coordinator.onNetworkTransferEnded = { [weak self] success in
            guard let self, !success else { return }
            ftpProbeGeneration += 1
            ftpProbeTask?.cancel()
            isFTPProbing = false
            ftpAddressValidated = false
            isDeviceConnected = false
            ftpValidationError = tr("传输已结束但连接状态已失效：请在 Switch 上确认 DBI 已退出安装界面，再点「连接」重新确认就绪。")
            coordinator.log(tr("[FTP] 已失效连接状态：请在 Switch 上确认 DBI 已退出安装界面，再点「连接」重新确认就绪。"),
                            level: .warning)
        }
    }

    /// 传输拦截弹窗：确认切换（断开当前传输）或留在原页。
    /// 取消后等任务短时收尾再真正切换，不挂起。MTP 等待
    /// 超时仍切换（suspend 串行代次兜底）；hekate 后台
    /// 写入/弹出超时未收尾则不切换，弹窗保留可重试。
    func confirmPendingSwitch() {
        guard let pending = pendingSwitch, !isSwitchingMode else { return }
        isSwitchingMode = true
        fileManager.cancelCurrentOperation()
        hekateUSB.cancelCurrentOperation()
        Task { [weak self] in
            guard let self else { return }
            await fileManager.waitForOperationToFinish(timeout: .seconds(10))
            // hekate 同样等它真收尾：不只看传输标志，后台
            // 写操作（手动删除/取消后 worker）与弹出中都
            // 要等 writeInFlight 归零、弹出结束（上限 10 秒）。
            var waited = 0
            while isHekateBusyBlockingSwitch, waited < 200 {
                try? await Task.sleep(for: .milliseconds(50))
                waited += 1
            }
            if isHekateBusyBlockingSwitch {
                // 超时仍有后台写入/弹出：安全处理是不切换，
                // 留在原模式、弹窗保留可重试或取消，绝不
                // 在旧写入没收尾时切走（stopMonitoring 后
                // 用户会在别的模式里以为已断开）。
                isSwitchingMode = false
                coordinator.log(
                    tr("后台写操作还没收尾，已取消切换模式。等它结束后再切换，不要拔卡。"),
                    level: .warning)
                return
            }
            // 等待期间用户可能改了目标，以最新 pendingSwitch 为准
            let target = pendingSwitch ?? pending
            pendingSwitch = nil
            isSwitchingMode = false
            switch target {
            case .transportMode(let mode):
                applyTransportMode(mode)
            }
        }
    }

    func cancelPendingSwitch() {
        if isSwitchingMode { return } // 已确认切换，等收尾中不能反悔
        pendingSwitch = nil
    }

    /// 安装入口：守护进程占着设备时先释放，再走原安装路径（安装路径零改动）。
    func startInstallation() {
        // 同步占位防双启动：suspend 等待期间重复点击直接忽略，
        // coordinator 内部还有状态占位双保险。
        // 模式切换收尾中、应用更新中同样禁安装入口（与更新互斥）。
        guard !isStartingInstallation, !isSwitchingMode,
              !appUpdate.isUpdating, !coordinator.state.isBusy else { return }
        isStartingInstallation = true
        Task { [weak self] in
            guard let self else { return }
            defer { isStartingInstallation = false }
            if coordinator.transportMode != .network {
                // 与模式切换的 suspend/resume 同一条串行链，
                // 不与在途 resume 并发抢设备。
                modeTransitionGeneration += 1
                let previous = modeTransitionTask
                let suspendTask = Task { [weak self] in
                    await previous?.value
                    await self?.fileManager.suspendForInstall()
                }
                modeTransitionTask = suspendTask
                await suspendTask.value
            }
            // suspend 等待期间若已确认切模式或开始更新，不再启动安装
            guard !isSwitchingMode, !appUpdate.isUpdating else { return }
            coordinator.startInstallation()
        }
    }

    /// connecting/connected 也算 busy：模式卡/分段控件统一禁用。
    var isTransferActive: Bool {
        coordinator.state.isBusy
    }

    var canClearQueue: Bool {
        !coordinator.progress.files.isEmpty && !coordinator.state.isBusy
    }

    var appVersionDisplay: String {
        let version = appVersionProvider.displayVersion
        guard shouldPrefixVersion(version) else { return version }
        return "v\(version)"
    }

    private func shouldPrefixVersion(_ version: String) -> Bool {
        guard let first = version.first else { return false }
        return first.isNumber
    }

    /// Help text depends on the selected mode.
    var installHelpText: String {
        switch coordinator.transportMode {
        case .dbiBackend:
            dbiTitleModeSetupHint + "\n"
                + tr("在 Switch 上打开 DBI，选择「Run DBI backend」后再连接 USB。")
        case .mtp:
            dbiTitleModeSetupHint + "\n"
                + tr("在 Switch 上打开 DBI → 启动 MTP 连接（Run MTP responder）。SWizardNeo 会要求输入一次管理员密码，以便从 macOS 手中接管 USB。")
        case .network:
            dbiTitleModeSetupHint + "\n"
                + tr("在 Switch 上：DBI → 启动 FTP 服务（Start FTP）→ 安装到 SD 卡（Install on SD Card）。输入 Switch 上显示的 IP:端口。")
        case .hekateUSB:
            tr("Switch 进 hekate → Tools → USB Mass Storage → SD Card，插 USB 线连电脑。在 hekate 下连接，升级大气层整合包使用，不用拔卡、不用输管理员密码。")
        }
    }

    func startMonitoring() {
        monitorTask?.cancel()
        monitorTask = Task {
            // Poll for device based on current transport mode
            while !Task.isCancelled {
                let found: Bool
                switch coordinator.transportMode {
                case .dbiBackend:
                    // Use USBDeviceMonitor's underlying check (libusb, PID 0x3000)
                    found = USBDeviceScanner.isDevicePresent(
                        vendorID: NintendoSwitchUSB.vendorID,
                        productID: NintendoSwitchUSB.backendProductID)
                case .mtp:
                    // Scan for MTP PID (0x201D)
                    found = USBDeviceScanner.isDevicePresent(
                        vendorID: NintendoSwitchUSB.vendorID,
                        productID: NintendoSwitchUSB.mtpProductID)
                case .network:
                    // Network mode: "已连接" when user validated FTP address
                    found = ftpAddressValidated
                case .hekateUSB:
                    // SD 卡卷已挂载即已连接
                    found = hekateUSB.isConnected
                }

                // 每轮都与公开状态对账：监控重启时旧的
                // isDeviceConnected 可能残留 true（停止期间
                // 设备已断开），只比局部 wasConnected 会
                // 永远修不回来。
                if isDeviceConnected != found {
                    isDeviceConnected = found
                }

                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    func updateTransferFlag() {
        _isTransferActive.value = isTransferActive
    }

    func dismissInstallHelp() {
        showInstallHelp = false
        preferences.set(true, forKey: Self.installHelpDismissedKey)
    }

    /// 本次关闭顶部提示：只藏到本次启动结束，下次打开
    /// 还会显示，不写偏好。
    func hideTitleModeBoxThisLaunch() {
        titleModeBoxHiddenThisLaunch = true
    }

    /// 永久关闭顶部提示：写入偏好，以后不再显示。
    func hideTitleModeBoxPermanently() {
        titleModeBoxPermanentlyHidden = true
        preferences.set(true, forKey: Self.titleModeBoxPermanentlyHiddenKey)
    }

    // MARK: - Copy Logs

    /// Formats all activity log entries as a string and copies to clipboard.
    @discardableResult
    func copyLogsToString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"

        let text = coordinator.logs.map { entry in
            let level = "[\(entry.level.displayName)]"
            let time = formatter.string(from: entry.timestamp)
            return "\(time) \(level) \(entry.message)"
        }.joined(separator: "\n")

        return text
    }

    func copyLogsToClipboard() {
        let text = copyLogsToString()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func exportDiagnosticsLogs() {
        let request = DiagnosticsExportRequest(
            appVersion: appVersionProvider.displayVersion,
            transportMode: coordinator.transportMode.displayName,
            installationState: coordinator.state.diagnosticsLabel
        )

        do {
            let exportedURL = try diagnosticsExportRunner.export(request: request, entries: coordinator.logs)
            if let exportedURL {
                diagnosticsExportStatusMessage = trf("诊断日志已导出到 {0}。", exportedURL.lastPathComponent)
            } else {
                diagnosticsExportStatusMessage = tr("诊断日志导出已取消。")
            }
        } catch {
            diagnosticsExportStatusMessage = trf("导出诊断日志失败：{0}", error.localizedDescription)
        }
    }

    // MARK: - FTP Address Validation

    var ftpValidationError: String?
    var ftpAddressValidated: Bool = false
    /// FTP 已连接：地址框与档案下拉锁定，按钮变「断开」，
    /// 断开后才能改地址/选档案/加新连接。
    var isFTPConnected: Bool { ftpAddressValidated }
    /// 传输中断开 FTP 的拦截确认弹窗。
    var showFTPDisconnectConfirm = false
    /// 正在真连探测中（首次会等 macOS 本地网络权限弹窗）。
    private(set) var isFTPProbing = false
    /// 断开确认后等传输收尾中（按钮显示「正在断开…」，地址仍锁定）。
    private(set) var isFTPDisconnecting = false
    private var ftpProbeTask: Task<Void, Never>?
    private var ftpProbeGeneration = 0

    /// 点「连接」/进 FTP 页/选档案时调用：先查格式，再真连 TCP 探测，
    /// 快速失败自动重试 3 次、超时失败不重试，仍失败才报错等用户手动连接。
    /// 这样 macOS 本地网络权限弹窗在连接阶段就出现，不等首次传输失败；
    /// 「已就绪」也只在真连上后才显示。
    /// forceReprobe：进 FTP 页时即使已连接也复探一次，
    /// Switch 已关 FTP 时及时发现，不留假「已就绪」。
    func validateFTPAddress(forceReprobe: Bool = false) {
        if isFTPConnected, !forceReprobe { return }
        if isFTPDisconnecting { return }
        let address = coordinator.ftpAddress.trimmingCharacters(in: .whitespaces)

        if address.isEmpty {
            ftpValidationError = tr("请输入 Switch 上显示的 IP 地址")
            ftpAddressValidated = false
            return
        }

        guard let connection = FTPConnectionInfo.parse(address) else {
            ftpValidationError = tr("格式无效。请用 IP:端口（例如 192.168.1.100:5000）")
            ftpAddressValidated = false
            return
        }

        ftpProbeTask?.cancel()
        ftpProbeGeneration += 1
        let generation = ftpProbeGeneration
        isFTPProbing = true
        ftpValidationError = nil
        // 复探期间保持已连接锁定，探失败再解锁；首次连接则未就绪
        if !forceReprobe { ftpAddressValidated = false }
        coordinator.log(trf("[FTP] 正在连接 {0}…", connection.displayString), level: .info)

        ftpProbeTask = Task { [weak self] in
            guard let self else { return }
            // 快速失败（拒绝连接等）自动重试 3 次（连首次共探
            // 4 次）：Switch 的 FTP 服务刚启动、Wi-Fi 刚唤醒时
            // 第一次常吃拒绝，给它机会自愈。超时失败不重试：
            // 单次探测上限 10 秒，FTPProbeResult 不带失败
            // 分类，按耗时区分——探满约 10 秒才失败的是
            // 超时（服务没开/不在同一网络），再探 3 次只会
            // 把报错拖到 4×10+3×1.5=44.5 秒。超时直接报错，
            // 之后由用户手动再点连接。
            var result: FTPProbeResult?
            for retry in 0...3 {
                let probeStartedAt = Date()
                result = await ftpProbe.probe(connection)
                let probeElapsed = Date().timeIntervalSince(probeStartedAt)
                // 探测期间地址又被改/重新连接/切模式取消：旧结果作废，不再重试
                guard generation == ftpProbeGeneration, !Task.isCancelled else { return }
                if case .reachable = result { break }
                guard retry < 3,
                      probeElapsed < ftpProbeSlowFailureThreshold else { break }
                coordinator.log(
                    trf("[FTP] 连接失败，正在自动重试（{0}/3）…", retry + 1),
                    level: .warning)
                do {
                    try await Task.sleep(for: ftpProbeRetryDelay)
                } catch {
                    return
                }
                guard generation == ftpProbeGeneration, !Task.isCancelled else { return }
            }
            guard let result else { return }
            isFTPProbing = false
            switch result {
            case .reachable:
                ftpValidationError = nil
                ftpAddressValidated = true
                preferences.setString(address, forKey: Self.lastFTPAddressKey)
                coordinator.log(trf("[FTP] 已连接 {0}，可通过 FTP 安装。", connection.displayString), level: .info)
                // 手改了地址再连接成功：同步回当前档案，下次选中就是新地址
                if let selected = selectedFTPProfile, selected.address != address,
                   let index = ftpProfiles.firstIndex(where: { $0.id == selected.id }) {
                    ftpProfiles[index].address = address
                    persistFTPProfiles()
                }
            case .unreachable(let message):
                ftpAddressValidated = false
                ftpValidationError = message
                coordinator.log("[FTP] \(message)", level: .error)
            }
        }
    }

    /// 取消进行中的连接探测（探测本身可取消，结果凭代次作废）。
    func cancelFTPProbe() {
        guard isFTPProbing else { return }
        ftpProbeGeneration += 1
        ftpProbeTask?.cancel()
        ftpProbeTask = nil
        isFTPProbing = false
        if !ftpAddressValidated {
            ftpValidationError = nil
            coordinator.log(tr("[FTP] 已取消连接。"), level: .info)
        }
    }

    /// 断开 FTP：传输中先弹窗拦截确认（会断开传输），
    /// 否则直接断开并解锁地址框与档案下拉。
    func requestDisconnectFTP() {
        guard isFTPConnected, !isFTPDisconnecting else { return }
        if coordinator.state.isBusy {
            showFTPDisconnectConfirm = true
        } else {
            disconnectFTP()
        }
    }

    func confirmDisconnectFTP() {
        showFTPDisconnectConfirm = false
        guard !isFTPDisconnecting else { return }
        isFTPDisconnecting = true
        // 等传输真正收尾（FTP 连接断开并退出）再解锁，
        // 否则新连接/新传输会与还没退出的旧传输打架。
        Task { [weak self] in
            guard let self else { return }
            await coordinator.cancelAndWait()
            isFTPDisconnecting = false
            disconnectFTP()
        }
    }

    func cancelDisconnectFTP() {
        showFTPDisconnectConfirm = false
    }

    private func disconnectFTP() {
        ftpProbeGeneration += 1
        ftpProbeTask?.cancel()
        isFTPProbing = false
        ftpAddressValidated = false
        ftpValidationError = nil
        isDeviceConnected = false
        coordinator.log(tr("[FTP] 已断开连接。"), level: .info)
    }

    /// 地址被手动编辑：之前的校验结果作废，进行中的探测结果也不再采信。
    func ftpAddressEdited() {
        if isFTPConnected { return }
        ftpProbeGeneration += 1
        ftpProbeTask?.cancel()
        isFTPProbing = false
        ftpAddressValidated = false
        ftpValidationError = nil
    }

    // MARK: - FTP 设备档案

    private func persistFTPProfiles() {
        // 档案一经落盘（含删空后的空数组），旧单地址
        // 迁移就此结束，重启不许复活已删档案。
        preferences.set(true, forKey: Self.ftpProfilesMigrationDoneKey)
        if let data = try? JSONEncoder().encode(ftpProfiles) {
            preferences.setData(data, forKey: Self.ftpProfilesKey)
        }
        preferences.setString(selectedFTPProfileID?.uuidString ?? "",
                              forKey: Self.selectedFTPProfileKey)
    }

    /// 下拉选中档案：自动填地址并记住，下次打开还是它。
    func selectFTPProfile(_ profile: FTPProfile) {
        if isFTPConnected { return }
        selectedFTPProfileID = profile.id
        coordinator.ftpAddress = profile.address
        ftpAddressEdited()
        preferences.setString(profile.address, forKey: Self.lastFTPAddressKey)
        persistFTPProfiles()
        validateFTPAddress()
    }

    /// 把当前输入的地址保存为档案。同名档案已存在时更新它的地址。
    /// 返回 nil 表示成功，否则是给弹窗显示的错误。
    @discardableResult
    func saveCurrentFTPProfile(name rawName: String) -> String? {
        if isFTPConnected { return tr("已连接，先断开再保存档案") }
        let name = rawName.trimmingCharacters(in: .whitespaces)
        let address = coordinator.ftpAddress.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return tr("请输入设备名称") }
        if address.isEmpty { return tr("先输入 FTP 地址再保存") }
        guard FTPConnectionInfo.parse(address) != nil else {
            return tr("地址格式无效。请用 IP:端口（例如 192.168.1.100:5000）")
        }
        if let index = ftpProfiles.firstIndex(where: { $0.name == name }) {
            ftpProfiles[index].address = address
            selectFTPProfile(ftpProfiles[index])
        } else {
            let profile = FTPProfile(name: name, address: address)
            ftpProfiles.append(profile)
            selectFTPProfile(profile)
        }
        return nil
    }

    /// 档案改名。返回 nil 表示成功，否则是给弹窗显示的错误。
    @discardableResult
    func renameFTPProfile(_ profile: FTPProfile, to rawName: String) -> String? {
        if isFTPConnected { return tr("已连接，先断开再改名") }
        let name = rawName.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return tr("请输入设备名称") }
        if ftpProfiles.contains(where: { $0.id != profile.id && $0.name == name }) {
            return trf("已有同名档案「{0}」", name)
        }
        guard let index = ftpProfiles.firstIndex(where: { $0.id == profile.id }) else {
            return tr("档案已不存在")
        }
        ftpProfiles[index].name = name
        persistFTPProfiles()
        return nil
    }

    /// 删除档案。删的是当前选中时自动切到剩余第一个；
    /// 没有剩余则保留地址文本，但清掉持久化的旧地址，
    /// 否则重启时迁移会把已删档案复活。删不存在的档案
    /// 直接无操作，不许顺手清地址/覆盖档案数据。
    func deleteFTPProfile(_ profile: FTPProfile) {
        if isFTPConnected { return }
        guard ftpProfiles.contains(where: { $0.id == profile.id }) else {
            return
        }
        ftpProfiles.removeAll { $0.id == profile.id }
        if selectedFTPProfileID == profile.id {
            if let first = ftpProfiles.first {
                selectFTPProfile(first)
                return
            }
            selectedFTPProfileID = nil
        }
        if ftpProfiles.isEmpty {
            preferences.removeObject(forKey: Self.lastFTPAddressKey)
        }
        persistFTPProfiles()
    }

    /// 安装页拖放/浏览选择统一入口：文件夹递归找游戏包，
    /// 非游戏包丢弃并按类型指路（金手指/补丁/压缩包等）。
    func handleInstallDrop(_ urls: [URL]) {
        let result = DropFileFilter.resolveInstallDrop(urls)
        var queueResult: InstallationCoordinator.QueueResult?
        if !result.accepted.isEmpty {
            queueResult = coordinator.queueFiles(result.accepted)
        }
        if let notice = DropFileFilter.installDropNotice(
            result,
            queuedCount: queueResult?.added.count,
            queueSkippedNames: queueResult?.skippedNames ?? [],
            queueBusy: queueResult?.busy ?? false) {
            installDropNotice = notice
            coordinator.log(notice, level: .warning)
        } else {
            installDropNotice = nil
        }
    }

    /// Change transport mode（不持久化，下次打开仍默认 MTP）。
    /// 离开 MTP（去 DBIbackend/网络）时释放守护进程占着的设备，不挡安装。
    func setTransportMode(_ mode: InstallationCoordinator.TransportMode) {
        guard mode != coordinator.transportMode else { return }
        // 安装 busy（含 connecting/connected）时模式锁定，
        // 与界面禁用口径统一；先取消安装再切。
        // 安装启动占位期间（suspend 等待中）同样锁定，
        // 否则切模式的 resume 会与安装的 suspend 抢设备。
        guard !coordinator.state.isBusy, !isStartingInstallation else { return }
        if isSwitchingMode {
            // 收尾等待中改目标：更新待切换目标，不另起一轮
            pendingSwitch = .transportMode(mode)
            return
        }
        if mode != .mtp, fileManager.isTransferring {
            pendingSwitch = .transportMode(mode)
            return
        }
        if mode != .hekateUSB, isHekateBusyBlockingSwitch {
            pendingSwitch = .transportMode(mode)
            return
        }
        applyTransportMode(mode)
    }

    /// hekate 是否有不许切走的在途操作：传输、后台写
    /// （手动递归删除/新建/改名、取消或超时后仍存活的
    /// worker）或弹出中，任一成立都拦截模式切换。
    var isHekateBusyBlockingSwitch: Bool {
        Self.hekateBlocksSwitch(
            isTransferring: hekateUSB.isTransferring,
            writeInFlight: hekateUSB.writeInFlight,
            isEjecting: hekateUSB.isEjecting)
    }

    static func hekateBlocksSwitch(isTransferring: Bool,
                                   writeInFlight: Int,
                                   isEjecting: Bool) -> Bool {
        isTransferring || writeInFlight > 0 || isEjecting
    }

    private func applyTransportMode(_ mode: InstallationCoordinator.TransportMode) {
        coordinator.transportMode = mode
        if mode == .network {
            // 进 FTP 页就真连探测（已连接也复探）：本地网络权限弹窗
            // 在连接阶段出现，不等首次传输失败。地址为空时不触发。
            if !coordinator.ftpAddress.trimmingCharacters(in: .whitespaces).isEmpty {
                validateFTPAddress(forceReprobe: true)
            }
        } else if isFTPProbing {
            cancelFTPProbe()
        }
        // suspend/resume 串行 + 代次：快速来回切模式时，
        // 旧的 suspend 不许在 resume 之后才执行把设备又释放掉。
        modeTransitionGeneration += 1
        let generation = modeTransitionGeneration
        let previous = modeTransitionTask
        modeTransitionTask = Task { [weak self] in
            await previous?.value
            guard let self, generation == modeTransitionGeneration else { return }
            if mode != .mtp {
                await fileManager.suspendForInstall()
            } else {
                await fileManager.resumeIfSuspended()
            }
        }
        if mode == .hekateUSB {
            hekateUSB.startMonitoring()
        } else {
            hekateUSB.stopMonitoring()
        }
    }

}

private extension InstallationCoordinator.State {
    var diagnosticsLabel: String {
        switch self {
        case .idle: tr("空闲")
        case .connecting: tr("连接中")
        case .connected: tr("已连接")
        case .waitingForSwitch: tr("等待 Switch")
        case .transferring: tr("传输中")
        case .finishingOnSwitch: tr("等待 Switch 收尾")
        case .reconnecting(let attempt): trf("重连中（{0}）", attempt)
        case .complete: tr("已完成")
        case .error(let message): trf("错误（{0}）", message)
        }
    }
}

/// Thread-safe flag bridging @MainActor state to background polling.
/// Uses os_unfair_lock for safe concurrent read/write.
final class TransferActiveFlag: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)

    var value: Bool {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}
