import Foundation
import Localization
import DBIProtocol
import USBTransport
import MTPTransport
import NativeMTPTransport
import NetworkTransport

/// Mediator: orchestrates USB connection, DBI protocol, and file serving.
/// MainActor-isolated to safely drive @Observable state for SwiftUI.
@Observable
@MainActor
public final class InstallationCoordinator {
    public enum State: Sendable, Equatable {
        case idle
        case connecting
        case connected
        /// DBI session is open but the Switch hasn't requested data yet (user picking a game).
        case waitingForSwitch
        case transferring
        /// DBI 数据已传完（覆盖达标且静默无新请求），
        /// 等 Switch 收尾并按 B 退出发 EXIT。不是还在
        /// 传输：速度/用时已冻结，界面明说等收尾，
        /// 免得用户以为卡住干等（真机实测等半天）。
        case finishingOnSwitch
        case reconnecting(attempt: Int)
        case complete
        case error(String)

        /// True while an install is in flight and the queue must not change under it.
        public var isBusy: Bool {
            switch self {
            case .connecting, .connected, .waitingForSwitch, .transferring, .finishingOnSwitch, .reconnecting: true
            case .idle, .complete, .error: false
            }
        }
    }

    /// 顺序即界面顺序：MTP 第一、DBIbackend 第二、FTP 第三、Hekate USB 第四。
    public enum TransportMode: String, Sendable, CaseIterable {
        case mtp = "MTP"
        case dbiBackend = "DBI Backend"
        case network = "Network"
        case hekateUSB = "Hekate USB"

        /// 中文显示名（rawValue 保持英文，用于持久化设置）。
        public var displayName: String {
            switch self {
            case .dbiBackend: "DBIbackend"
            case .mtp: "MTP"
            case .network: "FTP"
            case .hekateUSB: "Hekate USB"
            }
        }
    }

    public private(set) var state: State = .idle
    /// 已点取消、等传输收尾：界面立即显示「正在取消…」，
    /// 一次点击就生效，不用连点确认有没有反应。
    public private(set) var isCancelling = false
    public var transportMode: TransportMode = .mtp
    public var mtpInstallDestination: MTPInstallDestination?
    public let progress = TransferProgress()
    public private(set) var logs: [LogEntry] = []

    private let transport: any TransportProtocol
    private let mtpDevice: any MTPDeviceProtocol
    private let mtpSession: any MTPSessionProtocol
    private let fileServer = FileServer()
    private let session: DBISession
    private let sessionDelegateAdapter: SessionDelegateAdapter
    private let reconnectPolicy: ReconnectPolicy
    private let ftpClient: any FTPUploadClientProtocol
    private var installTask: Task<Void, Never>?
    /// 安装代次：迟到的进度/日志回调与已取消任务的收尾写入
    /// 凭它识别作废，绝不污染下一轮安装。
    private var installGeneration = 0
    /// 日志上限，防长会话无限增长拖慢界面。
    private static let maxLogEntries = 2000
    private var queuedURLs: [URL] = []
    /// 入队时跳过的包及原因（完整句）：开始时横幅/日志
    /// 说过一次，完成时再逐项写清，免得只剩「已跳过」
    /// 莫名其妙。完成/取消/清队列后清除，失败保留供重试
    /// 成功时再报。
    private var pendingSkipReasons: [String] = []
    /// 疑似被同批另一个包包含的包及失败原因（文件名→
    /// 完整句）：不预先拒绝，照常入队先装；装失败/
    /// 未完成时才把原因提示出来，装成功则静默清除。
    private var containedFailureReasons: [String: String] = [:]
    /// 本轮启动时的模式快照：cancel 按它判断怎么通知对端，
    /// 不读可能已被界面改掉的 transportMode。
    private var runningMode: TransportMode?
    /// FTP 本轮已成功上传的文件名：失败重试时跳过，不重传。
    private var ftpCompletedFileNames: Set<String> = []
    /// 本轮 DBI 强制断开任务：看门狗与异常收尾共用一份，
    /// 只真断一次，后到者等同一结果，不重复 reset。
    private var forceDisconnectGeneration: Int?
    private var forceDisconnectTask: Task<Bool, Never>?
    /// DBI 完成判定覆盖率门槛：EXIT 只说明会话结束，
    /// 文件已发送区间覆盖率达到此比例才算装完（分母是
    /// 有效数据，见 XCIValidDataSize；留 10% 给 DBI
    /// 不请求的区段）；只探了尾部元数据一小块的文件
    /// 覆盖率远低于此，报未完成不冒充装完。
    private static let dbiInstalledCoverageThreshold = 0.9
    /// 数据传完判定静默时长：覆盖达标后这么久无新
    /// fileRange 请求，判数据已传完、等 Switch 收尾。
    /// 太短会把 NAND 写入间隙误判收尾，太长用户干等。
    private static let dbiFinishingSilence: TimeInterval = 3
    /// DBI 最后一块数据到达时刻（收尾判定与冻结统计用）。
    private var lastDBIChunkAt: Date?
    private var dbiFinishingWatchdog: Task<Void, Never>?
    private var dbiFinishingWatchdogGeneration: Int?
    /// 收尾提示本轮只记一次（静默/请求交替不刷日志）。
    private var dbiFinishingLogged = false
    /// FTP 传输结束通知（true 成功）：取消/失败后 AppState
    /// 失效已连接状态，要求确认 Switch 就绪后重新连接。
    public var onNetworkTransferEnded: (@MainActor (Bool) -> Void)?
    public var ftpAddress: String = ""
    public private(set) var networkInfo: String?

    public init(
        transport: (any TransportProtocol)? = nil,
        mtpDevice: (any MTPDeviceProtocol)? = nil,
        mtpSession: (any MTPSessionProtocol)? = nil,
        ftpClient: (any FTPUploadClientProtocol)? = nil,
        reconnectPolicy: ReconnectPolicy = .default
    ) {
        self.transport = transport ?? USBTransport().withRetry()
        self.mtpDevice = mtpDevice ?? MTPDevice()
        self.mtpSession = mtpSession ?? PrivilegedMTPSession()
        self.ftpClient = ftpClient ?? FTPUploadClient()
        self.reconnectPolicy = reconnectPolicy
        let adapter = SessionDelegateAdapter()
        self.sessionDelegateAdapter = adapter
        self.session = DBISession()
        self.session.delegate = adapter
    }

    /// 入队结果：实际新增 / 同名等原因跳过 / 传输中整批未入。
    /// 调用方横幅必须按实际新增对账，不能拿拖入数冒充已加入。
    public struct QueueResult: Equatable {
        public struct SkippedItem: Equatable {
            public let name: String
            /// 完整一句（含文件名与跳过原因）。
            public let reason: String
            public init(name: String, reason: String) {
                self.name = name
                self.reason = reason
            }
        }
        public var added: [URL] = []
        public var skippedItems: [SkippedItem] = []
        public var skippedNames: [String] { skippedItems.map(\.name) }
        public var busy = false
    }

    @discardableResult
    public func queueFiles(_ urls: [URL]) -> QueueResult {
        // 传输中队列不能变：FileServer/进度行被抽换会让在途会话错位
        guard !state.isBusy else {
            log(tr("正在传输，文件未加入队列。"), level: .warning)
            return QueueResult(busy: true)
        }
        if state == .complete {
            removeAllQueued()
            pendingSkipReasons = []
            containedFailureReasons = [:]
            state = .idle
        }

        var result = QueueResult()
        for url in urls {
            let name = url.lastPathComponent
            // 入队处自带防御：文件夹/非游戏包绝不注册成队列行，
            // 不靠调用方过滤（上层已展开，这里兜底）。
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory)
            guard exists, !isDirectory.boolValue,
                  ["nsp", "nsz", "xci", "xcz"]
                    .contains(url.pathExtension.lowercased()) else {
                log(trf("「{0}」不是游戏包，已忽略。", name), level: .warning)
                continue
            }
            // FileServer keys by name, so a second file with the same name can't be served.
            guard !queuedURLs.contains(where: { $0.lastPathComponent == name }) else {
                let reason = trf("已跳过 {0}：已在队列中", name)
                log(reason, level: .warning)
                result.skippedItems.append(
                    QueueResult.SkippedItem(name: name, reason: reason))
                if !pendingSkipReasons.contains(reason) {
                    pendingSkipReasons.append(reason)
                }
                continue
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            queuedURLs.append(url)
            fileServer.register(files: [url])
            progress.register(name: name, totalBytes: size)
            result.added.append(url)
        }

        // 同批包含判定只做标注、不预先拒绝：疑似被另
        // 一个包包含的包照常入队先装（预判错了把主程
        // 序跳掉代价更大，2026-12-21 真机 DBIbackend
        // 跳 XCI 留更新包）；装失败/未完成时再用包内
        // 核对结果提示原因，装成功静默。
        // 本体→更新→DLC 排序：FTP/MTP 顺序安装时更新
        // 包先于本体到达会被 DBI 拒绝；DBIbackend 清单
        // 顺序也按此排。稳定排序，同级保持拖入顺序。
        queuedURLs = queuedURLs.enumerated().sorted {
            let rankL = PackageTitleIDs.installRank(
                fileName: $0.element.lastPathComponent)
            let rankR = PackageTitleIDs.installRank(
                fileName: $1.element.lastPathComponent)
            if rankL != rankR { return rankL < rankR }
            return $0.offset < $1.offset
        }.map(\.element)
        let infos = queuedURLs.map {
            PackageTitleIDs.info(url: $0)
        }
        containedFailureReasons = [:]
        for index in PackageTitleIDs.containedIndices(infos: infos) {
            let name = queuedURLs[index].lastPathComponent
            if let reason = PackageTitleIDs.failureReason(
                name: name, info: infos[index], infos: infos) {
                containedFailureReasons[name] = reason
            }
        }

        if !result.added.isEmpty {
            log(trf("已加入队列 {0} 个文件", result.added.count))
        }
        return result
    }

    /// Empties the queue but keeps the Activity Log for diagnostics.
    public func clearQueue() {
        guard !state.isBusy else { return }
        removeAllQueued()
        pendingSkipReasons = []
        containedFailureReasons = [:]
        state = .idle
    }

    public func startInstallation() {
        switch state {
        case .idle: break
        case .error: progress.resetProgress()
        default: return
        }
        guard fileServer.fileCount > 0 else {
            log(tr("队列中没有文件"))
            return
        }
        // 同步占位：状态立刻变 busy，任务真正跑起来之前
        // 双击/重复调用也进不来（防双启动）。
        installGeneration += 1
        let generation = installGeneration
        state = .connecting

        sessionDelegateAdapter.onLog = { [weak self] message, level in
            Task { @MainActor in
                guard let self, generation == self.installGeneration else { return }
                self.log(message, level: level)
            }
        }
        sessionDelegateAdapter.onFileChunk = { [weak self] fileName, bytesInChunk, totalOffset in
            Task { @MainActor in
                guard let self, generation == self.installGeneration,
                      self.state.isBusy else { return }
                if self.state == .waitingForSwitch
                    || self.state == .finishingOnSwitch {
                    // 收尾等待中又来请求：Switch 还要数据，
                    // 回传输中并解冻统计，不冒充已传完。
                    self.state = .transferring
                    self.progress.resumeTransfer()
                }
                self.lastDBIChunkAt = Date()
                self.ensureDBIFinishingWatchdog(generation: generation)
                // DBI 是随机读：Switch 先读尾部元数据，totalOffset
                // 会直接跳到文件尾。按实际发送区间记唯一字节，
                // 重复请求同一段不重复计数，进度/速度才真实。
                let length = UInt64(bytesInChunk)
                let offset = totalOffset >= length ? totalOffset - length : 0
                self.progress.recordSentRange(
                    fileName: fileName, offset: offset, length: length)
            }
        }

        // 模式/地址在占位时快照，任务跑起来后外界改动不影响本轮
        let mode = transportMode
        runningMode = mode
        // 进度分母按模式定：DBIbackend 只请求有效数据
        // （未修剪 XCI 尾部填充不传），其余模式整文件发送。
        // 重试换模式时在这里重新校准，不留上一轮口径。
        for url in queuedURLs {
            let size = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            progress.updateTotalBytes(
                fileName: url.lastPathComponent,
                totalBytes: mode == .dbiBackend
                    ? XCIValidDataSize.effectiveBytes(url: url, fileSize: size)
                    : size)
        }
        sessionDelegateAdapter.resetChunkedFileNames()
        lastDBIChunkAt = nil
        dbiFinishingLogged = false
        session.clearAbort()
        let address = ftpAddress
        installTask = Task { [weak self] in
            await self?.runInstallation(generation: generation, mode: mode,
                                        ftpAddress: address)
        }
    }

    public func cancel() {
        guard let installTask, state.isBusy, !isCancelling else { return }
        // 一次点击立即取消：界面当场变「正在取消…」+ 日志说明，
        // 任务取消信号同时发出（USB 最迟 1 秒见标志、FTP 关 socket）。
        // busy 保持到任务真正收尾，期间不能重启安装或切模式。
        isCancelling = true
        // DBIbackend 不立即取消任务：先让当前文件块发完，
        // 下一条请求回零长度应答，DBI 短读报错退出安装
        // （协议层通知）。立即取消任务会截断半块，DBI
        // 死等剩余字节；USB reset 在 macOS 上系统自动
        // 恢复配置，DBI 同样感知不到——两条老路真机
        // 反复卡住，根因在此。其余模式立即取消。
        if (runningMode ?? transportMode) != .dbiBackend {
            installTask.cancel()
        }
        networkInfo = nil
        log(tr("正在取消安装…"), level: .warning)
        if (runningMode ?? transportMode) == .network {
            // FTP 取消序列在 FTPUploadClient 内执行：ABOR +
            // 强制重置数据/控制连接（RST），每步日志由它回报。
            // 普通关 socket 是 FIN 正常结束，DBI 当文件传完
            // 收尾卡安装界面（真机实测），绝不能退回普通断开。
            log(tr("正在通知 Switch 中止 FTP 传输并强制断开连接…"),
                level: .warning)
        }
        if (runningMode ?? transportMode) == .dbiBackend {
            // 协议层中止：当前块发完，下一条请求回零长度
            // 应答，DBI 短读报错退出。看门狗兜底：6 秒内
            // 会话没结束（Switch 没发新请求/没退出），再
            // 强制去配置+重置 USB 并取消任务，双保险。
            log(tr("正在通知 Switch 中止安装（当前文件块发完即停）…"),
                level: .warning)
            session.requestAbort()
            let generation = installGeneration
            let task = installTask
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, generation == self.installGeneration,
                      self.isCancelling else { return }
                self.log(tr("Switch 未按协议退出，强制断开 USB 通知 DBI…"),
                         level: .warning)
                // 先置取消标志再强制断开：reset 引发的
                // disconnected 若先被重连循环接住、而任务
                // 还没取消，重连循环会误判断线去重连，
                // 取消反被撤销。顺序绝不能反。
                task.cancel()
                _ = await self.forceDisconnectOnce(generation: generation)
            }
        }
    }

    /// 取消并等任务收尾（断开 FTP/切模式解锁前用）。
    public func cancelAndWait() async {
        cancel()
        await installTask?.value
    }

    /// 等当前安装任务收尾（无任务立即返回）。
    public func waitForInstallToFinish() async {
        await installTask?.value
    }

    public func reset() {
        installTask?.cancel()
        installGeneration += 1 // 旧任务收尾写入与迟到回调全部作废
        isCancelling = false
        state = .idle
        removeAllQueued()
        pendingSkipReasons = []
        containedFailureReasons = [:]
        logs.removeAll()
        networkInfo = nil
    }

    /// The queue lives in three places (URLs, progress rows, file server); change them together.
    private func removeAllQueued() {
        ftpCompletedFileNames = []
        queuedURLs.removeAll()
        progress.clear()
        fileServer.removeAll()
    }

    // MARK: - Private

    private func runInstallation(generation: Int, mode: TransportMode,
                                 ftpAddress: String) async {
        switch mode {
        case .dbiBackend:
            await runDBIBackendInstallation(generation: generation)
        case .mtp:
            await runMTPInstallation(generation: generation)
        case .network:
            await runNetworkInstallation(generation: generation,
                                         ftpAddress: ftpAddress)
        case .hekateUSB:
            // Hekate USB 是本地 SD 卡文件管理，不走安装队列。
            if generation == installGeneration { state = .idle }
            log(tr("Hekate USB 模式直接管理 SD 卡文件，不用安装队列。"), level: .warning)
        }
        if generation == installGeneration {
            installTask = nil
            isCancelling = false
        }
    }

    /// 只有当前代次能写状态；已取消/已 reset 的旧任务收尾不覆盖新状态。
    private func setState(_ newState: State, generation: Int) {
        guard generation == installGeneration else { return }
        state = newState
    }

    /// 取消/完成收尾：自动清空队列，不用手动点「清空队列」。
    /// 失败不走这里——队列保留供「重试安装」（FTP 还跳过已传文件）。
    /// 原设计三处都留队列（取消免重拖、完成留进度、失败重试），
    /// 真机反馈取消后手动清多余，改为取消/完成自动清。
    private func finishClearingQueue(_ newState: State, generation: Int) {
        guard generation == installGeneration else { return }
        removeAllQueued()
        if newState != .complete {
            pendingSkipReasons = []
        }
        // 装成功/取消都不再提示疑似重复原因。
        containedFailureReasons = [:]
        state = newState
    }

    /// 失败提示附疑似重复原因：只附指定文件（DBI
    /// 未完成名单 / FTP·MTP 失败文件），没指定则附
    /// 全部疑似包。装成功不调用、不提示。
    private func appendingContainedReasons(
        to message: String, fileNames: [String]? = nil
    ) -> String {
        let reasons = (fileNames ?? Array(containedFailureReasons.keys))
            .compactMap { containedFailureReasons[$0] }
        guard !reasons.isEmpty else { return message }
        return message + " " + reasons.joined(separator: " ")
    }

    /// 完成时逐项复述跳过原因并清除：入队时的横幅容易
    /// 被传输日志刷掉，完成只报「安装完成」用户会忘了
    /// 那个包为什么没装。须在完成日志之后调用。
    private func logCompletionSkipReasons() {
        for reason in pendingSkipReasons {
            log(reason, level: .warning)
        }
        pendingSkipReasons = []
    }

    /// 本轮只强制断开一次：看门狗、协议中止、取消与异常
    /// 收尾谁先到谁执行，其余等同一任务结果。日志在任务
    /// 内打，保证等它的人（安装任务收尾）返回时日志已在。
    private func forceDisconnectOnce(generation: Int) async -> Bool {
        if forceDisconnectGeneration == generation,
           let existing = forceDisconnectTask {
            return await existing.value
        }
        forceDisconnectGeneration = generation
        let transport = self.transport
        let task = Task { [weak self] () -> Bool in
            let notified = await transport.forceDisconnect()
            if let self, generation == self.installGeneration {
                if notified {
                    self.log(tr("USB 已强制断开，已通知 Switch 端 DBI 退出等待。"),
                             level: .warning)
                } else {
                    self.log(tr("USB 强制断开失败，未能确认通知 Switch；")
                        + tr("若 DBI 仍卡住，请在 Switch 上按 B 退出或拔线重插。"),
                             level: .error)
                }
            }
            return notified
        }
        forceDisconnectTask = task
        return await task.value
    }

    // MARK: - DBI Backend Path

    private func runDBIBackendInstallation(generation: Int) async {
        setState(.connecting, generation: generation)
        log(tr("正在连接 Switch（DBIbackend）…"), level: .info)

        var didConnect = false
        do {
            try await transport.connect()
            didConnect = true
            try Task.checkCancellation()
            setState(.connected, generation: generation)
            log(tr("已连接 Switch"), level: .info)

            try await runSessionWithReconnect(generation: generation)

            // EXIT 只说明 Switch 结束了会话，不等于队列全装了：
            // 按每文件已发送区间覆盖率判定——零 chunk 报未
            // 安装，只探了元数据/传一半覆盖率不足报未完成，
            // 全部达标才算完成，否则部分完成。
            let queuedNames = queuedURLs.map(\.lastPathComponent)
            var installed: Set<String> = []
            var notRequested: [String] = []
            var insufficient: [String] = []
            for url in queuedURLs {
                let name = url.lastPathComponent
                let fileSize = (try? FileManager.default
                    .attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                // 分母用有效数据而非文件总大小：未修剪 XCI
                // 尾部填充 DBI 永不请求，按总大小算覆盖率
                // 装完也只有七成多，会误报未完成（真机实测）。
                let size = XCIValidDataSize.effectiveBytes(
                    url: url, fileSize: fileSize)
                let coverage = sessionDelegateAdapter.coverageBytes(fileName: name)
                if coverage == 0 {
                    notRequested.append(name)
                } else if size > 0,
                          Double(coverage) >= Double(size) * Self.dbiInstalledCoverageThreshold {
                    installed.insert(name)
                } else {
                    let percent = size > 0
                        ? Int(Double(coverage) * 100 / Double(size)) : 0
                    insufficient.append("\(name)（\(percent)%）")
                }
            }
            if notRequested.isEmpty && insufficient.isEmpty {
                progress.markAllComplete()
                finishClearingQueue(.complete, generation: generation)
                log(tr("安装完成！队列已自动清空。"), level: .info)
                logCompletionSkipReasons()
            } else {
                progress.markComplete(fileNames: installed)
                var message = trf("部分完成：{0}/{1} 个文件已传输；",
                                  installed.count, queuedNames.count)
                if !notRequested.isEmpty {
                    message += trf("未安装（Switch 未请求）：{0}。",
                                   notRequested.joined(separator: "、"))
                }
                if !insufficient.isEmpty {
                    message += trf("未完成（传输覆盖率不足）：{0}。",
                                   insufficient.joined(separator: "、"))
                }
                message += tr("请在 Switch 上确认后重新安装未完成的文件。")
                message = appendingContainedReasons(
                    to: message,
                    fileNames: notRequested + insufficient.map {
                        String($0.split(separator: "（").first ?? "")
                    })
                setState(.error(message), generation: generation)
                log(message, level: .warning)
            }
        } catch is CancellationError {
            // 异常收尾强制断开：普通 disconnect 对端感知
            // 不到，DBI 会继续等数据卡住。看门狗已断过
            // 的本轮不重复断（forceDisconnectOnce）。
            if didConnect {
                _ = await forceDisconnectOnce(generation: generation)
            }
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，队列已自动清空。"), level: .warning)
        } catch DBIError.abortedByUser {
            // 协议中止已通知 DBI 报错退出；再强制断开 USB
            // 让 gadget 彻底拆除，不留半开会话。
            _ = await forceDisconnectOnce(generation: generation)
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，已通知 Switch 中止，队列已自动清空。"),
                level: .warning)
        } catch {
            // 会话异常（断线重连耗尽/协议错误等）同样强制
            // 断开拆除 gadget，不留半开会话让 DBI 死等；
            // 从未连上则不碰设备。
            if didConnect {
                _ = await forceDisconnectOnce(generation: generation)
            }
            let message = appendingContainedReasons(
                to: error.localizedDescription)
            setState(.error(message), generation: generation)
            log(trf("错误：{0}。队列保留，可点「重试安装」。", message), level: .error)
        }

        try? await transport.disconnect()
    }

    /// 收尾看门狗：DBI 传完数据不发 EXIT，要等用户在
    /// Switch 显示完成后按 B 退出才发。覆盖达标且静默
    /// 无新请求时切到「等待收尾」并冻结速度/用时，
    /// 界面明说下一步，不让用户对着「安装中」干等。
    /// 只改显示状态，不提前判完成/清队列——完成仍以
    /// EXIT 到达后的覆盖率判定为准。
    private func ensureDBIFinishingWatchdog(generation: Int) {
        guard runningMode == .dbiBackend,
              dbiFinishingWatchdogGeneration != generation else { return }
        dbiFinishingWatchdogGeneration = generation
        dbiFinishingWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, generation == self.installGeneration,
                      self.state.isBusy, !self.isCancelling else { break }
                guard self.state == .transferring,
                      let last = self.lastDBIChunkAt,
                      Date().timeIntervalSince(last)
                          >= Self.dbiFinishingSilence,
                      !self.progress.files.isEmpty,
                      self.progress.files.allSatisfy({
                          $0.totalBytes > 0
                              && $0.fraction
                                  >= Self.dbiInstalledCoverageThreshold
                      }) else { continue }
                self.progress.finishTransfer(at: last)
                self.state = .finishingOnSwitch
                if !self.dbiFinishingLogged {
                    self.dbiFinishingLogged = true
                    self.log(tr("数据已传输完成，等待 Switch 收尾；Switch 显示完成后按 B 退出 DBI，这边随即完成。"),
                             level: .info)
                }
            }
            if let self,
               self.dbiFinishingWatchdogGeneration == generation {
                self.dbiFinishingWatchdog = nil
                self.dbiFinishingWatchdogGeneration = nil
            }
        }
    }

    private func runSessionWithReconnect(generation: Int) async throws {
        var reconnectAttempts = 0

        while true {
            do {
                setState(.waitingForSwitch, generation: generation)
                // 首次会话无限等用户选游戏；重连后 Switch 应很快
                // 恢复请求，180 秒无任何命令判失败，不无限等待。
                try await session.run(
                    transport: transport, fileServer: fileServer,
                    inactivityLimit: reconnectAttempts > 0
                        ? .seconds(180) : nil)
                return
            } catch let error as USBError where error == .disconnected {
                // 取消中（含看门狗强制断开引发的 disconnected）
                // 绝不重连：isCancelling 在点取消时同步置位，
                // 比任务取消标志更早可见。
                if Task.isCancelled || isCancelling {
                    throw CancellationError()
                }
                guard reconnectAttempts < reconnectPolicy.maxAttempts else {
                    throw error
                }

                reconnectAttempts += 1
                setState(.reconnecting(attempt: reconnectAttempts),
                         generation: generation)
                log(trf("连接已断开，正在重连（{0}/{1}）…", reconnectAttempts, reconnectPolicy.maxAttempts), level: .warning)

                try? await transport.disconnect()

                if reconnectPolicy.baseDelay > 0 {
                    try await Task.sleep(for: .seconds(reconnectPolicy.baseDelay))
                }
                if Task.isCancelled || isCancelling {
                    throw CancellationError()
                }

                try await transport.connect()
                log(tr("已重新连接 Switch，等待它恢复请求（长时间无响应将判失败）。"),
                    level: .info)
            }
        }
    }

    // MARK: - MTP Path

    private func runMTPInstallation(generation: Int) async {
        setState(.connecting, generation: generation)
        log(tr("正在连接 Switch（MTP）…"), level: .info)
        log(tr("MTP 需要管理员权限才能从 macOS 手中接管 USB。"), level: .warning)

        let files = queuedURLs.map { url -> PrivilegedMTPSession.FileToInstall in
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            return PrivilegedMTPSession.FileToInstall(path: url.path, name: url.lastPathComponent, size: size)
        }

        let mtpSess = mtpSession

        do {
            try await mtpSess.install(
                files: files,
                targetStorageID: mtpInstallDestination?.storageID,
                onProgress: { [weak self] fileName, sent, total in
                    Task { @MainActor in
                        guard let self, generation == self.installGeneration,
                              self.state.isBusy else { return }
                        if self.state == .connecting { self.state = .transferring }
                        self.progress.updateProgress(fileName: fileName, transferredBytes: sent)
                    }
                },
                onLog: { [weak self] (message: String) in
                    Task { @MainActor in
                        guard let self, generation == self.installGeneration else { return }
                        // 助手开始发文件即传输中，不再停在「连接中」
                        if message.hasPrefix(tr("正在安装")),
                           self.state == .connecting {
                            self.state = .transferring
                        }
                        self.log("[MTP] \(message)", level: .debug)
                    }
                }
            )

            finishClearingQueue(.complete, generation: generation)
            log(tr("安装完成！队列已自动清空。"), level: .info)
            logCompletionSkipReasons()
        } catch is CancellationError {
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，队列已自动清空。"), level: .warning)
        } catch {
            let message = appendingContainedReasons(
                to: error.localizedDescription)
            setState(.error(message), generation: generation)
            log(trf("错误：{0}。队列保留，可点「重试安装」。", message), level: .error)
        }
    }

    // MARK: - Network Path

    private func runNetworkInstallation(generation: Int, ftpAddress: String) async {
        setState(.connecting, generation: generation)

        guard let connection = FTPConnectionInfo.parse(ftpAddress) else {
            setState(.error(tr("FTP 地址无效。请输入 Switch 的 IP:端口（例如 192.168.1.100:5000）")),
                     generation: generation)
            log(trf("FTP 地址无效：{0}", ftpAddress), level: .error)
            return
        }

        log(trf("正在连接 Switch FTP（{0}）…", connection.displayString), level: .info)
        var currentFileName: String?

        do {
            setState(.transferring, generation: generation)
            // 上传开始就计时：平均速度 = 实际已发送字节 / 真实用时，
            // 字节由原生 FTP 逐块 send() 计数，不靠百分比推算。
            progress.beginTransfer()

            for url in queuedURLs {
                try Task.checkCancellation()
                let fileName = url.lastPathComponent
                currentFileName = fileName
                // 重试跳过本轮已成功的文件，不重传已装好的。
                if ftpCompletedFileNames.contains(fileName) {
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                    progress.updateProgress(fileName: fileName, transferredBytes: size)
                    log(trf("{0} 本轮已上传成功，跳过。", fileName), level: .info)
                    continue
                }
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0

                try await ftpClient.upload(
                    file: url,
                    to: connection,
                    onProgress: { [weak self] sentBytes in
                        Task { @MainActor in
                            guard let self, generation == self.installGeneration,
                                  self.state.isBusy else { return }
                            self.progress.updateProgress(
                                fileName: fileName,
                                transferredBytes: min(sentBytes, fileSize))
                        }
                    },
                    onLog: { [weak self] (message: String) in
                        Task { @MainActor in
                            guard let self, generation == self.installGeneration else { return }
                            self.log("[FTP] \(message)", level: .debug)
                        }
                    }
                )

                ftpCompletedFileNames.insert(fileName)
                progress.updateProgress(fileName: fileName,
                                        transferredBytes: fileSize)
                log(trf("{0} 上传完成，以 Switch 显示为准。", fileName), level: .info)
            }

            finishClearingQueue(.complete, generation: generation)
            log(tr("全部文件上传完成，以 Switch 显示为准。队列已自动清空。"), level: .info)
            logCompletionSkipReasons()
            if generation == installGeneration {
                onNetworkTransferEnded?(true)
            }
        } catch is CancellationError {
            finishClearingQueue(.idle, generation: generation)
            log(tr("FTP 传输已取消，队列已自动清空。已强制断开连接通知 Switch 端 DBI ")
                + tr("退出安装。若 DBI 仍停在安装界面，请在 Switch 上按 B 退出。"),
                level: .warning)
            if generation == installGeneration {
                onNetworkTransferEnded?(false)
            }
        } catch {
            let message = appendingContainedReasons(
                to: error.localizedDescription,
                fileNames: currentFileName.map { [$0] })
            setState(.error(message), generation: generation)
            log(trf("FTP 错误：{0}。队列保留，可点「重试安装」；", message)
                + tr("请在 Switch 上确认 DBI 已退出安装界面后再重试。"), level: .error)
            if generation == installGeneration {
                onNetworkTransferEnded?(false)
            }
        }
    }

    public func log(_ message: String, level: LogLevel = .info) {
        logs.append(LogEntry(message: message, level: level))
        if logs.count > Self.maxLogEntries {
            logs.removeFirst(logs.count - Self.maxLogEntries)
        }
    }
}
