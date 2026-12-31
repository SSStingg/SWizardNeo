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

private final class DirectoryEnumerationFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: (any Error)?

    func record(_ error: any Error) {
        lock.withLock { storedError = error }
    }

    var error: (any Error)? {
        lock.withLock { storedError }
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

    /// 上传提示通道（与 errorMessage 分开）：提示不是
    /// 错误，不许借红色错误横幅显示。info=部分成功
    /// 的汇总（已加入 N 个、忽略 M 个），warning=文件
    /// 被拒/放错位置的指路、分区限制等需用户改动作
    /// 的提示；真失败（未连接、传输失败）仍走
    /// errorMessage 红色横幅。
    enum UploadNoticeLevel: Equatable {
        case info
        case warning
    }

    struct UploadNotice: Equatable {
        let message: String
        let level: UploadNoticeLevel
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

        init(title: String, sent: UInt64 = 0, total: UInt64 = 0,
             bytesPerSecond: Double = 0, startedAt: Date = Date(),
             instantBytesPerSecond: Double = 0,
             sampleAt: Date = Date()) {
            self.title = title
            self.sent = sent
            self.total = total
            self.bytesPerSecond = bytesPerSecond
            self.startedAt = startedAt
            self.instantBytesPerSecond = instantBytesPerSecond
            // 每文件新建 TransferState 时 sent 已是整批已完成字节：
            // 采样基线必须从 sent 起算，否则首个采样把整批已完成量
            // 除以零点几秒，瞬时速度尖峰爆表。采样时刻用现在，
            // 不用整批 startedAt（那会把首个采样稀释到近乎为零）。
            self.lastSampleSent = sent
            self.lastSampleAt = sampleAt
        }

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

    /// 上传队列条目：一次拖多个文件逐个排队传，界面逐项显示状态。
    struct UploadQueueItem: Identifiable, Equatable {
        enum Status: Equatable {
            case waiting, transferring, done, failed, skipped, cancelled
        }
        let id: UUID
        let name: String
        let size: UInt64
        var status: Status = .waiting
    }

    /// 队列结束汇总弹窗：成功/失败/跳过数量 + 失败文件名逐个列出。
    struct UploadSummary: Equatable {
        let succeeded: Int
        let failed: Int
        let skipped: Int
        let cancelled: Int
        let failedNames: [String]
        /// 本轮有安装入口包失败：汇总弹窗提示完整高内存模式（Title Mode）。
        var showTitleModeHint = false
    }

    /// 待传批次：拖放当刻锁定目标分区/目录，排队期间用户
    /// 导航到别处也不串目录。
    private struct PendingUpload {
        let urls: [URL]
        let folder: MTPDaemonItem?
        let storage: MTPDaemonStorage
        /// 排队当刻的设备序列号（未报告为空）：断开重连后复验，
        /// 换了设备绝不把排队批传到新设备上。
        let deviceSerial: String
        /// 排队当刻的连接代次：与当前代次不同说明中间断开/暂停过，
        /// 属跨会话恢复，身份复验走严格口径（见 validatedStorage）。
        let connectionGeneration: Int
        /// 同守护进程 suspend/resume 可信标记：排队批在已连接
        /// 状态下被 suspend 打断保留、且恢复走同一守护进程
        /// resume 时，身份字段双空（序列号/卷标/容量均未报
        /// 告）不再必作废。设备消失/新连接一律撤销此标记，
        /// 跨会话严格复验不变（见 validatedStorage）。
        var trustedAcrossSuspend = false
        let pathNames: [String]
        let parentID: UInt32
        let queueIDs: [UUID]
        /// 入队时智能识别的提示（忽略了什么/该放哪），
        /// 执行时显示到横幅，排队批也不丢。
        var dropNotice: UploadNotice? = nil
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
    /// 上传提示（info/warning 分通道，不显红色，见 UploadNoticeLevel）。
    var uploadNotice: UploadNotice?
    private(set) var transfer: TransferState?
    /// 上传队列（当前批 + 排队批），传完保留结果供查看，
    /// 下一批新上传开始时清掉旧结果。
    private(set) var uploadQueue: [UploadQueueItem] = []
    private var pendingUploads: [PendingUpload] = []
    private var installEntranceUploadFailed = false
    private var uploadQueueToken: UUID?
    private var isProcessingUploadQueue: Bool { uploadQueueToken != nil }
    /// 队列恢复调度已挂起（防 busy 释放/connect 多处重复调度）。
    private var isUploadQueueResumeScheduled = false
    /// suspend 打断队列：当前批取消、根目录排队批保留，
    /// 恢复连接后复验续传（见 suspendForInstall）。
    private var uploadQueueInterruptRequested = false
    /// suspend 进行中计数：期间不许调度/启动队列处理，
    /// 否则队列会与 SUSPEND 并发抢设备。
    private var suspendInProgressCount = 0
    var isUploadQueueActive: Bool { isProcessingUploadQueue }
    var isBusyOperation = false // 内部可写，便于拦截逻辑测试
    var namePrompt: NamePrompt?
    var deletePrompt: DeletePrompt?
    var conflictPrompt: ConflictPrompt?
    var confirmPrompt: ConfirmPrompt?
    /// 队列全部传完后的汇总弹窗（单文件成功不弹）。
    var uploadSummaryPrompt: UploadSummary?
    /// 传输取消确认弹窗（点底部「取消」先确认，确认才断开）。
    var cancelTransferPrompt = false
    /// 已确认取消、等守护进程收尾中（按钮显示「正在取消…」防重复点）。
    private(set) var isCancellingTransfer = false

    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private var conflictContinuation: CheckedContinuation<ConflictDecision, Never>?
    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var applyToAllDecision: ConflictDecision?
    final class CancelFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }
    private var batchCancelRequested = false
    private(set) var activeExpandCancel: CancelFlagBox?
    var isExpandingUpload: Bool { activeExpandCancel != nil }
    private var activeDownloadMoveCancel: CancelFlagBox?
    func installExpandCancelForTesting(_ box: CancelFlagBox?) {
        activeExpandCancel = box
    }
    private var transferStartedAt: Date?
    private var listingToken = UUID()
    /// 操作代次：旧操作收尾不许清新操作的 busy/传输状态。
    private var operationGeneration = 0
    /// 连接代次：quit/设备消失/暂停后，在途 connect 的迟到结果
    /// 作废，绝不把已断开的状态「复活」成已连接。
    private var connectGeneration = 0
    /// 会话纪元：守护进程在同一连接内重开 MTP 会话时递增。
    /// 旧纪元里锁定的 parentID/item_id 全部失效，上传批凭它
    /// 识别自己已跨会话，收尾不许再拿旧 ID 刷新列表。
    private(set) var sessionEpoch = 0
    /// 当前 busy 操作开始时的会话纪元：重开后旧操作凭它
    /// 识别自己已跨会话，后续 job/删除一律停下。
    private var operationSessionEpoch = 0
    /// 设备详情异步抓取任务与代次：断开/重连后迟到结果作废。
    private var deviceDetailTasks: [Task<Void, Never>] = []
    private var deviceDetailGeneration = 0
    /// quit 后禁止自动重连，直到用户显式 connect。
    private var autoReconnectSuppressed = false
    /// 最近一次成功进入连接流程走的是同守护进程 resume
    /// （true）还是全新 start（false）：suspend 保留批的
    /// 双空身份豁免只认前者，新守护进程严格复验。
    private var lastConnectUsedDaemonResume = false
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
        daemon.onSessionReopened = { [weak self] in
            Task { @MainActor in self?.handleSessionReopened() }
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
    /// （升级保留文件夹）；全选后仍可手动勾保留文件夹。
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
    /// 保留等待重连/busy 释放的排队批也算：它还没传完，
    /// 更新重启/切模式必须先拦截确认，不能悄悄丢掉或打断。
    var isTransferring: Bool {
        isBusyOperation || transfer != nil || isProcessingUploadQueue
            || !pendingUploads.isEmpty
    }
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
        // 上传进行中允许继续拖放排队；其它操作占 busy 时不许。
        return isConnected && (!isBusyOperation || isProcessingUploadQueue)
            && (currentStorage?.canUpload(path: targetPath) ?? false)
    }

    var canDeleteSelection: Bool {
        isConnected && !isBusyOperation && !isProcessingUploadQueue
            && suspendInProgressCount == 0
            && !selectedItems.isEmpty
            && (currentStorage?.canDelete(path: currentPathNames) ?? false)
    }

    var canCreateFolderCurrent: Bool {
        isConnected && !isBusyOperation && !isProcessingUploadQueue
            && suspendInProgressCount == 0
            && (currentStorage?.canCreateFolder(path: currentPathNames) ?? false)
    }

    var canRenameSelection: Bool {
        isConnected && !isBusyOperation && !isProcessingUploadQueue
            && suspendInProgressCount == 0
            && selectedItems.count == 1
            && (currentStorage?.canRename(path: currentPathNames) ?? false)
    }

    var canDownloadSelection: Bool {
        isConnected && !isBusyOperation && !isProcessingUploadQueue
            && suspendInProgressCount == 0
            && !selectedItems.isEmpty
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
        connectGeneration += 1
        let generation = connectGeneration
        // 入口先清上一台设备详情并作废在途抓取，绝不串台显示
        clearDeviceDetailData()
        // 先无提权查设备在不在：不在就直接未连接，绝不弹管理员密码
        guard devicePresenceCheck() else {
            // 设备已不在：suspend 保留批的可信标记撤销，
            // 之后设备回来按新连接严格复验，不凭旧标记放行。
            revokeSuspendTrust()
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
                lastConnectUsedDaemonResume = true
                try await daemon.resume()
            } else {
                lastConnectUsedDaemonResume = false
                try await daemon.start { [weak self] message in
                    Task { @MainActor in self?.log(message, level: .debug) }
                }
                guard generation == connectGeneration else { return }
                try await daemon.openDevice()
            }
            // 每个 await 边界校验连接代次：期间 quit/设备消失/暂停
            // 已把状态置为断开，迟到结果不许复活成已连接。
            guard generation == connectGeneration else { return }
            let freshStorages = try await daemon.listStorages()
            guard generation == connectGeneration else { return }
            storages = freshStorages
            // 设备信息拿不到不挡连接（旧守护进程/DBI 未报告时信息栏不显示）
            let freshDeviceInfo = try? await daemon.deviceInfo()
            guard generation == connectGeneration else { return }
            deviceInfo = freshDeviceInfo
            let restoreSelection = currentStorage != nil
            if restoreSelection {
                await restoreCurrentLocation(listAfterRestore: false)
                guard generation == connectGeneration else { return }
            }
            phase = .connected
            log(trf("已连接，共 {0} 个存储。", storages.count))
            if restoreSelection {
                await listCurrent()
            } else if let preferred = storages.first(where: { $0.kind == .sdCard })
                        ?? storages.first {
                await selectStorage(preferred, recordHistory: false,
                                    allowWhileQueueProcessing: true)
            }
            guard generation == connectGeneration, phase == .connected
            else { return }
            // 大气层/hekate 版本、已装游戏、存档数量异步获取，不挡浏览；
            // 任务保存下来，断开时取消 + 代次校验双保险。
            let detailGeneration = deviceDetailGeneration
            deviceDetailTasks = [
                Task { await fetchAtmosphereVersion(generation: detailGeneration) },
                Task { await fetchDeviceExtras(generation: detailGeneration) },
            ]
            // 断开期间保留的根目录排队批：重连成功后恢复处理，
            // 逐批复验设备/存储身份，不一致的作废不传（见队列处理）。
            // 只调度不 await：队列可能传很久或停在冲突弹窗等用户，
            // connect 若等它排空，模式切换/安装的串行链会被无限
            // 拖住，suspend 永远轮不到。调度后 connect 立即返回，
            // 后续 suspend 可打断队列（见 suspendForInstall）。
            // 上传尾部重连时队列正在处理中，调度被守卫挡掉，
            // 由外层队列循环接着处理下一批，不嵌套。
            scheduleUploadQueueResume()
        } catch {
            // 已被 quit/设备消失/暂停作废的连接：失败收尾也不许
            // 把状态改成 failed 或触发自动重试重连。
            guard generation == connectGeneration else { return }
            // 连接失败（含 resume 时设备不在）：保留批可信
            // 标记撤销，下次连接严格复验身份。
            revokeSuspendTrust()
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
                guard generation == connectGeneration,
                      !autoReconnectSuppressed else { return }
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
        suspendInProgressCount += 1
        defer { suspendInProgressCount -= 1 }
        // 只有已连接状态下被 suspend 打断的保留批才可信：
        // 断开期间保留的批不因一次 suspend 调用升级可信。
        let trustRetainedBatches = phase == .connected && daemon.isRunning
        if isProcessingUploadQueue {
            // 打断队列而不是干等它传完：当前批取消，根目录排队批
            // 保留（恢复连接后复验续传），锁定子目录的批 parentID
            // 跨会话陈旧、作废标失败。只在批真正占 busy 时发取消，
            // 批间/尾部刷新窗口不误伤列目录请求，循环顶自会停下。
            uploadQueueInterruptRequested = true
            if discardPendingUploads(status: .failed,
                                     staleParentOnly: true) > 0 {
                log(tr("暂停释放设备：排队中锁定子目录的上传已作废，请恢复后重新拖放。"),
                    level: .warning)
            }
            if isBusyOperation {
                batchCancelRequested = true
                daemon.cancelCurrent()
                if conflictPrompt != nil { resolveConflict(.stop) }
                if confirmPrompt != nil { resolveConfirm(false) }
            }
            log(tr("暂停释放设备：已打断上传队列，根目录排队批保留，恢复连接后复验一致自动继续。"),
                level: .warning)
        }
        if trustRetainedBatches {
            for index in pendingUploads.indices {
                pendingUploads[index].trustedAcrossSuspend = true
            }
        }
        // 取消后守护进程恢复会话约需数秒到十几秒，等足 60 秒；
        // 队列处理中（含尾部 busy 已释放、正在重连的窗口）同样等，
        // 否则 SUSPEND 会与队列下一批/重连并发抢设备。
        _ = await waitWhile(timeout: .seconds(60),
                            interval: .milliseconds(100)) {
            isBusyOperation || isProcessingUploadQueue
        }
        if isBusyOperation || isProcessingUploadQueue {
            log(tr("传输取消后长时间未收尾，已强制清掉传输状态。"), level: .warning)
            // 弹窗与排队批一并清掉：旧操作迟到收尾/用户事后点
            // 旧弹窗，都不许拿陈旧 item_id 在新会话里继续传/删。
            batchCancelRequested = true
            deleteCancelRequested = true
            discardPendingUploads(status: .cancelled)
            resolveConflict(.stop)
            resolveConfirm(false)
            deletePrompt = nil
            deleteOperationGeneration = nil
            namePrompt = nil
            uploadSummaryPrompt = nil
            daemon.cancelCurrent()
            if isProcessingUploadQueue {
                uploadQueueToken = nil
                uploadQueueInterruptRequested = false
                for index in uploadQueue.indices
                where uploadQueue[index].status == .waiting
                    || uploadQueue[index].status == .transferring {
                    uploadQueue[index].status = .cancelled
                }
            }
            operationGeneration += 1 // 旧操作收尾不再碰状态
            finishTransferOperation()
        }
        guard daemon.isRunning else {
            // 守护进程还没起来（connect 在途启动中）同样作废连接，
            // 迟到启动完成不许把状态复活成已连接。
            connectGeneration += 1
            clearDeviceDetailData()
            if phase == .connected || phase == .connecting {
                phase = .disconnected
            }
            return
        }
        switch phase {
        case .connected, .connecting, .failed:
            break
        case .disconnected, .suspended:
            return
        }
        connectGeneration += 1
        clearDeviceDetailData()
        do {
            try await daemon.suspend()
            phase = .suspended
            log(tr("已释放 MTP 设备（给安装让路），回 MTP 模式时自动恢复。"))
        } catch {
            log(trf("暂停守护进程失败，改为退出：{0}", error.localizedDescription), level: .warning)
            revokeSuspendTrust()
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
        connectGeneration += 1
        phase = .disconnected
        clearDeviceDetailData()
        storages = []
        items = []
        selection = []
        namePrompt = nil
        isListing = false
        listingToken = UUID() // 在途列目录的流式追加全部作废
        // 排队批锁定的子目录 parentID 跨会话已陈旧：作废标失败，
        // 重连后绝不拿旧 ID 传（根目录批 ID 稳定，可保留）。
        discardPendingUploads(status: .failed, staleParentOnly: true)
        revokeSuspendTrust()
        // 传输中设备消失：只发取消，不提前清 busy——旧操作还在收尾，
        // 提前解锁会让新操作与它并发。操作自己的 defer 负责清状态。
        batchCancelRequested = true
        deleteCancelRequested = true
        if let deletePhase = deletePrompt?.phase, deletePhase != .deleting {
            deletePrompt = nil
            releaseDeletePlaceholder()
        } else if isBusyOperation {
            isCancellingTransfer = transfer != nil
        } else {
            finishTransferOperation()
        }
        errorMessage = nil
        log(message.isEmpty
            ? tr("Switch 已断开 MTP 连接。")
            : message, level: .warning)
    }

    /// 守护进程在同一 socket 内重开 MTP 会话（取消恢复）：
    /// 旧会话的对象 ID 全部失效。客户端只作废已提交的排队
    /// 请求还不够——状态层排队批与当前批后续 job 还没提交，
    /// 不停下就会拿旧 parentID 顺序续传到错误目录。这里整批
    /// 作废排队批、停当前批（取消标志 + 决议弹窗，不再发
    /// cancelCurrent 误杀重开后新发起的操作）、清文件列表，
    /// 再按路径名重新解析当前目录并刷新。连接本身保持，
    /// 不用重连、不用再输管理员密码。
    /// 例外：suspend 打断取消当前批时守护进程重开会话是预期
    /// 路径，根目录排队批是 suspend 明确保留待恢复复验续传
    /// 的，这里整批作废会与 suspend 的保留承诺自相矛盾。
    /// suspend 进行中只作废锁定子目录的批（与
    /// handleDeviceGone 同口径），根目录批保留、可信标记
    /// 不动；非 suspend 时整批作废不变。
    func handleSessionReopened() {
        guard phase == .connected || phase == .connecting else { return }
        sessionEpoch += 1
        let epoch = sessionEpoch
        let suspending = suspendInProgressCount > 0
        let discarded = discardPendingUploads(
            status: .failed, staleParentOnly: suspending)
        // suspend 中保留批的可信标记不动：撤销后双空身份批
        // 恢复复验必作废，保留承诺落空。非 suspend 照常撤销。
        if !suspending { revokeSuspendTrust() }
        batchCancelRequested = true
        deleteCancelRequested = true
        if conflictPrompt != nil { resolveConflict(.stop) }
        if confirmPrompt != nil { resolveConfirm(false) }
        if let deletePhase = deletePrompt?.phase, deletePhase != .deleting {
            deletePrompt = nil
            releaseDeletePlaceholder()
        }
        namePrompt = nil
        items = []
        selection = []
        isListing = false
        listingToken = UUID() // 在途列目录的流式追加全部作废
        let retained = suspending ? pendingUploads.count : 0
        let message: String
        if retained > 0, discarded > 0 {
            message = tr("守护进程已重开 MTP 会话，旧目录已失效：锁定子目录的排队上传已作废，请恢复后重新拖放；根目录排队上传保留，恢复连接后复验一致自动继续。")
        } else if retained > 0 {
            message = tr("守护进程已重开 MTP 会话，旧目录已失效：根目录排队上传保留，恢复连接后复验一致自动继续。")
        } else {
            message = tr("守护进程已重开 MTP 会话，旧目录已失效：排队上传已作废，请确认目录刷新后重新拖放。")
        }
        errorMessage = message
        log(message, level: .warning)
        if discarded > 0 {
            log(trf("会话重开：{0} 批排队上传已作废，未向新会话传输。", discarded),
                level: .warning)
        }
        if retained > 0 {
            log(trf("会话重开（暂停释放中）：{0} 批根目录排队上传保留，恢复连接后复验一致自动继续。", retained),
                level: .warning)
        }
        // 连接中重开由 connect 流程自己重新解析，不在这里抢；
        // suspend 进行中同样不解析，设备即将释放。
        guard phase == .connected, suspendInProgressCount == 0 else { return }
        let storageID = selectedStorageID
        let pathNames = currentPathNames
        Task { [weak self] in
            guard let self, epoch == sessionEpoch, isConnected,
                  suspendInProgressCount == 0,
                  selectedStorageID == storageID,
                  currentPathNames == pathNames else { return }
            await restoreCurrentLocation()
            // 刷新会清 errorMessage：作废提示恢复显示，
            // 用户必须知道排队批没传、要重新拖。
            if epoch == sessionEpoch { errorMessage = message }
        }
    }

    func quitDaemon() async {
        // quit 后绝不自动重连（旧操作收尾的 DEVICE_GONE 也不行），
        // 直到用户显式点连接。
        autoReconnectSuppressed = true
        connectGeneration += 1
        batchCancelRequested = true
        deleteCancelRequested = true
        discardPendingUploads(status: .cancelled)
        resolveConflict(.stop)
        resolveConfirm(false)
        cancelTransferPrompt = false
        // 删除扫描/确认/失败弹窗占着 busy：quit 时关掉并释放占位，
        // 否则扫描迟到返回后 busy 永远不清。删除进行中则等它收尾。
        if let deletePhase = deletePrompt?.phase, deletePhase != .deleting {
            deletePrompt = nil
            releaseDeletePlaceholder()
        }
        namePrompt = nil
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

    /// 撤销保留批的 suspend 可信标记：设备消失/连接失败后
    /// 再连上的一律按新连接严格复验，换设备防护不降级。
    private func revokeSuspendTrust() {
        for index in pendingUploads.indices {
            pendingUploads[index].trustedAcrossSuspend = false
        }
    }

    /// deadline + sleep 轮询等待只写一份：condition 变假
    /// 返回 true，时限耗尽返回 false 不挂起。
    private func waitWhile(timeout: Duration,
                           interval: Duration = .milliseconds(50),
                           condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while condition() {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: interval)
        }
        return true
    }

    /// 等当前操作收尾（切模式确认后用），超时返回 false 不挂起。
    @discardableResult
    func waitForOperationToFinish(timeout: Duration = .seconds(10)) async -> Bool {
        await waitWhile(timeout: timeout) {
            isBusyOperation || isProcessingUploadQueue
        }
    }

    private func refreshStorages() async {
        guard isConnected else { return }
        let generation = connectGeneration
        if let fresh = try? await daemon.listStorages(),
           generation == connectGeneration, isConnected {
            storages = fresh
        }
    }

    func refresh(manual: Bool = false) async {
        guard isConnected, !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0
        else { return }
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

    func selectStorage(_ storage: MTPDaemonStorage, recordHistory: Bool = true,
                       allowWhileQueueProcessing: Bool = false) async {
        guard !isBusyOperation, suspendInProgressCount == 0,
              allowWhileQueueProcessing || !isProcessingUploadQueue
        else { return }
        if recordHistory, storage.id != selectedStorageID { pushHistory() }
        selectedStorageID = storage.id
        path = []
        selection = []
        filterText = ""
        await listCurrent()
    }

    func navigate(into item: MTPDaemonItem) async {
        guard item.isDirectory, !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0
        else { return }
        pushHistory()
        path.append(Breadcrumb(name: item.name, itemID: item.id))
        selection = []
        filterText = ""
        await listCurrent()
    }

    /// index 为 nil 表示回到存储根目录。
    func navigateToBreadcrumb(index: Int?) async {
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0 else { return }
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
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0,
              let target = backStack.popLast(), let current = currentLocation else { return }
        forwardStack.append(current)
        await applyLocation(target)
    }

    func goForward() async {
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0,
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
    private func restoreCurrentLocation(listAfterRestore: Bool = true) async {
        guard let storageID = selectedStorageID else { return }
        let generation = connectGeneration
        var resolved: [Breadcrumb] = []
        var cumulative: [String] = []
        for crumb in path {
            cumulative.append(crumb.name)
            do {
                let result = try await daemon.resolve(
                    storageID: storageID, path: cumulative.joined(separator: "/"))
                guard generation == connectGeneration else { return }
                resolved.append(Breadcrumb(name: crumb.name, itemID: result.itemID))
            } catch {
                guard generation == connectGeneration else { return }
                log(trf("原路径 {0} 已不存在，停在上一层。", cumulative.joined(separator: "/")),
                    level: .warning)
                break
            }
        }
        path = resolved
        if listAfterRestore { await listCurrent() }
    }

    func listCurrent() async {
        guard let storage = currentStorage, isConnected else { return }
        let generation = connectGeneration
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
                    guard let self, self.listingToken == token,
                          self.connectGeneration == generation else { return }
                    self.items.append(item)
                    self.listingCount = self.items.count
                }
            }
            // 等流式追加的任务落完，再以守护进程计数为准校准
            try? await Task.sleep(for: .milliseconds(30))
            if listingToken == token, connectGeneration == generation {
                listingCount = result.count
                if result.skipped > 0 {
                    log(trf("列目录跳过了 {0} 条无法读取的条目。", result.skipped), level: .warning)
                }
            }
        } catch {
            let daemonError = error as? MTPDaemonError
            let isCurrentListing = listingToken == token
            if daemonError?.isDeviceGone == true, isCurrentListing {
                // 设备消失时连接代次可能已被 handleDeviceGone/quit
                // 推进：只要 token 没被新列目录接管，就清 isListing
                // 并作废 token，防 isListing 卡死、迟到条目串入。
                isListing = false
                listingToken = UUID()
            }
            if isCurrentListing, connectGeneration == generation {
                let message = daemonError?.message ?? error.localizedDescription
                if daemonError?.isDeviceGone == true {
                    handleDeviceGone(message: message)
                    phase = .failed(message)
                }
                errorMessage = message
                log(trf("列目录失败：{0}", message), level: .error)
            }
        }
        if listingToken == token, connectGeneration == generation {
            isListing = false
        }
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

    /// 表头全选：SD 卡根目录默认不勾保留文件夹；全选把可见选择
    /// 重置为全选目标，先前手动勾的保留文件夹一并取消（防全选
    /// 后误删），全选后仍可手动勾。已全选时取消全选（可见项
    /// 全清，含手动勾的保留文件夹）。
    func toggleSelectAllVisible() {
        let selectable = selectableVisibleItems
        let targets = selectAllVisibleItems
        // 全选目标为空（只剩保留文件夹等）：不动作，
        // 绝不把手动勾选当「取消全选」清掉。
        guard !selectable.isEmpty, !targets.isEmpty else { return }
        if visibleSelectionState == .all {
            selection.subtract(selectable.map(\.id))
        } else {
            // 重置可见选择为全选目标：不能只 formUnion，否则先前
            // 手动勾的保留文件夹会混进全选结果，违背排除规则。
            // 不可见项（被过滤/隐藏）的既有选择保留不动。
            selection.subtract(selectable.map(\.id))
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
        guard transfer != nil || activeExpandCancel != nil, !isCancellingTransfer else { return }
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
        guard transfer != nil || activeExpandCancel != nil || isBusyOperation,
              !isCancellingTransfer else { return }
        isCancellingTransfer = true
        log(tr("正在取消传输…"), level: .warning)
        cancelCurrentOperation()
    }

    /// 作废排队批并逐项标状态。staleParentOnly 时只作废锁定了
    /// 子目录/文件夹目标的批（其 parentID 跨会话陈旧），根目录批
    /// （parentID 为稳定根 ID、无文件夹目标）保留等待重连，
    /// 重连后逐批复验设备/存储身份才继续（见 processUploadQueue）。
    @discardableResult
    private func discardPendingUploads(
        status: UploadQueueItem.Status,
        staleParentOnly: Bool = false
    ) -> Int {
        var kept: [PendingUpload] = []
        var discarded = 0
        for pending in pendingUploads {
            if staleParentOnly, pending.folder == nil,
               pending.pathNames.isEmpty,
               pending.parentID == MTPDaemonCodec.rootParentID {
                kept.append(pending)
                continue
            }
            discarded += 1
            for index in uploadQueue.indices
            where pending.queueIDs.contains(uploadQueue[index].id)
                && uploadQueue[index].status == .waiting {
                uploadQueue[index].status = status
            }
        }
        pendingUploads = kept
        return discarded
    }

    func cancelCurrentOperation() {
        // 取消即取消整个队列：排队批不再传，逐项标已取消。
        discardPendingUploads(status: .cancelled)
        batchCancelRequested = true
        deleteCancelRequested = true
        activeExpandCancel?.cancel()
        activeDownloadMoveCancel?.cancel()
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
        operationSessionEpoch = sessionEpoch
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
        // busy 释放是排队批恢复的触发点：重连时因别的忙操作
        // （删除扫描/确认等）保留下来的批，不必等下次拖放或
        // 重连，当前操作一收尾就自动继续。队列处理中（批间
        // 窗口）/未连接/suspend 中时调度守卫会挡掉，不误触发。
        scheduleUploadQueueResume()
    }

    /// 本批操作是否仍是当前操作且未被取消。每个 job 与每个
    /// await 边界后都要查：取消发生在建目录/列目录/冲突弹窗/
    /// 暂存拷贝期间时，排队中的后续上传绝不执行。
    private func isOperationCurrent(_ generation: Int) -> Bool {
        generation == operationGeneration && !batchCancelRequested
            && operationSessionEpoch == sessionEpoch
    }

    private func checkOperationCurrent(_ generation: Int) throws {
        guard isOperationCurrent(generation) else {
            throw MTPDaemonError(code: "CANCELLED", message: tr("操作已取消。"))
        }
    }

    /// 删除操作是否仍拥有弹窗占位且未被取消。旧扫描迟到返回时
    /// 代次已变（取消后又开了新删除），不许覆盖新弹窗。
    private func isDeleteCurrent(_ generation: Int) -> Bool {
        generation == operationGeneration
            && deleteOperationGeneration == generation
            && !deleteCancelRequested
            && operationSessionEpoch == sessionEpoch
    }

    // MARK: - 上传

    struct UploadJob: Sendable {
        let queueID: UUID
        let source: URL
        /// 相对目标目录的子目录段（空表示直接传到目标目录）。
        var relativeDirectories: [String]
        let name: String
        let size: UInt64
        let isDirectory: Bool
    }

    struct ExpandUploadResult: Sendable {
        var jobs: [UploadJob] = []
        var missingNames: [String] = []
        var failures: [(queueID: UUID, name: String, message: String)] = []
        var cancelled = false
    }

    nonisolated static func expandUploadJobsOffMain(
        urls: [URL], queueIDs: [UUID], preserveOrder: Bool,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> ExpandUploadResult {
        var result = ExpandUploadResult()
        var jobs: [UploadJob] = []
        let fileManager = FileManager.default
        for (index, url) in urls.enumerated() {
            if isCancelled() || Task.isCancelled {
                result.cancelled = true
                return result
            }
            let queueID = queueIDs[index]
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                result.missingNames.append(url.lastPathComponent)
                continue
            }
            if !isDirectory.boolValue {
                let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                jobs.append(UploadJob(queueID: queueID, source: url, relativeDirectories: [],
                                      name: url.lastPathComponent, size: size,
                                      isDirectory: false))
                continue
            }
            let firstJob = jobs.count
            jobs.append(UploadJob(queueID: queueID, source: url, relativeDirectories: [],
                                  name: url.lastPathComponent, size: 0,
                                  isDirectory: true))
            // 枚举器子路径是解析过符号链接的形态
            // （/private/var/...），顶层 url 保留原样
            // （/var/...）：拿原始 rootPath 长度截子路径会
            // 截进路径中间，截出 UUID 尾巴之类的假目录段，
            // 在设备上建一串垃圾嵌套目录。根先规范化再
            // 枚举，相对段按 pathComponents 前缀逐段剥；
            // 前缀对不上再规范化子项重试，仍对不上就跳过
            // 该子项，绝不按长度盲截。顶层目录名仍用拖入
            // 的原名（符号链接文件夹不改名）。
            let canonicalRoot = url.resolvingSymlinksInPath()
                .standardizedFileURL
            let rootComponents = canonicalRoot.pathComponents
            let failure = DirectoryEnumerationFailure()
            if let enumerator = fileManager.enumerator(
                at: canonicalRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, error in
                    failure.record(error)
                    return false
                }) {
                for case let child as URL in enumerator {
                    if isCancelled() || Task.isCancelled {
                        result.cancelled = true
                        return result
                    }
                    var childComponents =
                        child.standardizedFileURL.pathComponents
                    if !childComponents.starts(with: rootComponents) {
                        childComponents = child.resolvingSymlinksInPath()
                            .standardizedFileURL.pathComponents
                    }
                    guard childComponents.starts(with: rootComponents),
                          childComponents.count > rootComponents.count
                    else { continue }
                    let components = Array(
                        childComponents.dropFirst(rootComponents.count))
                    guard let last = components.last else { continue }
                    guard let values = try? child.resourceValues(
                        forKeys: [.isDirectoryKey, .fileSizeKey]),
                          let childIsDirectory = values.isDirectory else {
                        failure.record(CocoaError(.fileReadUnknown))
                        break
                    }
                    jobs.append(UploadJob(
                        queueID: queueID, source: child,
                        relativeDirectories: [url.lastPathComponent] + Array(components.dropLast()),
                        name: last,
                        size: UInt64(values.fileSize ?? 0),
                        isDirectory: childIsDirectory))
                }
            } else {
                failure.record(CocoaError(.fileReadUnknown))
            }
            if let error = failure.error {
                jobs.removeSubrange(firstJob...)
                result.failures.append((queueID, url.lastPathComponent, error.localizedDescription))
            }
        }
        if preserveOrder {
            result.jobs = jobs
        } else {
            // 目录先于其内容，浅层先于深层
            result.jobs = jobs.sorted {
                let depthL = $0.relativeDirectories.count + ($0.isDirectory ? 0 : 1)
                let depthR = $1.relativeDirectories.count + ($1.isDirectory ? 0 : 1)
                if depthL != depthR { return depthL < depthR }
                if $0.name != $1.name { return $0.name < $1.name }
                return $0.source.path < $1.source.path // 严格弱序兜底
            }
        }
        return result
    }

    /// 受限分区过滤后剪目录 job：无保留后代文件的目录不建
    /// （存档/Mods 里只剩被拒游戏包/压缩包的文件夹，绝不
    /// 在设备上留一串空文件夹、队列还报完成）。用户明确拖
    /// 的空文件夹除外：顶层目录在展开结果里没有任何后代
    /// job（真空或只有隐藏文件），保留建目录。嵌套空子目
    /// 录不是用户明确拖的，无保留文件一并剪掉。
    private static func pruningDirectoryJobsWithoutRetainedFiles(
        jobs: [UploadJob], kept: [UploadJob]
    ) -> [UploadJob] {
        let keptFiles = kept.filter { !$0.isDirectory }
        return kept.filter { job in
            guard job.isDirectory else { return true }
            let directoryPath = job.relativeDirectories + [job.name]
            let hasRetainedDescendant = keptFiles.contains { file in
                file.queueID == job.queueID
                    && file.relativeDirectories.count >= directoryPath.count
                    && Array(file.relativeDirectories.prefix(directoryPath.count))
                        == directoryPath
            }
            if hasRetainedDescendant { return true }
            let isExplicitlyDraggedEmpty = job.relativeDirectories.isEmpty
                && !jobs.contains {
                    $0.queueID == job.queueID && $0.source != job.source
                }
            return isExplicitlyDraggedEmpty
        }
    }

    private func setQueueStatus(_ ids: [UUID],
                                _ status: UploadQueueItem.Status) {
        let wanted = Set(ids)
        for index in uploadQueue.indices
        where wanted.contains(uploadQueue[index].id)
            && uploadQueue[index].status != .failed {
            uploadQueue[index].status = status
        }
    }

    /// 清除已结束的队列结果（传输中不许清）。断开期间保留等待
    /// 重连的排队批一并放弃作废，绝不清除显示后又自己恢复传输。
    func clearUploadQueue() {
        guard !isProcessingUploadQueue else { return }
        discardPendingUploads(status: .cancelled)
        uploadQueue = []
        uploadSummaryPrompt = nil
    }

    func dismissUploadSummary() { uploadSummaryPrompt = nil }

    /// 拖放落点完整目标快照：松手当刻锁定存储、文件夹、
    /// 路径名、parentID 与连接/会话代次。provider 异步读
    /// URL 期间用户滚动、过滤、导航都不改目标；连接或会话
    /// 已换代则整批拒绝，绝不悄悄传到新目录/新设备。
    struct UploadTargetSnapshot: Sendable {
        let storage: MTPDaemonStorage
        let folder: MTPDaemonItem?
        let pathNames: [String]
        let parentID: UInt32
        let connectionGeneration: Int
        let sessionEpoch: Int
    }

    func uploadTargetSnapshot(toFolder folder: MTPDaemonItem? = nil)
        -> UploadTargetSnapshot? {
        guard let storage = currentStorage, isConnected else { return nil }
        return UploadTargetSnapshot(
            storage: storage, folder: folder,
            pathNames: currentPathNames, parentID: currentParentID,
            connectionGeneration: connectGeneration,
            sessionEpoch: sessionEpoch)
    }

    /// 上传入口：一次可拖多个文件；已有上传在传时新批自动
    /// 排队逐个传，不再报「已有操作在进行」。
    func upload(urls: [URL], toFolder folder: MTPDaemonItem? = nil) async {
        guard let target = uploadTargetSnapshot(toFolder: folder) else {
            errorMessage = tr("未连接 Switch，无法上传。")
            log(tr("上传中止：未连接或无当前分区。"), level: .error)
            return
        }
        await upload(urls: urls, target: target)
    }

    func upload(urls: [URL], target: UploadTargetSnapshot) async {
        let folder = target.folder
        log(trf("收到上传请求：{0} 项（{1}）。", urls.count, urls.map(\.lastPathComponent).joined(separator: "、")))
        guard !urls.isEmpty else {
            errorMessage = tr("没有收到要上传的文件，请重试。")
            log(tr("上传中止：文件列表为空。"), level: .error)
            return
        }
        guard isConnected,
              target.connectionGeneration == connectGeneration,
              target.sessionEpoch == sessionEpoch else {
            errorMessage = tr("拖放后连接或目录已变化，上传已取消，请重新拖放。")
            log(tr("上传中止：落点快照已失效（连接/会话换代）。"), level: .warning)
            return
        }
        let storage = target.storage
        guard suspendInProgressCount == 0 else {
            // suspend 释放设备期间入队的批会跨会话保留，子目录
            // parentID 恢复后已陈旧：直接拒绝，恢复后再拖。
            errorMessage = tr("正在释放设备给安装让路，等恢复连接后再试。")
            log(tr("上传中止：设备暂停释放中。"), level: .warning)
            return
        }
        guard !isBusyOperation || isProcessingUploadQueue else {
            errorMessage = tr("已有操作在进行，等它结束再试。")
            log(tr("上传中止：已有操作未结束。"), level: .warning)
            return
        }
        let targetPathNames = target.pathNames + (folder.map { [$0.name] } ?? [])
        guard storage.canUpload(path: targetPathNames) else {
            errorMessage = nil
            uploadNotice = UploadNotice(
                message: storage.restrictionHint(path: targetPathNames)
                    ?? tr("当前分区不允许上传。"),
                level: .warning)
            return
        }
        // 安装入口入队前先展开：不管拖几层文件夹，队列里
        // 只出现游戏包本身（与 DBIbackend / FTP 同一口径），
        // 绝不拿顶层文件夹名当一条队列项。非游戏包丢弃并
        // 按类型指路；一个游戏包都没有就不入队、直接提示。
        var urls = urls
        var dropNotice: UploadNotice?
        if storage.isInstallEntrance {
            let result = DropFileFilter.resolveInstallDrop(urls)
            // 有包入队、只忽略了不相关文件是部分成功的
            // info 汇总；一个都没入队是 warning 指路。
            dropNotice = DropFileFilter.installDropNotice(result)
                .map { UploadNotice(message: $0, level: .info) }
            guard !result.accepted.isEmpty else {
                errorMessage = nil
                uploadNotice = UploadNotice(
                    message: dropNotice?.message
                        ?? tr("安装入口只接受 .nsp / .nsz / .xci / .xcz 游戏包，普通文件请传到 1 · SD 卡。"),
                    level: .warning)
                if let dropNotice { log(dropNotice.message, level: .warning) }
                return
            }
            urls = result.accepted
        }
        if !isProcessingUploadQueue, pendingUploads.isEmpty {
            uploadQueue = []
            uploadSummaryPrompt = nil
            installEntranceUploadFailed = false
        }
        let queueIDs = urls.map { _ in UUID() }
        for (url, id) in zip(urls, queueIDs) {
            let size = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            uploadQueue.append(UploadQueueItem(
                id: id, name: url.lastPathComponent, size: size))
        }
        pendingUploads.append(PendingUpload(
            urls: urls, folder: folder, storage: storage,
            deviceSerial: deviceInfo?.serialNumber ?? "",
            connectionGeneration: target.connectionGeneration,
            pathNames: target.pathNames, parentID: target.parentID,
            queueIDs: queueIDs, dropNotice: dropNotice))
        if isProcessingUploadQueue {
            log(trf("已加入队列 {0} 个文件", urls.count))
            return
        }
        await processUploadQueue()
    }

    /// 排队批与当前连接的设备/存储是否同一身份：返回当前连接里
    /// 对应的新存储对象（不拿排队时的旧快照传），不一致返回 nil。
    /// 同会话（排队后没断开过）只查双方都报告且不同即换了设备/卡。
    /// 跨会话恢复（断开/暂停后重连）走严格口径，单侧缺失不许
    /// 降级放行：序列号/卷标/容量任一字段只有一侧报告，说明
    /// 身份证据对不上（排队时有、重连后读不到，或反之），直接
    /// 作废；且至少要有一个字段双方都报告且一致作佐证，全缺失
    /// 时仅靠存储 ID + 描述不足以证明是同一台设备/同一张卡，
    /// 同样作废，用户确认后重新拖放。容量佐证较弱（同型号卡
    /// 容量可相同），只在序列号/卷标双方均未报告时才轮到它。
    /// 唯一例外：同守护进程 suspend/resume 可信批（已连接时
    /// 被 suspend 打断保留、恢复走同一守护进程 resume）双空
    /// 不必作废——否则存档区等容量/卷标恒空、设备又不报告
    /// 序列号时，保留批恢复后必作废，与「恢复后自动继续」
    /// 的承诺不符。矛盾证据（双方报告且不同、单侧缺失）对
    /// 可信批照样作废；设备消失/新守护进程连接撤销可信，
    /// 换设备防护不降级。
    private func validatedStorage(for pending: PendingUpload)
        -> MTPDaemonStorage? {
        guard let fresh = storages.first(where: { $0.id == pending.storage.id }),
              fresh.kind == pending.storage.kind,
              fresh.rawDescription == pending.storage.rawDescription
        else { return nil }
        let crossSession = pending.connectionGeneration != connectGeneration
        if crossSession {
            guard pending.folder == nil, pending.pathNames.isEmpty,
                  pending.parentID == MTPDaemonCodec.rootParentID else { return nil }
        }
        var corroborated = false
        // 字符串身份字段：双方都有须相等并计佐证；跨会话单侧
        // 缺失作废；同会话单侧缺失不作证据（不误杀正常上传）。
        func checkIdentity(_ queued: String, _ current: String) -> Bool {
            let queued = queued.trimmingCharacters(in: .whitespacesAndNewlines)
            let current = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !queued.isEmpty, !current.isEmpty {
                guard queued == current else { return false }
                corroborated = true
                return true
            }
            return !(crossSession && queued.isEmpty != current.isEmpty)
        }
        guard checkIdentity(pending.deviceSerial,
                            deviceInfo?.serialNumber ?? ""),
              checkIdentity(pending.storage.volumeIdentifier,
                            fresh.volumeIdentifier)
        else { return nil }
        if pending.storage.capacity > 0, fresh.capacity > 0 {
            guard pending.storage.capacity == fresh.capacity else { return nil }
            corroborated = true
        } else if crossSession,
                  (pending.storage.capacity > 0) != (fresh.capacity > 0) {
            return nil
        }
        let suspendTrusted = pending.trustedAcrossSuspend
            && lastConnectUsedDaemonResume
        if crossSession, !corroborated, !suspendTrusted { return nil }
        return fresh
    }

    /// 调度队列恢复处理（不阻塞调用方）：connect 重连成功、
    /// busy 操作收尾时调用。已连接、无忙操作、队列未在处理、
    /// 不在 suspend 中且确有保留批才挂起一个任务；任务启动前
    /// 等当前列目录收尾——删除等操作释放 busy 后还要刷新列表，
    /// 队列若抢先启动，冲突判断会读到刷新中的半截列表。
    /// 等待期间状态变了（断开/新忙操作/suspend/队列被清）就
    /// 放弃本次调度，靠下一次 connect/busy 释放重新触发。
    private func scheduleUploadQueueResume() {
        guard isConnected, !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0, !pendingUploads.isEmpty,
              !isUploadQueueResumeScheduled
        else { return }
        isUploadQueueResumeScheduled = true
        Task { [weak self] in
            guard let self else { return }
            while isListing, isConnected, !pendingUploads.isEmpty,
                  suspendInProgressCount == 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            isUploadQueueResumeScheduled = false
            guard isConnected, !isBusyOperation,
                  suspendInProgressCount == 0
            else { return }
            await processUploadQueue()
        }
    }

    /// 队列处理循环：逐批传。设备断开时保留排队批等待重连，
    /// 绝不标失败作废（重连同一设备后由 connect 调度恢复，
    /// 清除队列/取消/退出守护进程可放弃）；重连后逐批复验
    /// 设备/存储身份，换了设备/卡的批作废标失败，绝不传到
    /// 新设备上。汇总只在队列真正排空时弹。
    private func processUploadQueue() async {
        guard !isProcessingUploadQueue, !pendingUploads.isEmpty,
              suspendInProgressCount == 0 else { return }
        let token = UUID()
        uploadQueueToken = token
        while let pending = pendingUploads.first {
            if uploadQueueInterruptRequested {
                // suspend 打断：保留批停在这里，恢复连接后
                // 由 connect 调度续传，不弹汇总。
                break
            }
            guard isConnected else {
                log(tr("设备已断开，排队上传保留等待重连：重连后复验同一设备才自动继续，身份无法确认将作废需重新拖放，清除队列可放弃。"),
                    level: .warning)
                break
            }
            guard !isBusyOperation else {
                // 重连恢复时别的忙操作（删除扫描等）还没收尾：
                // 保留排队批，不与它并发；它释放 busy 时
                // finishTransferOperation 会调度恢复，不用等
                // 下次拖放或重连。
                log(tr("已有操作在进行，排队上传保留，当前操作结束后自动继续。"),
                    level: .warning)
                break
            }
            guard let freshStorage = validatedStorage(for: pending) else {
                pendingUploads.removeFirst()
                setQueueStatus(pending.queueIDs, .failed)
                log(tr("重连的设备/存储与排队时不一致，该批上传已作废，未向新设备传输；请确认后重新拖放。"),
                    level: .error)
                continue
            }
            pendingUploads.removeFirst()
            await performUpload(pending, storage: freshStorage)
            guard uploadQueueToken == token else { return }
        }
        uploadQueueToken = nil
        uploadQueueInterruptRequested = false
        // 还有保留等待重连的批：队列没结束，不弹汇总，
        // 状态保持等待，重连排空后再汇总。
        guard pendingUploads.isEmpty else { return }
        // 队列全部结束弹汇总：失败文件逐个列出，不用翻日志找。
        // 单文件成功不打扰；多文件或有失败/跳过才弹。
        let summary = UploadSummary(
            succeeded: uploadQueue.filter { $0.status == .done }.count,
            failed: uploadQueue.filter { $0.status == .failed }.count,
            skipped: uploadQueue.filter { $0.status == .skipped }.count,
            cancelled: uploadQueue.filter { $0.status == .cancelled }.count,
            failedNames: uploadQueue.filter { $0.status == .failed }.map(\.name),
            showTitleModeHint: installEntranceUploadFailed)
        if uploadQueue.count > 1 || summary.failed > 0 || summary.skipped > 0 {
            uploadSummaryPrompt = summary
        }
    }

    /// 执行一批上传（队列逐批调用）。同名冲突逐个弹窗确认，
    /// 单个文件失败继续下一个，不停整批（会话级失败除外）。
    private func performUpload(_ pending: PendingUpload,
                               storage: MTPDaemonStorage) async {
        let urls = pending.urls
        let folder = pending.folder
        guard isConnected else {
            setQueueStatus(pending.queueIDs, .failed)
            errorMessage = tr("未连接 Switch，无法上传。")
            log(tr("上传中止：未连接或无当前分区。"), level: .error)
            return
        }
        // 同步占位：确认弹窗阶段也算 busy，防第二个操作进来
        // 覆盖确认 continuation 或与本批并发。
        let generation = beginBusyOperation()
        defer { finishTransferOperation(generation: generation) }
        let epochAtStart = sessionEpoch
        batchCancelRequested = false
        applyToAllDecision = nil
        let targetPathNames = pending.pathNames + (folder.map { [$0.name] } ?? [])
        guard storage.canUpload(path: targetPathNames) else {
            setQueueStatus(pending.queueIDs, .skipped)
            errorMessage = nil
            uploadNotice = UploadNotice(
                message: storage.restrictionHint(path: targetPathNames)
                    ?? tr("当前分区不允许上传。"),
                level: .warning)
            return
        }
        let preserveOrder = storage.isInstallEntrance
        let expandQueueIDs = pending.queueIDs
        let expandCancel = CancelFlagBox()
        activeExpandCancel = expandCancel
        let expanded = await Task.detached(priority: .userInitiated) {
            Self.expandUploadJobsOffMain(urls: urls, queueIDs: expandQueueIDs,
                                         preserveOrder: preserveOrder,
                                         isCancelled: { expandCancel.isCancelled })
        }.value
        if activeExpandCancel === expandCancel {
            activeExpandCancel = nil
        }
        guard operationGeneration == generation,
              sessionEpoch == epochAtStart else {
            setQueueStatus(pending.queueIDs, .skipped)
            log(tr("上传已中止：会话已变更。"), level: .warning)
            return
        }
        if expanded.cancelled || batchCancelRequested {
            setQueueStatus(pending.queueIDs, .skipped)
            log(tr("上传已取消。"), level: .warning)
            return
        }
        for name in expanded.missingNames {
            log(trf("跳过不存在的文件：{0}", name), level: .warning)
        }
        for failure in expanded.failures {
            setQueueStatus([failure.queueID], .failed)
            log(trf("上传 {0} 失败：{1}", failure.name, failure.message),
                level: .error)
        }
        var jobs = expanded.jobs
        guard !jobs.isEmpty else {
            setQueueStatus(pending.queueIDs, .skipped)
            errorMessage = tr("所选文件展开后为空（可能不存在或读不到），未上传。")
            log(tr("上传中止：展开后无文件。"), level: .error)
            return
        }
        log(trf("准备上传 {0} 项到 {1}。", jobs.count, storage.displayTitle))

        // 拖放智能识别：受限分区只收该放的东西，错放的丢弃
        // 并按类型指路；SD 卡/自定义等普通目录不限文件类型。
        // 文件夹已在 expandUploadJobs 递归展开，这里只判文件。
        var dropNotice: UploadNotice? = pending.dropNotice
        let inModsAndCheats = storage.kind == .installedGames
            && targetPathNames.contains("Mods & Cheats")
        if storage.isInstallEntrance || storage.kind == .saves
            || inModsAndCheats {
            var kept = jobs.filter { job in
                if job.isDirectory { return !storage.isInstallEntrance }
                let kind = DropFileFilter.classify(job.source)
                if storage.isInstallEntrance {
                    return kind == .gamePackage
                }
                // 存档区 / Mods & Cheats：游戏包和未解压的
                // 压缩包放错了地方，其余（存档文件/金手指/
                // 模组文件形态各异）不乱拦。
                return kind != .gamePackage && kind != .archive
            }
            // 过滤后剪掉无保留后代文件的目录 job（明确拖的
            // 空文件夹除外）：全被拒时 jobs 变空，下方统一
            // 标跳过报错，不在设备上建空文件夹冒充完成。
            kept = Self.pruningDirectoryJobsWithoutRetainedFiles(
                jobs: jobs, kept: kept)
            let keptKeys = Set(kept.map {
                "\($0.queueID.uuidString)|\($0.source.path)"
            })
            let rejectedFiles = jobs.filter {
                !$0.isDirectory
                    && !keptKeys.contains(
                        "\($0.queueID.uuidString)|\($0.source.path)")
            }
            if !rejectedFiles.isEmpty {
                let rejected = rejectedFiles.map {
                    DropFileFilter.Rejected(
                        name: $0.name,
                        kind: DropFileFilter.classify($0.source))
                }
                let guidance = DropFileFilter.guidance(for: rejected)
                    .joined(separator: " ")
                // 本批有文件被拒：warning 指路（不显红色）；
                // 入队时的 info 汇总与本批指路合并时升级
                // 为 warning，不丢任一段。
                if storage.isInstallEntrance {
                    dropNotice = UploadNotice(
                        message: kept.isEmpty
                            ? tr("安装入口只接受 .nsp / .nsz / .xci / .xcz 游戏包，普通文件请传到 1 · SD 卡。")
                                + " " + guidance
                            : trf("已加入 {0} 个游戏包，忽略 {1} 个不相关文件。", kept.count, rejectedFiles.count)
                                + " " + guidance,
                        level: .warning)
                } else {
                    dropNotice = UploadNotice(message: guidance,
                                              level: .warning)
                }
                if let enqueueNotice = pending.dropNotice,
                   let filterNotice = dropNotice,
                   enqueueNotice.message != filterNotice.message {
                    dropNotice = UploadNotice(
                        message: enqueueNotice.message + " "
                            + filterNotice.message,
                        level: .warning)
                }
                log(dropNotice?.message ?? "", level: .warning)
            }
            jobs = kept
            if storage.isInstallEntrance {
                // 安装入口只能往根目录传游戏包、不能建目录：
                // 文件夹里提取出的游戏包必须拍平原文件夹层级，
                // 否则 ensureDirectory 会先 mkdir 被守护进程拒绝，
                // 游戏包根本传不上去（DBIbackend 拖文件夹正常，
                // MTP 安装入口拖文件夹全失败就是这个原因）。
                for index in jobs.indices {
                    jobs[index].relativeDirectories = []
                }
            }
            // 被过滤掉的条目标已跳过（文件夹里有文件被保留
            // 时 queueID 还在 kept 里，不误标）
            let keptIDs = Set(jobs.map(\.queueID))
            setQueueStatus(pending.queueIDs.filter { !keptIDs.contains($0) },
                           .skipped)
            guard !jobs.isEmpty else {
                errorMessage = nil
                uploadNotice = dropNotice ?? UploadNotice(
                    message: tr("没有可上传的文件。"), level: .warning)
                return
            }
        }
        if storage.isInstallEntrance {
            if storage.kind == .nandInstall {
                let confirmed = await askConfirm(
                    title: tr("安装到机身内存？"),
                    message: trf("将把 {0} 个游戏包安装到机身内存。虚拟系统下装机身内存更慢、更不稳，一般建议装到 SD 卡。", jobs.count),
                    confirmTitle: tr("安装到机身内存"), isDestructive: false)
                guard generation == operationGeneration else { return }
                guard confirmed, isOperationCurrent(generation) else {
                    setQueueStatus(pending.queueIDs, .cancelled)
                    return
                }
            }
        }
        if storage.kind == .saves {
            let confirmed = await askConfirm(
                title: tr("恢复存档？"),
                message: tr("上传到存档区即恢复存档，同名文件会被覆盖且无回收站。建议先把现有存档下载备份。确定继续？"),
                confirmTitle: tr("继续恢复"), isDestructive: true)
            guard generation == operationGeneration else { return }
            guard confirmed, isOperationCurrent(generation) else {
                setQueueStatus(pending.queueIDs, .cancelled)
                return
            }
        }

        // 本批开传：清旧错误横幅，拖放提示走 info/warning
        // 通道显示（无提示时一并清掉上一批的残留提示）。
        errorMessage = nil
        uploadNotice = dropNotice
        // 整批口径：总字节/起始时间整批一份，速度不按单文件重置
        batchTotalBytes = jobs.reduce(0) { $0 + $1.size }
        batchCompletedBytes = 0
        transferStartedAt = Date()

        let targetParentID = folder?.id ?? pending.parentID
        // 每个父目录的现有条目缓存（小写名 -> 条目），冲突判断用
        var listings: [UInt32: [String: MTPDaemonItem]] = [:]
        func loadListing(parentID: UInt32) async throws -> [String: MTPDaemonItem] {
            if let cached = listings[parentID] { return cached }
            let collected: [MTPDaemonItem]
            if folder == nil, parentID == currentParentID,
               selectedStorageID == storage.id {
                collected = items
            } else {
                let collector = DaemonItemCollector()
                // 列目录失败必须上抛：吞掉错误会把「读不到」当空目录，
                // 冲突判断全漏，同名文件直接撞守护进程 EXISTS。
                _ = try await daemon.list(storageID: storage.id, parentID: parentID) { item in
                    collector.append(item)
                }
                // 列目录 await 期间被取消：不许再往下走到上传
                try checkOperationCurrent(generation)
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
                // 每层建目录前查取消：取消后排队目录不建、文件不传
                try checkOperationCurrent(generation)
                walked.append(component)
                let key = walked.joined(separator: "/")
                if let known = directoryIDs[key] {
                    parentID = known
                    continue
                }
                let result = try await daemon.mkdir(
                    storageID: storage.id, parentID: parentID, name: component)
                try checkOperationCurrent(generation)
                directoryIDs[key] = result.itemID
                parentID = result.itemID
                if result.existed {
                    _ = try await loadListing(parentID: parentID)
                } else {
                    listings[parentID] = [:]
                }
            }
            return parentID
        }

        var succeeded = 0
        var skipped = 0
        let batchIDs = Set(pending.queueIDs)
        var failed = uploadQueue.filter {
            batchIDs.contains($0.id) && $0.status == .failed
        }.count
        var batchCancelled = false
        var reconnectAfterCancel = false
        var lastFailureMessage: String?
        // 队列条目状态：文件夹展开多 job，全部结束才定最终状态，
        // 失败优先于跳过优先于完成。
        var queueRemaining: [UUID: Int] = [:]
        for job in jobs { queueRemaining[job.queueID, default: 0] += 1 }
        var queueWorst: [UUID: UploadQueueItem.Status] = [:]
        func noteQueueJob(_ job: UploadJob,
                          _ outcome: UploadQueueItem.Status) {
            let rank: [UploadQueueItem.Status: Int] =
                [.done: 0, .skipped: 1, .cancelled: 2, .failed: 3]
            if (rank[outcome] ?? 0) > (rank[queueWorst[job.queueID] ?? .done] ?? 0) {
                queueWorst[job.queueID] = outcome
            }
            queueRemaining[job.queueID, default: 1] -= 1
            if queueRemaining[job.queueID] == 0 {
                setQueueStatus([job.queueID],
                               queueWorst[job.queueID] ?? .done)
            }
        }
        for job in jobs {
            if !isOperationCurrent(generation) {
                batchCancelled = true
                break
            }
            var uploadStarted = false
            if let index = uploadQueue.firstIndex(where: { $0.id == job.queueID }),
               uploadQueue[index].status == .waiting {
                uploadQueue[index].status = .transferring
            }
            do {
                if job.isDirectory {
                    _ = try await ensureDirectory(
                        relativeDirectories: job.relativeDirectories + [job.name])
                    guard generation == operationGeneration else { return }
                    noteQueueJob(job, .done)
                    continue
                }
                let parentID = try await ensureDirectory(
                    relativeDirectories: job.relativeDirectories)
                try checkOperationCurrent(generation)
                var listing = try await loadListing(parentID: parentID)
                try checkOperationCurrent(generation)
                var remoteName = job.name
                var overwrite = MTPOverwriteMode.fail
                if let existing = listing[job.name.lowercased()] {
                    if existing.isDirectory {
                        log(trf("跳过 {0}：设备上有同名文件夹。", job.name), level: .warning)
                        skipped += 1
                        noteQueueJob(job, .skipped)
                        continue
                    }
                    let decision = await askConflict(
                        fileName: job.name, existingSize: existing.size,
                        newSize: job.size)
                    guard generation == operationGeneration else { return }
                    // 冲突弹窗期间被取消（设备消失/quit 等未走
                    // resolveConflict(.stop) 的路径）：用户即使点了
                    // 覆盖也不许再上传。
                    if decision != .stop {
                        try checkOperationCurrent(generation)
                    }
                    switch decision {
                    case .stop:
                        // 停止即停整个队列：排队批一并作废标已取消，
                        // 绝不只停本批、下一批又自己传起来。
                        // 例外：suspend 打断时由它 resolve 的 stop
                        // 不作废排队批，根目录批保留待恢复后续传。
                        batchCancelRequested = true
                        if !uploadQueueInterruptRequested {
                            discardPendingUploads(status: .cancelled)
                        }
                        noteQueueJob(job, .cancelled)
                        continue
                    case .skip:
                        skipped += 1
                        batchCompletedBytes += job.size
                        noteQueueJob(job, .skipped)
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
                    noteQueueJob(job, .skipped)
                    continue
                }
                guard let staging = daemon.stagingDirectory else {
                    throw MTPDaemonError(code: "IO_ERROR", message: tr("暂存目录不可用。"))
                }
                let stagingName = "upload-\(UUID().uuidString)"
                let stagedURL = staging.appendingPathComponent(stagingName)
                // defer 必须在拷贝前登记：拷贝失败/中途取消时
                // 半成品暂存文件也要清掉，绝不漏在暂存目录。
                defer { try? FileManager.default.removeItem(at: stagedURL) }
                transfer = TransferState(title: trf("正在准备 {0}…", remoteName),
                                         sent: batchCompletedBytes,
                                         total: batchTotalBytes,
                                         startedAt: transferStartedAt ?? Date())
                try await Task.detached {
                    try FileManager.default.copyItem(at: job.source, to: stagedURL)
                }.value
                // 暂存拷贝期间用户可能已取消：拷贝完先查取消再上传，
                // 绝不把已取消的文件又传上去。
                try checkOperationCurrent(generation)
                transfer = TransferState(title: trf("上传 {0}", remoteName),
                                         sent: batchCompletedBytes,
                                         total: batchTotalBytes,
                                         startedAt: transferStartedAt ?? Date())
                uploadStarted = true
                let result = try await daemon.upload(
                    storageID: storage.id, parentID: parentID, name: remoteName,
                    stagingName: stagingName, size: job.size, overwrite: overwrite
                ) { [weak self] sent, total in
                    Task { @MainActor in
                        self?.updateTransfer(sent: sent, total: total,
                                             generation: generation)
                    }
                }
                guard generation == operationGeneration else { return }
                batchCompletedBytes += job.size
                noteQueueJob(job, result.skipped ? .skipped : .done)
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
                guard generation == operationGeneration else { return }
                let daemonError = error as? MTPDaemonError
                if daemonError?.isCancelled == true
                    || daemonError?.isDeviceGone == true
                    || batchCancelRequested {
                    // 用户取消：守护进程正常会在进程内恢复连接并回
                    // CANCELLED，保持已连接；只有恢复失败才回
                    // DEVICE_GONE，此时守护进程仍在，下方自动重连
                    // （不用再输管理员密码）。DEVICE_GONE 本身就是
                    // 设备消失的证据，不等探活回调/取消标记先到：
                    // 回调与上传错误谁先到不定，错误先到时若按会话
                    // 失败停在 failed，后到的回调又被 phase 守卫
                    // 挡掉，保留批永远等不到自动重连复验。统一走
                    // 断开+重连，状态口径与回调先到一致（已取消）。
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
                        // 重连后 item_id 全变：排队批里锁定的子目录
                        // parentID 已陈旧，作废标失败，绝不拿旧 ID 传。
                        if discardPendingUploads(status: .failed,
                                                 staleParentOnly: true) > 0 {
                            log(tr("设备已断开，排队中锁定子目录的上传已作废，请重连后重新拖放。"),
                                level: .warning)
                        }
                        revokeSuspendTrust()
                        reconnectAfterCancel = daemon.isRunning
                            && !autoReconnectSuppressed
                            && generation == operationGeneration
                    }
                    break
                }
                failed += 1
                noteQueueJob(job, .failed)
                var message = daemonError?.message ?? error.localizedDescription
                if storage.isInstallEntrance {
                    installEntranceUploadFailed = true
                    message += dbiTitleModeFailureHint
                }
                errorMessage = message
                lastFailureMessage = message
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
            // 本批没传完的条目（当前+排队）标已取消，已完成的不动
            for index in uploadQueue.indices
            where pending.queueIDs.contains(uploadQueue[index].id)
                && (uploadQueue[index].status == .waiting
                    || uploadQueue[index].status == .transferring) {
                uploadQueue[index].status = .cancelled
            }
        }
        if !batchCancelled {
            // 会话级失败停批等路径下没轮到的条目算失败，
            // 汇总数量才对得上总数。
            for index in uploadQueue.indices
            where pending.queueIDs.contains(uploadQueue[index].id)
                && (uploadQueue[index].status == .waiting
                    || uploadQueue[index].status == .transferring) {
                uploadQueue[index].status = .failed
            }
        }
        if batchCancelled {
            log(trf("已取消：已完成 {0} 个（已保留），其余未传。", succeeded),
                level: .warning)
        } else if succeeded > 0 || skipped > 0 || failed > 0 {
            log(trf("上传完成：成功 {0}，跳过 {1}，失败 {2}。", succeeded, skipped, failed),
                level: failed > 0 ? .warning : .info)
        }
        // 先清传输显示再刷新列表：刷新慢/卡住也不能让界面停在
        // 「正在传输」。
        transfer = nil
        isCancellingTransfer = false
        cancelTransferPrompt = false
        // 已被强制接管（suspend 超时等）的旧批不许再刷新/重连。
        guard generation == operationGeneration else { return }
        // 重连/刷新前先释放 busy：busy 占着重连，connect 的初始
        // 选分区会被 selectStorage 的 busy 守卫挡掉，换卡后选中
        // 分区不存在、文件列表空。批间窗口不靠 busy 挡人——
        // isProcessingUploadQueue 还在，导航/删除/下载/选分区
        // 都被它挡住，不与下一批并发；defer 的迟到释放凭代次
        // 不匹配自动作废。
        finishTransferOperation(generation: generation)
        if reconnectAfterCancel, !autoReconnectSuppressed {
            // 取消后会话恢复失败但守护进程还在：自动重连恢复浏览，
            // 不用再输管理员密码；设备不在时 connect 前置检测会
            // 直接停在未连接，也不弹密码。
            log(tr("正在自动重新连接…"), level: .warning)
            await connect()
            return
        }
        // 会话已重开：pending.parentID 是旧会话 ID，绝不拿它
        // 刷新列表；目录重解析由 handleSessionReopened 负责，
        // 作废提示也由它恢复显示，这里不覆盖。
        guard epochAtStart == sessionEpoch else { return }
        let token = uploadQueueToken
        if folder == nil, isConnected, selectedStorageID == storage.id,
           currentParentID == pending.parentID {
            await listCurrent()
            guard uploadQueueToken == token else { return }
        }
        await refreshStorages()
        guard uploadQueueToken == token else { return }
        // 刷新列表会清 errorMessage：失败原因（含完整高内存模式（Title Mode）提示）恢复显示。
        if let lastFailureMessage { errorMessage = lastFailureMessage }
    }

    private func updateTransfer(sent: UInt64, total: UInt64, generation: Int) {
        // 进度回调带操作代次：旧批迟到的进度不许写进新批的
        // 传输状态；已取消的批也不再更新。
        guard generation == operationGeneration, !batchCancelRequested,
              var current = transfer else { return }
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
        guard let storage = currentStorage, isConnected, !isBusyOperation,
              !isProcessingUploadQueue, suspendInProgressCount == 0
        else { return }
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
            if !isOperationCurrent(generation) {
                batchCancelled = true
                break
            }
            do {
                succeeded += try await downloadItem(
                    item, into: destination, generation: generation)
            } catch {
                let daemonError = error as? MTPDaemonError
                if daemonError?.isCancelled == true
                    || daemonError?.isDeviceGone == true
                    || batchCancelRequested {
                    // 与上传同口径：DEVICE_GONE 不等探活回调先到，
                    // 统一走断开+自动重连，不停在 failed。
                    // 守护进程取消详情原样记日志，不丢弃。
                    batchCancelled = true
                    log(daemonError?.message ?? tr("下载已取消。"), level: .warning)
                    if daemonError?.isDeviceGone == true {
                        phase = .disconnected
                        clearDeviceDetailData()
                        storages = []
                        items = []
                        revokeSuspendTrust()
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

    /// 设备端文件名落盘校验：设备返回的名字不可信，`../`、路径
    /// 分隔符、`.`/`..` 等一律拒绝，绝不让下载写出目标目录。
    /// 先过与上传同一套文件名校验，再验落点父目录确为目标目录
    /// （双保险，防 appendingPathComponent 的路径穿越语义）。
    nonisolated static func validatedDownloadURL(directory: URL,
                                                 deviceName: String) throws -> URL {
        if let invalid = MTPFileNameValidator.validate(deviceName) {
            throw MTPDaemonError(
                code: "INVALID_NAME",
                message: trf("设备端文件名不合法，已拒绝下载：{0}（{1}）",
                             deviceName, invalid))
        }
        let url = directory.appendingPathComponent(deviceName)
        guard url.standardizedFileURL.deletingLastPathComponent().path
                == directory.standardizedFileURL.path else {
            throw MTPDaemonError(
                code: "INVALID_NAME",
                message: trf("设备端文件名不合法，已拒绝下载：{0}", deviceName))
        }
        return url
    }

    private func downloadItem(_ item: MTPDaemonItem, into directory: URL,
                              generation: Int) async throws -> Int {
        try checkOperationCurrent(generation)
        // 文件与文件夹都先验名再落盘/建目录，子条目递归时逐个验
        let localURL = try Self.validatedDownloadURL(
            directory: directory, deviceName: item.name)
        if item.isDirectory {
            try FileManager.default.createDirectory(
                at: localURL, withIntermediateDirectories: true)
            let collector = DaemonItemCollector()
            _ = try await daemon.list(storageID: item.storageID, parentID: item.id) { child in
                collector.append(child)
            }
            var count = 0
            let children = collector.items
            for child in children {
                if !isOperationCurrent(generation) { break }
                count += try await downloadItem(
                    child, into: localURL, generation: generation)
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
        try checkOperationCurrent(generation)
        _ = try await daemon.download(itemID: item.id, stagingName: stagingName) {
            [weak self] sent, total in
            Task { @MainActor in
                self?.updateTransfer(sent: sent, total: total,
                                     generation: generation)
            }
        }
        try checkOperationCurrent(generation)
        let itemName = item.name
        let moveCancel = CancelFlagBox()
        activeDownloadMoveCancel = moveCancel
        defer {
            if activeDownloadMoveCancel === moveCancel {
                activeDownloadMoveCancel = nil
            }
        }
        let finalName: String = try await Task.detached(priority: .userInitiated) {
            if moveCancel.isCancelled { throw CancellationError() }
            let existingNames = Set((try? FileManager.default.contentsOfDirectory(
                atPath: directory.path)) ?? [])
            let name = Self.uniqueName(itemName, existing: existingNames)
            // 改名后的落点同样验一遍（长度等），不直接拼路径
            let finalURL = try Self.validatedDownloadURL(
                directory: directory, deviceName: name)
            if moveCancel.isCancelled { throw CancellationError() }
            do {
                try FileManager.default.moveItem(at: stagedURL, to: finalURL)
            } catch {
                try FileManager.default.copyItem(at: stagedURL, to: finalURL)
            }
            return name
        }.value
        try checkOperationCurrent(generation)
        batchCompletedBytes += item.size
        log(trf("已下载 {0}。", finalName))
        return 1
    }

    // MARK: - 删除

    func requestDelete(items deleteItems: [MTPDaemonItem]) async {
        guard let storage = currentStorage, isConnected, !isBusyOperation,
              !isProcessingUploadQueue, suspendInProgressCount == 0
        else { return }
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
                guard isDeleteCurrent(generation) else { return }
                let scanned = try await scanForDelete(item, generation: generation)
                // 扫描 await 期间被取消、或取消后已开新删除：
                // 旧扫描结果作废，绝不覆盖新弹窗/新占位。
                guard isDeleteCurrent(generation) else { return }
                prompt.fileCount += scanned.files
                prompt.folderCount += scanned.folders
                prompt.totalBytes += scanned.bytes
            }
            guard isDeleteCurrent(generation) else { return }
            prompt.phase = .confirm
            deletePrompt = prompt
        } catch {
            guard isDeleteCurrent(generation) else { return }
            prompt.phase = .failed(
                (error as? MTPDaemonError)?.message ?? error.localizedDescription)
            deletePrompt = prompt
        }
    }

    private func releaseDeletePlaceholder(generation: Int? = nil) {
        guard let current = deleteOperationGeneration else { return }
        // 带代次时只有占位拥有者能释放，旧操作迟到收尾不许
        // 把新删除的占位/busy 清掉。
        if let generation, generation != current { return }
        deleteOperationGeneration = nil
        finishTransferOperation(generation: current)
    }

    private func scanForDelete(_ item: MTPDaemonItem, generation: Int) async throws
        -> (files: Int, folders: Int, bytes: UInt64) {
        guard isDeleteCurrent(generation) else {
            throw MTPDaemonError(code: "CANCELLED", message: tr("已取消。"))
        }
        if !item.isDirectory {
            return (1, 0, item.size)
        }
        let collector = DaemonItemCollector()
        _ = try await daemon.list(storageID: item.storageID, parentID: item.id) { child in
            collector.append(child)
        }
        guard isDeleteCurrent(generation) else {
            throw MTPDaemonError(code: "CANCELLED", message: tr("已取消。"))
        }
        let children = collector.items
        var result = (files: 0, folders: 1, bytes: UInt64(0))
        for child in children {
            guard isDeleteCurrent(generation) else {
                throw MTPDaemonError(code: "CANCELLED", message: tr("已取消。"))
            }
            let scanned = try await scanForDelete(child, generation: generation)
            result.files += scanned.files
            result.folders += scanned.folders
            result.bytes += scanned.bytes
        }
        return result
    }

    func confirmDelete() async {
        guard isConnected, suspendInProgressCount == 0,
              var prompt = deletePrompt, prompt.phase == .confirm,
              let generation = deleteOperationGeneration,
              isDeleteCurrent(generation) else { return }
        let epochAtStart = sessionEpoch
        prompt.phase = .deleting
        deletePrompt = prompt
        do {
            var deleted = 0
            for item in prompt.items {
                // 取消停整批：不再删后面的条目
                if deleteCancelRequested { break }
                let baseCount = deleted
                deleted += try await daemon.delete(itemID: item.id, recursive: true) {
                    [weak self] count in
                    Task { @MainActor in
                        // 进度回调带删除代次：旧删除迟到的进度
                        // 不许写进新删除弹窗。
                        guard let self,
                              self.deleteOperationGeneration == generation,
                              self.deletePrompt?.phase == .deleting
                        else { return }
                        self.deletePrompt?.deletedCount = baseCount + count
                    }
                }
                guard deleteOperationGeneration == generation else { return }
                log(trf("已删除 {0}。", item.name))
            }
            guard deleteOperationGeneration == generation else { return }
            deletePrompt = nil
            if deleteCancelRequested {
                log(trf("删除已取消，共删除 {0} 项。", deleted), level: .warning)
            } else {
                log(trf("删除完成，共 {0} 项。", deleted))
            }
            releaseDeletePlaceholder(generation: generation)
            // 会话已重开时目录重解析由 handleSessionReopened
            // 负责，不拿旧 parentID 刷新。
            guard epochAtStart == sessionEpoch else { return }
            await listCurrent()
            await refreshStorages()
        } catch {
            guard deleteOperationGeneration == generation else { return }
            if deleteCancelRequested
                || (error as? MTPDaemonError)?.isCancelled == true {
                deletePrompt = nil
                log(tr("删除已取消。"), level: .warning)
                releaseDeletePlaceholder(generation: generation)
                if epochAtStart == sessionEpoch { await listCurrent() }
                return
            }
            // 反馈留在弹窗内，不关弹窗；占位等用户关闭弹窗才释放
            prompt.phase = .failed(
                (error as? MTPDaemonError)?.message ?? error.localizedDescription)
            deletePrompt = prompt
            if case .failed(let message) = prompt.phase {
                log(trf("删除失败：{0}", message), level: .error)
            }
            if epochAtStart == sessionEpoch { await listCurrent() }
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
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0,
              namePrompt == nil else { return }
        namePrompt = NamePrompt(kind: .createFolder, text: "")
    }

    func beginRename(_ item: MTPDaemonItem) {
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0,
              namePrompt == nil else { return }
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
        guard !isBusyOperation, !isProcessingUploadQueue,
              suspendInProgressCount == 0 else { return }
        let generation = beginBusyOperation()
        let connection = connectGeneration
        let epoch = sessionEpoch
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
            guard connection == connectGeneration,
                  epoch == sessionEpoch else { return }
            namePrompt = nil
            await listCurrent()
        } catch {
            guard connection == connectGeneration,
                  epoch == sessionEpoch else { return }
            // 失败原因显示在弹窗内
            prompt.isWorking = false
            prompt.error = (error as? MTPDaemonError)?.message ?? error.localizedDescription
            namePrompt = prompt
        }
    }

    // MARK: - 工具

    /// 同名时生成「名称 2.扩展名」「名称 3.扩展名」…
    nonisolated static func uniqueName(_ name: String, existing: Set<String>) -> String {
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
