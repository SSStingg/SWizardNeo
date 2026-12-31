import Foundation
import Localization
import AppKit
#if canImport(Darwin)
import Darwin
#endif
import Installer
import DBIProtocol

/// hekate USB Mass Storage 卷识别：可移除/可弹出卷中，卷名 SWITCH SD，
/// 或根目录同时含 atmosphere 与 bootloader。内置盘哪怕目录结构像
/// SD 卡备份也不认——hekate 挂出来的必然是可移除卷。
struct HekateVolumeCandidate: Equatable, Sendable {
    var name: String
    var path: String
    var childNames: Set<String>
    var isRemovable: Bool
    var isEjectable: Bool
    /// 卷标识（volumeIdentifierKey），同一张卡重挂到不同路径时靠它认身份。
    var volumeUUID: String?

    var isSwitchSDName: Bool {
        name.trimmingCharacters(in: .whitespaces).uppercased() == "SWITCH SD"
    }
}

enum HekateVolumeDetector {
    static func isSwitchSD(_ candidate: HekateVolumeCandidate) -> Bool {
        guard candidate.isRemovable || candidate.isEjectable else {
            return false
        }
        if candidate.isSwitchSDName { return true }
        let lowered = Set(candidate.childNames.map { $0.lowercased() })
        return lowered.contains("atmosphere") && lowered.contains("bootloader")
    }

    /// 优先保持当前卷（身份相同就不跳到另一张卡），其次卷名精确
    /// 匹配 SWITCH SD，最后目录结构匹配。
    static func pick(_ candidates: [HekateVolumeCandidate],
                     preferringUUID: String? = nil,
                     preferringPath: String? = nil) -> HekateVolumeCandidate? {
        let matches = candidates.filter(isSwitchSD)
        if let preferringUUID,
           let current = matches.first(where: { $0.volumeUUID == preferringUUID }) {
            return current
        }
        if let preferringPath,
           let current = matches.first(where: { $0.path == preferringPath }) {
            return current
        }
        return matches.first(where: \.isSwitchSDName) ?? matches.first
    }
}

struct HekateVolume: Equatable, Sendable {
    var url: URL
    var name: String
    var totalBytes: UInt64
    var freeBytes: UInt64
    var volumeUUID: String?
    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(totalBytes - min(freeBytes, totalBytes)) / Double(totalBytes))
    }

    /// 同一张卡：都有 UUID 时比 UUID（路径变了也算同一张），
    /// 否则退回比路径。
    func isSameVolume(as other: HekateVolume) -> Bool {
        if let volumeUUID, let otherUUID = other.volumeUUID {
            return volumeUUID == otherUUID
        }
        return url.standardizedFileURL.path
            == other.url.standardizedFileURL.path
    }
}

struct HekateLocalItem: Identifiable, Equatable, Sendable {
    var url: URL
    var name: String
    var isDirectory: Bool
    var size: UInt64
    var modificationDate: Date?
    var id: URL { url }
}

/// SD 卡文件名校验（FAT32/exFAT 规则，界面先拦）：
/// 非法字符、控制字符、尾点/尾空格、保留设备名、单分量长度。
enum HekateFileNameValidator {
    private static let reservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5",
        "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5",
        "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    /// 合法返回 nil，否则返回中文原因。
    static func validate(_ name: String) -> String? {
        if name.isEmpty { return tr("名称不能为空") }
        if name == "." || name == ".." { return tr("名称不能是 . 或 ..") }
        // FAT32 长文件名 / exFAT 单分量上限 255 个 UTF-16 字符
        if name.utf16.count > 255 { return tr("名称太长（超过 255 个字符）") }
        let illegal: Set<Character> = ["/", "\\", "<", ">", ":", "\"", "|", "?", "*"]
        if name.contains(where: { illegal.contains($0) }) {
            return tr("名称包含非法字符 / \\ < > : \" | ? *")
        }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return tr("名称包含控制字符")
        }
        if name.hasSuffix(".") || name.hasSuffix(" ") {
            return tr("名称不能以点或空格结尾")
        }
        let stem = name.split(separator: ".", maxSplits: 1).first
            .map(String.init) ?? name
        if reservedNames.contains(stem.uppercased()) {
            return trf("「{0}」是 FAT 保留设备名，不能用作文件名", stem)
        }
        return nil
    }
}

/// 线程安全拷贝进度累加器：后台拷贝线程加，主线程轮询读。
final class CopyProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func add(_ chunk: UInt64) {
        lock.lock(); value += chunk; lock.unlock()
    }
    var total: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// 线程安全取消标志：后台收集任务轮询，主线程置位。
final class TransferCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// 阻塞等待看门狗（纯逻辑可测）：进度/心跳持续推进就绝不
/// 误杀正常大文件拷贝；无进展先警告、到 stallAfter 请求
/// 取消，取消后 graceAfterCancel 内 worker 仍不退出就放弃
/// 等待（等待真正结束，worker 本身靠写计数闸门挡住新写
/// 操作与弹出，直到它真退出）。用户主动取消同样起宽限
/// 计时，阻塞在系统调用里的 worker 不会让界面无限等。
struct StallWatchdog {
    enum Decision: Equatable {
        case waiting
        case warn
        case requestCancel
        case abandon
    }

    let warnAfter: TimeInterval
    let stallAfter: TimeInterval
    let graceAfterCancel: TimeInterval
    private var lastProgress: UInt64 = 0
    private var lastProgressAt: Date
    private var warned = false
    private var cancelRequestedAt: Date?

    init(now: Date = Date(), warnAfter: TimeInterval = 10,
         stallAfter: TimeInterval = 60,
         graceAfterCancel: TimeInterval = 30) {
        self.warnAfter = warnAfter
        self.stallAfter = stallAfter
        self.graceAfterCancel = graceAfterCancel
        lastProgressAt = now
    }

    mutating func evaluate(now: Date, progress: UInt64,
                           isCancelled: Bool) -> Decision {
        if progress != lastProgress {
            lastProgress = progress
            lastProgressAt = now
            warned = false
            // 取消后仍有进展说明 worker 在收尾，宽限重新计，
            // 不在它快退出时放弃等待去并发回滚。
            if cancelRequestedAt != nil {
                cancelRequestedAt = isCancelled ? now : nil
            }
            return .waiting
        }
        if isCancelled, cancelRequestedAt == nil {
            cancelRequestedAt = now
        }
        if let cancelAt = cancelRequestedAt,
           now.timeIntervalSince(cancelAt) >= graceAfterCancel {
            return .abandon
        }
        let stalledFor = now.timeIntervalSince(lastProgressAt)
        if cancelRequestedAt == nil, stalledFor >= stallAfter {
            cancelRequestedAt = now
            return .requestCancel
        }
        if !warned, stalledFor >= warnAfter {
            warned = true
            return .warn
        }
        return .waiting
    }
}

/// 线程安全写操作 in-flight 计数：后台 worker 真正退出
/// 才减（取消后界面先复位、worker 还在写时计数仍 >0），
/// 安全弹出据此等真收尾，不等界面状态。
final class InFlightCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func begin() { lock.withLock { count += 1 } }
    func end() { lock.withLock { count = max(0, count - 1) } }
    var current: Int { lock.withLock { count } }
}

/// 日志回调的 Sendable 盒：后台 worker（半成品清理失败、
/// 清扫残留）也要记活动日志，回调本身由 AppState 跳回
/// 主线程，跨线程调用安全。
final class LogHandlerBox: @unchecked Sendable {
    private let handler: (String, LogLevel) -> Void
    init(_ handler: @escaping (String, LogLevel) -> Void) {
        self.handler = handler
    }
    func log(_ message: String, _ level: LogLevel) {
        handler(message, level)
    }
}

/// 只 resume 一次的 continuation 盒：看门狗竞速用，
/// 工作线程与超时计时谁先到谁赢，后到者丢弃。
final class OnceResumeBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?

    init(_ continuation: CheckedContinuation<Value?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// 后台拷贝结果盒：拷贝线程写，主线程轮询读，
/// 不 await 拷贝任务本身（阻塞 I/O 挂住时界面仍能取消复位）。
enum CopyOutcome: Sendable {
    case success
    case cancelled
    case failure(String)
}

final class CopyOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: CopyOutcome?

    func set(_ outcome: CopyOutcome) {
        lock.lock()
        self.outcome = outcome
        lock.unlock()
    }

    var value: CopyOutcome? {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }
}

/// Hekate USB 模式状态：SD 卡被 hekate 挂成 U 盘后直接本地读写，
/// 不用管理员密码。浏览/上传/下载/新建/改名/删除/冲突弹窗与
/// MTP 文件管理一致，传输中切换模式由 AppState 拦截。
@Observable
@MainActor
final class HekateUSBState {
    struct TransferState: Equatable {
        var title: String
        var sent: UInt64
        var total: UInt64
        var startedAt: Date
        var fraction: Double {
            total > 0 ? min(1, Double(sent) / Double(total)) : 0
        }
        func elapsed(at now: Date) -> TimeInterval {
            max(0, now.timeIntervalSince(startedAt))
        }
        func averageBytesPerSecond(at now: Date) -> Double {
            let seconds = elapsed(at: now)
            return seconds > 0.5 ? Double(sent) / seconds : 0
        }

        /// 瞬时速度（指数平滑），与平均速度同一口径四模式统一。
        var instantBytesPerSecond: Double = 0
        var lastProgressAt: Date = Date()
        private var lastSampleSent: UInt64 = 0
        private var lastSampleAt: Date = Date()

        init(title: String, sent: UInt64, total: UInt64, startedAt: Date) {
            self.title = title
            self.sent = sent
            self.total = total
            self.startedAt = startedAt
        }

        mutating func noteSent(_ newSent: UInt64, at now: Date = Date()) {
            if newSent != sent { lastProgressAt = now }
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

    enum ConflictDecision: Equatable {
        case skip, keepBoth, replace, stop
    }

    struct NamePrompt: Equatable, Sendable {
        var title: String
        var text: String
        var error: String?
        var target: URL?
    }

    struct DeletePrompt: Equatable, Sendable {
        var items: [HekateLocalItem]
        var fileCount: Int
        var folderCount: Int
        var totalBytes: UInt64
        /// 统计时捕获的卷身份：统计/确认期间换卡（同挂载路径）
        /// 时靠它识别，旧弹窗不得在新卡上复活或执行。
        var volumeURL: URL? = nil
        var volumeUUID: String? = nil
        /// 统计时捕获的条目身份（路径 → 设备:inode）：卷 UUID
        /// 拿不到时卷身份只能比路径，同路径换卡/同名条目被
        /// 替换都靠它识别，确认删除前逐项核对，不误删新条目
        /// 也不误报已删除。
        var itemIdentities: [String: String] = [:]
    }

    struct ConflictPrompt: Equatable {
        var fileName: String
        var existingSize: UInt64
        var newSize: UInt64
        /// 现有同名条目是文件夹：替换等于递归删掉整个文件夹，
        /// 必须再二次确认，且不吃「应用于全部」。
        var existingIsDirectory: Bool = false
        var applyToAll: Bool = false
    }

    /// 文件撞目录选「替换」后的二次确认（递归删除整个文件夹）。
    struct ReplaceDirectoryPrompt: Equatable {
        var fileName: String
        var fileCount: Int
        var folderCount: Int
        var totalBytes: UInt64
    }

    private static let showHiddenFilesKey = "swizard.hekateUSB.showHiddenFiles"

    private(set) var volume: HekateVolume?
    private(set) var currentURL: URL?
    private(set) var items: [HekateLocalItem] = []
    var selection: Set<URL> = []
    var filterText = ""
    var showHiddenFiles: Bool {
        didSet { preferences.set(showHiddenFiles, forKey: Self.showHiddenFilesKey) }
    }
    var transfer: TransferState?
    private(set) var isCancellingTransfer = false
    private(set) var isEjecting = false
    var errorMessage: String?
    var namePrompt: NamePrompt?
    var deletePrompt: DeletePrompt?
    var conflictPrompt: ConflictPrompt?
    var replaceDirectoryPrompt: ReplaceDirectoryPrompt?
    var cancelTransferPrompt = false
    var ejectConfirmPrompt = false

    /// 一键升级预览：删什么、放什么、保留什么，确认后才执行。
    struct UpgradePreview: Equatable, Sendable {
        var packURL: URL
        var volumeURL: URL
        var volumeUUID: String? = nil
        var plan: SDCardUpgradePlan
        var installFileCount: Int
        var installBytes: UInt64
        /// 金手指合并时因旧文件已存在而跳过的新文件数。
        var skippedContentsCount: Int
        /// 升级前自动备份规模（将删除旧文件，校验通过才删）。
        var backupFileCount: Int = 0
        var backupBytes: UInt64 = 0
        /// 预览生成时绑定的写纪元：之后任何写操作开始/完成
        /// 纪元都会变，确认时对不上就作废预览，绝不拿
        /// 陈旧清单删新文件。
        var writeEpoch: Int = 0
    }

    var upgradePreview: UpgradePreview?
    var upgradeConfirmPrompt = false
    /// 第二次确认（危险提示）：第一遍确认后还要再确认一次，
    /// 明说一键升级大气层有损坏系统的风险，确认后才执行。
    var upgradeDangerConfirmPrompt = false
    /// 一键升级成功后弹窗，可直接安全弹出 SD 卡；失败/取消不弹。
    var upgradeCompletedPrompt = false
    /// 最近一次一键升级的自动备份（Backup-日期时间，在 Mac 上）。
    var lastUpgradeBackup: UpgradeBackupInfo?
    /// 安全弹出成功后弹备份清理窗：备份文件夹链接可点开，
    /// 确认开机正常后可自行删除。
    var backupCleanupPrompt = false
    private var pendingBackupCleanupAfterEject = false
    /// 一键升级执行中：取消不直接复位界面，改走自动回滚；
    /// 回滚中取消无效，必须等回滚完成。
    private(set) var isUpgradeExecuting = false
    private(set) var isUpgradeRollingBack = false
    /// 升级窗口当前步（1-6），nil 不显示升级窗口。
    private(set) var upgradeStage: Int?
    /// 重连检测到未完成升级：弹窗让用户选继续或回滚。
    struct UpgradeResumePrompt: Equatable, Sendable {
        var stage: Int
        var reason: String?
        var packName: String
    }
    var upgradeResumePrompt: UpgradeResumePrompt?
    /// 中断提示弹窗（原因分类，简洁文案）。
    var upgradeInterruptionPrompt: String?
    /// 30 秒无进展时升级窗口显示的慢提示（仍在等待）。
    private(set) var upgradeSlowHint = false
    private var pendingResumeJournal: UpgradeStagingEngine.Journal?
    private var pendingResumeStage = 1
    /// 续做弹窗挂起时绑定的卷身份：弹窗期间换卡靠它
    /// 识别并清弹窗重检；同卡重挂新路径只迁移路径
    /// 不误清。执行续做/回滚前还要过 journal 身份校验。
    private var pendingResumeVolumeURL: URL?
    private var pendingResumeVolumeUUID: String?
    private var resumeCheckedVolumePath: String?
    /// 重连检测代次：异步检测结果回来代次对不上（期间
    /// 换卡/消失/同卡重挂）直接丢弃，旧结果不落新卡。
    private var resumeCheckGeneration = 0
    /// 中止/回滚等后台 worker 的有界等待秒数（测试可调小）。
    var upgradeWorkerWaitSeconds: TimeInterval = 30
    /// 测试注入备份根目录；nil 用默认 Application Support。
    var upgradeBackupRootOverride: URL?
    private var pendingUpgradeJobs: [CopyJob] = []
    private var pendingUpgradeDirectories: [URL] = []
    private var pendingUpgradeDeleteURLs: [URL] = []

    var isConnected: Bool { volume != nil }
    var isTransferring: Bool { transfer != nil }

    var visibleItems: [HekateLocalItem] {
        items.filter { item in
            if !showHiddenFiles, item.name.hasPrefix(".") { return false }
            if !filterText.isEmpty,
               !item.name.localizedCaseInsensitiveContains(filterText) { return false }
            return true
        }
    }

    var hiddenItemCount: Int {
        items.filter { $0.name.hasPrefix(".") }.count
    }

    var selectedItems: [HekateLocalItem] {
        visibleItems.filter { selection.contains($0.url) }
    }

    /// 全选目标：根目录默认不勾 switch/Nintendo/emuMMC
    /// （升级保留文件夹）；全选后仍可手动勾保留文件夹。
    var selectAllVisibleItems: [HekateLocalItem] {
        visibleItems.filter {
            !SDCardKeepHint.isKeepFolder(
                name: $0.name, isDirectory: $0.isDirectory,
                isRoot: pathComponents.isEmpty)
        }
    }

    var visibleSelectionState: VisibleSelectionState {
        let targets = selectAllVisibleItems
        let selectedTargets = targets.filter { selection.contains($0.url) }.count
        if !targets.isEmpty, selectedTargets == targets.count { return .all }
        return selectedItems.isEmpty ? .none : .some
    }

    var selectedVisibleCount: Int { selectedItems.count }

    /// 面包屑：相对卷根的路径分量。
    var pathComponents: [String] {
        guard let volume, let currentURL else { return [] }
        let root = Self.canonicalPath(volume.url)
        let current = Self.canonicalPath(currentURL)
        guard current.hasPrefix(root + "/") else { return [] }
        return current.dropFirst(root.count)
            .split(separator: "/").map(String.init)
    }

    /// 路径边界：URL 必须落在当前卷根之内（含根本身）。
    /// 先标准化并解析符号链接再比，且前缀必须带分隔符，
    /// 避免 /Volumes/SWITCH SD2 被误判为在 /Volumes/SWITCH SD 内。
    func isWithinVolume(_ url: URL) -> Bool {
        guard let volume else { return false }
        return Self.isWithinVolume(url, volumeURL: volume.url)
    }

    nonisolated static func isWithinVolume(_ url: URL, volumeURL: URL) -> Bool {
        let root = canonicalPath(volumeURL)
        let path = canonicalPath(url)
        return path == root || path.hasPrefix(root + "/")
    }

    nonisolated static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    var currentPathDisplay: String {
        guard let volume else { return tr("未连接") }
        return ([volume.name] + pathComponents).joined(separator: " / ")
    }

    var canGoUp: Bool { !pathComponents.isEmpty }
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []

    private let preferences: PreferencesStore
    private let logHandler: (String, LogLevel) -> Void
    private let logBox: LogHandlerBox
    private var monitorTask: Task<Void, Never>?
    /// 卷扫描在后台跑且不重入：同步扫卷（读每个可移除卷根目录）
    /// 在主线程每秒执行，慢速 FAT 卡会把界面和文件面板拖到转圈。
    private var isScanningVolumes = false
    private var refreshGeneration = 0
    /// 已报告过的 .swz-backup-* 残留路径（旧格式、原位
    /// 已有同名条目等保留未删的，防每次刷新刷屏）。
    private var reportedBackupResidues: Set<String> = []
    private var manualRefreshGeneration = -1
    private enum NamePromptResult: Sendable { case success(String), failure(String) }
    private var cancelRequested = false
    /// 后台收集任务读的取消标志（线程安全）。
    private var activeCancelFlag: TransferCancelFlag?
    /// 传输代次：取消时立即递增并复位界面，旧传输的后台结果
    /// 回来发现代次对不上就丢弃，不复活已取消的传输状态。
    private var transferGeneration = 0
    /// 后台写操作还没真退出的数量（拷贝 worker、raceBlocking
    /// 写操作、删除/改名/建目录）：取消后界面已复位，
    /// 但弹出 SD 卡仍须等它真正收尾（文件句柄关掉）。
    private let writeCounter = InFlightCounter()
    var writeInFlight: Int { writeCounter.current }
    /// 写纪元：任何语义写操作（拷贝/升级执行/删除/新建/
    /// 改名）开始与完成各递增一次。删除统计与升级预览
    /// 捕获它，期间有写开始或完成就作废，防陈旧统计/
    /// 清单在已被改动的树上执行。
    private(set) var writeEpoch = 0
    /// 删除请求代次：连点删除时只有最后一次统计能弹窗，
    /// 旧统计迟到直接丢弃，不覆盖新弹窗。
    private var deleteRequestGeneration = 0

    private func noteWriteStarted() {
        writeEpoch += 1
        invalidateUpgradePreviewForWrite()
    }

    private func noteWriteFinished() {
        writeEpoch += 1
        invalidateUpgradePreviewForWrite()
    }

    /// 写操作开始/完成即作废升级预览：卡上文件已被改动，
    /// 预览的删除/放入清单随即陈旧。升级执行自身开始时
    /// 预览已被确认消费（nil），不会误伤。
    private func invalidateUpgradePreviewForWrite() {
        guard upgradePreview != nil else { return }
        cancelUpgradePreview()
        logHandler(tr("[Hekate USB] 一键升级预览已作废：SD 卡有新的写操作，请重新选择整合包生成预览。"), .warning)
    }

    /// 后台写未收尾闸门：一键升级/拷贝的删除、建目录等阶段
    /// 超时或取消后界面已复位（transfer == nil），但 tracked
    /// worker 还在后台删/拷同一棵树。此时放行任何新写操作，
    /// 旧 worker 都可能把新文件一并删掉。writeInFlight > 0
    /// 一律拒绝新写操作（调用方须先过 transfer/isEjecting
    /// 检查，保留原有提示口径），界面报错 + 日志双反馈。
    /// 返回 true 表示已拒绝。入口与 writeCounter.begin()
    /// 之间无 await（MainActor 同步段），检查与占位原子。
    private func rejectIfWriteInFlight(_ action: String) -> Bool {
        guard writeInFlight > 0 else { return false }
        errorMessage = trf("上一个写操作还没收尾，后台仍在处理 SD 卡文件，不能{0}。等它结束后再试，不要拔卡。", action)
        logHandler(trf("[Hekate USB] {0}被拒绝：仍有 {1} 个后台写操作未收尾。", action, writeInFlight), .warning)
        return true
    }

    /// 用户主动操作被拒绝时界面报错 + 日志双反馈，
    /// 不许点了没反应、只在日志里留痕。
    private func rejectWithFeedback(_ message: String) {
        errorMessage = message
        logHandler("[Hekate USB] \(message)", .warning)
    }

    /// 手动指定卷（测试）：扫描不清除、不替换它。
    private var isAdoptedVolume = false
    private var conflictContinuation: CheckedContinuation<(ConflictDecision, Bool), Never>?
    private var replaceDirectoryContinuation: CheckedContinuation<Bool, Never>?
    /// 当前冲突/替换目录弹窗所属的传输代次：内部「停止」
    /// （取消/换卡清弹窗）只决议自己那一代的弹窗，迟到的
    /// 停止不许误杀新一轮传输刚弹出的冲突弹窗。
    private var conflictPromptGeneration: Int?
    private var replaceDirectoryPromptGeneration: Int?

    init(preferences: PreferencesStore = UserDefaults.standard,
         logHandler: @escaping (String, LogLevel) -> Void = { _, _ in }) {
        self.preferences = preferences
        self.logHandler = logHandler
        self.logBox = LogHandlerBox(logHandler)
        self.showHiddenFiles = preferences.bool(forKey: Self.showHiddenFilesKey)
    }

    /// 阻塞式文件 I/O 一律走 GCD 全局队列，不占 Swift 协作
    /// 线程池：慢速 FAT 卷（hekate UMS + 访达/聚焦同时访问）
    /// 能把同步 I/O 堵几十秒，Task.detached 堵满协作池后
    /// 后续统计/拷贝任务根本排不上，取消也落不了地——
    /// 真机 0 字节 txt 卡「正在统计文件」31 秒就是这么来的。
    nonisolated static func runBlocking<T: Sendable>(
        _ work: @Sendable @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    /// 阻塞阶段看门狗：seconds 内没结果返回 nil，
    /// 调用方报错中止并复位；后台工作本身继续跑完，
    /// 只读阶段无害，写入阶段靠取消标志收尾。
    nonisolated static func raceBlocking<T: Sendable>(
        seconds: Double = 10,
        _ work: @Sendable @escaping () -> T) async -> T? {
        await withCheckedContinuation { continuation in
            let once = OnceResumeBox(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                once.resume(work())
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + seconds) {
                once.resume(nil)
            }
        }
    }

    /// raceBlocking 的写操作版：超时返回后后台写仍在跑，
    /// 计数到 worker 真退出才减，弹出不会抢在它前面。
    nonisolated static func raceBlockingTracked<T: Sendable>(
        seconds: Double = 10, counter: InFlightCounter,
        _ work: @Sendable @escaping () -> T) async -> T? {
        counter.begin()
        return await raceBlocking(seconds: seconds) {
            defer { counter.end() }
            return work()
        }
    }

    // MARK: - 卷检测

    func startMonitoring() {
        guard monitorTask == nil else { return }
        scanVolumes()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                scanVolumes()
            }
        }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    func scanVolumes() {
        // 传输中冻结切卷：卷消失/换卡都等传输收尾（copy 结束会再扫），
        // 避免传输目标在脚下被换掉。后台写未收尾（超时/取消后
        // worker 仍在删/拷）同样冻结：切卷/清弹窗会让旧 worker
        // 在新卷同路径上继续动手。finish 时自带计数未减，本次
        // 扫描跳过，监控循环 3 秒后计数归零再扫。
        guard transfer == nil, writeInFlight == 0, !isAdoptedVolume,
              !isEjecting, !isScanningVolumes else { return }
        isScanningVolumes = true
        let preferringUUID = volume?.volumeUUID
        let preferringPath = volume?.url.path
        Task { [weak self] in
            let result = await Self.runBlocking { Self.collectVolumes() }
            self?.applyVolumeScan(result,
                                  preferringUUID: preferringUUID,
                                  preferringPath: preferringPath)
        }
    }

    /// 后台收集卷信息：mountedVolumeURLs、resourceValues、
    /// 读卷根目录都是同步 I/O，慢速 FAT 卡上能堵主线程，
    /// 绝不能在主线程跑。
    nonisolated private static func collectVolumes()
        -> (candidates: [HekateVolumeCandidate],
            volumesByPath: [String: HekateVolume]) {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey,
                                      .volumeAvailableCapacityKey,
                                      .volumeIsRemovableKey, .volumeIsEjectableKey,
                                      .volumeIdentifierKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var candidates: [HekateVolumeCandidate] = []
        var volumesByPath: [String: HekateVolume] = [:]
        for url in urls where url.path != "/" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isRemovable = values?.volumeIsRemovable ?? false
            let isEjectable = values?.volumeIsEjectable ?? false
            // 内置盘不可能是 hekate 挂的 SD 卡，连根目录都不用读
            guard isRemovable || isEjectable else { continue }
            let name = values?.volumeName ?? url.lastPathComponent
            // 卷名已精确匹配就不用读根目录，少一次慢 I/O
            let children: [String]
            if name.trimmingCharacters(in: .whitespaces)
                .uppercased() == "SWITCH SD" {
                children = []
            } else {
                children = (try? FileManager.default
                    .contentsOfDirectory(atPath: url.path)) ?? []
            }
            let uuid = values?.volumeIdentifier.map { String(describing: $0) }
            candidates.append(HekateVolumeCandidate(
                name: name, path: url.path, childNames: Set(children),
                isRemovable: isRemovable, isEjectable: isEjectable,
                volumeUUID: uuid))
            volumesByPath[url.path] = HekateVolume(
                url: url, name: name,
                totalBytes: UInt64(max(0, values?.volumeTotalCapacity ?? 0)),
                freeBytes: UInt64(max(0, values?.volumeAvailableCapacity ?? 0)),
                volumeUUID: uuid)
        }
        return (candidates, volumesByPath)
    }

    private func applyVolumeScan(
        _ result: (candidates: [HekateVolumeCandidate],
                   volumesByPath: [String: HekateVolume]),
        preferringUUID: String?, preferringPath: String?) {
        isScanningVolumes = false
        // 扫描期间状态变了（开始传输/弹出/手动指定卷/后台写
        // 未收尾）就丢弃结果，下轮监控再扫。
        guard transfer == nil, writeInFlight == 0, !isAdoptedVolume,
              !isEjecting else { return }
        let picked = HekateVolumeDetector.pick(
            result.candidates,
            preferringUUID: preferringUUID,
            preferringPath: preferringPath)
        if let picked, let found = result.volumesByPath[picked.path] {
            if let current = volume, current.isSameVolume(as: found) {
                if current.url != found.url {
                    // 同一张卡重挂到新路径：当前目录与历史栈跟着迁移
                    currentURL = Self.remapped(currentURL,
                                               from: current.url, to: found.url)
                    backStack = backStack.map {
                        Self.remapped($0, from: current.url, to: found.url) ?? found.url
                    }
                    forwardStack = forwardStack.map {
                        Self.remapped($0, from: current.url, to: found.url) ?? found.url
                    }
                    volume = found
                    // 同卡重挂新路径：续做弹窗不误清，只迁移
                    // 绑定路径；旧路径的异步检测结果作废，
                    // 没弹窗时按新路径重检。
                    resumeCheckGeneration += 1
                    if upgradeResumePrompt != nil {
                        pendingResumeVolumeURL = found.url
                        resumeCheckedVolumePath = found.url.path
                    } else {
                        resumeCheckedVolumePath = nil
                    }
                    refresh()
                    if upgradeResumePrompt == nil {
                        checkUpgradeResume()
                    }
                } else if current != found {
                    // 容量变了才更新，避免每秒无谓重绘
                    volume = found
                }
            } else {
                clearPendingPrompts()
                volume = found
                currentURL = found.url
                backStack = []
                forwardStack = []
                updateNavFlags()
                selection = []
                errorMessage = nil
                logHandler(trf("[Hekate USB] 已检测到 SD 卡卷「{0}」，可直接管理文件。", found.name), .info)
                refresh()
                checkUpgradeResume()
            }
        } else if volume != nil {
            logHandler(tr("[Hekate USB] SD 卡卷已消失（已弹出或断开）。"), .warning)
            clearPendingPrompts()
            resumeCheckedVolumePath = nil
            volume = nil
            currentURL = nil
            items = []
            selection = []
            backStack = []
            forwardStack = []
            updateNavFlags()
        }
    }

    private static func remapped(_ url: URL?, from oldRoot: URL,
                                 to newRoot: URL) -> URL? {
        guard let url else { return newRoot }
        let oldPath = oldRoot.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == oldPath { return newRoot }
        guard path.hasPrefix(oldPath + "/") else { return newRoot }
        return URL(fileURLWithPath: newRoot.path + path.dropFirst(oldPath.count))
    }

    /// 测试与手动指定卷用：直接把某个目录当 SD 卡根。
    /// 换一张卡指定时清续做弹窗并重检；同一张卡换路径
    /// 指定（同 UUID）不误清弹窗，只迁移绑定路径。
    func adoptVolume(url: URL, name: String,
                     volumeUUID: String? = nil) {
        guard writeInFlight == 0, !isEjecting else {
            logHandler(trf("[Hekate USB] 指定卷被拒绝：仍有 {0} 个后台写操作未收尾或正在弹出。", writeInFlight), .warning)
            return
        }
        let sameCard = volume.map {
            UpgradeStagingEngine.sameVolumeIdentity(
                oldURL: $0.url, oldUUID: $0.volumeUUID,
                newURL: url, newUUID: volumeUUID)
        } ?? false
        if !sameCard {
            // 只清续做弹窗并作废在途检测；删除/预览等弹窗
            // 各有卷身份校验，确认时自行作废并反馈。
            clearUpgradeResumePrompt()
            resumeCheckGeneration += 1
        } else if volume?.url != url {
            resumeCheckGeneration += 1
            if upgradeResumePrompt != nil {
                pendingResumeVolumeURL = url
                resumeCheckedVolumePath = url.path
            } else {
                resumeCheckedVolumePath = nil
            }
        }
        isAdoptedVolume = true
        volume = HekateVolume(url: url, name: name, totalBytes: 0,
                              freeBytes: 0, volumeUUID: volumeUUID)
        currentURL = url
        backStack = []
        forwardStack = []
        updateNavFlags()
        refresh()
        checkUpgradeResume()
    }

    /// 挂起续做弹窗并绑定当前卷身份。弹窗期间换卡清
    /// 弹窗重检，同卡重挂只迁移路径（见 applyVolumeScan）。
    private func presentUpgradeResumePrompt(
        journal: UpgradeStagingEngine.Journal, stage: Int,
        reason: String?) {
        pendingResumeJournal = journal
        pendingResumeStage = stage
        pendingResumeVolumeURL = volume?.url
        pendingResumeVolumeUUID = volume?.volumeUUID
        upgradeResumePrompt = UpgradeResumePrompt(
            stage: stage, reason: reason, packName: journal.packName)
    }

    private func clearUpgradeResumePrompt() {
        upgradeResumePrompt = nil
        pendingResumeJournal = nil
        pendingResumeVolumeURL = nil
        pendingResumeVolumeUUID = nil
        resumeCheckedVolumePath = nil
    }

    /// 重连自动检测未完成升级：判断出续做步数或状态
    /// 对不上时弹窗，用户选继续升级或回滚，不瞎猜。
    /// 异步结果带代次与卷身份回来核对：期间换卡/消失/
    /// 同卡重挂，旧结果一律不落，由新卷重新检测。
    func checkUpgradeResume() {
        guard let volume, transfer == nil, !isUpgradeExecuting,
              upgradeResumePrompt == nil else { return }
        if resumeCheckedVolumePath == volume.url.path { return }
        resumeCheckedVolumePath = volume.url.path
        resumeCheckGeneration += 1
        let generation = resumeCheckGeneration
        let backupRoot = upgradeBackupRootOverride
            ?? UpgradeBackupEngine.defaultBackupRoot()
        let volumeURL = volume.url
        let volumeUUID = volume.volumeUUID
        Task { [weak self] in
            let (decision, journal) = await Self.runBlocking {
                () -> (UpgradeStagingEngine.ResumeDecision,
                       UpgradeStagingEngine.Journal?) in
                let decision = UpgradeStagingEngine.detectResume(
                    volumeURL: volumeURL, volumeUUID: volumeUUID,
                    backupRoot: backupRoot)
                let journal = UpgradeStagingEngine.loadMarker(
                    volumeURL: volumeURL)
                    ?? UpgradeStagingEngine.loadJournal(
                        backupRoot: backupRoot)
                return (decision, journal)
            }
            guard let self else { return }
            let stillCurrent = generation == self.resumeCheckGeneration
                && self.volume.map {
                    UpgradeStagingEngine.sameVolumeIdentity(
                        oldURL: volumeURL, oldUUID: volumeUUID,
                        newURL: $0.url, newUUID: $0.volumeUUID)
                        && $0.url == volumeURL
                } == true
            guard stillCurrent, self.transfer == nil,
                  !self.isUpgradeExecuting,
                  self.upgradeResumePrompt == nil else {
                // 只是忙（传输/执行中）挡住落地时放开已检
                // 标记，忙完下轮扫描可重检；换卡的旧结果
                // 不碰新卡的已检标记。
                if stillCurrent,
                   self.resumeCheckedVolumePath == volumeURL.path {
                    self.resumeCheckedVolumePath = nil
                }
                return
            }
            switch decision {
            case .none:
                break
            case .resume(let stage):
                guard let journal else { return }
                self.presentUpgradeResumePrompt(
                    journal: journal, stage: stage, reason: nil)
                self.logHandler(trf(
                    "[Hekate USB] 检测到上次升级中断，可从第 {0} 步继续。",
                    stage), .warning)
            case .askUser(let reason):
                if let journal {
                    self.presentUpgradeResumePrompt(
                        journal: journal, stage: journal.stage,
                        reason: reason)
                } else {
                    self.pendingResumeJournal = nil
                    self.pendingResumeStage = 1
                    self.pendingResumeVolumeURL = volumeURL
                    self.pendingResumeVolumeUUID = volumeUUID
                    self.upgradeResumePrompt = UpgradeResumePrompt(
                        stage: 1, reason: reason, packName: "")
                }
                self.logHandler(trf(
                    "[Hekate USB] 检测到上次升级未完成：{0}", reason),
                    .warning)
            }
        }
    }

    func dismissUpgradeResumePrompt() {
        upgradeResumePrompt = nil
    }

    /// 续做/回滚执行前统一校验：忙时保留弹窗不消费；
    /// 弹窗绑定卷与当前卷对不上、或 journal 卷身份
    /// 校验不过（UUID 对不上/标记对不上/证明不了是
    /// 同一张卡），清弹窗按当前卡重检，绝不在新卡上
    /// 执行旧记录。无 UUID 卷靠卡上标记证明放行。
    private func validatedPendingResume(forRollback: Bool)
        -> (journal: UpgradeStagingEngine.Journal,
            volume: HekateVolume, stage: Int)? {
        guard let journal = pendingResumeJournal,
              let volume else { return nil }
        guard transfer == nil, !isUpgradeExecuting, !isEjecting,
              writeInFlight == 0 else {
            rejectWithFeedback(tr(
                "上一个写操作还没收尾，后台仍在处理 SD 卡文件，等它结束后再选择继续升级或回滚，不要拔卡。"))
            return nil
        }
        let promptIdentityMatches = pendingResumeVolumeURL.map {
            UpgradeStagingEngine.sameVolumeIdentity(
                oldURL: $0, oldUUID: pendingResumeVolumeUUID,
                newURL: volume.url, newUUID: volume.volumeUUID)
        } ?? true
        let rejection = promptIdentityMatches
            ? UpgradeStagingEngine.validateResumeIdentity(
                journal: journal, volumeURL: volume.url,
                volumeUUID: volume.volumeUUID,
                forRollback: forRollback)
            : tr("SD 卡已更换，上次升级的弹窗已作废，未动当前卡上任何文件。")
        if let rejection {
            clearUpgradeResumePrompt()
            errorMessage = rejection
            logHandler("[Hekate USB] \(rejection)", .error)
            checkUpgradeResume()
            return nil
        }
        let stage = pendingResumeStage
        clearUpgradeResumePrompt()
        return (journal, volume, stage)
    }

    /// 继续未完成升级：按检测步数续做，已完成步在
    /// 升级窗口直接显示绿色。
    func continueUpgradeResume() async {
        guard let (journal, volume, stage) =
            validatedPendingResume(forRollback: false) else { return }
        var plan = SDCardUpgradePlan()
        plan.installNames = journal.installNames
        plan.deleteNames = journal.deleteNames
        plan.keepNames = journal.keepNames
        plan.mergeContents = journal.mergeContents
        let preview = UpgradePreview(
            packURL: URL(fileURLWithPath: journal.packPath),
            volumeURL: volume.url, volumeUUID: volume.volumeUUID,
            plan: plan,
            installFileCount: journal.manifest.count,
            installBytes: journal.manifest.reduce(0) { $0 + $1.size },
            skippedContentsCount: journal.skippedContentsCount,
            backupFileCount: journal.backupFileCount,
            backupBytes: journal.backupBytes,
            writeEpoch: writeEpoch)
        await executeUpgrade(preview, resumeJournal: journal,
                             resumeStage: stage)
    }

    /// 回滚未完成升级：contents 移回、删暂存；已删旧
    /// 文件时靠 Mac 备份恢复。备份记录缺失分档：旧尚存
    /// 安全回滚，合法空备份照常回滚，旧已删报错保留
    /// 暂存与记录并引导继续升级，绝不删暂存假报回滚。
    func rollbackUpgradeResume() async {
        guard let (journal, volume, _) =
            validatedPendingResume(forRollback: true) else { return }
        let volumeURL = volume.url
        let backupRoot = upgradeBackupRootOverride
            ?? UpgradeBackupEngine.defaultBackupRoot()
        let backupState = UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: volumeURL)
        if backupState == .oldGoneOrPartial {
            let message = tr(
                "自动备份记录缺失，旧文件已删除，无法回滚到升级前。暂存与升级记录已保留，请选择继续升级完成放入新文件。")
            presentUpgradeResumePrompt(
                journal: journal, stage: journal.stage,
                reason: message)
            errorMessage = message
            logHandler("[Hekate USB] \(message)", .error)
            return
        }
        transfer = TransferState(
            title: tr("一键升级：正在自动回滚…"),
            sent: 0, total: 0, startedAt: Date())
        isUpgradeExecuting = true
        isUpgradeRollingBack = true
        let result = await Self.runBlocking { () -> String? in
            do {
                if journal.stage >= 4,
                   backupState == .recorded
                    || backupState == .legitEmpty {
                    // 已删旧：先把 contents 归位到根目录，
                    // 再靠备份恢复旧文件。合法空备份现建
                    // 空备份目录走同一回滚（删新条目、校验空）。
                    try UpgradeStagingEngine.moveContentsBack(
                        volumeURL: volumeURL,
                        newContentsPaths: journal.newContentsPaths)
                    let backup: UpgradeBackupInfo
                    if let backupPath = journal.backupDirectory {
                        backup = UpgradeBackupInfo(
                            directory: URL(fileURLWithPath: backupPath),
                            fileCount: journal.backupFileCount,
                            bytes: journal.backupBytes)
                    } else {
                        let directory = UpgradeBackupEngine
                            .backupDirectory(root: backupRoot)
                        try FileManager.default.createDirectory(
                            at: directory.appendingPathComponent(
                                "card-root", isDirectory: true),
                            withIntermediateDirectories: true)
                        backup = UpgradeBackupInfo(
                            directory: directory,
                            fileCount: 0, bytes: 0)
                    }
                    var snapshot = UpgradeBackupEngine.ContentsSnapshot()
                    snapshot.files = Set(journal.contentsFiles)
                    snapshot.directories = Set(
                        journal.contentsDirectories)
                    try UpgradeBackupEngine.performRollback(
                        backup: backup, volumeURL: volumeURL,
                        installNames: journal.installNames,
                        deleteNames: journal.deleteNames,
                        mergeContents: journal.mergeContents,
                        contentsSnapshot: snapshot) { _ in }
                } else {
                    // 删旧前（或旧尚存）：contents 移回即可，
                    // 旧系统原样不动。
                    try UpgradeStagingEngine.moveContentsBack(
                        volumeURL: volumeURL,
                        newContentsPaths: journal.newContentsPaths)
                }
                // 暂存真删掉才清 journal；删不掉保留记录
                // 报错重弹，不假报回滚完成。
                let staging = UpgradeStagingEngine.stagingURL(
                    volumeURL: volumeURL)
                if FileManager.default.fileExists(atPath: staging.path) {
                    try FileManager.default.removeItem(at: staging)
                }
                UpgradeStagingEngine.syncVolume(volumeURL)
                UpgradeStagingEngine.clearJournal(
                    backupRoot: backupRoot)
                return nil
            } catch let error as UpgradeBackupEngine.BackupError {
                return error.text
            } catch {
                return error.localizedDescription
            }
        }
        isUpgradeExecuting = false
        isUpgradeRollingBack = false
        transfer = nil
        if let result {
            errorMessage = trf("自动回滚失败：{0}", result)
            logHandler("[Hekate USB] \(errorMessage ?? "")", .error)
            // 失败保留暂存与记录，重弹续做/回滚；期间
            // 换了卡则清掉按新卡重检，不在新卡上重弹旧记录。
            if let current = self.volume,
               UpgradeStagingEngine.sameVolumeIdentity(
                   oldURL: volumeURL, oldUUID: volume.volumeUUID,
                   newURL: current.url, newUUID: current.volumeUUID) {
                presentUpgradeResumePrompt(
                    journal: journal, stage: journal.stage,
                    reason: errorMessage)
            } else {
                resumeCheckedVolumePath = nil
                checkUpgradeResume()
            }
        } else {
            logHandler(tr("[Hekate USB] 已回滚到升级前状态。"), .info)
        }
        refresh()
    }

    func requestEject() {
        guard volume != nil, !isEjecting else { return }
        if isTransferring {
            ejectConfirmPrompt = true
        } else {
            Task { await eject() }
        }
    }

    func confirmEject() {
        ejectConfirmPrompt = false
        guard !isEjecting else { return }
        cancelCurrentOperation()
        Task { await eject() }
    }

    /// 弹出前等传输真正收尾（取消是异步的，文件句柄关掉才算完），
    /// 弹出后复查卷是否还在——还在说明系统拒绝
    /// 而不抛错时旧代码会误报已弹出。
    private func eject() async {
        guard let ejectingVolume = volume, !isEjecting else { return }
        isEjecting = true
        defer { isEjecting = false }
        var waited = 0
        while writeInFlight > 0, waited < 600 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        guard writeInFlight == 0 else {
            errorMessage = tr("传输还没收尾，已取消弹出。等传输停下后再试。")
            logHandler(trf("[Hekate USB] 弹出「{0}」中止：仍有 {1} 个写操作未收尾。", ejectingVolume.name, writeInFlight), .error)
            return
        }
        // 等待期间卷被换过就不弹，避免弹错卡
        guard let current = volume, current.isSameVolume(as: ejectingVolume) else {
            errorMessage = tr("SD 卡卷已变化，已取消弹出。")
            logHandler(trf("[Hekate USB] 弹出「{0}」中止：SD 卡卷已变化。", ejectingVolume.name), .error)
            return
        }
        // 卸载同步阻塞（访达占用时能挂很久），放后台，主线程不卡
        let ejectURL = ejectingVolume.url
        let outcome: (stillMounted: Bool, error: String?) =
            await Self.runBlocking {
                do {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: ejectURL)
                    let still = (FileManager.default.mountedVolumeURLs(
                        includingResourceValuesForKeys: nil,
                        options: [.skipHiddenVolumes]) ?? [])
                        .contains { $0.path == ejectURL.path }
                    return (still, nil)
                } catch {
                    return (true, error.localizedDescription)
                }
            }
        if let message = outcome.error {
            errorMessage = trf("弹出失败：{0}。确认没有其他程序在用这张卡再试。", message)
            logHandler(trf("[Hekate USB] 弹出「{0}」失败：{1}。", ejectingVolume.name, message), .error)
            return
        }
        guard !outcome.stillMounted else {
            errorMessage = trf("弹出失败：系统拒绝卸载「{0}」。确认没有其他程序在用这张卡再试。", ejectingVolume.name)
            logHandler(trf("[Hekate USB] 弹出「{0}」失败：系统拒绝卸载，卷仍挂载。", ejectingVolume.name), .error)
            return
        }
        logHandler(trf("[Hekate USB] 已安全弹出「{0}」，可在 hekate 里退出 USB 模式。", ejectingVolume.name), .info)
        clearPendingPrompts()
        if pendingBackupCleanupAfterEject, lastUpgradeBackup != nil {
            pendingBackupCleanupAfterEject = false
            backupCleanupPrompt = true
        }
        self.volume = nil
        isAdoptedVolume = false
        currentURL = nil
        items = []
        selection = []
        backStack = []
        forwardStack = []
        updateNavFlags()
    }

    // MARK: - 浏览

    /// 列目录全后台：同步 contentsOfDirectory 在主线程读慢速
    /// FAT UMS 卷会转圈卡死界面，连带主机侧 USB 阻塞。
    /// 代次防旧结果覆盖新目录。
    func refresh(manual: Bool = false) {
        // guard 前移：无卷时不记「正在刷新」、不占手动代次，
        // 免得下一次普通刷新误报手动刷新完成。
        guard let volume, let currentURL else { items = []; return }
        if manual { logHandler(tr("[Hekate USB] 正在刷新当前目录…"), .info); manualRefreshGeneration = refreshGeneration + 1 }
        refreshGeneration += 1
        let generation = refreshGeneration
        let volumeURL = volume.url
        // 无传输且无后台写操作时清扫半成品残留（上次取消/崩溃
        // 留下的 .swz-partial-*）；写操作进行中绝不扫，
        // 不能把正在写的临时文件删掉。
        let sweepPartials = transfer == nil && writeInFlight == 0
        let logBox = self.logBox
        let counter = writeCounter
        let alreadyReported = reportedBackupResidues
        Task { [weak self] in
            let (listed, directory, newlyReported) = await Self.runBlocking {
            var directory = currentURL
            var isDirectory: ObjCBool = false
            if !Self.isWithinVolume(directory, volumeURL: volumeURL)
                || !FileManager.default.fileExists(atPath: directory.path,
                                                   isDirectory: &isDirectory)
                || !isDirectory.boolValue {
                directory = volumeURL
            }
            var newlyReported: Set<String> = []
            if sweepPartials {
                // 清扫自家残留：.swz-partial-* 半成品直接删；
                // .swz-backup-* 是目录替换时移开的旧目录，崩溃
                // 残留可能是唯一副本——新格式编码了原目录名，
                // 原位置缺失则把备份恢复回原名；原位置已有
                // 同名条目无法证明是新目录落位（也可能是崩溃
                // 后用户手动新建），保守保留并报告（去重），
                // 绝不盲删唯一副本；旧格式无法证明归属，同样
                // 只报告保留。写操作进行中绝不扫。
                newlyReported = Self.sweepResidues(
                    in: directory,
                    isWriteActive: { counter.current != 0 },
                    alreadyReported: alreadyReported) { message, level in
                    logBox.log(message, level)
                }
            }
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                          .contentModificationDateKey]
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys,
                options: [])) ?? []
            let listed = urls.map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return HekateLocalItem(
                    url: url, name: url.lastPathComponent,
                    isDirectory: values?.isDirectory ?? false,
                    size: UInt64(max(0, values?.fileSize ?? 0)),
                    modificationDate: values?.contentModificationDate)
            }.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return (listed, directory, newlyReported)
            }
            self?.reportedBackupResidues.formUnion(newlyReported)
            self?.applyRefresh(listed, directory: directory,
                               generation: generation)
        }
    }

    private func applyRefresh(_ listed: [HekateLocalItem], directory: URL,
                              generation: Int) {
        guard generation == refreshGeneration, volume != nil else { return }
        if currentURL != directory { currentURL = directory }
        items = listed
        selection = selection.intersection(Set(items.map(\.url)))
        if generation == manualRefreshGeneration {
            manualRefreshGeneration = -1
            logHandler(trf("[Hekate USB] 刷新完成，共 {0} 项。", items.count), .info)
        }
    }

    private func updateNavFlags() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }

    /// 导航被拒绝的原因（nil = 可导航）：传输中/后台写未收尾
    /// 冻结导航与切卷一致（旧 worker 还在删/拷当前树，导航后
    /// 新操作的目标目录会漂移）；目标必须在卷内。
    private func navigationRejection(to url: URL) -> String? {
        if volume == nil { return tr("未检测到 SD 卡") }
        if transfer != nil { return tr("已有传输在进行，等它结束再试。") }
        if writeInFlight > 0 {
            return tr("上一个写操作还没收尾，后台仍在处理 SD 卡文件，等它结束后再试，不要拔卡。")
        }
        if !isWithinVolume(url) { return tr("目标不在 SD 卡卷内，已拒绝。") }
        return nil
    }

    private func navigate(to url: URL, recordHistory: Bool = true) {
        if let rejection = navigationRejection(to: url) {
            // 点的正是当前目录时本就无事发生，不报错打扰；
            // 真要去别处被拦必须有反馈，不许点了没反应。
            if url != currentURL { rejectWithFeedback(rejection) }
            return
        }
        // 存在性/目录校验在 refresh 后台做，主线程不碰慢速卷
        if recordHistory, let currentURL, currentURL != url {
            backStack.append(currentURL)
            forwardStack = []
        }
        currentURL = url
        selection = []
        updateNavFlags()
        refresh()
    }

    func navigate(into item: HekateLocalItem) {
        guard item.isDirectory else { return }
        navigate(to: item.url)
    }

    func goUp() {
        guard canGoUp, let currentURL else { return }
        navigate(to: currentURL.deletingLastPathComponent())
    }

    func goBack() {
        // 先校验后改栈：navigate 会拒绝时（传输中/目标出卷）
        // 历史栈原样保留，不丢目标、不误压反向栈；拒绝有反馈。
        guard let target = backStack.last, let currentURL else { return }
        if let rejection = navigationRejection(to: target) {
            rejectWithFeedback(rejection)
            return
        }
        backStack.removeLast()
        forwardStack.append(currentURL)
        navigate(to: target, recordHistory: false)
        updateNavFlags()
    }

    func goForward() {
        guard let target = forwardStack.last, let currentURL else { return }
        if let rejection = navigationRejection(to: target) {
            rejectWithFeedback(rejection)
            return
        }
        forwardStack.removeLast()
        backStack.append(currentURL)
        navigate(to: target, recordHistory: false)
        updateNavFlags()
    }

    func navigateToBreadcrumb(index: Int?) {
        guard let volume else {
            rejectWithFeedback(tr("未检测到 SD 卡"))
            return
        }
        if let index, index < 0 || index >= pathComponents.count { return }
        var target = volume.url
        if let index {
            for component in pathComponents.prefix(index + 1) {
                target.appendPathComponent(component)
            }
        }
        navigate(to: target)
    }

    func toggleSelection(_ item: HekateLocalItem, extend: Bool) {
        if extend {
            if selection.contains(item.url) {
                selection.remove(item.url)
            } else {
                selection.insert(item.url)
            }
        } else {
            selection = [item.url]
        }
    }

    /// 点勾选框：多选切换，不清掉已勾的其他项。
    func toggleCheckboxSelection(_ item: HekateLocalItem) {
        toggleSelection(item, extend: true)
    }

    /// 表头全选：根目录默认不勾保留文件夹；全选把可见选择重置
    /// 为全选目标，先前手动勾的保留文件夹一并取消（防全选后
    /// 误删），全选后仍可手动勾。已全选时取消全选（可见项
    /// 全清，含手动勾的保留文件夹）。
    /// 全选目标为空（可见项只剩保留文件夹）时状态不是「全选」，
    /// 不许把手动勾选当取消全选清掉，与 MTP 版口径一致。
    func toggleSelectAllVisible() {
        guard !visibleItems.isEmpty else { return }
        let targets = selectAllVisibleItems
        guard !targets.isEmpty else {
            rejectWithFeedback(tr("当前可见项都是升级保留文件夹，不参与全选，可手动勾选。"))
            return
        }
        if visibleSelectionState == .all {
            selection.subtract(visibleItems.map(\.url))
        } else {
            // 重置可见选择为全选目标：不能只 formUnion，否则先前
            // 手动勾的保留文件夹会混进全选结果，违背排除规则。
            // 不可见项（被过滤/隐藏）的既有选择保留不动。
            selection.subtract(visibleItems.map(\.url))
            selection.formUnion(targets.map(\.url))
        }
    }

    // MARK: - 新建 / 改名 / 删除

    func beginCreateFolder() {
        guard isConnected else {
            rejectWithFeedback(tr("未检测到 SD 卡"))
            return
        }
        guard !isEjecting else {
            rejectWithFeedback(tr("正在弹出 SD 卡，不能新建或改名。"))
            return
        }
        guard transfer == nil else {
            rejectWithFeedback(tr("传输中不能新建或改名，等传输结束再试。"))
            return
        }
        if rejectIfWriteInFlight(tr("新建文件夹")) { return }
        namePrompt = NamePrompt(title: tr("新建文件夹"), text: "", error: nil, target: nil)
    }

    func beginRename(_ item: HekateLocalItem) {
        guard isConnected else {
            rejectWithFeedback(tr("未检测到 SD 卡"))
            return
        }
        guard !isEjecting else {
            rejectWithFeedback(tr("正在弹出 SD 卡，不能新建或改名。"))
            return
        }
        guard transfer == nil else {
            rejectWithFeedback(tr("传输中不能新建或改名，等传输结束再试。"))
            return
        }
        guard isWithinVolume(item.url) else {
            rejectWithFeedback(tr("目标不在 SD 卡卷内，已拒绝。"))
            return
        }
        if rejectIfWriteInFlight(tr("重命名")) { return }
        namePrompt = NamePrompt(title: tr("重命名"), text: item.name,
                                error: nil, target: item.url)
    }

    func cancelNamePrompt() { namePrompt = nil }

    func submitNamePrompt() {
        guard var prompt = namePrompt else { return }
        guard let currentURL else {
            prompt.error = tr("未检测到 SD 卡")
            namePrompt = prompt
            logHandler(tr("[Hekate USB] 新建/改名被拒绝：未检测到 SD 卡。"), .warning)
            return
        }
        guard !isEjecting else {
            prompt.error = tr("正在弹出 SD 卡，不能新建或改名。")
            namePrompt = prompt
            logHandler(tr("[Hekate USB] 新建/改名被拒绝：正在弹出 SD 卡。"), .warning)
            return
        }
        guard transfer == nil else {
            prompt.error = tr("传输中不能新建或改名，等传输结束再试。")
            namePrompt = prompt
            return
        }
        // 弹窗挂着期间起了后台写（手动删除/超时 worker 未退）：
        // 弹窗内报错，不关弹窗，等收尾后可直接再提交。
        guard writeInFlight == 0 else {
            prompt.error = tr("上一个写操作还没收尾，后台仍在处理 SD 卡文件，等它结束后再试，不要拔卡。")
            namePrompt = prompt
            logHandler(trf("[Hekate USB] 新建/改名被拒绝：仍有 {0} 个后台写操作未收尾。", writeInFlight), .warning)
            return
        }
        let name = prompt.text.trimmingCharacters(in: .whitespaces)
        if let invalid = HekateFileNameValidator.validate(name) {
            prompt.error = invalid
            namePrompt = prompt
            return
        }
        guard let volumeURL = volume?.url else {
            prompt.error = tr("未检测到 SD 卡")
            namePrompt = prompt
            logHandler(tr("[Hekate USB] 新建/改名被拒绝：未检测到 SD 卡。"), .warning)
            return
        }
        let target = prompt.target
        noteWriteStarted()
        writeCounter.begin()
        Task { [weak self] in
            defer { self?.writeCounter.end() }
            let result: NamePromptResult = await Self.runBlocking {
        do {
            if let target {
                guard Self.isWithinVolume(target, volumeURL: volumeURL),
                      Self.canonicalPath(target) != Self.canonicalPath(volumeURL)
                else {
                    return .failure(tr("目标不在 SD 卡卷内，已拒绝。"))
                }
                let destination = target.deletingLastPathComponent()
                    .appendingPathComponent(name)
                if destination != target,
                   FileManager.default.fileExists(atPath: destination.path) {
                    // 仅大小写不同时 destination 就是 target 自己
                    // （FAT 不分大小写），放行走两步改名
                    if Self.isSameFile(target, destination) {
                        try Self.renameCaseOnly(target, to: destination)
                        return .success(trf("[Hekate USB] 已改名为「{0}」", name))
                    }
                    return .failure(trf("已有同名条目「{0}」", name))
                }
                if destination != target {
                    try FileManager.default.moveItem(at: target, to: destination)
                }
                return .success(trf("[Hekate USB] 已改名为「{0}」", name))
            } else {
                guard Self.isWithinVolume(currentURL, volumeURL: volumeURL) else {
                    return .failure(tr("当前目录不在 SD 卡卷内，已拒绝。"))
                }
                let destination = currentURL.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: destination.path) {
                    return .failure(trf("已有同名条目「{0}」", name))
                }
                try FileManager.default.createDirectory(
                    at: destination, withIntermediateDirectories: false)
                return .success(trf("[Hekate USB] 已新建文件夹「{0}」", name))
            }
        } catch {
            return .failure(error.localizedDescription)
        }
            }
            self?.applyNamePrompt(result, prompt: prompt)
        }
    }

    private func applyNamePrompt(_ result: NamePromptResult,
                                 prompt: NamePrompt) {
        noteWriteFinished()
        switch result {
        case .success(let message):
            if !message.isEmpty { logHandler(message, .info) }
            namePrompt = nil
            refresh()
        case .failure(let message):
            var updatedPrompt = prompt
            updatedPrompt.error = message
            namePrompt = updatedPrompt
            logHandler(trf("[Hekate USB] 新建/改名失败（{0}）：{1}", updatedPrompt.target?.lastPathComponent ?? updatedPrompt.text, message), .error)
        }
    }

    /// 两个路径指向同一文件（同设备+inode）：自拷、硬链接、
    /// 大小写不敏感卷上的同名都算。
    nonisolated static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = fileIdentity(lhs), let right = fileIdentity(rhs) else {
            return false
        }
        return left == right
    }

    nonisolated static func fileIdentity(_ url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path),
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            return nil
        }
        return "\(device.uint64Value):\(inode.uint64Value)"
    }

    /// 大小写不敏感卷上仅改大小写：先挪到临时名再挪回，
    /// 直接 moveItem 会因目标已存在（就是自己）失败。
    nonisolated private static func renameCaseOnly(_ target: URL, to destination: URL) throws {
        let directory = target.deletingLastPathComponent()
        var temporary = directory.appendingPathComponent(
            ".swz-rename-\(UUID().uuidString)")
        while FileManager.default.fileExists(atPath: temporary.path) {
            temporary = directory.appendingPathComponent(
                ".swz-rename-\(UUID().uuidString)")
        }
        try FileManager.default.moveItem(at: target, to: temporary)
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            // 挪不回去就尽量恢复原名，不留临时名
            try? FileManager.default.moveItem(at: temporary, to: target)
            throw error
        }
    }

    func requestDelete(items deleteItems: [HekateLocalItem]) {
        guard !deleteItems.isEmpty else {
            rejectWithFeedback(tr("没有选中要删除的条目。"))
            return
        }
        guard !isEjecting else {
            errorMessage = tr("正在弹出 SD 卡，不能删除。")
            logHandler(tr("[Hekate USB] 删除被拒绝：正在弹出 SD 卡。"), .warning)
            return
        }
        guard transfer == nil else {
            rejectWithFeedback(tr("传输中不能删除，等传输结束再试。"))
            return
        }
        if rejectIfWriteInFlight(tr("删除")) { return }
        // 只删卷内条目，卷根自身永不删
        let inVolume = deleteItems.filter {
            isWithinVolume($0.url)
                && Self.canonicalPath($0.url)
                    != Self.canonicalPath(volume?.url ?? $0.url)
        }
        guard inVolume.count == deleteItems.count else {
            errorMessage = tr("所选条目不在 SD 卡卷内，已拒绝删除。")
            logHandler(trf("[Hekate USB] 删除被拒绝：所选条目不在 SD 卡卷内（{0}）。", deleteItems.map(\.name).joined(separator: "、")), .error)
            return
        }
        guard let capturedVolume = volume else {
            rejectWithFeedback(tr("未检测到 SD 卡"))
            return
        }
        // 条目身份在请求时同步捕获（只查所选条目本身，
        // 不递归）：统计放后台期间条目被替换/写操作改动
        // 树，靠它与写纪元在弹窗前识别并作废。读不到
        // 身份也占位空串：确认时对不上就拒绝，不让统计
        // 后新建的同名条目被旧弹窗删掉。
        let identities: [String: String] = Dictionary(
            inVolume.map { ($0.url.path, Self.fileIdentity($0.url) ?? "") },
            uniquingKeysWith: { first, _ in first })
        deleteRequestGeneration += 1
        let generation = deleteRequestGeneration
        let capturedWriteEpoch = writeEpoch
        // 递归统计放后台：大目录在主线程遍历慢速卷会卡死。
        Task { [weak self] in
            let prompt = await Self.runBlocking {
                var files = 0, folders = 0
                var bytes: UInt64 = 0
                for item in inVolume {
                    let stats = Self.stats(of: item.url)
                    files += stats.files
                    folders += stats.folders
                    bytes += stats.bytes
                }
                return DeletePrompt(
                    items: inVolume, fileCount: files,
                    folderCount: folders, totalBytes: bytes,
                    volumeURL: capturedVolume.url,
                    volumeUUID: capturedVolume.volumeUUID,
                    itemIdentities: identities)
            }
            self?.applyDeletePrompt(prompt, generation: generation,
                                    capturedWriteEpoch: capturedWriteEpoch)
        }
    }

    /// 弹窗捕获的卷身份是否仍是当前卷（都有 UUID 比 UUID，
    /// 否则比路径，与 HekateVolume.isSameVolume 同口径）。
    private func isCapturedVolumeCurrent(url: URL?, uuid: String?) -> Bool {
        guard let volume, let url else { return false }
        return volume.isSameVolume(as: HekateVolume(
            url: url, name: "", totalBytes: 0, freeBytes: 0,
            volumeUUID: uuid))
    }

    private func applyDeletePrompt(_ prompt: DeletePrompt,
                                   generation: Int,
                                   capturedWriteEpoch: Int) {
        // 连点删除：旧统计已被新请求取代，迟到直接丢弃，
        // 不覆盖新弹窗、也不报错打扰（新请求还在统计）。
        guard generation == deleteRequestGeneration else { return }
        // 统计期间状态变了旧弹窗作废，但用户点了删除却没弹窗，
        // 必须界面报错说明，不许静默吞掉。
        // 统计期间有写操作开始/完成：统计的树已被改动，
        // 弹窗作废。
        guard capturedWriteEpoch == writeEpoch else {
            errorMessage = tr("统计期间 SD 卡文件已被其他写操作改动，删除弹窗已作废，请重新选择要删除的条目。")
            logHandler(tr("[Hekate USB] 删除统计期间有写操作开始或完成，删除弹窗已作废。"), .warning)
            return
        }
        guard transfer == nil else {
            rejectWithFeedback(tr("传输中不能删除，等传输结束再试。"))
            return
        }
        // 统计期间起了后台写（改名/手动删除/超时 worker 未退）：
        // 不在正在被改的树上确认删除。
        guard writeInFlight == 0 else {
            errorMessage = tr("上一个写操作还没收尾，后台仍在处理 SD 卡文件，等它结束后再试，不要拔卡。")
            logHandler(trf("[Hekate USB] 删除统计完成但仍有 {0} 个后台写操作未收尾，删除弹窗已作废。", writeInFlight), .warning)
            return
        }
        // 统计期间换卡：旧弹窗作废，不在新卡上复活。
        guard isCapturedVolumeCurrent(url: prompt.volumeURL,
                                      uuid: prompt.volumeUUID) else {
            errorMessage = tr("SD 卡卷已变化，已取消删除。")
            logHandler(tr("[Hekate USB] 删除统计完成但 SD 卡卷已变化，删除弹窗已作废。"), .warning)
            return
        }
        // 统计期间条目身份变了（被替换/已消失/同路径换卡）：
        // 统计数字与所见条目已对不上，弹窗作废。
        for item in prompt.items {
            let captured = prompt.itemIdentities[item.url.path] ?? ""
            if (Self.fileIdentity(item.url) ?? "") != captured {
                errorMessage = tr("所选条目已变化，删除弹窗已作废，请重新选择要删除的条目。")
                logHandler(trf("[Hekate USB] 删除统计期间条目「{0}」身份已变化，删除弹窗已作废。", item.name), .warning)
                return
            }
        }
        deletePrompt = prompt
    }

    func cancelDeletePrompt() {
        deletePrompt = nil
        // 统计中的请求一并作废，迟到结果不复活弹窗。
        deleteRequestGeneration += 1
    }

    func confirmDelete() {
        guard let prompt = deletePrompt else { return }
        // 确认时再查卷身份：弹窗挂着期间换卡绝不删新卡
        // 同路径条目，弹窗作废。只有卷变才作废弹窗；
        // 忙（传输/弹出/后台写未收尾）只是暂时不能删，
        // 保留弹窗，忙完可直接再确认，不用重新统计。
        guard isCapturedVolumeCurrent(url: prompt.volumeURL,
                                      uuid: prompt.volumeUUID) else {
            deletePrompt = nil
            errorMessage = tr("SD 卡卷已变化，已取消删除。")
            logHandler(tr("[Hekate USB] 删除被拒绝：SD 卡卷已变化。"), .warning)
            return
        }
        guard transfer == nil, !isEjecting else {
            errorMessage = isEjecting
                ? tr("正在弹出 SD 卡，不能删除。")
                : tr("传输中不能删除，等传输结束再试。")
            logHandler(trf("[Hekate USB] 删除被拒绝：{0}", errorMessage ?? ""), .warning)
            return
        }
        if rejectIfWriteInFlight(tr("删除")) { return }
        guard let volumeURL = volume?.url else {
            deletePrompt = nil
            rejectWithFeedback(tr("未检测到 SD 卡"))
            return
        }
        deletePrompt = nil
        noteWriteStarted()
        let items = prompt.items
        let identities = prompt.itemIdentities
        // 递归删除放后台，主线程不堵慢速卷；计入 writeInFlight，
        // 弹出须等删除真收尾。逐项核对统计时捕获的条目身份：
        // 同路径换卡/同名条目已被替换时身份对不上，绝不删新
        // 条目；出卷条目也记失败，不静默跳过后误报已删除。
        writeCounter.begin()
        Task { [weak self] in
            defer { self?.writeCounter.end() }
            let outcome = await Self.runBlocking {
                var failed: [(name: String, reason: String)] = []
                var deleted = 0
                for item in items {
                    guard Self.isWithinVolume(item.url, volumeURL: volumeURL) else {
                        failed.append((item.name, tr("条目不在 SD 卡卷内，未删除")))
                        continue
                    }
                    if let captured = identities[item.url.path],
                       Self.fileIdentity(item.url) != captured {
                        failed.append((item.name, tr("条目已变化或已换卡，未删除")))
                        continue
                    }
                    do {
                        try FileManager.default.removeItem(at: item.url)
                        deleted += 1
                    } catch {
                        failed.append((item.name, error.localizedDescription))
                    }
                }
                return (failed: failed, deleted: deleted)
            }
            self?.applyDeleteResult(failed: outcome.failed,
                                    count: outcome.deleted)
        }
    }

    private func applyDeleteResult(
        failed: [(name: String, reason: String)], count: Int) {
        noteWriteFinished()
        if failed.isEmpty {
            logHandler(trf("[Hekate USB] 已删除 {0} 项。", count), .info)
        } else {
            let detail = failed
                .map { "\($0.name)（\($0.reason)）" }
                .joined(separator: "、")
            errorMessage = trf("删除失败：{0}", failed.map(\.name).joined(separator: "、"))
            logHandler(trf("[Hekate USB] 删除失败：{0}。", detail)
                       + (count > 0 ? trf("已删除 {0} 项。", count) : ""), .error)
        }
        selection = []
        refresh()
    }

    nonisolated private static func stats(
        of url: URL, cancelFlag: TransferCancelFlag? = nil)
        -> (files: Int, folders: Int, bytes: UInt64) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path,
                                             isDirectory: &isDirectory) else {
            return (0, 0, 0)
        }
        if !isDirectory.boolValue {
            let size = (try? FileManager.default.attributesOfItem(
                atPath: url.path)[.size] as? UInt64) ?? 0
            return (1, 0, size)
        }
        var files = 0, folders = 1
        var bytes: UInt64 = 0
        if let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for case let child as URL in enumerator {
                if cancelFlag?.isCancelled == true { break }
                let values = try? child.resourceValues(
                    forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    folders += 1
                } else {
                    files += 1
                    bytes += UInt64(max(0, values?.fileSize ?? 0))
                }
            }
        }
        return (files, folders, bytes)
    }

    /// 界面层诊断日志（拖放/面板回调），与状态层同一活动日志。
    func logDiagnostic(_ message: String, level: LogLevel = .info) {
        logBox.log("[Hekate USB] \(message)", level)
    }

    // MARK: - 传输（上传到 SD 卡 / 下载到 Mac，同一套拷贝引擎）

    /// 拖放落点完整目标快照：松手当刻锁定目标目录 URL，
    /// 异步读 URL 期间导航/过滤/滚动都不改落点。
    func dropDestinationSnapshot(toFolder folder: HekateLocalItem? = nil)
        -> URL? {
        folder?.url ?? currentURL
    }

    func upload(urls: [URL], toFolder folder: HekateLocalItem? = nil) async {
        guard let destination = dropDestinationSnapshot(toFolder: folder)
        else {
            errorMessage = tr("SD 卡未挂载或当前目录未知，无法上传。")
            logHandler(trf("[Hekate USB] 上传中止：当前目录未知（卷={0}）。", volume?.name ?? tr("无")), .error)
            return
        }
        await upload(urls: urls, toDestination: destination)
    }

    func upload(urls: [URL], toDestination destination: URL) async {
        logHandler(trf("[Hekate USB] 收到上传请求：{0} 项（{1}）。", urls.count, urls.map(\.lastPathComponent).joined(separator: "、")), .info)
        guard !isEjecting else {
            errorMessage = tr("正在弹出 SD 卡，不能上传。")
            logHandler(tr("[Hekate USB] 上传中止：正在弹出 SD 卡。"), .warning)
            return
        }
        guard transfer == nil else {
            errorMessage = tr("已有传输在进行，等它结束再试。")
            logHandler(trf("[Hekate USB] 上传中止：已有传输「{0}」未结束。", transfer?.title ?? ""), .warning)
            return
        }
        if rejectIfWriteInFlight(tr("上传")) { return }
        guard !urls.isEmpty else {
            errorMessage = tr("没有收到要上传的文件，请重试。")
            logHandler(tr("[Hekate USB] 上传中止：文件列表为空。"), .error)
            return
        }
        guard volume != nil, isWithinVolume(destination) else {
            errorMessage = tr("目标目录不在 SD 卡卷内，已拒绝上传。")
            logHandler(trf("[Hekate USB] 上传中止：目标 {0} 不在卷 {1} 内。", destination.path, volume?.url.path ?? tr("无")), .error)
            return
        }
        errorMessage = nil
        await copy(sources: urls, into: destination,
                   title: trf("上传到 {0}", destination.lastPathComponent))
    }

    func download(items downloadItems: [HekateLocalItem], to destination: URL) async {
        logHandler(trf("[Hekate USB] 收到下载请求：{0} 项到 {1}。", downloadItems.count, destination.path), .info)
        guard !isEjecting else {
            errorMessage = tr("正在弹出 SD 卡，不能下载。")
            logHandler(tr("[Hekate USB] 下载中止：正在弹出 SD 卡。"), .warning)
            return
        }
        guard transfer == nil else {
            errorMessage = tr("已有传输在进行，等它结束再试。")
            logHandler(trf("[Hekate USB] 下载中止：已有传输「{0}」未结束。", transfer?.title ?? ""), .warning)
            return
        }
        if rejectIfWriteInFlight(tr("下载")) { return }
        guard downloadItems.allSatisfy({ isWithinVolume($0.url) }) else {
            errorMessage = tr("所选条目不在 SD 卡卷内，已拒绝下载。")
            logHandler(tr("[Hekate USB] 下载中止：所选条目不在卷内。"), .error)
            return
        }
        await copy(sources: downloadItems.map(\.url), into: destination,
                   title: trf("下载到 {0}", destination.lastPathComponent))
    }

    func requestCancelTransfer() {
        guard transfer != nil else { return }
        cancelTransferPrompt = true
    }

    func dismissCancelTransferPrompt() { cancelTransferPrompt = false }

    func confirmCancelTransfer() {
        cancelTransferPrompt = false
        cancelCurrentOperation()
    }

    /// 取消立即生效：置后台取消标志、递增代次、界面当场复位，
    /// 不等后台阻塞 I/O 返回（慢速卷上能堵几十秒，
    /// 旧版就卡在「正在取消」出不来）。旧传输的后台结果
    /// 回来发现代次对不上直接丢弃；半成品由拷贝线程
    /// 检查取消标志后自行删除。
    func cancelCurrentOperation() {
        guard transfer != nil else { return }
        if isUpgradeExecuting {
            // 一键升级取消不放弃：置取消标志，执行流程停下后
            // 自动回滚到升级前状态；回滚中取消无效。
            if isUpgradeRollingBack {
                logHandler(tr("[Hekate USB] 正在自动回滚，不能取消，请不要拔卡，等回滚完成。"), .warning)
            } else {
                cancelRequested = true
                activeCancelFlag?.cancel()
                logHandler(tr("[Hekate USB] 已请求取消一键升级：将停止升级并自动回滚，请不要拔卡。"), .warning)
            }
            return
        }
        // 先记下要取消的那一代：停止只决议这一代的弹窗，
        // 新一轮传输的冲突弹窗不许被这次取消误杀。
        let cancelledGeneration = transferGeneration
        cancelRequested = true
        activeCancelFlag?.cancel()
        transferGeneration += 1
        transfer = nil
        isCancellingTransfer = false
        activeCancelFlag = nil
        resolveConflict(.stop, generation: cancelledGeneration)
        resolveReplaceDirectory(confirmed: false,
                                generation: cancelledGeneration)
        logHandler(tr("[Hekate USB] 传输已取消。"), .warning)
        refresh()
        scanVolumes()
    }

    /// 界面按钮决议当前正显示的弹窗。
    func resolveConflict(_ decision: ConflictDecision) {
        resolveConflict(decision, generation: conflictPromptGeneration)
    }

    /// 内部决议带代次：弹窗已换成新一代传输的时直接忽略，
    /// 迟到的停止不误杀新队列。先摘 continuation 再 resume，
    /// 被唤醒的操作立刻再问下一个冲突也不会被误清。
    func resolveConflict(_ decision: ConflictDecision, generation: Int?) {
        // 没有冲突弹窗时取消传输也会走到这里：无事发生，
        // 不打「忽略迟到决议」的误报日志。
        guard conflictPrompt != nil || conflictContinuation != nil else {
            return
        }
        guard generation == conflictPromptGeneration else {
            logHandler(tr("[Hekate USB] 忽略迟到的冲突决议：弹窗已属于新一轮传输。"), .warning)
            return
        }
        let applyToAll = conflictPrompt?.applyToAll ?? false
        conflictPrompt = nil
        conflictPromptGeneration = nil
        let continuation = conflictContinuation
        conflictContinuation = nil
        continuation?.resume(returning: (decision, applyToAll))
    }

    func resolveReplaceDirectory(confirmed: Bool) {
        resolveReplaceDirectory(confirmed: confirmed,
                                generation: replaceDirectoryPromptGeneration)
    }

    func resolveReplaceDirectory(confirmed: Bool, generation: Int?) {
        guard replaceDirectoryPrompt != nil
                || replaceDirectoryContinuation != nil else {
            return
        }
        guard generation == replaceDirectoryPromptGeneration else {
            logHandler(tr("[Hekate USB] 忽略迟到的替换目录决议：弹窗已属于新一轮传输。"), .warning)
            return
        }
        replaceDirectoryPrompt = nil
        replaceDirectoryPromptGeneration = nil
        let continuation = replaceDirectoryContinuation
        replaceDirectoryContinuation = nil
        continuation?.resume(returning: confirmed)
    }

    private struct CopyJob: Sendable {
        var source: URL
        var destinationDirectory: URL
        var size: UInt64
        /// 一键升级金手指合并：目标已存在就跳过，旧文件保留不覆盖。
        var preserveExisting: Bool = false
    }

    private struct CollectResult: Sendable {
        var jobs: [CopyJob] = []
        var directories: [URL] = []
        /// 收集不到的条目（不存在/读不了/链接环/特殊文件），不静默漏。
        var errors: [String] = []
        var cancelled = false
    }

    // MARK: - 一键升级整合包

    private struct UpgradePrepareResult: Sendable {
        var preview: UpgradePreview?
        var jobs: [CopyJob] = []
        var directories: [URL] = []
        var deleteURLs: [URL] = []
        var error: String?
    }

    /// 选整合包文件夹后先校验并生成预览，不删任何文件：
    /// 整合包必须含 atmosphere 与 bootloader，且不能在 SD 卡上
    /// （删旧文件时会把整合包本身删掉）。
    func prepareUpgrade(packURL: URL) async {
        logHandler(trf("[Hekate USB] 收到一键升级请求：整合包「{0}」。", packURL.lastPathComponent), .info)
        // 选了新整合包即作废旧预览：无论本次准备成功、
        // 失败还是忙时被拒，旧清单都不能留着被误确认。
        let hadPreview = upgradePreview != nil
        cancelUpgradePreview()
        let discardedNote = hadPreview
            ? tr("一键升级预览已作废，请重新选择整合包。") : ""
        guard let volume else {
            errorMessage = tr("SD 卡未挂载，无法一键升级。") + discardedNote
            logHandler(trf("[Hekate USB] 一键升级中止：{0}", errorMessage ?? ""), .error)
            return
        }
        guard transfer == nil, !isEjecting else {
            // 忙时旧预览同样作废：忙的这段时间卡上文件在变，
            // 保留的清单会变陈旧（与确认时忙同一口径）。
            errorMessage = (isEjecting
                ? tr("正在弹出 SD 卡，不能一键升级。")
                : tr("已有传输在进行，等它结束再一键升级。"))
                + discardedNote
            logHandler(trf("[Hekate USB] 一键升级中止：{0}", errorMessage ?? ""), .warning)
            return
        }
        if rejectIfWriteInFlight(tr("一键升级")) {
            if hadPreview {
                errorMessage = (errorMessage ?? "") + discardedNote
            }
            return
        }
        errorMessage = nil
        transferGeneration += 1
        let generation = transferGeneration
        writeCounter.begin()
        defer { writeCounter.end() }
        let cancelFlag = TransferCancelFlag()
        activeCancelFlag = cancelFlag
        cancelRequested = false
        isCancellingTransfer = false
        transfer = TransferState(
            title: tr("一键升级：正在检查整合包…"),
            sent: 0, total: 0, startedAt: Date())
        let volumeURL = volume.url
        let result = await Self.runBlocking {
            Self.collectUpgrade(packURL: packURL, volumeURL: volumeURL,
                                cancelFlag: cancelFlag)
        }
        guard generation == transferGeneration else { return }
        transfer = nil
        isCancellingTransfer = false
        cancelRequested = false
        activeCancelFlag = nil
        if let error = result.error {
            // 准备失败旧预览已在入口作废，不留陈旧清单。
            errorMessage = error + discardedNote
            logHandler(trf("[Hekate USB] 一键升级中止：{0}", errorMessage ?? ""), .error)
            return
        }
        guard var preview = result.preview else {
            errorMessage = tr("整合包检查失败，未做任何改动。") + discardedNote
            logHandler(trf("[Hekate USB] 一键升级中止：{0}", errorMessage ?? ""), .error)
            return
        }
        if FileManager.default.fileExists(atPath:
            UpgradeStagingEngine.stagingURL(volumeURL: volume.url).path) {
            resumeCheckedVolumePath = nil
            checkUpgradeResume()
            errorMessage = tr("检测到上次升级未完成，请先选择继续升级或回滚。")
                + discardedNote
            logHandler(tr("[Hekate USB] 一键升级中止：卡上有未完成升级的暂存。"),
                       .warning)
            return
        }
        if let free = UpgradeStagingEngine.freeBytes(
            volumeURL: volume.url),
           free < preview.installBytes + 67_108_864 {
            errorMessage = trf(
                "SD 卡空间不足，暂存新整合包需要 {0}，升级已中止，未删除卡上任何文件。",
                Self.formatBytes(preview.installBytes)) + discardedNote
            logHandler(trf("[Hekate USB] 一键升级中止：{0}",
                           errorMessage ?? ""), .error)
            return
        }
        preview.volumeUUID = volume.volumeUUID
        preview.writeEpoch = writeEpoch
        pendingUpgradeJobs = result.jobs
        pendingUpgradeDirectories = result.directories
        pendingUpgradeDeleteURLs = result.deleteURLs
        upgradePreview = preview
        logHandler(trf("[Hekate USB] 一键升级预览就绪：将删除 {0} 项、放入 {1} 个文件，保留 {2}。", preview.plan.deleteNames.count, preview.installFileCount, preview.plan.keepNames.joined(separator: "、")), .info)
    }

    func cancelUpgradePreview() {
        upgradePreview = nil
        upgradeConfirmPrompt = false
        upgradeDangerConfirmPrompt = false
        pendingUpgradeJobs = []
        pendingUpgradeDirectories = []
        pendingUpgradeDeleteURLs = []
    }

    /// 卷身份变化（换卡/消失/弹出）时作废全部待确认操作，
    /// 防同挂载路径的新卡被旧预览/旧弹窗误删。
    private func clearPendingPrompts() {
        cancelUpgradePreview()
        // 续做弹窗挂起期间换卡/消失/弹出：清弹窗与待续
        // 记录、作废在途检测，新卡重新检测，旧记录绝不
        // 在新卡上执行。
        clearUpgradeResumePrompt()
        resumeCheckGeneration += 1
        cancelDeletePrompt()
        namePrompt = nil
        ejectConfirmPrompt = false
        // 冲突/替换目录弹窗挂着 continuation，只清弹窗会让
        // 传输协程永久挂起；直接 resolve 按停止/不确认收尾。
        resolveConflict(.stop)
        resolveReplaceDirectory(confirmed: false)
    }

    func requestUpgradeConfirm() {
        guard let preview = upgradePreview else { return }
        guard preview.writeEpoch == writeEpoch else {
            cancelUpgradePreview()
            errorMessage = tr("一键升级预览已作废：SD 卡文件已被其他写操作改动，请重新选择整合包。")
            logHandler(tr("[Hekate USB] 一键升级预览写纪元对不上，已作废。"), .warning)
            return
        }
        upgradeDangerConfirmPrompt = false
        upgradeConfirmPrompt = true
    }

    func dismissUpgradeConfirm() {
        upgradeConfirmPrompt = false
        upgradeDangerConfirmPrompt = false
    }

    /// 第一遍确认后进入第二次确认（危险提示），不直接执行：
    /// 一键升级大气层有损坏系统的风险，用户自行判断后再确认。
    func requestUpgradeDangerConfirm() {
        guard let preview = upgradePreview else { return }
        guard preview.writeEpoch == writeEpoch else {
            cancelUpgradePreview()
            errorMessage = tr("一键升级预览已作废：SD 卡文件已被其他写操作改动，请重新选择整合包。")
            logHandler(tr("[Hekate USB] 一键升级预览写纪元对不上，已作废。"), .warning)
            return
        }
        upgradeConfirmPrompt = false
        upgradeDangerConfirmPrompt = true
    }

    /// 危险提示里点返回：回到第一遍确认，不执行、不作废预览。
    func dismissUpgradeDangerConfirm() {
        upgradeDangerConfirmPrompt = false
        upgradeConfirmPrompt = true
    }

    func dismissUpgradeCompleted() {
        upgradeCompletedPrompt = false
    }

    /// 升级完成弹窗里直接安全弹出：先关弹窗再走正常弹出流程。
    func ejectAfterUpgradeCompleted() {
        upgradeCompletedPrompt = false
        requestEject()
    }

    func dismissBackupCleanup() {
        backupCleanupPrompt = false
    }

    /// 打开备份文件夹（Backup-日期时间）在访达里。
    func openUpgradeBackup() {
        guard let backup = lastUpgradeBackup else { return }
        NSWorkspace.shared.open(backup.directory)
    }

    /// 删除备份：移到废纸篓（可恢复），失败明说不静默。
    func deleteUpgradeBackup() {
        guard let backup = lastUpgradeBackup else {
            backupCleanupPrompt = false
            return
        }
        do {
            if FileManager.default.fileExists(atPath: backup.directory.path) {
                try FileManager.default.trashItem(
                    at: backup.directory, resultingItemURL: nil)
            }
            // 移完复验：原地还在就不算删干净，明说不关窗
            guard !FileManager.default.fileExists(
                atPath: backup.directory.path) else {
                errorMessage = trf("删除备份失败：{0}。备份文件夹还在：{1}",
                                   tr("移到废纸篓后原文件夹仍存在"),
                                   backup.directory.path)
                logHandler("[Hekate USB] \(errorMessage ?? "")", .error)
                return
            }
            logHandler(trf("[Hekate USB] 备份文件夹「{0}」已移到废纸篓。", backup.folderName), .info)
            lastUpgradeBackup = nil
            backupCleanupPrompt = false
        } catch {
            errorMessage = trf("删除备份失败：{0}。备份文件夹还在：{1}",
                               error.localizedDescription,
                               backup.directory.path)
            logHandler("[Hekate USB] \(errorMessage ?? "")", .error)
        }
    }

    func confirmUpgrade() async {
        guard let preview = upgradePreview else { return }
        upgradeConfirmPrompt = false
        upgradeDangerConfirmPrompt = false
        guard preview.writeEpoch == writeEpoch else {
            cancelUpgradePreview()
            errorMessage = tr("一键升级预览已作废：SD 卡文件已被其他写操作改动，请重新选择整合包。")
            logHandler(tr("[Hekate USB] 一键升级预览写纪元对不上，已作废，未删任何文件。"), .warning)
            return
        }
        upgradePreview = nil
        await executeUpgrade(preview)
    }

    /// 后台收集升级清单：校验整合包、列卡根目录、递归收集
    /// 整合包文件（保留文件夹跳过，金手指已存在文件跳过）。
    /// 收集不到任何条目都报错中止，此时还没删任何文件。
    nonisolated private static func collectUpgrade(
        packURL: URL, volumeURL: URL,
        cancelFlag: TransferCancelFlag) -> UpgradePrepareResult {
        func failure(_ message: String) -> UpgradePrepareResult {
            UpgradePrepareResult(preview: nil, error: message)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: packURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return failure(tr("选的不是文件夹，无法一键升级。"))
        }
        guard !isWithinVolume(packURL, volumeURL: volumeURL) else {
            return failure(tr("整合包在 SD 卡上，一键升级会删掉它。请先把整合包放到 Mac 上再选。"))
        }
        let packChildren: [URL]
        let rootChildren: [URL]
        do {
            packChildren = try FileManager.default.contentsOfDirectory(
                at: packURL, includingPropertiesForKeys: [.isDirectoryKey])
            rootChildren = try FileManager.default.contentsOfDirectory(
                at: volumeURL, includingPropertiesForKeys: [.isDirectoryKey])
        } catch {
            return failure(trf("读不到整合包或 SD 卡根目录：{0}", error.localizedDescription))
        }
        func directoryNames(_ urls: [URL]) -> [String] {
            urls.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?
                    .isDirectory == true
            }.map(\.lastPathComponent)
        }
        guard SDCardUpgradePlan.isValidPack(
            childDirectoryNames: directoryNames(packChildren)) else {
            return failure(tr("这不像大气层整合包（缺 atmosphere 或 bootloader 文件夹），已拒绝，未删任何文件。"))
        }
        // 旧 atmosphere / contents 实际名字（大小写以卡上为准）
        let oldAtmosphere = rootChildren.first {
            $0.lastPathComponent.lowercased() == "atmosphere"
        }
        var oldContentsName: String?
        if let oldAtmosphere,
           let children = try? FileManager.default.contentsOfDirectory(
               at: oldAtmosphere, includingPropertiesForKeys: [.isDirectoryKey]) {
            oldContentsName = children.first {
                $0.lastPathComponent.lowercased() == "contents"
                    && (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?
                        .isDirectory == true
            }?.lastPathComponent
        }
        let plan = SDCardUpgradePlan.make(
            existingNames: rootChildren.map(\.lastPathComponent),
            packNames: packChildren.map(\.lastPathComponent).filter {
                !SDCardUpgradePlan.isSystemEntry($0)
            },
            oldHasContents: oldContentsName != nil)
        var result = UpgradePrepareResult(preview: nil)
        result.deleteURLs = rootChildren.filter {
            !SDCardKeepHint.folderNames.contains(
                $0.lastPathComponent.lowercased())
                && !SDCardUpgradePlan.isSystemEntry($0.lastPathComponent)
        }
        var skippedContents = 0
        var errors: [String] = []
        var ancestors: Set<String> = []
        for child in packChildren.sorted(by: {
            $0.lastPathComponent < $1.lastPathComponent
        }) {
            if cancelFlag.isCancelled {
                return failure(tr("已取消检查整合包，未做任何改动。"))
            }
            let name = child.lastPathComponent
            // switch/Nintendo 仅当卡上已有同名才跳过（与 plan
            // 同口径），卡上没有时正常收集放入、计入 jobs/
            // 4GiB 预检；emuMMC 整合包里有也不放入。
            if SDCardKeepHint.folderNames.contains(name.lowercased()),
               name.lowercased() == "emummc"
                || rootChildren.contains(where: {
                    $0.lastPathComponent.lowercased()
                        == name.lowercased()
                }) {
                continue
            }
            if SDCardUpgradePlan.isSystemEntry(name) { continue }
            let targetName = name.lowercased() == "atmosphere"
                ? (oldAtmosphere?.lastPathComponent ?? name) : name
            collectUpgradeItem(
                source: child, destinationDirectory: volumeURL,
                targetName: targetName, relativeComponents: [],
                cancelFlag: cancelFlag, ancestors: &ancestors,
                jobs: &result.jobs, directories: &result.directories,
                skippedContents: &skippedContents, errors: &errors)
            if cancelFlag.isCancelled {
                return failure(tr("已取消检查整合包，未做任何改动。"))
            }
        }
        if !errors.isEmpty {
            let shown = errors.prefix(5).joined(separator: "；")
            let more = errors.count > 5 ? trf("，另有 {0} 项", errors.count - 5) : ""
            return failure(trf("整合包有 {0} 项读不到，已中止（未删任何文件）：{1}{2}", errors.count, shown, more))
        }
        if (try? volumeURL.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames != true {
            // 大小写查重覆盖全部任务（含 contents 金手指合并
            // 任务）与待建目录：只差大小写的两个目标在 FAT 卷
            // 上是同一个，漏查会互相覆盖/合并。
            let destinationPaths = result.directories.map(\.path)
                + result.jobs.map {
                    $0.destinationDirectory
                        .appendingPathComponent($0.source.lastPathComponent).path
                }
            if cancelFlag.isCancelled {
                return failure(tr("已取消检查整合包，未做任何改动。"))
            }
            if let collision = Self.caseInsensitiveCollision(
                paths: destinationPaths) {
                return failure(tr("一键升级已中止。") + " " + collision)
            }
        }
        // FAT32 4GiB 单文件预检：整合包有超限文件就在预览
        // 阶段中止，绝不删了旧文件拷到一半才失败再回滚。
        for job in result.jobs {
            if let message = fat32PrecheckError(
                sourceName: job.source.lastPathComponent, size: job.size,
                destinationDirectory: job.destinationDirectory) {
                return failure(message + tr("一键升级已中止，未删任何文件。"))
            }
        }
        // 自动备份预检：旧文件读不到就无法备份，绝不升级。
        let backupScan = UpgradeBackupEngine.scan(
            deleteURLs: result.deleteURLs,
            mergeContents: plan.mergeContents, cancelFlag: cancelFlag)
        if cancelFlag.isCancelled {
            return failure(tr("已取消检查整合包，未做任何改动。"))
        }
        if !backupScan.errors.isEmpty {
            let shown = backupScan.errors.prefix(5)
                .joined(separator: "；")
            let more = backupScan.errors.count > 5
                ? trf("，另有 {0} 项", backupScan.errors.count - 5) : ""
            return failure(trf("旧文件有 {0} 项读不到，无法自动备份，已中止（未删任何文件）：{1}{2}", backupScan.errors.count, shown, more))
        }
        result.preview = UpgradePreview(
            packURL: packURL, volumeURL: volumeURL, plan: plan,
            installFileCount: result.jobs.count,
            installBytes: result.jobs.reduce(UInt64(0)) { $0 + $1.size },
            skippedContentsCount: skippedContents,
            backupFileCount: backupScan.fileCount,
            backupBytes: backupScan.bytes)
        return result
    }

    nonisolated private static func collectUpgradeItem(
        source: URL, destinationDirectory: URL, targetName: String,
        relativeComponents: [String], cancelFlag: TransferCancelFlag,
        ancestors: inout Set<String>, jobs: inout [CopyJob],
        directories: inout [URL], skippedContents: inout Int,
        errors: inout [String]) {
        if cancelFlag.isCancelled { return }
        let name = source.lastPathComponent
        if SDCardUpgradePlan.isSystemEntry(name) { return }
        // 自家半成品临时文件不迁入整合包清单。
        if UpgradeStagingEngine.isPartialEntryName(name) { return }
        guard let target = collectTarget(of: source) else {
            errors.append(trf("「{0}」不存在或读不到", name))
            return
        }
        let attributes = target.attributes
        let relative = relativeComponents + [name.lowercased()]
        let inContents = relative.count >= 2
            && relative[0] == "atmosphere" && relative[1] == "contents"
        let type = attributes[.type] as? FileAttributeType
        if type == .typeDirectory {
            if symlinkLoopsIntoDestination(
                source: source, destinationDirectory: destinationDirectory) {
                errors.append(trf("「{0}」是符号链接且指向 SD 卡目标目录，已中止", name))
                return
            }
            // 身份按解析后的目标算，链接自身的 inode 认不出环
            let identity = fileIdentity(target.url)
            if let identity {
                if ancestors.contains(identity) {
                    errors.append(trf("「{0}」形成符号链接环，已中止", name))
                    return
                }
                ancestors.insert(identity)
            }
            defer {
                if let identity { ancestors.remove(identity) }
            }
            let targetDirectory = destinationDirectory
                .appendingPathComponent(targetName)
            directories.append(targetDirectory)
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(
                    at: target.url, includingPropertiesForKeys: nil)
            } catch {
                errors.append(trf("文件夹「{0}」读不到：{1}", name, error.localizedDescription))
                return
            }
            for child in children.sorted(by: {
                $0.lastPathComponent < $1.lastPathComponent
            }) {
                collectUpgradeItem(
                    source: child, destinationDirectory: targetDirectory,
                    targetName: child.lastPathComponent,
                    relativeComponents: relative, cancelFlag: cancelFlag,
                    ancestors: &ancestors, jobs: &jobs,
                    directories: &directories,
                    skippedContents: &skippedContents, errors: &errors)
                if cancelFlag.isCancelled { return }
            }
        } else if type == .typeRegular {
            let destinationFile = destinationDirectory
                .appendingPathComponent(targetName)
            if inContents,
               FileManager.default.fileExists(atPath: destinationFile.path) {
                // 旧金手指保留：同名新文件跳过不覆盖
                skippedContents += 1
                return
            }
            jobs.append(CopyJob(
                source: source, destinationDirectory: destinationDirectory,
                size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
                preserveExisting: inContents))
        } else {
            errors.append(trf("「{0}」是特殊文件，无法拷贝", name))
        }
    }

    /// 执行一键升级（暂存法，PAPA 设计）：
    /// 1 新整合包拷进卡上暂存并校验 2 金手指合并进暂存
    /// 3 旧文件备份到 Mac 并校验 4 删除旧文件
    /// 5 暂存移到根目录 6 清理并完成。
    /// 每步幂等、断点双记（Mac + 卡上标记），中断重连
    /// 自动检测续做步数；删旧前失败清暂存旧系统不动，
    /// 删旧后失败靠备份自动回滚。
    private func executeUpgrade(
        _ previewInput: UpgradePreview,
        resumeJournal: UpgradeStagingEngine.Journal? = nil,
        resumeStage: Int = 1) async {
        var effectiveResumeStage = resumeStage
        var preview = previewInput
        var jobs = pendingUpgradeJobs
        var directories = pendingUpgradeDirectories
        var deleteURLs = pendingUpgradeDeleteURLs
        pendingUpgradeJobs = []
        pendingUpgradeDirectories = []
        pendingUpgradeDeleteURLs = []
        guard let volume, volume.url == preview.volumeURL,
              preview.volumeUUID == nil
                || volume.volumeUUID == preview.volumeUUID else {
            errorMessage = tr("SD 卡卷已变化，已取消一键升级，未删任何文件。")
            logHandler(tr("[Hekate USB] 一键升级中止：SD 卡卷已变化。"), .error)
            return
        }
        guard transfer == nil, !isEjecting, writeInFlight == 0 else {
            let reason = isEjecting
                ? tr("正在弹出 SD 卡，不能一键升级。")
                : transfer != nil
                    ? tr("已有传输在进行，等它结束再一键升级。")
                    : tr("上一个写操作还没收尾，后台仍在处理 SD 卡文件，等它结束后再试，不要拔卡。")
            errorMessage = reason
                + tr("一键升级预览已作废，忙完后请重新选择整合包。")
            logHandler(trf("[Hekate USB] 一键升级已取消：{0}",
                           errorMessage ?? ""), .warning)
            return
        }
        let volumeURL = volume.url
        let stagingURL = UpgradeStagingEngine.stagingURL(
            volumeURL: volumeURL)
        let backupRoot = upgradeBackupRootOverride
            ?? UpgradeBackupEngine.defaultBackupRoot()
        // 全新升级但卡上已有暂存残留：先走重连检测弹窗，
        // 不直接覆盖残留。
        if resumeJournal == nil,
           FileManager.default.fileExists(atPath: stagingURL.path) {
            resumeCheckedVolumePath = nil
            checkUpgradeResume()
            errorMessage = tr("检测到上次升级未完成，请先选择继续升级或回滚。")
            logHandler(tr("[Hekate USB] 一键升级中止：卡上有未完成升级的暂存。"),
                       .warning)
            return
        }
        errorMessage = nil
        upgradeCompletedPrompt = false
        selection = []
        transferGeneration += 1
        let generation = transferGeneration
        noteWriteStarted()
        defer { noteWriteFinished() }
        writeCounter.begin()
        defer { writeCounter.end() }
        let baselineWriteCount = writeCounter.current
        isUpgradeExecuting = true
        defer {
            isUpgradeExecuting = false
            isUpgradeRollingBack = false
            upgradeStage = nil
        }
        let cancelFlag = TransferCancelFlag()
        activeCancelFlag = cancelFlag
        cancelRequested = false
        isCancellingTransfer = false
        func isCurrent() -> Bool { generation == transferGeneration }
        func finish(_ message: String?, level: LogLevel,
                    completed: Bool = false) {
            guard isCurrent() else { return }
            if let message, level == .error { errorMessage = message }
            if completed {
                upgradeCompletedPrompt = true
                pendingBackupCleanupAfterEject = lastUpgradeBackup != nil
            }
            transfer = nil
            upgradeStage = nil
            isCancellingTransfer = false
            cancelRequested = false
            activeCancelFlag = nil
            refresh()
            scanVolumes()
            if let message {
                logBox.log("[Hekate USB] \(message)", level)
            }
        }
        // 续做第 1 步：重新收集整合包清单。
        if resumeJournal != nil, effectiveResumeStage == 1 {
            let resumePackURL = preview.packURL
            let result = await Self.runBlocking {
                Self.collectUpgrade(packURL: resumePackURL,
                                    volumeURL: volumeURL,
                                    cancelFlag: cancelFlag)
            }
            guard isCurrent() else { return }
            if let error = result.error {
                finish(error, level: .error)
                return
            }
            guard let recollected = result.preview else {
                finish(tr("整合包检查失败，未做任何改动。"), level: .error)
                return
            }
            preview = recollected
            preview.volumeUUID = volume.volumeUUID
            jobs = result.jobs
            directories = result.directories
            deleteURLs = result.deleteURLs
        }
        if resumeJournal != nil, effectiveResumeStage > 1 {
            // 续做后续步：删除清单按记录重建。
            deleteURLs = preview.plan.deleteNames.map {
                volumeURL.appendingPathComponent($0)
            }.filter {
                FileManager.default.fileExists(atPath: $0.path)
            }
        }
        let mergeContents = preview.plan.mergeContents
        // 清单（相对卡根路径）：暂存校验与断点记录共用。
        func relativePath(of url: URL) -> String {
            let root = Self.canonicalPath(volumeURL)
            let path = Self.canonicalPath(url)
            return path.hasPrefix(root + "/")
                ? String(path.dropFirst(root.count + 1))
                : url.lastPathComponent
        }
        var journal = resumeJournal ?? UpgradeStagingEngine.Journal()
        if resumeJournal == nil || effectiveResumeStage == 1 {
            journal.packPath = preview.packURL.path
            journal.packName = preview.packURL.lastPathComponent
            journal.volumeName = volume.name
            journal.volumeUUID = volume.volumeUUID
            journal.installNames = preview.plan.installNames
            journal.deleteNames = preview.plan.deleteNames
            journal.keepNames = preview.plan.keepNames
            journal.mergeContents = mergeContents
            journal.manifest = jobs.map {
                UpgradeStagingEngine.ManifestEntry(
                    relativePath: relativePath(
                        of: $0.destinationDirectory
                            .appendingPathComponent(
                                $0.source.lastPathComponent)),
                    size: $0.size)
            }
            journal.directories = directories.map {
                relativePath(of: $0)
            }
            journal.newContentsPaths = journal.manifest
                .map(\.relativePath).filter {
                    let parts = $0.lowercased()
                        .split(separator: "/").map(String.init)
                    return parts.count > 2
                        && parts[0] == "atmosphere"
                        && parts[1] == "contents"
                }
            journal.skippedContentsCount = preview.skippedContentsCount
            journal.backupFileCount = preview.backupFileCount
            journal.backupBytes = preview.backupBytes
        }
        // 备份记录缺失分档（续做删旧阶段）：旧尚存退回
        // 第 3 步重新备份再删，绝不无备份删旧；旧已删
        // 无法回滚，无备份模式继续完成放入，失败时保留
        // 暂存与记录引导继续，绝不清暂存假报中止未删。
        // 合法空备份（无旧条目可删）不误伤，照常续做。
        var hasRecordedBackup = true
        if resumeJournal != nil, effectiveResumeStage >= 4 {
            switch UpgradeStagingEngine.backupRecordState(
                journal: journal, volumeURL: volumeURL) {
            case .recorded, .legitEmpty:
                break
            case .oldIntact:
                effectiveResumeStage = 3
                logHandler(tr(
                    "[Hekate USB] 自动备份记录缺失但旧文件尚存，退回第 3 步重新备份后再删除旧文件。"),
                    .warning)
            case .oldGoneOrPartial:
                hasRecordedBackup = false
                lastUpgradeBackup = nil
                logHandler(tr(
                    "[Hekate USB] 自动备份记录缺失且旧文件已删除，无法回滚；继续完成升级放入新文件，暂存与升级记录保留到完成。"),
                    .error)
            }
        }
        let stageTitles = [
            tr("正在传输新整合包"), tr("合并金手指"),
            tr("备份原整合包"), tr("删除原整合包"),
            tr("移动新整合包到根目录"), tr("清理并完成"),
        ]
        /// 进入某步：journal 双写并返回结果，调用方按
        /// journalGateFailure 分级门控。
        @discardableResult
        func setStage(_ stage: Int, total: UInt64)
            -> UpgradeStagingEngine.JournalSaveResult {
            upgradeStage = stage
            journal.stage = stage
            let result = UpgradeStagingEngine.saveJournal(
                journal, backupRoot: backupRoot, volumeURL: volumeURL)
            transfer = TransferState(
                title: stageTitles[stage - 1], sent: 0, total: total,
                startedAt: Date())
            logHandler(trf("[Hekate USB] 一键升级第 {0} 步：{1}",
                           stage, stageTitles[stage - 1]), .info)
            return result
        }
        /// journal 双写分级门控：删旧前（stage 1-4）任一
        /// 写失败返回中止文案，调用方中止且不删旧；
        /// stage 5/6 旧已删，只警告继续完成，返回 nil。
        func journalGateFailure(
            _ result: UpgradeStagingEngine.JournalSaveResult,
            stage: Int) -> String? {
            guard let failure = result.failureDescription else {
                return nil
            }
            if stage >= 5 {
                logHandler(trf(
                    "[Hekate USB] 警告：{0}。旧文件已删除，继续完成升级放入新文件。",
                    failure), .warning)
                return nil
            }
            return trf(
                "升级记录保存失败：{0}。已中止，未继续删除旧文件。",
                failure)
        }
        /// 保存 journal 并过门控（非 setStage 的保存点）。
        func saveJournalGated(stage: Int) -> String? {
            journalGateFailure(
                UpgradeStagingEngine.saveJournal(
                    journal, backupRoot: backupRoot,
                    volumeURL: volumeURL),
                stage: stage)
        }
        /// 保留暂存与 journal 并重弹续做/回滚（移回失败、
        /// worker 超时、无备份无法回滚等）：不删暂存、
        /// 不清记录，用户选回滚重试或继续完成。
        func retainAndReprompt(_ message: String, reason: String) {
            presentUpgradeResumePrompt(
                journal: journal, stage: journal.stage,
                reason: reason)
            logHandler("[Hekate USB] \(message)", .error)
            finish(message, level: .error)
        }
        /// 删旧前中止：先有界等后台 worker 真退出，超时
        /// 保留暂存与 journal 重弹，绝不与仍在写的 worker
        /// 并发删暂存；contents 移回成功才清暂存与断点，
        /// 移回失败保留暂存与 journal 重弹并引导回滚，
        /// 正常中止旧系统原样不动。
        func abortBeforeDelete(_ message: String, isCancelled: Bool) async {
            if !FileManager.default.fileExists(
                atPath: volumeURL.path) {
                // 连接断开：保留断点与暂存，重连自动续做。
                logHandler(trf(
                    "[Hekate USB] 升级中断（连接断开）：{0}", message),
                    .error)
                upgradeInterruptionPrompt =
                    UpgradeStagingEngine.Interruption.connection.prompt
                resumeCheckedVolumePath = nil
                finish(UpgradeStagingEngine.Interruption
                    .connection.prompt, level: .error)
                return
            }
            let workerExited = await UpgradeStagingEngine
                .waitForWorkers(
                    counter: writeCounter,
                    baseline: baselineWriteCount,
                    timeout: upgradeWorkerWaitSeconds)
            guard isCurrent() else { return }
            if !workerExited {
                let guidance = tr(
                    "后台写操作长时间未退出，已保留暂存与升级记录，未清理也未继续删除旧文件。请不要拔卡，等后台收尾后选择回滚或继续升级。")
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            }
            let newContents = journal.newContentsPaths
            let cleanup = await Self.runBlocking {
                UpgradeStagingEngine.abortCleanup(
                    volumeURL: volumeURL, backupRoot: backupRoot,
                    newContentsPaths: newContents)
            }
            guard isCurrent() else { return }
            switch cleanup {
            case .cleaned:
                break
            case .moveBackFailed(let detail):
                let guidance = trf(
                    "金手指移回失败：{0}。暂存与升级记录已保留，金手指还在暂存里，未删除。请选择回滚重试移回，或继续升级。",
                    detail)
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            case .stagingRemovalFailed(let detail):
                let guidance = trf(
                    "暂存清理失败：{0}。暂存与升级记录已保留。请选择回滚重试清理，或继续升级。",
                    detail)
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            }
            let kind = UpgradeStagingEngine.classify(
                errorText: message, volumeExists: true)
            if !isCancelled {
                upgradeInterruptionPrompt = kind.prompt
            }
            logHandler(trf(
                "[Hekate USB] 升级中断（{0}）：{1}",
                String(describing: kind), message), .error)
            finish(message, level: .error)
        }
        logHandler(trf(
            "[Hekate USB] 开始一键升级：删除 {0} 项旧条目，放入 {1} 个新文件，保留 {2}。",
            preview.plan.deleteNames.count,
            preview.installFileCount,
            preview.plan.keepNames.joined(separator: "、")), .info)
        if effectiveResumeStage > 1 {
            logHandler(trf(
                "[Hekate USB] 从第 {0} 步继续上次中断的升级。",
                effectiveResumeStage), .warning)
        }

        // 金手指清单（回滚剪枝用），删任何文件前枚举。
        var contentsSnapshot = UpgradeBackupEngine.ContentsSnapshot()
        contentsSnapshot.files = Set(journal.contentsFiles)
        contentsSnapshot.directories = Set(journal.contentsDirectories)
        if effectiveResumeStage <= 2 {
            let snapshotOrNil = await Self.raceBlocking(seconds: 30) {
                UpgradeBackupEngine.contentsSnapshot(
                    volumeURL: volumeURL)
            }
            guard isCurrent() else { return }
            guard let snapshot = snapshotOrNil else {
                finish(tr("读取 atmosphere/contents 清单超过 30 秒无响应，一键升级已中止，未删除卡上任何文件。"),
                       level: .error)
                return
            }
            if mergeContents, let readError = snapshot.readError,
               effectiveResumeStage == 1 {
                finish(readError, level: .error)
                return
            }
            if !snapshot.files.isEmpty
                || !snapshot.directories.isEmpty
                || effectiveResumeStage == 1 {
                contentsSnapshot = snapshot
                journal.contentsFiles = Array(snapshot.files).sorted()
                journal.contentsDirectories = Array(
                    snapshot.directories).sorted()
            }
        }

        // MARK: 第 1 步：新整合包拷进暂存并校验
        if effectiveResumeStage <= 1 {
            if let failure = journalGateFailure(
                setStage(1, total: preview.installBytes), stage: 1) {
                await abortBeforeDelete(failure, isCancelled: false)
                return
            }
            if let free = UpgradeStagingEngine.freeBytes(
                volumeURL: volumeURL),
               free < preview.installBytes + 67_108_864 {
                await abortBeforeDelete(trf(
                    "SD 卡空间不足，暂存新整合包需要 {0}，升级已中止，未删除卡上任何文件。",
                    Self.formatBytes(preview.installBytes)), isCancelled: false)
                return
            }
            let stagingDirectories = journal.directories
            let createResult = await Self.runBlocking { () -> String? in
                do {
                    try FileManager.default.createDirectory(
                        at: stagingURL, withIntermediateDirectories: true)
                    for relative in stagingDirectories {
                        try FileManager.default.createDirectory(
                            at: stagingURL.appendingPathComponent(
                                relative, isDirectory: true),
                            withIntermediateDirectories: true)
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            guard isCurrent() else { return }
            if let createResult {
                await abortBeforeDelete(trf(
                    "创建暂存文件夹失败：{0}。升级已中止，未删除卡上任何文件。",
                    createResult), isCancelled: false)
                return
            }
            // 断点标记落卡（暂存已建）：双写失败删旧前中止。
            if let failure = saveJournalGated(stage: 1) {
                await abortBeforeDelete(failure, isCancelled: false)
                return
            }
            var sent: UInt64 = 0
            for job in jobs {
                guard isCurrent() else { return }
                if cancelFlag.isCancelled {
                    await abortBeforeDelete(
                        tr("已取消一键升级，未删除卡上任何文件。"),
                        isCancelled: true)
                    return
                }
                let relative = relativePath(
                    of: job.destinationDirectory
                        .appendingPathComponent(
                            job.source.lastPathComponent))
                let destination = stagingURL.appendingPathComponent(
                    relative)
                let progress = CopyProgressBox()
                let outcome = CopyOutcomeBox()
                let baseSent = sent
                let jobSource = job.source
                let jobSize = job.size
                let flag = cancelFlag
                let counter = writeCounter
                let logBox = self.logBox
                counter.begin()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { counter.end() }
                    // 单文件写报错自动重试 3 次再报。
                    var attempt = 0
                    while true {
                        attempt += 1
                        let firstAttempt = attempt == 1
                        do {
                            try Self.copyFileBlocking(
                                jobSource, to: destination,
                                expectedSize: jobSize,
                                replaceExisting: true, cancelFlag: flag,
                                onEvent: { message, level in
                                    logBox.log("[Hekate USB] \(message)",
                                               level)
                                }) { chunk in
                                    if firstAttempt {
                                        progress.add(chunk)
                                    }
                                }
                            outcome.set(.success)
                            break
                        } catch is CancellationError {
                            outcome.set(.cancelled)
                            break
                        } catch {
                            if attempt >= 3 || flag.isCancelled {
                                outcome.set(.failure(
                                    error.localizedDescription))
                                break
                            }
                            logBox.log(trf(
                                "[Hekate USB] 拷贝「{0}」失败，自动重试（第 {1} 次）：{2}",
                                jobSource.lastPathComponent,
                                attempt, error.localizedDescription),
                                .warning)
                        }
                    }
                }
                var watchdog = StallWatchdog(warnAfter: 30, stallAfter: 120)
                var stalled = false
                while outcome.value == nil {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard isCurrent() else { return }
                    transfer?.noteSent(baseSent + progress.total)
                    switch watchdog.evaluate(
                        now: Date(), progress: progress.total,
                        isCancelled: cancelFlag.isCancelled) {
                    case .waiting:
                        break
                    case .warn:
                        upgradeSlowHint = true
                        logHandler(trf(
                            "[Hekate USB] 传输「{0}」超过 30 秒无进展，继续等待…",
                            job.source.lastPathComponent), .warning)
                    case .requestCancel, .abandon:
                        cancelFlag.cancel()
                        stalled = true
                    }
                    if stalled { break }
                }
                if stalled {
                    await abortBeforeDelete(trf(
                        "传输「{0}」长时间无进展，一键升级已中止，未删除卡上任何文件。",
                        job.source.lastPathComponent), isCancelled: false)
                    return
                }
                upgradeSlowHint = false
                switch outcome.value {
                case .success:
                    sent = baseSent + job.size
                    transfer?.noteSent(sent)
                case .cancelled:
                    await abortBeforeDelete(
                        tr("已取消一键升级，未删除卡上任何文件。"),
                        isCancelled: true)
                    return
                case .failure(let message):
                    await abortBeforeDelete(trf(
                        "拷贝「{0}」失败：{1}。升级已中止，未删除卡上任何文件。",
                        job.source.lastPathComponent, message), isCancelled: false)
                    return
                case nil:
                    await abortBeforeDelete(tr("一键升级已中止。"), isCancelled: false)
                    return
                }
            }
            // 逐文件校验暂存完整，不完整绝不删旧。
            let manifest = journal.manifest
            let bad = await Self.runBlocking {
                UpgradeStagingEngine.verifyStaging(
                    volumeURL: volumeURL, manifest: manifest)
            }
            guard isCurrent() else { return }
            if !bad.isEmpty {
                await abortBeforeDelete(trf(
                    "暂存校验失败：{0} 等 {1} 个文件不完整，升级已中止，未删除卡上任何文件。",
                    bad[0], bad.count), isCancelled: false)
                return
            }
            UpgradeStagingEngine.syncVolume(volumeURL)
        }

        // MARK: 第 2 步：金手指合并进暂存
        if effectiveResumeStage <= 2 {
            if let failure = journalGateFailure(
                setStage(2, total: 0), stage: 2) {
                await abortBeforeDelete(failure, isCancelled: false)
                return
            }
            if mergeContents && !journal.contentsMerged {
                let mergeResult = await Self.runBlocking { () -> String? in
                    do {
                        try UpgradeStagingEngine
                            .mergeContentsIntoStaging(
                                volumeURL: volumeURL)
                        UpgradeStagingEngine.syncVolume(volumeURL)
                        return nil
                    } catch let error as UpgradeBackupEngine.BackupError {
                        return error.text
                    } catch {
                        return error.localizedDescription
                    }
                }
                guard isCurrent() else { return }
                if let mergeResult {
                    await abortBeforeDelete(trf(
                        "合并金手指失败：{0}。升级已中止，未删除卡上任何文件。",
                        mergeResult), isCancelled: false)
                    return
                }
                journal.contentsMerged = true
                if let failure = saveJournalGated(stage: 2) {
                    await abortBeforeDelete(failure, isCancelled: false)
                    return
                }
            }
            if cancelFlag.isCancelled {
                await abortBeforeDelete(
                    tr("已取消一键升级，未删除卡上任何文件。"),
                    isCancelled: true)
                return
            }
        }

        // MARK: 第 3 步：旧文件备份到 Mac 并校验
        var backupInfo: UpgradeBackupInfo?
        if effectiveResumeStage <= 3 {
            if let failure = journalGateFailure(
                setStage(3, total: preview.backupBytes), stage: 3) {
                await abortBeforeDelete(failure, isCancelled: false)
                return
            }
            let freeBytes = (try? FileManager.default
                .attributesOfFileSystem(forPath: NSHomeDirectory()))?[
                    .systemFreeSize] as? NSNumber
            if let freeBytes,
               freeBytes.uint64Value < preview.backupBytes + 67_108_864 {
                await abortBeforeDelete(trf(
                    "Mac 空间不足，自动备份需要 {0}，升级已中止，未删除卡上任何文件。",
                    Self.formatBytes(preview.backupBytes)), isCancelled: false)
                return
            }
            logHandler(trf(
                "[Hekate USB] 自动备份开始：将备份 {0} 个文件（{1}）到 Mac，校验通过才删除旧文件。",
                preview.backupFileCount,
                Self.formatBytes(preview.backupBytes)), .info)
            let backupProgress = CopyProgressBox()
            let scanProgress = CopyProgressBox()
            let backupOutcome = UpgradeBackupOutcomeBox()
            let backupCounter = writeCounter
            let volumeName = volume.name
            let deleteURLsSnapshot = deleteURLs
            backupCounter.begin()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { backupCounter.end() }
                let scan = UpgradeBackupEngine.scan(
                    deleteURLs: deleteURLsSnapshot,
                    mergeContents: mergeContents,
                    cancelFlag: cancelFlag) {
                    scanProgress.add(1)
                }
                if cancelFlag.isCancelled {
                    backupOutcome.set(.cancelled)
                    return
                }
                if !scan.errors.isEmpty {
                    backupOutcome.set(.failure(scan.errors[0]))
                    return
                }
                do {
                    let info = try UpgradeBackupEngine.performBackup(
                        scan: scan, backupRoot: backupRoot,
                        volumeName: volumeName, cancelFlag: cancelFlag,
                        onChunk: { backupProgress.add($0) },
                        onHeartbeat: { scanProgress.add(1) })
                    backupOutcome.set(.success(info))
                } catch is CancellationError {
                    backupOutcome.set(.cancelled)
                } catch let error as UpgradeBackupEngine.BackupError {
                    backupOutcome.set(.failure(error.text))
                } catch {
                    backupOutcome.set(.failure(
                        error.localizedDescription))
                }
            }
            var backupWatchdog = StallWatchdog(warnAfter: 30, stallAfter: 120)
            var backupStalled = false
            var backupAbandoned = false
            while backupOutcome.value == nil {
                try? await Task.sleep(for: .milliseconds(200))
                guard isCurrent() else { return }
                let bytes = backupProgress.total
                transfer?.noteSent(bytes)
                switch backupWatchdog.evaluate(
                    now: Date(), progress: bytes + scanProgress.total,
                    isCancelled: cancelFlag.isCancelled) {
                case .waiting:
                    break
                case .warn:
                    logHandler(tr(
                        "[Hekate USB] 自动备份超过 10 秒无进展，继续等待…"),
                        .warning)
                case .requestCancel:
                    cancelFlag.cancel()
                    backupStalled = true
                case .abandon:
                    backupAbandoned = true
                }
                if backupAbandoned { break }
            }
            if backupAbandoned {
                await abortBeforeDelete(tr(
                    "自动备份长时间无响应且取消后未退出，一键升级已中止，未删除卡上任何文件。请不要拔卡，等后台收尾后再试。"), isCancelled: false)
                return
            }
            switch backupOutcome.value {
            case .success(let info):
                backupInfo = info
                pendingBackupCleanupAfterEject = false
                lastUpgradeBackup = info
                journal.backupDirectory = info.directory.path
                journal.backupFileCount = info.fileCount
                journal.backupBytes = info.bytes
                if let failure = saveJournalGated(stage: 3) {
                    await abortBeforeDelete(failure, isCancelled: false)
                    return
                }
                logHandler(trf(
                    "[Hekate USB] 自动备份完成并校验通过：{0} 个文件（{1}），备份文件夹「{2}」。开始删除旧文件。",
                    info.fileCount, Self.formatBytes(info.bytes),
                    info.folderName), .info)
            case .cancelled:
                await abortBeforeDelete(backupStalled
                    ? tr("自动备份长时间无进展，升级已中止，未删除卡上任何文件。")
                    : tr("已取消自动备份，未删除卡上任何文件，升级已中止。"),
                    isCancelled: !backupStalled)
                return
            case .failure(let message):
                await abortBeforeDelete(trf(
                    "自动备份失败：{0}。未删除卡上任何文件，升级已中止。",
                    message), isCancelled: false)
                return
            case .rolledBack, nil:
                await abortBeforeDelete(tr("一键升级已中止。"), isCancelled: false)
                return
            }
            if cancelFlag.isCancelled {
                await abortBeforeDelete(trf(
                    "已取消一键升级，未删除卡上任何文件。备份文件夹「{0}」保留在 Mac 上，可自行删除。",
                    backupInfo?.folderName ?? ""),
                    isCancelled: true)
                return
            }
        } else if let backupPath = journal.backupDirectory {
            // 有记录（含合法空备份：目录在、文件数为 0）
            // 照常使用，不误伤。
            backupInfo = UpgradeBackupInfo(
                directory: URL(fileURLWithPath: backupPath),
                fileCount: journal.backupFileCount,
                bytes: journal.backupBytes)
            lastUpgradeBackup = backupInfo
        } else if UpgradeStagingEngine.backupRecordState(
            journal: journal, volumeURL: volumeURL) == .legitEmpty {
            // 合法空备份：无旧条目可删，现建空备份目录
            // 并记入 journal，回滚/完成文案与正常备份同口径。
            let directory = UpgradeBackupEngine.backupDirectory(
                root: backupRoot)
            do {
                try FileManager.default.createDirectory(
                    at: directory.appendingPathComponent(
                        "card-root", isDirectory: true),
                    withIntermediateDirectories: true)
                backupInfo = UpgradeBackupInfo(
                    directory: directory, fileCount: 0, bytes: 0)
                lastUpgradeBackup = backupInfo
                journal.backupDirectory = directory.path
                journal.backupFileCount = 0
                journal.backupBytes = 0
                if let failure = saveJournalGated(stage: 4) {
                    await abortBeforeDelete(failure, isCancelled: false)
                    return
                }
            } catch {
                await abortBeforeDelete(trf(
                    "创建空备份文件夹失败：{0}。升级已中止，未删除卡上任何文件。",
                    error.localizedDescription), isCancelled: false)
                return
            }
        }
        // backupInfo 为 nil 只剩无备份模式（旧已删、备份
        // 记录缺失）：继续完成放入，失败保留引导继续，
        // 绝不走删旧前中止清暂存。旧尚存已在前面退回
        // 第 3 步重新备份，不会落到这里。
        guard backupInfo != nil || !hasRecordedBackup else {
            await abortBeforeDelete(tr(
                "找不到自动备份，升级已中止，未删除卡上任何文件。"), isCancelled: false)
            return
        }

        /// 删旧后失败自动回滚：contents 归位、删新条目、
        /// 拷回备份并校验、清暂存与断点。
        func rollbackAndFinish(_ message: String) async {
            if !FileManager.default.fileExists(
                atPath: volumeURL.path) {
                logHandler(trf(
                    "[Hekate USB] 升级中断（连接断开）：{0}", message),
                    .error)
                upgradeInterruptionPrompt =
                    UpgradeStagingEngine.Interruption.connection.prompt
                resumeCheckedVolumePath = nil
                finish(UpgradeStagingEngine.Interruption
                    .connection.prompt, level: .error)
                return
            }
            let workerExited = await UpgradeStagingEngine
                .waitForWorkers(
                    counter: writeCounter,
                    baseline: baselineWriteCount,
                    timeout: upgradeWorkerWaitSeconds)
            guard isCurrent() else { return }
            if !workerExited {
                // 有界等待超时：保留暂存与 journal 重弹，
                // 不与仍在写的 worker 并发回滚。
                let guidance = backupInfo.map {
                    trf("后台写操作长时间未退出，未执行自动回滚以免并发破坏。暂存与升级记录已保留，备份文件夹「{0}」保留在 Mac 上，请勿删除；请不要拔卡，等后台收尾后选择回滚或继续升级。",
                        $0.folderName)
                } ?? tr("后台写操作长时间未退出，未执行自动回滚以免并发破坏。暂存与升级记录已保留；请不要拔卡，等后台收尾后选择继续升级。")
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            }
            guard let backupInfo else {
                // 无备份模式无法回滚：保留暂存与 journal，
                // 报错引导继续完成放入。
                let guidance = tr(
                    "自动备份记录缺失，旧文件已删除，无法回滚到升级前。暂存与升级记录已保留，请选择继续升级完成放入新文件。")
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            }
            isUpgradeRollingBack = true
            transfer = TransferState(
                title: tr("一键升级：正在自动回滚…"),
                sent: 0, total: backupInfo.bytes, startedAt: Date())
            logHandler(tr(
                "[Hekate USB] 升级失败，正在自动回滚到升级前状态，请不要拔卡…"),
                .warning)
            let progress = CopyProgressBox()
            let outcome = UpgradeBackupOutcomeBox()
            let counter = writeCounter
            let installNames = preview.plan.installNames
            let deleteNames = preview.plan.deleteNames
            let newContents = journal.newContentsPaths
            let snapshotForRollback = contentsSnapshot
            counter.begin()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { counter.end() }
                do {
                    try UpgradeStagingEngine.moveContentsBack(
                        volumeURL: volumeURL,
                        newContentsPaths: newContents)
                    try UpgradeBackupEngine.performRollback(
                        backup: backupInfo, volumeURL: volumeURL,
                        installNames: installNames,
                        deleteNames: deleteNames,
                        mergeContents: mergeContents,
                        contentsSnapshot: snapshotForRollback) {
                        progress.add($0)
                    }
                    if FileManager.default.fileExists(
                        atPath: stagingURL.path) {
                        try FileManager.default.removeItem(
                            at: stagingURL)
                    }
                    UpgradeStagingEngine.syncVolume(volumeURL)
                    UpgradeStagingEngine.clearJournal(
                        backupRoot: backupRoot)
                    outcome.set(.rolledBack)
                } catch let error as UpgradeBackupEngine.BackupError {
                    outcome.set(.failure(error.text))
                } catch {
                    outcome.set(.failure(error.localizedDescription))
                }
            }
            var rollbackWatchdog = StallWatchdog(warnAfter: 30, stallAfter: 120)
            var rollbackAbandoned = false
            while outcome.value == nil {
                try? await Task.sleep(for: .milliseconds(200))
                guard isCurrent() else { return }
                transfer?.noteSent(progress.total)
                switch rollbackWatchdog.evaluate(
                    now: Date(), progress: progress.total,
                    isCancelled: false) {
                case .waiting:
                    break
                case .warn:
                    logHandler(tr(
                        "[Hekate USB] 自动回滚超过 10 秒无进展，继续等待，请不要拔卡…"),
                        .warning)
                case .requestCancel:
                    logHandler(tr(
                        "[Hekate USB] 自动回滚长时间无进展，继续等待最后宽限，请不要拔卡…"),
                        .error)
                case .abandon:
                    rollbackAbandoned = true
                }
                if rollbackAbandoned { break }
            }
            isUpgradeRollingBack = false
            if rollbackAbandoned {
                let guidance = trf(
                    "自动回滚长时间无响应，已停止等待。暂存与升级记录已保留，备份文件夹「{0}」保留在 Mac 上，请勿删除；请不要拔卡，等后台收尾后选择回滚或继续升级。",
                    backupInfo.folderName)
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
                return
            }
            switch outcome.value {
            case .rolledBack:
                finish(message + " " + trf(
                    "已自动回滚到升级前状态。备份文件夹「{0}」保留在 Mac 上，可自行删除。",
                    backupInfo.folderName), level: .error)
            case .failure(let rollbackError):
                let guidance = trf(
                    "自动回滚失败：{0}。暂存与升级记录已保留，备份文件夹「{1}」保留在 Mac 上，请勿删除；请选择回滚重试或继续升级，也可手动把备份里 card-root 文件夹中的文件拷回 SD 卡根目录恢复。",
                    rollbackError, backupInfo.folderName)
                retainAndReprompt(
                    message + " " + guidance, reason: guidance)
            case .success, .cancelled, nil:
                finish(message, level: .error)
            }
        }

        // MARK: 第 4 步：删除旧文件
        var deleteWarningCount = 0
        if effectiveResumeStage <= 4 {
            if let failure = journalGateFailure(
                setStage(4, total: UInt64(
                    preview.plan.deleteNames.count)), stage: 4) {
                await rollbackAndFinish(failure)
                return
            }
            let progress = CopyProgressBox()
            let outcome = UpgradeBackupOutcomeBox()
            let warningsBox = CopyProgressBox()
            let counter = writeCounter
            let deleteNames = preview.plan.deleteNames
            let logBox = self.logBox
            counter.begin()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { counter.end() }
                let warnings = UpgradeStagingEngine.deleteOldEntries(
                    volumeURL: volumeURL, deleteNames: deleteNames,
                    cancelFlag: cancelFlag) {
                    progress.add(1)
                }
                warningsBox.add(UInt64(warnings.count))
                for warning in warnings {
                    logBox.log("[Hekate USB] \(warning)", .warning)
                }
                outcome.set(cancelFlag.isCancelled
                    ? .cancelled : .rolledBack)
            }
            var watchdog = StallWatchdog(warnAfter: 30, stallAfter: 120)
            var stalled = false
            while outcome.value == nil {
                try? await Task.sleep(for: .milliseconds(200))
                guard isCurrent() else { return }
                transfer?.noteSent(progress.total)
                switch watchdog.evaluate(
                    now: Date(), progress: progress.total,
                    isCancelled: cancelFlag.isCancelled) {
                case .waiting, .warn:
                    break
                case .requestCancel, .abandon:
                    cancelFlag.cancel()
                    stalled = true
                }
                if stalled { break }
            }
            deleteWarningCount = Int(warningsBox.total)
            if stalled {
                await rollbackAndFinish(tr(
                    "删除旧文件长时间无进展，一键升级已中止。"))
                return
            }
            if cancelFlag.isCancelled {
                await rollbackAndFinish(tr("一键升级已取消。"))
                return
            }
            UpgradeStagingEngine.syncVolume(volumeURL)
        }

        // MARK: 第 5 步：暂存移到根目录
        if effectiveResumeStage <= 5 {
            // stage 5 journal 双写失败只警告继续（门控内记日志）。
            _ = journalGateFailure(
                setStage(5, total: UInt64(
                    preview.plan.installNames.count)), stage: 5)
            let outcome = UpgradeBackupOutcomeBox()
            let counter = writeCounter
            let moveProgress = CopyProgressBox()
            counter.begin()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { counter.end() }
                do {
                    try UpgradeStagingEngine.moveStagingToRoot(
                        volumeURL: volumeURL,
                        cancelFlag: cancelFlag) {
                        moveProgress.add(1)
                    }
                    UpgradeStagingEngine.syncVolume(volumeURL)
                    outcome.set(.rolledBack)
                } catch is CancellationError {
                    outcome.set(.cancelled)
                } catch {
                    outcome.set(.failure(error.localizedDescription))
                }
            }
            var watchdog = StallWatchdog(warnAfter: 30, stallAfter: 120)
            var stalled = false
            while outcome.value == nil {
                try? await Task.sleep(for: .milliseconds(200))
                guard isCurrent() else { return }
                transfer?.noteSent(moveProgress.total)
                switch watchdog.evaluate(
                    now: Date(), progress: moveProgress.total,
                    isCancelled: cancelFlag.isCancelled) {
                case .waiting, .warn:
                    break
                case .requestCancel, .abandon:
                    cancelFlag.cancel()
                    stalled = true
                }
                if stalled { break }
            }
            if stalled {
                await rollbackAndFinish(tr(
                    "移动新整合包长时间无进展，一键升级已中止。"))
                return
            }
            if case .cancelled = outcome.value {
                await rollbackAndFinish(tr("一键升级已取消。"))
                return
            }
            if case .failure(let message) = outcome.value {
                await rollbackAndFinish(trf(
                    "移动新整合包失败：{0}。升级已中止。", message))
                return
            }
            if cancelFlag.isCancelled {
                await rollbackAndFinish(tr("一键升级已取消。"))
                return
            }
        }

        // MARK: 第 6 步：清理并完成
        _ = journalGateFailure(setStage(6, total: 0), stage: 6)
        _ = await Self.runBlocking { () -> Bool in
            try? FileManager.default.removeItem(at: stagingURL)
            UpgradeStagingEngine.syncVolume(volumeURL)
            UpgradeStagingEngine.clearJournal(backupRoot: backupRoot)
            return true
        }
        guard isCurrent() else { return }
        finish(trf("一键升级完成：放入 {0} 个文件，保留 {1}",
                   preview.installFileCount,
                   preview.plan.keepNames.joined(separator: "、"))
               + (preview.plan.mergeContents
                   ? trf("，金手指合并保留（跳过 {0} 个同名新文件）",
                         preview.skippedContentsCount) : "")
               + (deleteWarningCount > 0
                   ? trf("。有 {0} 项旧条目删不掉已跳过，残留不影响使用",
                         deleteWarningCount) : "")
               + (backupInfo.map {
                   trf(" 旧文件备份文件夹「{0}」保留在 Mac 上，确认开机正常后可自行删除。",
                       $0.folderName)
               } ?? tr(" 本次无自动备份可回滚（备份记录缺失、旧文件此前已删除）。"))
               + tr("。必须重启 Switch，不要直接进入虚拟系统！安全弹出 SD 卡后，回到 hekate 首页正常重启，再进入虚拟系统。"),
               level: .info, completed: true)
    }


    private func copy(sources: [URL], into destination: URL, title: String) async {
        guard !isEjecting else {
            errorMessage = tr("正在弹出 SD 卡，不能传输。")
            logHandler(tr("[Hekate USB] 拷贝中止：正在弹出 SD 卡。"), .warning)
            return
        }
        guard transfer == nil else {
            errorMessage = tr("已有传输在进行，等它结束再试。")
            logHandler(trf("[Hekate USB] 拷贝中止：已有传输「{0}」未结束。", transfer?.title ?? ""), .warning)
            return
        }
        if rejectIfWriteInFlight(tr("拷贝")) { return }
        guard !sources.isEmpty else {
            errorMessage = tr("没有要拷贝的文件。")
            logHandler(tr("[Hekate USB] 拷贝中止：源列表为空。"), .error)
            return
        }
        logHandler(trf("[Hekate USB] 准备{0}：{1} 项到 {2}。", title, sources.count, destination.path), .info)
        noteWriteStarted()
        defer { noteWriteFinished() }
        // 先占住传输状态再做任何磁盘检查：预检/收集都要碰慢速卷，
        // 占位前无进度无日志，慢了就像文件拖进去没了。
        // 单文件不显示「统计」：直接进拷贝，统计只算源大小。
        transferGeneration += 1
        let generation = transferGeneration
        writeCounter.begin()
        defer { writeCounter.end() }
        let cancelFlag = TransferCancelFlag()
        activeCancelFlag = cancelFlag
        cancelRequested = false
        isCancellingTransfer = false
        transfer = TransferState(
            title: sources.count == 1
                ? "\(title)：\(sources[0].lastPathComponent)"
                : trf("{0}：正在统计文件…", title),
            sent: 0, total: 0, startedAt: Date())
        func isCurrent() -> Bool { generation == transferGeneration }
        func clearPlaceholder() {
            guard isCurrent() else { return }
            transfer = nil
            isCancellingTransfer = false
            cancelRequested = false
            activeCancelFlag = nil
        }
        func abortStalled(_ phase: String) {
            guard isCurrent() else { return }
            cancelFlag.cancel()
            errorMessage = trf("{0}超过 10 秒无响应，已中止传输。SD 卡可能卡住，检查 hekate USB 连接后重试。", phase)
            logHandler(trf("[Hekate USB] {0}超过 10 秒无响应，已中止传输。", phase), .error)
            clearPlaceholder()
            refresh()
            scanVolumes()
        }
        // 预检（后台 GCD + 10 秒看门狗）：自拷跳过、目录拷进自己
        // 拒绝；全是普通文件时直接生成拷贝清单，跳过递归统计——
        // 统计只看源文件大小，绝不枚举目标目录。
        let sourcesSnapshot = sources
        let precheck = await Self.raceBlocking {
            var effective: [URL] = []
            var skippedNames: [String] = []
            var descendantName: String?
            var jobs: [CopyJob] = []
            var allRegularFiles = true
            for source in sourcesSnapshot {
                if cancelFlag.isCancelled { break }
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: source.path)
                let type = attributes?[.type] as? FileAttributeType
                if type != .typeRegular { allRegularFiles = false }
                let destinationItem = destination
                    .appendingPathComponent(source.lastPathComponent)
                if FileManager.default.fileExists(atPath: destinationItem.path),
                   Self.isSameFile(source, destinationItem) {
                    skippedNames.append(source.lastPathComponent)
                    continue
                }
                // 只有目录才可能拷进自己里面，文件不用查祖先链
                if type == .typeDirectory,
                   Self.isSameOrDescendant(destination, of: source) {
                    descendantName = source.lastPathComponent
                    break
                }
                effective.append(source)
                if type == .typeRegular {
                    jobs.append(CopyJob(
                        source: source,
                        destinationDirectory: destination,
                        size: (attributes?[.size] as? NSNumber)?
                            .uint64Value ?? 0))
                }
            }
            return (effective: effective, skipped: skippedNames,
                    descendant: descendantName,
                    jobs: allRegularFiles && descendantName == nil
                        ? jobs : nil)
        }
        guard isCurrent() else { return }
        guard let precheck else {
            abortStalled(tr("准备传输"))
            return
        }
        for name in precheck.skipped {
            logHandler(trf("[Hekate USB] 「{0}」已在目标位置，跳过自拷。", name), .info)
        }
        if let descendantName = precheck.descendant {
            errorMessage = trf("不能把「{0}」拷进它自己里面。", descendantName)
            logHandler(trf("[Hekate USB] 拷贝中止：「{0}」不能拷进它自己里面。", descendantName), .error)
            clearPlaceholder()
            return
        }
        let effectiveSources = precheck.effective
        let selfSkipped = precheck.skipped.count
        guard !effectiveSources.isEmpty else {
            // 自拷跳过必须有界面反馈，不然拖进来像没反应
            errorMessage = tr("所选文件已在目标位置，无需重复上传。")
            logHandler(trf("[Hekate USB] 全部为自拷，已跳过 {0} 项。", selfSkipped), .info)
            clearPlaceholder()
            return
        }

        func finishEarly(_ message: String?, level: LogLevel) {
            guard isCurrent() else { return }
            if let message { self.errorMessage = message }
            self.transfer = nil
            self.isCancellingTransfer = false
            self.cancelRequested = false
            self.activeCancelFlag = nil
            self.refresh()
            self.scanVolumes()
            if let message {
                self.logHandler("[Hekate USB] \(message)", level)
            }
        }

        // 含目录才递归收集源清单；普通文件已在预检生成清单。
        let jobs: [CopyJob]
        let directories: [URL]
        if let fastJobs = precheck.jobs {
            jobs = fastJobs
            directories = []
        } else {
            let sourcesToCollect = effectiveSources
            let collected = await Self.raceBlocking {
                Self.collectJobs(sources: sourcesToCollect,
                                 destinationDirectory: destination,
                                 cancelFlag: cancelFlag)
            }
            guard isCurrent() else { return }
            guard let collected else {
                abortStalled(tr("统计文件"))
                return
            }
            if collected.cancelled {
                finishEarly(nil, level: .warning)
                logHandler(tr("[Hekate USB] 传输已取消（统计阶段）。"), .warning)
                return
            }
            if !collected.errors.isEmpty {
                let shown = collected.errors.prefix(5).joined(separator: "；")
                let more = collected.errors.count > 5
                    ? trf("，另有 {0} 项", collected.errors.count - 5) : ""
                finishEarly(trf("有 {0} 项收集不到，已中止拷贝（未拷任何文件）：{1}{2}", collected.errors.count, shown, more),
                            level: .error)
                return
            }
            // 目录撞文件：要建的目录位置已有同名文件，整批中止并明说，
            // 不静默失败后让里面的文件逐个报错。
            if !collected.directories.isEmpty {
                let directoriesSnapshot = collected.directories
                let colliding = await Self.raceBlocking {
                    directoriesSnapshot.first { directory in
                        var isDirectory: ObjCBool = false
                        return FileManager.default.fileExists(
                            atPath: directory.path, isDirectory: &isDirectory)
                            && !isDirectory.boolValue
                    }
                }
                guard isCurrent() else { return }
                guard let collidingDirectory = colliding else {
                    abortStalled(tr("检查目标目录"))
                    return
                }
                if let collidingDirectory {
                    finishEarly(trf("目标位置已有同名文件「{0}」，无法建同名文件夹，已中止拷贝（未拷任何文件）。", collidingDirectory.lastPathComponent),
                                level: .error)
                    return
                }
            }
            jobs = collected.jobs
            directories = collected.directories
        }

        // FAT32 4GiB 整批预检：有超限文件整批中止，
        // 不拷一半才失败。下载到 Mac（APFS）不受影响。
        for job in jobs {
            if let message = Self.fat32PrecheckError(
                sourceName: job.source.lastPathComponent, size: job.size,
                destinationDirectory: job.destinationDirectory) {
                finishEarly(message + tr("未拷任何文件。"), level: .error)
                return
            }
        }
        let total = jobs.reduce(UInt64(0)) { $0 + $1.size }
        transfer = TransferState(
            title: effectiveSources.count == 1
                ? "\(title)：\(effectiveSources[0].lastPathComponent)"
                : trf("{0}：{1} 项", title, effectiveSources.count),
            sent: 0, total: total, startedAt: Date())
        logHandler(trf("[Hekate USB] 开始{0}，共 {1} 个文件。", title, jobs.count), .info)

        var replaceDirectory = false
        var sent: UInt64 = 0
        var copied = 0, skipped = selfSkipped
        var rememberedDecision: ConflictDecision?
        var stopped = false

        // 建目录放后台，主线程不碰慢速卷
        if !directories.isEmpty {
            let directoriesToCreate = directories
            let createError = await Self.raceBlockingTracked(
                counter: writeCounter) { () -> String in
                for directory in directoriesToCreate {
                    if cancelFlag.isCancelled { return "" }
                    if FileManager.default.fileExists(atPath: directory.path) { continue }
                    do {
                        try FileManager.default.createDirectory(
                            at: directory, withIntermediateDirectories: true)
                    } catch {
                        return trf("建文件夹「{0}」失败：{1}", directory.lastPathComponent, error.localizedDescription)
                    }
                }
                return ""
            }
            guard isCurrent() else { return }
            guard let createError else {
                abortStalled(tr("建文件夹"))
                return
            }
            if !createError.isEmpty {
                errorMessage = createError
                logHandler(trf("[Hekate USB] 传输失败：{0}。", createError), .error)
                stopped = true
            }
        }

        if !stopped {
            for job in jobs {
                guard isCurrent() else { return }
                var destinationFile = job.destinationDirectory
                    .appendingPathComponent(job.source.lastPathComponent)
                var replaceExisting = false
                let jobSourceSnapshot = job.source
                let destinationSnapshot = destinationFile
                let existing = await Self.raceBlocking {
                    var isDirectory: ObjCBool = false
                    let exists = FileManager.default.fileExists(
                        atPath: destinationSnapshot.path,
                        isDirectory: &isDirectory)
                    return (exists,
                            exists && Self.isSameFile(jobSourceSnapshot,
                                                      destinationSnapshot),
                            isDirectory.boolValue)
                }
                guard isCurrent() else { return }
                guard let existing else {
                    abortStalled(tr("检查目标文件"))
                    return
                }
                if existing.0 {
                    // 同文件自拷（含硬链接/大小写别名）：直接跳过，
                    // 绝不走 replace 把源文件删掉。
                    if existing.1 {
                        skipped += 1
                        sent += job.size
                        transfer?.noteSent(sent)
                        continue
                    }
                    let existingIsDirectory = existing.2
                    let decision: ConflictDecision
                    if let rememberedDecision {
                        decision = rememberedDecision
                    } else {
                        let conflictTarget = destinationFile
                        let existingSize = await Self.raceBlocking {
                            Self.stats(of: conflictTarget,
                                       cancelFlag: cancelFlag).bytes
                        }
                        guard isCurrent() else { return }
                        if existingSize == nil {
                            logHandler(tr("[Hekate USB] 统计同名条目大小超时，冲突弹窗大小按 0 显示。"), .warning)
                        }
                        let (chosen, applyToAll) = await askConflict(
                            fileName: job.source.lastPathComponent,
                            existingSize: existingSize ?? 0, newSize: job.size,
                            existingIsDirectory: existingIsDirectory)
                        guard isCurrent() else { return }
                        decision = chosen
                        if applyToAll { rememberedDecision = chosen }
                    }
                    switch decision {
                    case .skip:
                        skipped += 1
                        sent += job.size
                        transfer?.noteSent(sent)
                        continue
                    case .stop:
                        stopped = true
                    case .keepBoth:
                        let keepBothTarget = destinationFile
                        let unique = await Self.raceBlocking {
                            Self.uniqueURL(for: keepBothTarget)
                        }
                        guard isCurrent() else { return }
                        guard let unique else {
                            abortStalled(tr("生成不重名文件名"))
                            return
                        }
                        destinationFile = unique
                    case .replace:
                        if existingIsDirectory {
                            // 文件撞目录：递归删整个文件夹必须二次确认，
                            // 「应用于全部」也不能免掉逐个确认。
                            let replaceTarget = destinationFile
                            let stats = await Self.raceBlocking {
                                Self.stats(of: replaceTarget,
                                           cancelFlag: cancelFlag)
                            }
                            guard isCurrent() else { return }
                            guard let stats else {
                                abortStalled(tr("统计同名文件夹"))
                                return
                            }
                            let confirmed = await askReplaceDirectory(
                                fileName: job.source.lastPathComponent,
                                stats: stats)
                            guard isCurrent() else { return }
                            guard confirmed else {
                                skipped += 1
                                sent += job.size
                                transfer?.noteSent(sent)
                                continue
                            }
                            replaceDirectory = true
                        } else {
                            // 不先删旧文件：新文件拷到临时名后原子替换，
                            // 中途失败/取消旧文件完好。
                            replaceExisting = true
                        }
                    }
                    if stopped { break }
                }
                // 拷贝在 GCD 后台线程流式读写：同步读/写慢速
                // FAT 卡在主线程会转圈，在协作池会堵死后续任务。
                // 进度经线程安全累加器轮询；10 秒无进展报错中止，
                // 取消由代次检查立即退出（界面已在取消时复位）。
                let progress = CopyProgressBox()
                let outcome = CopyOutcomeBox()
                let baseSent = sent
                let jobSource = job.source
                let jobSize = job.size
                let jobDestination = destinationFile
                let jobReplace = replaceExisting
                let jobReplaceDirectory = replaceDirectory
                replaceDirectory = false
                let flag = cancelFlag
                let counter = writeCounter
                let logBox = self.logBox
                counter.begin()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { counter.end() }
                    do {
                        try Self.copyFileBlocking(
                            jobSource, to: jobDestination,
                            expectedSize: jobSize,
                            replaceExisting: jobReplace,
                            replaceDirectory: jobReplaceDirectory,
                            cancelFlag: flag,
                            onEvent: { message, level in
                                logBox.log("[Hekate USB] \(message)", level)
                            }) { chunk in
                            progress.add(chunk)
                        }
                        outcome.set(.success)
                    } catch is CancellationError {
                        outcome.set(.cancelled)
                    } catch {
                        outcome.set(.failure(error.localizedDescription))
                    }
                }
                var copyWatchdog = StallWatchdog()
                while outcome.value == nil {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard isCurrent() else { return }
                    transfer?.noteSent(baseSent + progress.total)
                    switch copyWatchdog.evaluate(
                        now: Date(), progress: progress.total,
                        isCancelled: cancelFlag.isCancelled) {
                    case .waiting:
                        break
                    case .warn:
                        logHandler(trf("[Hekate USB] 拷贝「{0}」超过 10 秒无进展，继续等待…", job.source.lastPathComponent), .warning)
                    case .requestCancel, .abandon:
                        cancelFlag.cancel()
                        errorMessage = trf("拷贝「{0}」长时间无进展，已中止传输。SD 卡可能卡住，检查 hekate USB 连接后重试。", job.source.lastPathComponent)
                        logHandler(trf("[Hekate USB] 拷贝「{0}」长时间无进展，已中止传输。", job.source.lastPathComponent), .error)
                        stopped = true
                    }
                    if stopped { break }
                }
                if stopped { break }
                guard isCurrent() else { return }
                upgradeSlowHint = false
                switch outcome.value {
                case .success:
                    sent = baseSent + job.size
                    transfer?.noteSent(sent)
                    copied += 1
                case .cancelled:
                    stopped = true
                case .failure(let message):
                    errorMessage = trf("拷贝「{0}」失败：{1}", job.source.lastPathComponent, message)
                    logHandler("[Hekate USB] \(errorMessage ?? "")。", .error)
                    stopped = true
                case nil:
                    stopped = true
                }
                if stopped { break }
            }
        }

        guard isCurrent() else { return }
        transfer = nil
        isCancellingTransfer = false
        cancelRequested = false
        activeCancelFlag = nil
        refresh()
        scanVolumes()
        if stopped {
            logHandler(trf("[Hekate USB] 传输停止，已完成 {0} 个文件。", copied), .warning)
        } else {
            logHandler(trf("[Hekate USB] 传输完成：{0} 个文件", copied)
                       + (skipped > 0 ? trf("，跳过 {0} 个", skipped) : "") + "。", .info)
        }
    }

    /// destination 是否等于 source 或在 source 目录之内
    /// （含经符号链接/大小写别名绕进去的情况：逐级比 inode）。
    nonisolated static func isSameOrDescendant(_ destination: URL, of source: URL) -> Bool {
        let sourcePath = canonicalPath(source)
        let destinationPath = canonicalPath(destination)
        if destinationPath == sourcePath
            || destinationPath.hasPrefix(sourcePath + "/") {
            return true
        }
        guard let sourceIdentity = fileIdentity(source) else { return false }
        var ancestor = destination.standardizedFileURL
        while true {
            if fileIdentity(ancestor) == sourceIdentity { return true }
            // 根目录的 deletingLastPathComponent 是 "/.." 而非
            // 自身，不标准化就永远走不到头、无限循环；
            // 标准化后 "/.." 归一为 "/"，与自身相等即到顶。
            let parent = ancestor.deletingLastPathComponent()
                .standardizedFileURL
            if parent.path == ancestor.path { return false }
            ancestor = parent
        }
    }

    /// 符号链接指向目标目录本身/其内/其祖先：收集会把目标
    /// 自己的内容绕进来（甚至无限递归），整批中止。普通目录
    /// 不查（源在目标父级下是合法拷贝），只拦链接绕入。
    /// 路径前缀比对分大小写，链接目标写成大小写别名
    /// （FAT/APFS 不分大小写）就能绕过；改用解析链接后的
    /// 真实路径逐级比 inode 身份，大小写别名也认得出，
    /// 大小写敏感卷上同名不同目录不会误拦。
    nonisolated private static func symlinkLoopsIntoDestination(
        source: URL, destinationDirectory: URL) -> Bool {
        guard (try? FileManager.default.destinationOfSymbolicLink(
            atPath: source.path)) != nil else { return false }
        let resolvedSource = URL(fileURLWithPath: canonicalPath(source))
        let resolvedDestination = URL(
            fileURLWithPath: canonicalPath(destinationDirectory))
        return isSameOrDescendant(resolvedSource, of: resolvedDestination)
            || isSameOrDescendant(resolvedDestination, of: resolvedSource)
    }

    /// 后台收集拷贝清单：读不到/不存在/链接环/特殊文件都记进
    /// errors 由调用方整批中止，绝不静默漏文件。
    nonisolated private static func collectJobs(
        sources: [URL], destinationDirectory: URL,
        cancelFlag: TransferCancelFlag) -> CollectResult {
        var result = CollectResult()
        var ancestorDirectories: Set<String> = []
        for source in sources {
            collect(source: source, destinationDirectory: destinationDirectory,
                    cancelFlag: cancelFlag,
                    ancestorDirectories: &ancestorDirectories, result: &result)
            if result.cancelled { break }
        }
        return result
    }

    nonisolated private static func collect(
        source: URL, destinationDirectory: URL,
        cancelFlag: TransferCancelFlag,
        ancestorDirectories: inout Set<String>,
        result: inout CollectResult) {
        if cancelFlag.isCancelled {
            result.cancelled = true
            return
        }
        guard let target = collectTarget(of: source) else {
            result.errors.append(trf("「{0}」不存在或读不到", source.lastPathComponent))
            return
        }
        let attributes = target.attributes
        let type = attributes[.type] as? FileAttributeType
        if type == .typeDirectory {
            if symlinkLoopsIntoDestination(
                source: source, destinationDirectory: destinationDirectory) {
                result.errors.append(trf("「{0}」是符号链接且指向目标目录，已中止", source.lastPathComponent))
                return
            }
            // 防符号链接环：目录（设备+inode）已在当前祖先链里
            // 说明绕回来了；不在祖先链的重复目录照常收集。
            // 身份按解析后的目标算，链接自身的 inode 认不出环。
            let identity = fileIdentity(target.url)
            if let identity {
                if ancestorDirectories.contains(identity) {
                    result.errors.append(trf("「{0}」形成符号链接环，已中止", source.lastPathComponent))
                    return
                }
                ancestorDirectories.insert(identity)
            }
            defer {
                if let identity { ancestorDirectories.remove(identity) }
            }
            let targetDirectory = destinationDirectory
                .appendingPathComponent(source.lastPathComponent)
            result.directories.append(targetDirectory)
            let children: [URL]
            do {
                // 列解析后的目录：contentsOfDirectory 对指向
                // 目录的链接 URL 直接报 ENOTDIR。
                children = try FileManager.default.contentsOfDirectory(
                    at: target.url, includingPropertiesForKeys: nil)
            } catch {
                result.errors.append(trf("文件夹「{0}」读不到：{1}", source.lastPathComponent, error.localizedDescription))
                return
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                collect(source: child, destinationDirectory: targetDirectory,
                        cancelFlag: cancelFlag,
                        ancestorDirectories: &ancestorDirectories, result: &result)
                if result.cancelled { return }
            }
        } else if type == .typeRegular {
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            result.jobs.append(CopyJob(source: source,
                                       destinationDirectory: destinationDirectory,
                                       size: size))
        } else {
            // 符号链接已在 collectTarget 解析到目标类型；
            // 到这里的是管道/设备/套接字等特殊文件，拷不了，明说。
            result.errors.append(trf("「{0}」是特殊文件，无法拷贝", source.lastPathComponent))
        }
    }

    /// 收集用目标解析：attributesOfItem 不跟随符号链接，返回
    /// 的是链接自身的类型与 inode。链接先解析到真实目标再
    /// 按目标类型收集（拷贝时读链接路径即读目标内容，落位
    /// 名仍是链接名）；不存在/断链返回 nil 由调用方报错。
    nonisolated private static func collectTarget(
        of source: URL) -> (url: URL, attributes: [FileAttributeKey: Any])? {
        guard let attributes = try? FileManager.default
            .attributesOfItem(atPath: source.path) else { return nil }
        guard (attributes[.type] as? FileAttributeType)
            == .typeSymbolicLink else {
            return (source, attributes)
        }
        let resolved = URL(fileURLWithPath: canonicalPath(source))
        guard let targetAttributes = try? FileManager.default
            .attributesOfItem(atPath: resolved.path) else { return nil }
        return (resolved, targetAttributes)
    }

    /// 目录替换备份名：编码原目录名（base64url），崩溃残留
    /// 清扫时凭它判断恢复还是删除，不靠猜。
    nonisolated static func backupResidueName(
        forDestinationName name: String) -> String {
        let encoded = Data(name.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let candidate = ".swz-backup-\(UUID().uuidString)-\(encoded)"
        if candidate.utf8.count <= 255 {
            return candidate
        }
        return ".swz-backup-\(UUID().uuidString)"
    }

    /// 解析 .swz-backup-* 残留名：新格式返回原目录名；
    /// 旧格式（只有 UUID）原名 nil；非自家命名返回 nil。
    nonisolated static func parseBackupResidueName(
        _ name: String) -> (isResidue: Bool, originalName: String?) {
        let prefix = ".swz-backup-"
        guard name.hasPrefix(prefix) else { return (false, nil) }
        let rest = String(name.dropFirst(prefix.count))
        if UUID(uuidString: rest) != nil { return (true, nil) }
        guard rest.count > 37,
              UUID(uuidString: String(rest.prefix(36))) != nil,
              rest[rest.index(rest.startIndex, offsetBy: 36)] == "-"
        else { return (false, nil) }
        var encoded = String(rest.dropFirst(37))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        guard let data = Data(base64Encoded: encoded),
              let original = String(data: data, encoding: .utf8),
              !original.isEmpty, !original.contains("/"),
              original != ".", original != "..",
              !original.hasPrefix(".swz-")
        else { return (true, nil) }
        return (true, original)
    }

    /// 清扫目录内自家残留，返回新报告的保留未删备份路径
    /// （旧格式、原位已有同名条目、处理失败；调用方并入
    /// alreadyReported 去重，防每次刷新刷屏）。
    /// isWriteActive 为真（当前操作进行中）立即停手，
    /// 绝不删正在写的临时文件/正在用的备份。
    nonisolated static func sweepResidues(
        in directory: URL,
        isWriteActive: () -> Bool,
        alreadyReported: Set<String>,
        log: (String, LogLevel) -> Void) -> Set<String> {
        var newlyReported: Set<String> = []
        let names = (try? FileManager.default
            .contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names.sorted() {
            if isWriteActive() { break }
            let url = directory.appendingPathComponent(name)
            if name.hasPrefix(".swz-partial-"),
               UUID(uuidString: String(
                   name.dropFirst(".swz-partial-".count))) != nil {
                guard let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path),
                    (attributes[.type] as? FileAttributeType)
                        == .typeRegular else { continue }
                if isWriteActive() { break }
                do {
                    guard unlink(url.path) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain,
                                      code: Int(errno))
                    }
                    log(trf("[Hekate USB] 已清扫半成品残留：{0}。", url.path),
                        .warning)
                } catch {
                    log(trf("[Hekate USB] 半成品残留删除失败：{0}：{1}。请手动删除。", url.path, error.localizedDescription), .error)
                }
                continue
            }
            let parsed = parseBackupResidueName(name)
            guard parsed.isResidue else { continue }
            guard let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path),
                let fileType = attributes[.type] as? FileAttributeType,
                fileType == .typeDirectory || fileType == .typeRegular else {
                if !alreadyReported.contains(url.path) {
                    newlyReported.insert(url.path)
                    log(trf("[Hekate USB] 发现备份残留但类型异常，已保留未删：{0}。请确认后手动处理。", url.path), .warning)
                }
                continue
            }
            guard let originalName = parsed.originalName else {
                if !alreadyReported.contains(url.path) {
                    newlyReported.insert(url.path)
                    log(trf("[Hekate USB] 发现旧格式备份残留，无法确认归属，已保留未删：{0}。它可能是某次目录替换的旧目录唯一副本，请确认后手动处理。", url.path), .warning)
                }
                continue
            }
            let destination = directory
                .appendingPathComponent(originalName)
            if isWriteActive() { break }
            // 原位已有同名条目（大小写变体、断链符号链接
            // 都算）：无法证明它是替换落位的新目录，也可能
            // 是崩溃后用户手动新建的，备份仍是旧目录唯一
            // 副本——保守保留并报告（去重），绝不盲删。
            let destinationOccupied = names.contains {
                $0.lowercased() == originalName.lowercased()
            } || (try? FileManager.default.attributesOfItem(
                atPath: destination.path)) != nil
            if destinationOccupied {
                if !alreadyReported.contains(url.path) {
                    newlyReported.insert(url.path)
                    log(trf("[Hekate USB] 发现备份残留且原位置已有同名条目，无法确认是新目录落位还是手动新建，已保留未删：{0}（原位置：{1}）。它可能是旧目录唯一副本，请确认后手动处理。", url.path, destination.path), .warning)
                }
                continue
            }
            do {
                // 原位置缺失：备份是唯一副本，恢复回原名。
                try FileManager.default.moveItem(
                    at: url, to: destination)
                syncDirectory(directory)
                log(trf("[Hekate USB] 已恢复备份残留到原位置：{0}。", destination.path), .warning)
            } catch {
                // 恢复失败同样去重报告：仍每次清扫重试恢复，
                // 但不每次刷新刷屏报错。
                if !alreadyReported.contains(url.path) {
                    newlyReported.insert(url.path)
                    log(trf("[Hekate USB] 备份残留处理失败：{0}：{1}。请手动处理。", url.path, error.localizedDescription), .error)
                }
            }
        }
        return newlyReported
    }

    /// 大小写不敏感目标查重：返回第一个冲突路径，无冲突 nil。
    nonisolated static func caseInsensitiveCollision(
        paths: [String]) -> String? {
        var seen: Set<String> = []
        for path in paths {
            guard seen.insert(path.uppercased()).inserted else {
                return path
            }
        }
        return nil
    }

    /// FAT32 单文件上限 4GiB-1 字节；exFAT/APFS 无此限。
    nonisolated static let fat32MaxFileSize: UInt64 = 4_294_967_295

    nonisolated static func exceedsFAT32Limit(
        size: UInt64, fileSystemType: String?) -> Bool {
        size > fat32MaxFileSize && fileSystemType == "msdos"
    }

    /// 目标目录所在卷的文件系统类型（statfs f_fstypename，
    /// FAT32 为 msdos、exFAT 为 exfat）；目录还不存在时
    /// 逐级上溯到已存在的祖先。
    nonisolated static func fileSystemType(
        ofDirectory directory: URL) -> String? {
        var current = directory.standardizedFileURL
        while true {
            var info = statfs()
            if statfs(current.path, &info) == 0 {
                let capacity = MemoryLayout.size(
                    ofValue: info.f_fstypename)
                return withUnsafePointer(to: &info.f_fstypename) {
                    $0.withMemoryRebound(
                        to: CChar.self, capacity: capacity) {
                        String(cString: $0)
                    }
                }
            }
            let parent = current.deletingLastPathComponent()
                .standardizedFileURL
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    /// FAT32 4GiB 单文件预检：拷贝前拦截报错，不拷到一半
    /// 才被文件系统拒绝留半成品。返回错误文案，合法 nil。
    nonisolated static func fat32PrecheckError(
        sourceName: String, size: UInt64,
        destinationDirectory: URL) -> String? {
        guard exceedsFAT32Limit(
            size: size,
            fileSystemType: fileSystemType(ofDirectory: destinationDirectory))
        else { return nil }
        return trf("「{0}」大小 {1} 超过 FAT32 单文件 4GiB 上限，无法拷到这张 SD 卡，已中止。", sourceName, formatBytes(size))
    }

    /// 拷到目标目录内的临时名，写完同步后原子落位：
    /// replace 用 replaceItemAt 换掉旧文件，新文件用 moveItem；
    /// 取消/失败删临时文件，目标位置不留半成品、旧文件不先删。
    nonisolated private static func copyFileBlocking(
        _ source: URL, to destination: URL,
        expectedSize: UInt64? = nil,
        replaceExisting: Bool, replaceDirectory: Bool = false,
        cancelFlag: TransferCancelFlag,
        onEvent: @Sendable (String, LogLevel) -> Void = { _, _ in },
        onChunk: @Sendable (UInt64) -> Void) throws {
        let directory = destination.deletingLastPathComponent()
        // FAT32 4GiB 预检在建临时文件前：超限直接报错，
        // 目标位置与旧文件原样不动。
        let measuredSize = ((try? FileManager.default.attributesOfItem(
            atPath: canonicalPath(source)))?[.size] as? NSNumber)?
            .uint64Value ?? 0
        let sourceSize = expectedSize ?? measuredSize
        if let message = fat32PrecheckError(
            sourceName: source.lastPathComponent, size: sourceSize,
            destinationDirectory: directory) {
            throw NSError(domain: "SWizardNeo.HekateCopy", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        var temporary = directory.appendingPathComponent(
            ".swz-partial-\(UUID().uuidString)")
        while FileManager.default.fileExists(atPath: temporary.path) {
            temporary = directory.appendingPathComponent(
                ".swz-partial-\(UUID().uuidString)")
        }
        do {
            let reader = try FileHandle(forReadingFrom: source)
            defer { try? reader.close() }
            guard FileManager.default.createFile(
                atPath: temporary.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let writer = try FileHandle(forWritingTo: temporary)
            do {
                var written: UInt64 = 0
                while true {
                    if cancelFlag.isCancelled { throw CancellationError() }
                    let data = try reader.read(upToCount: 262_144) ?? Data()
                    if data.isEmpty { break }
                    try writer.write(contentsOf: data)
                    written += UInt64(data.count)
                    onChunk(UInt64(data.count))
                }
                // 源文件拷贝中被改大/改小都算不一致：写出字节
                // 与收集时大小不等就中止，不落位对不上的文件。
                if let expectedSize, written != expectedSize {
                    if cancelFlag.isCancelled { throw CancellationError() }
                    throw CocoaError(.fileReadCorruptFile)
                }
                // mtime 在 sync 前落好，sync 后不再改元数据。
                // attributesOfItem 不跟随符号链接，源是链接时
                // 取到的是链接自身 mtime；内容拷的是目标，
                // mtime 也须解析到目标再取。
                if let modified = (try? FileManager.default.attributesOfItem(
                    atPath: canonicalPath(source)))?[.modificationDate] {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: modified],
                        ofItemAtPath: temporary.path)
                }
                try writer.synchronize()
                try writer.close()
            } catch {
                try? writer.close()
                throw error
            }
            // 收尾阶段再查取消：改名前取消就删临时文件按取消报；
            // 一旦改名落地就是成功，之后到达的取消不再翻案。
            if cancelFlag.isCancelled { throw CancellationError() }
            if replaceDirectory {
                let backup = directory.appendingPathComponent(
                    backupResidueName(
                        forDestinationName: destination.lastPathComponent))
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(
                    atPath: destination.path, isDirectory: &isDirectory),
                    isDirectory.boolValue else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try FileManager.default.moveItem(at: destination, to: backup)
                do {
                    if cancelFlag.isCancelled { throw CancellationError() }
                    try FileManager.default.moveItem(at: temporary, to: destination)
                } catch {
                    do {
                        try FileManager.default.moveItem(at: backup, to: destination)
                        syncDirectory(directory)
                    } catch let restoreError {
                        onEvent("\(backup.path)：\(restoreError.localizedDescription)", .error)
                        throw restoreError
                    }
                    throw error
                }
                syncDirectory(directory)
                do {
                    try FileManager.default.removeItem(at: backup)
                } catch {
                    onEvent(trf("删同名文件夹「{0}」失败：{1}", backup.path, error.localizedDescription), .error)
                }
            } else if replaceExisting,
               FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(
                    destination, withItemAt: temporary,
                    backupItemName: nil, options: [.usingNewMetadataOnly])
            } else {
                // 目标中途被别人建出来时 moveItem 会失败报错，
                // 不会悄悄覆盖。
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            // 改名后刷目标目录，目录项落盘再算完成
            syncDirectory(directory)
            if cancelFlag.isCancelled {
                onEvent(trf("「{0}」已在取消到达前写完并落地，按成功处理。", destination.lastPathComponent),
                        .warning)
            }
        } catch {
            do {
                if FileManager.default.fileExists(atPath: temporary.path) {
                    try FileManager.default.removeItem(at: temporary)
                }
            } catch let cleanupError {
                // 半成品删不掉必须大声记日志带路径，不静默留残留
                onEvent(trf("半成品清理失败：{0}：{1}。请手动删除。", temporary.path, cleanupError.localizedDescription),
                        .error)
            }
            throw error
        }
    }

    /// fsync 目录本身，让改名产生的目录项真正落盘（FAT UMS
    /// 上拔卡/断电不丢目录项）。失败无从补救，静默即可。
    nonisolated private static func syncDirectory(_ directory: URL) {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        close(fd)
    }

    private func askConflict(fileName: String, existingSize: UInt64,
                             newSize: UInt64,
                             existingIsDirectory: Bool) async -> (ConflictDecision, Bool) {
        guard conflictContinuation == nil else {
            // 已有未决冲突弹窗时不覆盖它的 continuation，
            // 本项按跳过处理并记日志，不静默漏文件。
            logHandler(trf("[Hekate USB] 「{0}」冲突弹窗被占用，已跳过本项。", fileName), .warning)
            return (.skip, false)
        }
        conflictPromptGeneration = transferGeneration
        conflictPrompt = ConflictPrompt(fileName: fileName,
                                        existingSize: existingSize,
                                        newSize: newSize,
                                        existingIsDirectory: existingIsDirectory)
        return await withCheckedContinuation { continuation in
            conflictContinuation = continuation
        }
    }

    private func askReplaceDirectory(
        fileName: String,
        stats: (files: Int, folders: Int, bytes: UInt64)) async -> Bool {
        guard replaceDirectoryContinuation == nil else {
            logHandler(trf("[Hekate USB] 「{0}」替换目录确认被占用，已跳过本项。", fileName), .warning)
            return false
        }
        replaceDirectoryPromptGeneration = transferGeneration
        replaceDirectoryPrompt = ReplaceDirectoryPrompt(
            fileName: fileName, fileCount: stats.files,
            folderCount: stats.folders, totalBytes: stats.bytes)
        return await withCheckedContinuation { continuation in
            replaceDirectoryContinuation = continuation
        }
    }

    nonisolated static func formatBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(
            fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    nonisolated static func uniqueURL(for url: URL) -> URL {
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }
}
