import Foundation
import Localization
import NativeMTPTransport
import DBIProtocol


/// 流式列目录回调的线程安全收集器（回调在守护进程请求队列上执行）。
private final class DaemonItemCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [MTPDaemonItem] = []

    func append(_ item: MTPDaemonItem) {
        lock.withLock { storage.append(item) }
    }

    var items: [MTPDaemonItem] {
        lock.withLock { storage }
    }
}

/// MTP 文件管理状态：浏览导航、传输队列、冲突/删除/确认弹窗。
/// 与安装共用活动日志；守护进程占设备时由 AppState 在安装前暂停释放。
@Observable
@MainActor
final class MTPFileManagerState {
    enum Phase: Equatable {
        case disconnected
        case connecting
        case connected
        case suspended
        case failed(String)
    }

    struct Breadcrumb: Identifiable, Equatable, Sendable {
        let name: String
        var itemID: UInt32
        var id: UInt32 { itemID }
    }

    struct Location: Equatable {
        let storageID: UInt32
        var path: [Breadcrumb]
    }

    enum SortField: Equatable {
        case name
        case size
    }

    struct TransferState: Equatable {
        var title: String
        var sent: UInt64 = 0
        var total: UInt64 = 0
        /// 平均速度（已传字节 / 已用时），实时更新。
        var bytesPerSecond: Double = 0
        var startedAt: Date = Date()

        var fraction: Double {
            total > 0 ? min(1, Double(sent) / Double(total)) : 0
        }

        func elapsed(at now: Date = Date()) -> TimeInterval {
            max(0, now.timeIntervalSince(startedAt))
        }

        func averageBytesPerSecond(at now: Date = Date()) -> Double {
            let elapsed = elapsed(at: now)
            return elapsed > 0.2 ? Double(sent) / elapsed : bytesPerSecond
        }

        /// 瞬时速度（指数平滑），与平均速度同一口径四模式统一。
        var instantBytesPerSecond: Double = 0
        private var lastSampleSent: UInt64 = 0
        private var lastSampleAt: Date = Date()

        mutating func noteSent(_ newSent: UInt64, at now: Date = Date()) {
            sent = newSent
            let dt = now.timeIntervalSince(lastSampleAt)
            guard dt >= 0.25 else { return }
            let rate = max(Double(newSent) - Double(lastSampleSent), 0) / dt
            instantBytesPerSecond = instantBytesPerSecond == 0 ? rate
                : 0.3 * rate + 0.7 * instantBytesPerSecond
            lastSampleSent = newSent
            lastSampleAt = now
        }
    }

    struct NamePrompt: Equatable {
        enum Kind: Equatable {
            case createFolder
            case rename(MTPDaemonItem)
        }
        let kind: Kind
        var text: String
        var error: String?
        var isWorking = false

        var title: String {
            switch kind {
            case .createFolder: return tr("新建文件夹")
            case .rename: return tr("重命名")
            }
        }
    }

    struct DeletePrompt: Equatable {
        enum Phase: Equatable {
            case scanning
            case confirm
            case deleting
            case failed(String)
        }
        let items: [MTPDaemonItem]
        var fileCount = 0
        var folderCount = 0
        var totalBytes: UInt64 = 0
        var deletedCount = 0
        var phase: Phase = .scanning
    }

    struct ConflictPrompt: Equatable {
        let fileName: String
        let existingSize: UInt64
        let newSize: UInt64
        var applyToAll = false
    }

    struct ConfirmPrompt: Equatable {
        let title: String
        let message: String
        let confirmTitle: String
        let isDestructive: Bool
    }

    enum ConflictDecision: Equatable {
        case replace
        case skip
        case keepBoth
        case stop
    }

    private static let showHiddenFilesKey = "swizard.fileManager.showHiddenFiles"

    private let daemon: any MTPFileDaemonProtocol
    private let logHandler: (String, LogLevel) -> Void
    private let preferences: PreferencesStore
    /// 无提权检测 Switch MTP 设备在不在（连接前先查，不在不弹密码）。
    private let devicePresenceCheck: @Sendable () -> Bool

    /// 存储列表刷新后回调（AppState 用真实存储同步安装目标选择器）。

    private(set) var phase: Phase = .disconnected
    /// MTP 已连接时顶部信息栏显示的设备基本信息，断开清除。
    private(set) var deviceInfo: MTPDeviceInfo?
    /// 大气层版本：连接后异步获取（版本串解析或读 SD 小文件），断开清除。
    private(set) var atmosphereVersion: String?
    /// hekate 版本：连接后异步读 bootloader/update.bin 解析，断开清除。
    private(set) var hekateVersion: String?
    /// 已装游戏清单：nil 表示尚未读完；4 号分区未开启时为空且标记未开启。
    private(set) var installedGames: [InstalledGame]?
    private(set) var installedGamesStorageMissing = false
    /// 游戏清单读取失败标记：失败与「0 个游戏」必须分开显示。
    private(set) var installedGamesLoadFailed = false
    /// 存档数量：nil 表示尚未读完或 7 号分区未开启。
    private(set) var saveCount: Int?
    private(set) var storages: [MTPDaemonStorage] = []
    private(set) var selectedStorageID: UInt32?
    private(set) var path: [Breadcrumb] = []
    private(set) var items: [MTPDaemonItem] = []
    var selection: Set<UInt32> = []
    var filterText = ""
    /// 点开头的隐藏文件/文件夹默认不显示，开关状态记住。
    var showHiddenFiles: Bool {
        didSet { preferences.set(showHiddenFiles, forKey: Self.showHiddenFilesKey) }
    }
    private(set) var sortField: SortField = .name
    private(set) var sortAscending = true
    private(set) var isListing = false
    private(set) var listingCount = 0
    var errorMessage: String?
    private(set) var transfer: TransferState?
    var isBusyOperation = false // 内部可写，便于拦截逻辑测试
    var namePrompt: NamePrompt?
    var deletePrompt: DeletePrompt?
    var conflictPrompt: ConflictPrompt?
    var confirmPrompt: ConfirmPrompt?
    /// 传输取消确认弹窗（点底部「取消」先确认，确认才断开）。
    var cancelTransferPrompt = false
    /// 已确认取消、等守护进程收尾中（按钮显示「正在取消…」防重复点）。
    private(set) var isCancellingTransfer = false

    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private var conflictContinuation: CheckedContinuation<ConflictDecision, Never>?
    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var applyToAllDecision: ConflictDecision?
    private var batchCancelRequested = false
    private var transferStartedAt: Date?
    private var listingToken = UUID()
    /// 操作代次：旧操作收尾不许清新操作的 busy/传输状态。
    private var operationGeneration = 0
    /// 设备详情异步抓取任务与代次：断开/重连后迟到结果作废。
    private var deviceDetailTasks: [Task<Void, Never>] = []
    private var deviceDetailGeneration = 0
    /// quit 后禁止自动重连，直到用户显式 connect。
    private var autoReconnectSuppressed = false
    /// 删除弹窗占位代次：扫描/确认阶段都占 busy，取消后扫描作废。
    private var deleteOperationGeneration: Int?
    private var deleteCancelRequested = false
    /// 整批传输口径：速度/进度按整批算，不按单个文件重置。
    private var batchTotalBytes: UInt64 = 0
    private var batchCompletedBytes: UInt64 = 0

    init(daemon: any MTPFileDaemonProtocol = PrivilegedMTPDaemonClient(),
         preferences: PreferencesStore = UserDefaults.standard,
         devicePresenceCheck: @escaping @Sendable () -> Bool = {
             USBDeviceScanner.isDevicePresent(
                 vendorID: NintendoSwitchUSB.vendorID,
                 productID: NintendoSwitchUSB.mtpProductID)
         },
         logHandler: @escaping (String, LogLevel) -> Void = { _, _ in }) {
        self.daemon = daemon
        self.preferences = preferences
        self.devicePresenceCheck = devicePresenceCheck
        self.showHiddenFiles = preferences.bool(forKey: Self.showHiddenFilesKey)
        self.logHandler = logHandler
        daemon.onDeviceGone = { [weak self] message in
            Task { @MainActor in self?.handleDeviceGone(message: message) }
        }
    }

    // MARK: - 派生状态

    var currentStorage: MTPDaemonStorage? {
        storages.first { $0.id == selectedStorageID }
    }

    var currentParentID: UInt32 {
        path.last?.itemID ?? MTPDaemonCodec.rootParentID
    }

    var currentPathNames: [String] { path.map(\.name) }

    var currentPathDisplay: String {
        guard let storage = currentStorage else { return tr("未选择存储") }
        return ([storage.displayTitle] + currentPathNames).joined(separator: " / ")
    }

    /// 当前目录里被隐藏开关挡住的条目数（空状态文案用）。
    var hiddenItemCount: Int {
        items.filter { $0.name.hasPrefix(".") }.count
    }

    var visibleItems: [MTPDaemonItem] {
        var pool = items
        if !showHiddenFiles {
            pool = pool.filter { !$0.name.hasPrefix(".") }
        }
        let filtered = filterText.isEmpty ? pool : pool.filter {
            $0.name.localizedCaseInsensitiveContains(filterText)
        }
        return filtered.sorted { lhs, rhs in
            // 严格弱序：相等时用 id 兜底，降序只反转主比较，
            // 绝不用 !order（相等时双向都 true 会破坏排序不变式）。
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            let primary: ComparisonResult
            switch sortField {
            case .name:
                primary = lhs.name.localizedStandardCompare(rhs.name)
            case .size:
                if lhs.size != rhs.size {
                    primary = lhs.size < rhs.size ? .orderedAscending : .orderedDescending
                } else {
                    primary = lhs.name.localizedStandardCompare(rhs.name)
                }
            }
            if primary != .orderedSame {
                return sortAscending
                    ? primary == .orderedAscending
                    : primary == .orderedDescending
            }
            return lhs.id < rhs.id
        }
    }

    var selectedItems: [MTPDaemonItem] {
        items.filter { selection.contains($0.id) }
    }

    /// 可勾选的可见条目：安装入口占位条目不参与多选/全选。
    var selectableVisibleItems: [MTPDaemonItem] {
        visibleItems.filter {
            !((currentStorage?.isInstallEntrance ?? false)
              && $0.name.hasPrefix("Place "))
        }
    }

    /// 全选目标：SD 卡根目录默认不勾 switch/Nintendo/emuMMC
    /// （升级保留文件夹），手动勾选不受影响。
    var selectAllVisibleItems: [MTPDaemonItem] {
        selectableVisibleItems.filter {
            !SDCardKeepHint.isKeepFolder(
                name: $0.name, isDirectory: $0.isDirectory,
                isRoot: path.isEmpty && currentStorage?.kind == .sdCard)
        }
    }

    var visibleSelectionState: VisibleSelectionState {
        let targets = selectAllVisibleItems
        let selectedTargets = targets.filter { selection.contains($0.id) }.count
        if !targets.isEmpty, selectedTargets == targets.count { return .all }
        let anySelected = selectableVisibleItems.contains {
            selection.contains($0.id)
        }
        return anySelected ? .some : .none
    }

    var selectedVisibleCount: Int {
        selectableVisibleItems.filter { selection.contains($0.id) }.count
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { !path.isEmpty }
    var isConnected: Bool { phase == .connected }
    /// 正在传输/执行批量操作（切换页面前拦截确认用）。
    var isTransferring: Bool { isBusyOperation || transfer != nil }
    var daemonIsRunning: Bool { daemon.isRunning }
    var installDestinations: [MTPInstallDestination] { storages.installDestinations }

    /// 顶部信息栏用量：SD 卡与机身内存 USER 分区。
    var sdCardStorage: MTPDaemonStorage? {
        storages.first { $0.kind == .sdCard }
    }

    var nandUserStorage: MTPDaemonStorage? {
        storages.first { $0.kind == .nandUser }
    }

    var canUploadCurrent: Bool {
        canUpload(toFolder: nil)
    }

    /// 上传到当前目录（folder 为 nil）或指定文件夹行是否允许。
    func canUpload(toFolder folder: MTPDaemonItem?) -> Bool {
        let targetPath = currentPathNames + (folder.map { [$0.name] } ?? [])
        return isConnected && !isBusyOperation
            && (currentStorage?.canUpload(path: targetPath) ?? false)
    }

    var canDeleteSelection: Bool {
        isConnected && !isBusyOperation && !selectedItems.isEmpty
            && (currentStorage?.canDelete(path: currentPathNames) ?? false)
    }

    var canCreateFolderCurrent: Bool {
        isConnected && !isBusyOperation
            && (currentStorage?.canCreateFolder(path: currentPathNames) ?? false)
    }

    var canRenameSelection: Bool {
        isConnected && !isBusyOperation && selectedItems.count == 1
            && (currentStorage?.canRename(path: currentPathNames) ?? false)
    }

    var canDownloadSelection: Bool {
        isConnected && !isBusyOperation && !selectedItems.isEmpty
            && (currentStorage?.canDownload ?? false)
    }

    private func log(_ message: String, level: LogLevel = .info) {
        logHandler(trf("[文件管理] {0}", message), level)
    }

    /// 界面层诊断日志（拖放/面板回调）。
    func logDiagnostic(_ message: String, level: LogLevel = .info) {
        log(message, level: level)
    }

    // MARK: - 连接生命周期

    func connect() async {
        autoReconnectSuppressed = false // 显式连接解除 quit 的抑制
        await connect(isRetry: false)
    }

    private func connect(isRetry: Bool) async {
        if phase == .connecting || phase == .connected { return }
        // 入口先清上一台设备详情并作废在途抓取，绝不串台显示
        clearDeviceDetailData()
        // 先无提权查设备在不在：不在就直接未连接，绝不弹管理员密码
        guard devicePresenceCheck() else {
            phase = .disconnected
            errorMessage = tr("未检测到 Switch。请在 Switch 上打开 DBI，")
                + tr("启动 MTP 连接（Run MTP responder），用 USB 数据线连好后再点连接。")
            log(tr("未检测到 Switch（DBI 未启动 MTP 连接或 USB 未连接），未请求管理员密码。"),
                level: .warning)
            return
        }
        phase = .connecting
        errorMessage = nil
        do {
            if daemon.isRunning {
                try await daemon.resume()
            } else {
                try await daemon.start { [weak self] message in
                    Task { @MainActor in self?.log(message, level: .debug) }
                }
                try await daemon.openDevice()
            }
            storages = try await daemon.listStorages()
            // 设备信息拿不到不挡连接（旧守护进程/DBI 未报告时信息栏不显示）
            deviceInfo = try? await daemon.deviceInfo()
            phase = .connected
            log(trf("已连接，共 {0} 个存储。", storages.count))
            if let selectedStorageID,
               storages.contains(where: { $0.id == selectedStorageID }) {
                await restoreCurrentLocation()
            } else if let preferred = storages.first(where: { $0.kind == .sdCard })
                        ?? storages.first {
                await selectStorage(preferred, recordHistory: false)
            }
            // 大气层/hekate 版本、已装游戏、存档数量异步获取，不挡浏览；
            // 任务保存下来，断开时取消 + 代次校验双保险。
            let detailGeneration = deviceDetailGeneration
            deviceDetailTasks = [
                Task { await fetchAtmosphereVersion(generation: detailGeneration) },
                Task { await fetchDeviceExtras(generation: detailGeneration) },
            ]
        } catch {
            clearDeviceDetailData()
            let daemonError = error as? MTPDaemonError
            let message = daemonError?.message ?? error.localizedDescription
            if daemonError?.isNoDevice == true {
                // 设备不在（按 B 退出/未开 MTP）：守护进程还活着，
                // 绝不重启它——重启会重复弹管理员密码。直接未连接。
                phase = .disconnected
                errorMessage = tr("设备未连接：Switch 没有处于 MTP 连接状态。")
                    + tr("请在 DBI 里启动 MTP 连接（Run MTP responder）后再点连接。")
                log(trf("连接未完成：{0}", message), level: .warning)
                return
            }
            if !isRetry, daemon.isRunning,
               daemonError?.code == "DEVICE_GONE" {
                // socket 已死：退出守护进程后重新拉起一次
                //（重试入口会再做无提权设备检测，不在就不弹密码）
                log(tr("与守护进程的连接已失效，重新启动守护进程…"), level: .warning)
                await daemon.quit()
                phase = .disconnected
                await connect(isRetry: true)
                return
            }
            phase = .failed(message)
            errorMessage = message
            log(trf("连接失败：{0}", message), level: .error)
        }
    }

    /// 大气层版本：先解析设备版本串的 AMS x.y.z；没有再异步读 SD 卡
    /// 候选文件（package3 文件头二进制版本 / 明文版本串，限 16MB）。
    /// 每步写诊断日志（路径/大小/结果，不记序列号），读不到保持 nil。
    private func fetchAtmosphereVersion(generation: Int) async {
        guard generation == deviceDetailGeneration else { return }
        if let version = deviceInfo?.deviceVersion,
           let parsed = AtmosphereVersion.fromDeviceVersion(version) {
            atmosphereVersion = parsed
            log(trf("大气层版本：AMS {0}（设备版本串解析）。", parsed))
            return
        }
        guard let sd = sdCardStorage, let staging = daemon.stagingDirectory
        else {
            log(tr("大气层版本：无 SD 卡存储，跳过读取。"), level: .warning)
            return
        }
        for path in AtmosphereVersion.candidatePaths {
            guard isConnected, generation == deviceDetailGeneration,
                  atmosphereVersion == nil else { return }
            do {
                let resolved = try await daemon.resolve(
                    storageID: sd.id, path: path)
                guard !resolved.isDirectory else {
                    log(trf("大气层版本诊断：{0} 是目录，跳过。", path))
                    continue
                }
                let item = try await daemon.stat(itemID: resolved.itemID)
                guard item.size > 0, item.size <= 16 * 1024 * 1024 else {
                    log(trf("大气层版本诊断：{0} 大小 {1}，超出扫描范围跳过。", path, item.size))
                    continue
                }
                let stagingName = "ams-\(UUID().uuidString)"
                let stagedURL = staging.appendingPathComponent(stagingName)
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                _ = try await daemon.download(
                    itemID: resolved.itemID, stagingName: stagingName) { _, _ in }
                guard isConnected, generation == deviceDetailGeneration else { return }
                guard let data = try? Data(contentsOf: stagedURL) else {
                    log(trf("大气层版本诊断：{0} 下载后读不到暂存文件。", path), level: .warning)
                    continue
                }
                if let parsed = AtmosphereVersion.scanBinary(data) {
                    atmosphereVersion = parsed
                    log(trf("大气层版本：AMS {0}（读 SD 卡 {1}，{2} 字节解析）。", parsed, path, data.count))
                    return
                }
                log(trf("大气层版本诊断：{0} {1} 字节，未扫到版本。", path, data.count))
            } catch {
                log(trf("大气层版本诊断：{0} 读取失败（{1}）。", path, error.localizedDescription))
                continue
            }
        }
        log(tr("大气层版本：候选文件均未读到版本。"), level: .warning)
    }

    private func clearDeviceDetailData() {
        deviceDetailGeneration += 1
        deviceDetailTasks.forEach { $0.cancel() }
        deviceDetailTasks = []
        deviceInfo = nil
        atmosphereVersion = nil
        hekateVersion = nil
        installedGames = nil
        installedGamesStorageMissing = false
        installedGamesLoadFailed = false
        saveCount = nil
    }

    private func isCurrentDetailFetch(_ generation: Int) -> Bool {
        isConnected && generation == deviceDetailGeneration
    }

    /// 已装游戏清单、存档数量、hekate 版本：连接后异步读，
    /// 读不到不报错，详情弹窗如实标注。
    private func fetchDeviceExtras(generation: Int) async {
        await fetchInstalledGames(generation: generation)
        guard isCurrentDetailFetch(generation) else { return }
        await fetchSaveCount(generation: generation)
        guard isCurrentDetailFetch(generation) else { return }
        await fetchHekateVersion(generation: generation)
    }

    private func listRootItems(storageID: UInt32) async throws -> [MTPDaemonItem] {
        let collector = DaemonItemCollector()
        _ = try await daemon.list(
            storageID: storageID, parentID: MTPDaemonCodec.rootParentID
        ) { item in collector.append(item) }
        return collector.items
    }

    private func fetchInstalledGames(generation: Int) async {
        guard let storage = storages.first(where: { $0.kind == .installedGames })
        else {
            guard isCurrentDetailFetch(generation) else { return }
            installedGames = []
            installedGamesStorageMissing = true
            log(tr("已装游戏：4 号 Installed games 分区未开启，详情里已提示开启方法。"))
            return
        }
        do {
            let entries = try await listRootItems(storageID: storage.id)
                .filter { $0.name != "Mods & Cheats" }
            var games: [InstalledGame] = []
            for entry in entries {
                guard isCurrentDetailFetch(generation) else { return }
                var size = entry.size
                if entry.isDirectory {
                    // 游戏文件夹内是本体/更新/DLC 文件，大小求和
                    let collector = DaemonItemCollector()
                    _ = try? await daemon.list(
                        storageID: storage.id, parentID: entry.id
                    ) { item in collector.append(item) }
                    size = collector.items.reduce(0) { $0 + $1.size }
                }
                games.append(InstalledGame(
                    name: entry.name, size: size,
                    storageID: storage.id, entryID: entry.id))
            }
            guard isCurrentDetailFetch(generation) else { return }
            installedGames = games.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                if order != .orderedSame { return order == .orderedAscending }
                if $0.size != $1.size { return $0.size < $1.size }
                return $0.id < $1.id
            }
            installedGamesLoadFailed = false
            log(trf("已装游戏：共 {0} 个。", games.count))
        } catch {
            guard isCurrentDetailFetch(generation) else { return }
            installedGames = []
            installedGamesLoadFailed = true
            log(trf("已装游戏读取失败：{0}", error.localizedDescription), level: .warning)
        }
    }

    private func fetchSaveCount(generation: Int) async {
        guard let storage = storages.first(where: { $0.kind == .saves }) else {
            log(tr("存档数量：7 号存档分区未开启。"))
            return
        }
        do {
            let entries = try await listRootItems(storageID: storage.id)
            guard isCurrentDetailFetch(generation) else { return }
            saveCount = entries.count
            log(trf("存档数量：共 {0} 个。", entries.count))
        } catch {
            log(trf("存档数量读取失败：{0}", error.localizedDescription), level: .warning)
        }
    }

    private func fetchHekateVersion(generation: Int) async {
        guard let sd = sdCardStorage, let staging = daemon.stagingDirectory
        else { return }
        for path in HekateVersion.candidatePaths {
            guard isCurrentDetailFetch(generation), hekateVersion == nil else { return }
            do {
                let resolved = try await daemon.resolve(storageID: sd.id, path: path)
                guard !resolved.isDirectory else { continue }
                let item = try await daemon.stat(itemID: resolved.itemID)
                guard item.size > 0, item.size <= 2 * 1024 * 1024 else { continue }
                let stagingName = "hekate-\(UUID().uuidString)"
                let stagedURL = staging.appendingPathComponent(stagingName)
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                _ = try await daemon.download(
                    itemID: resolved.itemID, stagingName: stagingName) { _, _ in }
                guard isCurrentDetailFetch(generation),
                      let data = try? Data(contentsOf: stagedURL) else { continue }
                if let parsed = HekateVersion.scanBinary(data) {
                    hekateVersion = parsed
                    log(trf("hekate 版本：v{0}（读 SD 卡 {1} 解析）。", parsed, path))
                    return
                }
                log(trf("hekate 版本诊断：{0} 未扫到版本串。", path))
            } catch {
                log(trf("hekate 版本诊断：{0} 读取失败（{1}）。", path, error.localizedDescription))
                continue
            }
        }
    }

    /// 释放设备给安装/DBIbackend让路；守护进程保留，恢复不用再输密码。
    /// 传输中被切换确认打断时，先等传输真正收尾再发 SUSPEND——
    /// 否则 SUSPEND 排在上传请求后面，状态永远卡在「正在传输」。
    func suspendForInstall() async {
        var waited = 0
        // 取消后守护进程恢复会话约需数秒到十几秒，等足 60 秒
        while isBusyOperation, waited < 600 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        if isBusyOperation {
            log(tr("传输取消后长时间未收尾，已强制清掉传输状态。"), level: .warning)
            operationGeneration += 1 // 旧操作收尾不再碰状态
            finishTransferOperation()
        }
        guard daemon.isRunning else {
            clearDeviceDetailData()
            if phase == .connected { phase = .disconnected }
            return
        }
        switch phase {
        case .connected, .failed:
            break
        case .disconnected, .connecting, .suspended:
            return
        }
        clearDeviceDetailData()
        do {
            try await daemon.suspend()
            phase = .suspended
            log(tr("已释放 MTP 设备（给安装让路），回 MTP 模式时自动恢复。"))
        } catch {
            log(trf("暂停守护进程失败，改为退出：{0}", error.localizedDescription), level: .warning)
            await daemon.quit()
            clearDeviceDetailData()
            phase = .disconnected
        }
    }

    func resumeIfSuspended() async {
        if autoReconnectSuppressed { return }
        switch phase {
        case .suspended:
            await connect()
        case .disconnected where daemon.isRunning:
            // 守护进程还活着且设备回来了：自动恢复，不用输密码；
            // 设备不在时 connect 的前置检测会直接返回，不弹密码。
            if devicePresenceCheck() {
                await connect()
            }
        default:
            return
        }
    }

    /// 守护进程探活发现 Switch 断开：立即未连接、清列表、日志提示。
    /// 保留选中分区与路径，重连后恢复到原位置。
    func handleDeviceGone(message: String) {
        guard phase == .connected || phase == .connecting else { return }
        phase = .disconnected
        clearDeviceDetailData()
        storages = []
        items = []
        selection = []
        isListing = false
        // 传输中设备消失：只发取消，不提前清 busy——旧操作还在收尾，
        // 提前解锁会让新操作与它并发。操作自己的 defer 负责清状态。
        batchCancelRequested = true
        if isBusyOperation {
            isCancellingTransfer = transfer != nil
        } else {
            finishTransferOperation()
        }
        errorMessage = nil
        log(message.isEmpty
            ? tr("Switch 已断开 MTP 连接。")
            : message, level: .warning)
    }

    func quitDaemon() async {
        // quit 后绝不自动重连（旧操作收尾的 DEVICE_GONE 也不行），
        // 直到用户显式点连接。
        autoReconnectSuppressed = true
        batchCancelRequested = true
        deleteCancelRequested = true
        resolveConflict(.stop)
        resolveConfirm(false)
        cancelTransferPrompt = false
        clearDeviceDetailData()
        // 不提前清 busy：旧操作还在收尾，它的 defer 凭代次清状态；
        // 这里只等它一小会儿，超时凭代次强制接管。
        await daemon.quit()
        phase = .disconnected
        storages = []
        items = []
        selection = []
        if !isBusyOperation {
            finishTransferOperation()
        }
        log(tr("守护进程已退出，设备已释放。"))
    }

    /// 等当前操作收尾（切模式确认后用），超时返回 false 不挂起。
    @discardableResult
    func waitForOperationToFinish(timeout: Duration = .seconds(10)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while isBusyOperation {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func refreshStorages() async {
        guard isConnected else { return }
        if let fresh = try? await daemon.listStorages() {
            storages = fresh
        }
    }

    func refresh(manual: Bool = false) async {
        guard isConnected, !isBusyOperation else { return }
        if manual { logHandler(tr("[文件管理] 正在刷新当前目录…"), .info) }
        await refreshStorages()
        await listCurrent()
        if manual { logHandler(trf("[文件管理] 刷新完成，共 {0} 项。", items.count), .info) }
    }

    // MARK: - 导航

    private var currentLocation: Location? {
        selectedStorageID.map { Location(storageID: $0, path: path) }
    }

    private func pushHistory() {
        guard let location = currentLocation else { return }
        backStack.append(location)
        if backStack.count > 50 { backStack.removeFirst() }
        forwardStack.removeAll()
    }

    func selectStorage(_ storage: MTPDaemonStorage, recordHistory: Bool = true) async {
        guard !isBusyOperation else { return }
        if recordHistory, storage.id != selectedStorageID { pushHistory() }
        selectedStorageID = storage.id
        path = []
        selection = []
        filterText = ""
        await listCurrent()
    }

    func navigate(into item: MTPDaemonItem) async {
        guard item.isDirectory, !isBusyOperation else { return }
        pushHistory()
        path.append(Breadcrumb(name: item.name, itemID: item.id))
        selection = []
        filterText = ""
        await listCurrent()
    }

    /// index 为 nil 表示回到存储根目录。
    func navigateToBreadcrumb(index: Int?) async {
        guard !isBusyOperation else { return }
        pushHistory()
        if let index {
            path = Array(path.prefix(index + 1))
        } else {
            path = []
        }
        selection = []
        filterText = ""
        await listCurrent()
    }

    func goUp() async {
        guard canGoUp else { return }
        await navigateToBreadcrumb(index: path.count >= 2 ? path.count - 2 : nil)
    }

    func goBack() async {
        guard !isBusyOperation,
              let target = backStack.popLast(), let current = currentLocation else { return }
        forwardStack.append(current)
        await applyLocation(target)
    }

    func goForward() async {
        guard !isBusyOperation,
              let target = forwardStack.popLast(), let current = currentLocation else { return }
        backStack.append(current)
        await applyLocation(target)
    }

    private func applyLocation(_ location: Location) async {
        selectedStorageID = location.storageID
        path = location.path
        selection = []
        filterText = ""
        await restoreCurrentLocation()
    }

    /// item_id 跨会话不稳定：按路径逐层重新解析，解析不到就截断到存在的那层。
    private func restoreCurrentLocation() async {
        guard let storageID = selectedStorageID else { return }
        var resolved: [Breadcrumb] = []
        var cumulative: [String] = []
        for crumb in path {
            cumulative.append(crumb.name)
            do {
                let result = try await daemon.resolve(
                    storageID: storageID, path: cumulative.joined(separator: "/"))
                resolved.append(Breadcrumb(name: crumb.name, itemID: result.itemID))
            } catch {
                log(trf("原路径 {0} 已不存在，停在上一层。", cumulative.joined(separator: "/")),
                    level: .warning)
                break
            }
        }
        path = resolved
        await listCurrent()
    }

    func listCurrent() async {
        guard let storage = currentStorage, isConnected else { return }
        let token = UUID()
        listingToken = token
        isListing = true
        listingCount = 0
        items = []
        selection = []
        errorMessage = nil
        let parentID = currentParentID
        do {
            let result = try await daemon.list(
                storageID: storage.id, parentID: parentID
            ) { [weak self] item in
                Task { @MainActor in
                    guard let self, self.listingToken == token else { return }
                    self.items.append(item)
                    self.listingCount = self.items.count
                }
            }
            // 等流式追加的任务落完，再以守护进程计数为准校准
            try? await Task.sleep(for: .milliseconds(30))
            if listingToken == token {
                listingCount = result.count
                if result.skipped > 0 {
                    log(trf("列目录跳过了 {0} 条无法读取的条目。", result.skipped), level: .warning)
                }
            }
        } catch {
            if listingToken == token {
                let message = (error as? MTPDaemonError)?.message ?? error.localizedDescription
                errorMessage = message
                log(trf("列目录失败：{0}", message), level: .error)
                if (error as? MTPDaemonError)?.isDeviceGone == true {
                    clearDeviceDetailData()
                    phase = .failed(message)
                }
            }
        }
        if listingToken == token { isListing = false }
    }

    func toggleSelection(_ item: MTPDaemonItem, extend: Bool) {
        if extend {
            if selection.contains(item.id) {
                selection.remove(item.id)
            } else {
                selection.insert(item.id)
            }
        } else {
            selection = [item.id]
        }
    }

    /// 点勾选框：多选切换，不清掉已勾的其他项。
    func toggleCheckboxSelection(_ item: MTPDaemonItem) {
        toggleSelection(item, extend: true)
    }

    /// 表头全选：SD 卡根目录默认不勾保留文件夹，手动可勾；
    /// 已全选时取消全选（可见项全清，含手动勾的保留文件夹）。
    func toggleSelectAllVisible() {
        let selectable = selectableVisibleItems
        guard !selectable.isEmpty else { return }
        let targets = selectAllVisibleItems
        if visibleSelectionState == .all || targets.isEmpty {
            selection.subtract(selectable.map(\.id))
        } else {
            selection.formUnion(targets.map(\.id))
        }
    }

    func setSort(_ field: SortField) {
        if sortField == field {
            sortAscending.toggle()
        } else {
            sortField = field
            sortAscending = true
        }
    }

    // MARK: - 弹窗决议

    func resolveConflict(_ decision: ConflictDecision) {
        if conflictPrompt?.applyToAll == true, decision != .stop {
            applyToAllDecision = decision
        }
        conflictPrompt = nil
        // 先摘下 continuation 再 resume：resume 唤醒的操作可能
        // 立刻再问下一个冲突，不能把新 continuation 误清掉。
        let continuation = conflictContinuation
        conflictContinuation = nil
        continuation?.resume(returning: decision)
    }

    func resolveConfirm(_ confirmed: Bool) {
        confirmPrompt = nil
        let continuation = confirmContinuation
        confirmContinuation = nil
        continuation?.resume(returning: confirmed)
    }

    private func askConfirm(title: String, message: String,
                            confirmTitle: String, isDestructive: Bool) async -> Bool {
        // continuation 防覆盖：已有弹窗未决时新请求直接按取消，
        // 绝不覆盖旧 continuation 让旧操作永远挂起。
        guard confirmContinuation == nil, confirmPrompt == nil else { return false }
        confirmPrompt = ConfirmPrompt(title: title, message: message,
                                      confirmTitle: confirmTitle,
                                      isDestructive: isDestructive)
        return await withCheckedContinuation { continuation in
            confirmContinuation = continuation
        }
    }

    private func askConflict(fileName: String, existingSize: UInt64,
                             newSize: UInt64) async -> ConflictDecision {
        if let preset = applyToAllDecision { return preset }
        guard conflictContinuation == nil, conflictPrompt == nil else { return .stop }
        conflictPrompt = ConflictPrompt(fileName: fileName,
                                        existingSize: existingSize,
                                        newSize: newSize)
        return await withCheckedContinuation { continuation in
            conflictContinuation = continuation
        }
    }

    /// 点底部「取消」：先弹窗确认，不直接断。
    func requestCancelTransfer() {
        guard transfer != nil, !isCancellingTransfer else { return }
        cancelTransferPrompt = true
    }

    func dismissCancelTransferPrompt() {
        cancelTransferPrompt = false
    }

    /// 确认取消：发 CANCEL 给守护进程，状态在传输收尾时统一复位；
    /// 守护进程在进程内恢复 MTP 会话后回 CANCELLED，保持连接，
    /// 恢复失败则自动重连（不用再输管理员密码）。
    func confirmCancelTransfer() {
        cancelTransferPrompt = false
        guard transfer != nil, !isCancellingTransfer else { return }
        isCancellingTransfer = true
        log(tr("正在取消传输…"), level: .warning)
        cancelCurrentOperation()
    }

    func cancelCurrentOperation() {
        batchCancelRequested = true
        deleteCancelRequested = true
        daemon.cancelCurrent()
        if conflictPrompt != nil { resolveConflict(.stop) }
        if confirmPrompt != nil { resolveConfirm(false) }
        // 删除确认/失败弹窗占着 busy：取消时关掉并释放占位，
        // 否则切模式要等满超时。删除进行中则等它收尾释放。
        if let phase = deletePrompt?.phase, phase != .deleting {
            deletePrompt = nil
            releaseDeletePlaceholder()
        }
        if namePrompt?.isWorking != true {
            namePrompt = nil
        }
    }

    /// 同步占位 busy 并返回操作代次。确认弹窗阶段也算 busy，
    /// 弹窗期间不许第二个操作进来覆盖 continuation。
    @discardableResult
    private func beginBusyOperation() -> Int {
        operationGeneration += 1
        isBusyOperation = true
        return operationGeneration
    }

    /// 传输状态统一复位：取消/失败/完成三条路都走这里，
    /// 左上角徽标与底部进度随 transfer=nil 一起清掉。
    /// 带代次时只有当前操作能清，旧操作迟到收尾不碰新操作。
    func finishTransferOperation(generation: Int? = nil) {
        if let generation, generation != operationGeneration { return }
        operationGeneration += 1
        transfer = nil
        isBusyOperation = false
        isCancellingTransfer = false
        cancelTransferPrompt = false
        transferStartedAt = nil
        batchTotalBytes = 0
        batchCompletedBytes = 0
    }

    // MARK: - 上传

    private struct UploadJob {
        let source: URL
        /// 相对目标目录的子目录段（空表示直接传到目标目录）。
        let relativeDirectories: [String]
        let name: String
        let size: UInt64
        let isDirectory: Bool
    }

    private func expandUploadJobs(urls: [URL]) -> [UploadJob] {
        var jobs: [UploadJob] = []
        let fileManager = FileManager.default
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                log(trf("跳过不存在的文件：{0}", url.lastPathComponent), level: .warning)
                continue
            }
            if !isDirectory.boolValue {
                let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                jobs.append(UploadJob(source: url, relativeDirectories: [],
                                      name: url.lastPathComponent, size: size,
                                      isDirectory: false))
                continue
            }
            jobs.append(UploadJob(source: url, relativeDirectories: [],
                                  name: url.lastPathComponent, size: 0,
                                  isDirectory: true))
            let rootPath = url.path
            if let enumerator = fileManager.enumerator(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]) {
                for case let child as URL in enumerator {
                    let relative = String(child.path.dropFirst(rootPath.count + 1))
                    let components = relative.split(separator: "/").map(String.init)
                    guard let last = components.last else { continue }
                    let values = try? child.resourceValues(
                        forKeys: [.isDirectoryKey, .fileSizeKey])
                    let childIsDirectory = values?.isDirectory ?? false
                    jobs.append(UploadJob(
                        source: child,
                        relativeDirectories: [url.lastPathComponent] + Array(components.dropLast()),
                        name: last,
                        size: UInt64(values?.fileSize ?? 0),
                        isDirectory: childIsDirectory))
                }
            }
        }
        // 目录先于其内容，浅层先于深层
        return jobs.sorted {
            let depthL = $0.relativeDirectories.count + ($0.isDirectory ? 0 : 1)
            let depthR = $1.relativeDirectories.count + ($1.isDirectory ? 0 : 1)
            if depthL != depthR { return depthL < depthR }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.source.path < $1.source.path // 严格弱序兜底
        }
    }

    /// 上传文件/文件夹到当前目录（或指定文件夹行）。同名冲突逐个弹窗确认。
    func upload(urls: [URL], toFolder folder: MTPDaemonItem? = nil) async {
        log(trf("收到上传请求：{0} 项（{1}）。", urls.count, urls.map(\.lastPathComponent).joined(separator: "、")))
        guard !urls.isEmpty else {
            errorMessage = tr("没有收到要上传的文件，请重试。")
            log(tr("上传中止：文件列表为空。"), level: .error)
            return
        }
        guard let storage = currentStorage, isConnected else {
            errorMessage = tr("未连接 Switch，无法上传。")
            log(tr("上传中止：未连接或无当前分区。"), level: .error)
            return
        }
        guard !isBusyOperation else {
            errorMessage = tr("已有操作在进行，等它结束再试。")
            log(tr("上传中止：已有操作未结束。"), level: .warning)
            return
        }
        // 同步占位：确认弹窗阶段也算 busy，防第二个操作进来
        // 覆盖确认 continuation 或与本批并发。
        let generation = beginBusyOperation()
        defer { finishTransferOperation(generation: generation) }
        batchCancelRequested = false
        applyToAllDecision = nil
        let targetPathNames = currentPathNames + (folder.map { [$0.name] } ?? [])
        guard storage.canUpload(path: targetPathNames) else {
            errorMessage = storage.restrictionHint(path: targetPathNames)
                ?? tr("当前分区不允许上传。")
            return
        }
        var jobs = expandUploadJobs(urls: urls)
        guard !jobs.isEmpty else {
            errorMessage = tr("所选文件展开后为空（可能不存在或读不到），未上传。")
            log(tr("上传中止：展开后无文件。"), level: .error)
            return
        }
        log(trf("准备上传 {0} 项到 {1}。", jobs.count, storage.displayTitle))

        if storage.isInstallEntrance {
            let packages = jobs.filter { !$0.isDirectory && MTPInstallPackage.isPackage(fileName: $0.name) }
            let rejected = jobs.count - packages.count
            if rejected > 0 {
                log(trf("安装入口只接受游戏包，已跳过 {0} 个非包文件/文件夹。", rejected),
                    level: .warning)
            }
            jobs = packages
            guard !jobs.isEmpty else {
                errorMessage = tr("安装入口只接受 .nsp / .nsz / .xci / .xcz 游戏包，普通文件请传到 1 · SD 卡。")
                return
            }
            if storage.kind == .nandInstall {
                let confirmed = await askConfirm(
                    title: tr("安装到机身内存？"),
                    message: trf("将把 {0} 个游戏包安装到机身内存。虚拟系统下装机身内存更慢、更不稳，一般建议装到 SD 卡。", jobs.count),
                    confirmTitle: tr("安装到机身内存"), isDestructive: false)
                guard confirmed else { return }
            }
        }
        if storage.kind == .saves {
            let confirmed = await askConfirm(
                title: tr("恢复存档？"),
                message: tr("上传到存档区即恢复存档，同名文件会被覆盖且无回收站。建议先把现有存档下载备份。确定继续？"),
                confirmTitle: tr("继续恢复"), isDestructive: true)
            guard confirmed else { return }
        }

        errorMessage = nil
        // 整批口径：总字节/起始时间整批一份，速度不按单文件重置
        batchTotalBytes = jobs.reduce(0) { $0 + $1.size }
        batchCompletedBytes = 0
        transferStartedAt = Date()

        let targetParentID = folder?.id ?? currentParentID
        // 每个父目录的现有条目缓存（小写名 -> 条目），冲突判断用
        var listings: [UInt32: [String: MTPDaemonItem]] = [:]
        func loadListing(parentID: UInt32) async -> [String: MTPDaemonItem] {
            if let cached = listings[parentID] { return cached }
            let collected: [MTPDaemonItem]
            if folder == nil, parentID == currentParentID {
                collected = items
            } else {
                let collector = DaemonItemCollector()
                _ = try? await daemon.list(storageID: storage.id, parentID: parentID) { item in
                    collector.append(item)
                }
                collected = collector.items
            }
            let map = Dictionary(collected.map { ($0.name.lowercased(), $0) },
                                 uniquingKeysWith: { first, _ in first })
            listings[parentID] = map
            return map
        }
        // 子目录路径 -> item_id
        var directoryIDs: [String: UInt32] = ["": targetParentID]
        func ensureDirectory(relativeDirectories: [String]) async throws -> UInt32 {
            var parentID = targetParentID
            var walked: [String] = []
            for component in relativeDirectories {
                walked.append(component)
                let key = walked.joined(separator: "/")
                if let known = directoryIDs[key] {
                    parentID = known
                    continue
                }
                let result = try await daemon.mkdir(
                    storageID: storage.id, parentID: parentID, name: component)
                directoryIDs[key] = result.itemID
                parentID = result.itemID
                if result.existed {
                    _ = await loadListing(parentID: parentID)
                } else {
                    listings[parentID] = [:]
                }
            }
            return parentID
        }

        var succeeded = 0
        var skipped = 0
        var failed = 0
        var batchCancelled = false
        var reconnectAfterCancel = false
        for job in jobs {
            if batchCancelRequested { batchCancelled = true; break }
            var uploadStarted = false
            do {
                if job.isDirectory {
                    _ = try await ensureDirectory(
                        relativeDirectories: job.relativeDirectories + [job.name])
                    continue
                }
                let parentID = try await ensureDirectory(
                    relativeDirectories: job.relativeDirectories)
                var listing = await loadListing(parentID: parentID)
                var remoteName = job.name
                var overwrite = MTPOverwriteMode.fail
                if let existing = listing[job.name.lowercased()] {
                    if existing.isDirectory {
                        log(trf("跳过 {0}：设备上有同名文件夹。", job.name), level: .warning)
                        skipped += 1
                        continue
                    }
                    let decision = await askConflict(
                        fileName: job.name, existingSize: existing.size,
                        newSize: job.size)
                    switch decision {
                    case .stop:
                        batchCancelRequested = true
                        continue
                    case .skip:
                        skipped += 1
                        batchCompletedBytes += job.size
                        continue
                    case .replace:
                        overwrite = .replace
                    case .keepBoth:
                        remoteName = Self.uniqueName(
                            job.name, existing: Set(listing.values.map(\.name)))
                    }
                }
                if let invalid = MTPFileNameValidator.validate(remoteName) {
                    log(trf("跳过 {0}：{1}", job.name, invalid), level: .warning)
                    skipped += 1
                    continue
                }
                guard let staging = daemon.stagingDirectory else {
                    throw MTPDaemonError(code: "IO_ERROR", message: tr("暂存目录不可用。"))
                }
                let stagingName = "upload-\(UUID().uuidString)"
                let stagedURL = staging.appendingPathComponent(stagingName)
                transfer = TransferState(title: trf("正在准备 {0}…", remoteName),
                                         sent: batchCompletedBytes,
                                         total: batchTotalBytes,
                                         startedAt: transferStartedAt ?? Date())
                try await Task.detached {
                    try FileManager.default.copyItem(at: job.source, to: stagedURL)
                }.value
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                // 暂存拷贝期间用户可能已取消：拷贝完先查取消再上传，
                // 绝不把已取消的文件又传上去。
                if batchCancelRequested {
                    throw MTPDaemonError(code: "CANCELLED", message: tr("上传已取消。"))
                }
                transfer = TransferState(title: trf("上传 {0}", remoteName),
                                         sent: batchCompletedBytes,
                                         total: batchTotalBytes,
                                         startedAt: transferStartedAt ?? Date())
                uploadStarted = true
                let result = try await daemon.upload(
                    storageID: storage.id, parentID: parentID, name: remoteName,
                    stagingName: stagingName, size: job.size, overwrite: overwrite
                ) { [weak self] sent, total in
                    Task { @MainActor in self?.updateTransfer(sent: sent, total: total) }
                }
                batchCompletedBytes += job.size
                if result.skipped {
                    skipped += 1
                } else {
                    succeeded += 1
                    listing[remoteName.lowercased()] = MTPDaemonItem(
                        id: result.itemID, parentID: parentID, storageID: storage.id,
                        isDirectory: false, size: job.size, modificationDate: 0,
                        fileType: 0, name: remoteName)
                    listings[parentID] = listing
                    log(trf("已上传 {0}{1}。", remoteName, result.replaced ? tr("（覆盖）") : ""))
                }
            } catch {
                let daemonError = error as? MTPDaemonError
                if daemonError?.isCancelled == true || batchCancelRequested {
                    // 用户取消：守护进程正常会在进程内恢复连接并回
                    // CANCELLED，保持已连接；只有恢复失败才回
                    // DEVICE_GONE，此时守护进程仍在，下方自动重连
                    // （不用再输管理员密码）。
                    // 守护进程的取消详情（半成品清理结果、原文件已删、
                    // 安装入口可能已开始安装）必须原样记日志，不丢弃。
                    batchCancelled = true
                    var detail = daemonError?.message ?? tr("上传已取消。")
                    if storage.isInstallEntrance, uploadStarted,
                       !detail.contains(tr("可能已开始安装")) {
                        detail += tr("安装入口已接收的游戏包可能已开始安装，请以 Switch 显示为准。")
                    }
                    log(detail, level: .warning)
                    if daemonError?.isDeviceGone == true {
                        phase = .disconnected
                        clearDeviceDetailData()
                        storages = []
                        items = []
                        reconnectAfterCancel = daemon.isRunning
                            && !autoReconnectSuppressed
                            && generation == operationGeneration
                    }
                    break
                }
                failed += 1
                let message = daemonError?.message ?? error.localizedDescription
                errorMessage = message
                log(trf("上传 {0} 失败：{1}", job.name, message), level: .error)
                if daemonError?.isSessionFailure == true {
                    // 会话级失败：停批，其余文件不再逐个试错。
                    log(tr("会话已不可用，已停止本批其余文件。"), level: .error)
                    clearDeviceDetailData()
                    phase = .failed(message)
                    break
                }
            }
        }
        if batchCancelRequested { batchCancelled = true }
        if batchCancelled {
            log(trf("已取消：已完成 {0} 个（已保留），其余未传。", succeeded),
                level: .warning)
        } else if succeeded > 0 || skipped > 0 || failed > 0 {
            log(trf("上传完成：成功 {0}，跳过 {1}，失败 {2}。", succeeded, skipped, failed),
                level: failed > 0 ? .warning : .info)
        }
        // 先清传输状态再刷新列表：刷新慢/卡住也不能让界面停在「正在传输」
        finishTransferOperation(generation: generation)
        if reconnectAfterCancel, !autoReconnectSuppressed {
            // 取消后会话恢复失败但守护进程还在：自动重连恢复浏览，
            // 不用再输管理员密码；设备不在时 connect 前置检测会
            // 直接停在未连接，也不弹密码。
            log(tr("正在自动重新连接…"), level: .warning)
            await connect()
            return
        }
        if folder == nil, isConnected {
            await listCurrent()
        }
        await refreshStorages()
    }

    private func updateTransfer(sent: UInt64, total: UInt64) {
        guard var current = transfer else { return }
        // 回调是单文件口径，显示换算成整批：已完成 + 当前文件已传，
        // 速度用整批起始时间算，换文件不重置。
        let batchSent = batchCompletedBytes + sent
        current.noteSent(batchSent)
        if batchTotalBytes > 0 {
            current.total = max(batchTotalBytes, batchSent)
        } else if total > 0 {
            current.total = batchCompletedBytes + total
        }
        if let started = transferStartedAt {
            current.startedAt = started
            let elapsed = Date().timeIntervalSince(started)
            if elapsed > 0.2 {
                current.bytesPerSecond = Double(batchSent) / elapsed
            }
        }
        transfer = current
    }

    // MARK: - 下载

    func download(items downloadItems: [MTPDaemonItem], to destination: URL) async {
        guard let storage = currentStorage, isConnected, !isBusyOperation else { return }
        guard storage.canDownload else {
            errorMessage = tr("安装入口不能下载。")
            return
        }
        let generation = beginBusyOperation()
        defer { finishTransferOperation(generation: generation) }
        batchCancelRequested = false
        errorMessage = nil
        batchTotalBytes = downloadItems.reduce(0) { $0 + $1.size }
        batchCompletedBytes = 0
        transferStartedAt = Date()
        var succeeded = 0
        var failed = 0
        var batchCancelled = false
        var reconnectAfterCancel = false
        for item in downloadItems {
            if batchCancelRequested { batchCancelled = true; break }
            do {
                succeeded += try await downloadItem(item, into: destination)
            } catch {
                let daemonError = error as? MTPDaemonError
                if daemonError?.isCancelled == true || batchCancelRequested {
                    // 守护进程取消详情原样记日志，不丢弃。
                    batchCancelled = true
                    log(daemonError?.message ?? tr("下载已取消。"), level: .warning)
                    if daemonError?.isDeviceGone == true {
                        phase = .disconnected
                        clearDeviceDetailData()
                        storages = []
                        items = []
                        reconnectAfterCancel = daemon.isRunning
                            && !autoReconnectSuppressed
                            && generation == operationGeneration
                    }
                    break
                }
                failed += 1
                let message = daemonError?.message ?? error.localizedDescription
                errorMessage = message
                log(trf("下载 {0} 失败：{1}", item.name, message), level: .error)
                if daemonError?.isSessionFailure == true {
                    log(tr("会话已不可用，已停止本批其余文件。"), level: .error)
                    clearDeviceDetailData()
                    phase = .failed(message)
                    break
                }
            }
        }
        finishTransferOperation(generation: generation)
        if batchCancelRequested { batchCancelled = true }
        if batchCancelled {
            log(trf("已取消：已完成 {0} 个（已保留），其余未传。", succeeded),
                level: .warning)
        } else {
            log(trf("下载完成：成功 {0} 个文件{1}，已保存到 {2}。", succeeded, failed > 0 ? trf("，失败 {0}", failed) : "", destination.path),
                level: failed > 0 ? .warning : .info)
        }
        if reconnectAfterCancel, !autoReconnectSuppressed {
            log(tr("正在自动重新连接…"), level: .warning)
            await connect()
        }
    }

    private func downloadItem(_ item: MTPDaemonItem, into directory: URL) async throws -> Int {
        if item.isDirectory {
            let localDirectory = directory.appendingPathComponent(item.name)
            try FileManager.default.createDirectory(
                at: localDirectory, withIntermediateDirectories: true)
            let collector = DaemonItemCollector()
            _ = try await daemon.list(storageID: item.storageID, parentID: item.id) { child in
                collector.append(child)
            }
            var count = 0
            let children = collector.items
            for child in children {
                if batchCancelRequested { break }
                count += try await downloadItem(child, into: localDirectory)
            }
            return count
        }
        guard let staging = daemon.stagingDirectory else {
            throw MTPDaemonError(code: "IO_ERROR", message: tr("暂存目录不可用。"))
        }
        let stagingName = "download-\(UUID().uuidString)"
        let stagedURL = staging.appendingPathComponent(stagingName)
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        if batchTotalBytes < batchCompletedBytes + item.size {
            batchTotalBytes = batchCompletedBytes + item.size
        }
        transfer = TransferState(title: trf("下载 {0}", item.name),
                                 sent: batchCompletedBytes,
                                 total: batchTotalBytes,
                                 startedAt: transferStartedAt ?? Date())
        _ = try await daemon.download(itemID: item.id, stagingName: stagingName) {
            [weak self] sent, total in
            Task { @MainActor in self?.updateTransfer(sent: sent, total: total) }
        }
        if batchCancelRequested {
            throw MTPDaemonError(code: "CANCELLED", message: tr("下载已取消。"))
        }
        let existingNames = Set((try? FileManager.default.contentsOfDirectory(
            atPath: directory.path)) ?? [])
        let finalName = Self.uniqueName(item.name, existing: existingNames)
        let finalURL = directory.appendingPathComponent(finalName)
        do {
            try FileManager.default.moveItem(at: stagedURL, to: finalURL)
        } catch {
            try FileManager.default.copyItem(at: stagedURL, to: finalURL)
        }
        batchCompletedBytes += item.size
        log(trf("已下载 {0}。", finalName))
        return 1
    }

    // MARK: - 删除

    func requestDelete(items deleteItems: [MTPDaemonItem]) async {
        guard let storage = currentStorage, isConnected, !isBusyOperation else { return }
        guard storage.canDelete(path: currentPathNames) else {
            errorMessage = storage.restrictionHint(path: currentPathNames)
                ?? tr("当前分区不允许删除。")
            return
        }
        // 删除占位：扫描+确认+删除全程占 busy，期间不许其他操作进来；
        // 占位在确认删除完成或取消弹窗时才释放。
        let generation = beginBusyOperation()
        deleteOperationGeneration = generation
        deleteCancelRequested = false
        var prompt = DeletePrompt(items: deleteItems)
        deletePrompt = prompt
        do {
            for item in deleteItems {
                if deleteCancelRequested { return }
                let scanned = try await scanForDelete(item)
                prompt.fileCount += scanned.files
                prompt.folderCount += scanned.folders
                prompt.totalBytes += scanned.bytes
            }
            guard deletePrompt != nil, !deleteCancelRequested else { return }
            prompt.phase = .confirm
            deletePrompt = prompt
        } catch {
            guard deletePrompt != nil, !deleteCancelRequested else { return }
            prompt.phase = .failed(
                (error as? MTPDaemonError)?.message ?? error.localizedDescription)
            deletePrompt = prompt
        }
    }

    private func releaseDeletePlaceholder() {
        guard let generation = deleteOperationGeneration else { return }
        deleteOperationGeneration = nil
        finishTransferOperation(generation: generation)
    }

    private func scanForDelete(_ item: MTPDaemonItem) async throws
        -> (files: Int, folders: Int, bytes: UInt64) {
        if !item.isDirectory {
            return (1, 0, item.size)
        }
        let collector = DaemonItemCollector()
        _ = try await daemon.list(storageID: item.storageID, parentID: item.id) { child in
            collector.append(child)
        }
        let children = collector.items
        var result = (files: 0, folders: 1, bytes: UInt64(0))
        for child in children {
            if deleteCancelRequested {
                throw MTPDaemonError(code: "CANCELLED", message: tr("已取消。"))
            }
            let scanned = try await scanForDelete(child)
            result.files += scanned.files
            result.folders += scanned.folders
            result.bytes += scanned.bytes
        }
        return result
    }

    func confirmDelete() async {
        guard var prompt = deletePrompt, prompt.phase == .confirm else { return }
        prompt.phase = .deleting
        deletePrompt = prompt
        deleteCancelRequested = false
        do {
            var deleted = 0
            for item in prompt.items {
                // 取消停整批：不再删后面的条目
                if deleteCancelRequested { break }
                let baseCount = deleted
                deleted += try await daemon.delete(itemID: item.id, recursive: true) {
                    [weak self] count in
                    Task { @MainActor in
                        self?.deletePrompt?.deletedCount = baseCount + count
                    }
                }
                log(trf("已删除 {0}。", item.name))
            }
            deletePrompt = nil
            if deleteCancelRequested {
                log(trf("删除已取消，共删除 {0} 项。", deleted), level: .warning)
            } else {
                log(trf("删除完成，共 {0} 项。", deleted))
            }
            releaseDeletePlaceholder()
            await listCurrent()
            await refreshStorages()
        } catch {
            if deleteCancelRequested
                || (error as? MTPDaemonError)?.isCancelled == true {
                deletePrompt = nil
                log(tr("删除已取消。"), level: .warning)
                releaseDeletePlaceholder()
                await listCurrent()
                return
            }
            // 反馈留在弹窗内，不关弹窗；占位等用户关闭弹窗才释放
            prompt.phase = .failed(
                (error as? MTPDaemonError)?.message ?? error.localizedDescription)
            deletePrompt = prompt
            if case .failed(let message) = prompt.phase {
                log(trf("删除失败：{0}", message), level: .error)
            }
            await listCurrent()
        }
    }

    func cancelDeletePrompt() {
        switch deletePrompt?.phase {
        case .deleting, .scanning:
            // 扫描/删除中取消：发取消并停整批，收尾后释放占位
            deleteCancelRequested = true
            daemon.cancelCurrent()
            if deletePrompt?.phase == .scanning {
                deletePrompt = nil
                releaseDeletePlaceholder()
            }
        case .confirm, .failed(_), nil:
            deletePrompt = nil
            releaseDeletePlaceholder()
        }
    }

    // MARK: - 新建文件夹 / 重命名

    func beginCreateFolder() {
        guard !isBusyOperation, namePrompt == nil else { return }
        namePrompt = NamePrompt(kind: .createFolder, text: "")
    }

    func beginRename(_ item: MTPDaemonItem) {
        guard !isBusyOperation, namePrompt == nil else { return }
        namePrompt = NamePrompt(kind: .rename(item), text: item.name)
    }

    func cancelNamePrompt() {
        if namePrompt?.isWorking != true {
            namePrompt = nil
        }
    }

    func submitNamePrompt() async {
        guard var prompt = namePrompt, let storage = currentStorage else { return }
        let name = prompt.text.trimmingCharacters(in: .whitespaces)
        if let invalid = MTPFileNameValidator.validate(name) {
            prompt.error = invalid
            namePrompt = prompt
            return
        }
        guard !isBusyOperation else { return }
        let generation = beginBusyOperation()
        defer { finishTransferOperation(generation: generation) }
        prompt.isWorking = true
        prompt.error = nil
        namePrompt = prompt
        do {
            switch prompt.kind {
            case .createFolder:
                let result = try await daemon.mkdir(
                    storageID: storage.id, parentID: currentParentID, name: name)
                log(result.existed ? trf("文件夹 {0} 已存在。", name) : trf("已新建文件夹 {0}。", name))
            case .rename(let item):
                try await daemon.rename(itemID: item.id, newName: name)
                log(trf("已将 {0} 重命名为 {1}。", item.name, name))
            }
            namePrompt = nil
            await listCurrent()
        } catch {
            // 失败原因显示在弹窗内
            prompt.isWorking = false
            prompt.error = (error as? MTPDaemonError)?.message ?? error.localizedDescription
            namePrompt = prompt
        }
    }

    // MARK: - 工具

    /// 同名时生成「名称 2.扩展名」「名称 3.扩展名」…
    static func uniqueName(_ name: String, existing: Set<String>) -> String {
        let lowered = Set(existing.map { $0.lowercased() })
        guard lowered.contains(name.lowercased()) else { return name }
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let base = ext.isEmpty ? name : nsName.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty
                ? "\(base) \(counter)"
                : "\(base) \(counter).\(ext)"
            if !lowered.contains(candidate.lowercased()) { return candidate }
            counter += 1
        }
    }
}
