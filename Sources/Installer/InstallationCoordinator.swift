import Foundation
import Darwin
import Localization
import DBIProtocol
import USBTransport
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
    /// 本轮启动时的模式快照：cancel 按它判断怎么通知对端，
    /// 不读可能已被界面改掉的 transportMode。
    private var runningMode: TransportMode?
    /// FTP 失败重试时只复用同一目标地址、同一文件版本的成功记录。
    private struct FTPUploadVersion: Equatable {
        let address: String
        let device: dev_t
        let inode: ino_t
        let size: UInt64
        let modifiedSeconds: time_t
        let modifiedNanos: Int
        let changedSeconds: time_t
        let changedNanos: Int

        init?(url: URL, address: String) {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_size >= 0 else { return nil }
            self.address = address
            device = info.st_dev
            inode = info.st_ino
            size = UInt64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }
    private var ftpCompletedUploads: [String: FTPUploadVersion] = [:]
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
        mtpSession: (any MTPSessionProtocol)? = nil,
        ftpClient: (any FTPUploadClientProtocol)? = nil,
        reconnectPolicy: ReconnectPolicy = .default
    ) {
        self.transport = transport ?? USBTransport().withRetry()
        self.mtpSession = mtpSession ?? PrivilegedMTPSession()
        self.ftpClient = ftpClient ?? FTPUploadClient()
        self.reconnectPolicy = reconnectPolicy
        let adapter = SessionDelegateAdapter()
        self.sessionDelegateAdapter = adapter
        self.session = DBISession()
        self.session.delegate = adapter
    }

    /// 解析符号链接后的目标文件大小：attributesOfItem 不跟随
    /// 链接，拿链接自身大小（路径长度）当进度分母会让 FTP/MTP
    /// 进度瞬间爆表。所有分母/发送大小统一走这里。
    nonisolated static func resolvedFileSize(_ url: URL) -> UInt64 {
        (try? FileManager.default.attributesOfItem(
            atPath: url.resolvingSymlinksInPath().path)[.size] as? UInt64) ?? 0
    }

    private static let supportedExtensions: Set<String> = [
        "nsp", "nsz", "xci", "xcz",
    ]

    /// 队列安装顺序档位，只看文件名、不解析包内票据：
    /// XCI/XCZ 本体最前，其次无更新/DLC 标记的本体，
    /// 再 [UPD]/标题 ID 以 800 结尾的更新，DLC 最后。
    /// 只排序不预跳：疑似重复包照样入队先装，装不上
    /// 再由失败提示说明。
    public nonisolated static func installOrderRank(fileName: String) -> Int {
        let name = fileName.lowercased()
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "xci" || ext == "xcz" { return 0 }
        // 方括号里的 16 位十六进制标题 ID：尾三位 000 本体、
        // 800 更新、其余（001、002…）是 DLC。
        var bracketTitleSuffix: String?
        var rest = Substring(name)
        while let open = rest.firstIndex(of: "["),
              let close = rest[open...].firstIndex(of: "]") {
            let inside = rest[rest.index(after: open)..<close]
            if inside.count == 16,
               inside.allSatisfy({ $0.isHexDigit }) {
                bracketTitleSuffix = String(inside.suffix(3))
                break
            }
            rest = rest[rest.index(after: close)...]
        }
        if name.contains("[dlc]")
            || (bracketTitleSuffix != nil
                && bracketTitleSuffix != "000"
                && bracketTitleSuffix != "800") {
            return 3
        }
        if name.contains("[upd]") || name.contains("[update]")
            || bracketTitleSuffix == "800" {
            return 2
        }
        return 1
    }

    /// 入队结果：实际新增 / 同名等原因跳过 / 传输中整批未入。
    /// 调用方横幅必须按实际新增对账，不能拿拖入数冒充已加入。
    public struct QueueResult: Equatable {
        public var added: [URL] = []
        public var skippedNames: [String] = []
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
                  Self.supportedExtensions
                    .contains(url.pathExtension.lowercased()) else {
                log(trf("「{0}」不是游戏包，已忽略。", name), level: .warning)
                result.skippedNames.append(name)
                continue
            }
            // FileServer keys by name, so a second file with the same name can't be served.
            guard !queuedURLs.contains(where: { $0.lastPathComponent == name }) else {
                log(trf("已跳过 {0}：已在队列中", name), level: .warning)
                result.skippedNames.append(name)
                continue
            }
            let size = Self.resolvedFileSize(url)
            queuedURLs.append(url)
            fileServer.register(files: [url])
            progress.register(name: name, totalBytes: size)
            result.added.append(url)
        }

        if !result.added.isEmpty {
            // 整队按本体→更新→DLC 稳定排序：分批拖入时
            // 后拖的本体也排到先拖的更新/DLC 前面，同档
            // 保持原相对顺序。进度行与队列同步重排。
            queuedURLs.sort {
                Self.installOrderRank(fileName: $0.lastPathComponent)
                    < Self.installOrderRank(fileName: $1.lastPathComponent)
            }
            progress.files.sort {
                Self.installOrderRank(fileName: $0.name)
                    < Self.installOrderRank(fileName: $1.name)
            }
            result.added.sort {
                Self.installOrderRank(fileName: $0.lastPathComponent)
                    < Self.installOrderRank(fileName: $1.lastPathComponent)
            }
            log(trf("已加入队列 {0} 个文件", result.added.count))
        }
        return result
    }

    /// Empties the queue but keeps the Activity Log for diagnostics.
    public func clearQueue() {
        guard !state.isBusy else { return }
        removeAllQueued()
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
            // FTP/MTP 整文件发送、DBIbackend 有效数据：分母一律
            // 用解析链接后的目标大小，不用链接自身大小。
            let size = Self.resolvedFileSize(url)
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
        logs.removeAll()
        networkInfo = nil
    }

    /// The queue lives in three places (URLs, progress rows, file server); change them together.
    private func removeAllQueued() {
        ftpCompletedUploads.removeAll()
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
        state = newState
    }

    /// 本轮只强制断开一次：看门狗、协议中止、取消与异常
    /// 收尾谁先到谁执行，其余等同一任务结果。日志在任务
    /// 内打，保证等它的人（安装任务收尾）返回时日志已在。
    private func forceDisconnectOnce(generation: Int) async -> Bool {
        // reset() 只 cancel 旧任务不等收尾：旧任务迟到走到这里
        // 时，新安装可能已经 connect 上同一 transport。此时对设备
        // 执行 SET_CONFIGURATION 0 + reset 会把新会话打断（表现为
        // 瞬间断线并烧掉重连预算）。旧代次一律不动设备——死会话
        // 的半开 gadget 由新安装的连接流程重建，无需旧任务代劳。
        guard generation == installGeneration else { return false }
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

        // 固定本轮启动时的有效数据分母，EXIT 时不再查询源文件。
        let initialSizes = Dictionary(uniqueKeysWithValues: progress.files.map {
            ($0.name, $0.totalBytes)
        })
        var didConnect = false
        do {
            // 首次 connect 失败纳入同一套三次重连预算：设备
            // 枚举/DBI 刚启动时首次连接常 transient 失败，
            // 不该一次就判死；安装失败本身仍不重试。
            let connectAttempts = try await connectWithReconnect(
                generation: generation)
            didConnect = true
            try Task.checkCancellation()
            setState(.connected, generation: generation)
            log(tr("已连接 Switch"), level: .info)

            try await runSessionWithReconnect(
                generation: generation,
                initialReconnectAttempts: connectAttempts)
            // 先断开再发布 complete/error（与取消路径同口径）：
            // 状态先变非 busy 的话，用户立刻重试/新装会 connect，
            // 本轮尾随 disconnect 迟到会打断新连接。断开期间
            // 状态仍 busy，发布后无尾随断开竞态。断开期间点
            // 取消仍由下面的 isCancelling 检查接住。
            try? await transport.disconnect()
            guard generation == installGeneration else { return }
            if isCancelling { throw CancellationError() }

            // EXIT 只说明 Switch 结束了会话，不等于队列全装了：
            // 按每文件已发送区间覆盖率判定——零 chunk 报未
            // 安装，只探了元数据/传一半覆盖率不足报未完成，
            // 全部达标才算完成，否则部分完成。
            let queuedNames = queuedURLs.map(\.lastPathComponent)
            var installed: Set<String> = []
            var notRequested: [String] = []
            var insufficient: [String] = []
            for name in queuedNames {
                let size = initialSizes[name] ?? 0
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
                message += dbiTitleModeFailureHint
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
            try? await transport.disconnect()
            guard generation == installGeneration else { return }
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，队列已自动清空。"), level: .warning)
            return
        } catch DBIError.abortedByUser {
            // 协议中止已通知 DBI 报错退出；再强制断开 USB
            // 让 gadget 彻底拆除，不留半开会话。
            _ = await forceDisconnectOnce(generation: generation)
            try? await transport.disconnect()
            guard generation == installGeneration else { return }
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，已通知 Switch 中止，队列已自动清空。"),
                level: .warning)
            return
        } catch {
            // 会话异常（断线重连耗尽/协议错误等）同样强制
            // 断开拆除 gadget，不留半开会话让 DBI 死等；
            // 从未连上则不碰设备。
            if didConnect {
                _ = await forceDisconnectOnce(generation: generation)
            }
            // 同上：先断开再发布 error，尾随 disconnect 不许
            // 打断用户立刻重试的新连接。从未连上也断一次清
            // 半开连接（原尾随断开口径不变，次数不变）。
            try? await transport.disconnect()
            guard generation == installGeneration else { return }
            setState(.error(error.localizedDescription + "\n" + dbiTitleModeFailureHint),
                     generation: generation)
            log(trf("错误：{0}。队列保留，可点「重试安装」。", error.localizedDescription)
                + dbiTitleModeFailureHint, level: .error)
        }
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
        Task { [weak self] in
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
                self.dbiFinishingWatchdogGeneration = nil
            }
        }
    }

    /// 首次连接带重连：失败后按 reconnectPolicy 重试
    /// （状态/日志与断线重连同一口径），返回已消耗的
    /// 重连次数，供会话断线重连共享同一预算。取消立即停，
    /// 不把取消当连接失败继续重试。
    private func connectWithReconnect(
        generation: Int,
        initialAttempts: Int = 0
    ) async throws -> Int {
        var reconnectAttempts = initialAttempts
        while true {
            do {
                try await transport.connect()
                return reconnectAttempts
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled || isCancelling {
                    throw CancellationError()
                }
                guard reconnectAttempts < reconnectPolicy.maxAttempts else {
                    throw error
                }
                reconnectAttempts += 1
                setState(.reconnecting(attempt: reconnectAttempts),
                         generation: generation)
                log(trf("连接失败，正在重连（{0}/{1}）…", reconnectAttempts, reconnectPolicy.maxAttempts), level: .warning)
                try? await transport.disconnect()
                if reconnectPolicy.baseDelay > 0 {
                    try await Task.sleep(
                        for: .seconds(reconnectPolicy.baseDelay))
                }
                if Task.isCancelled || isCancelling {
                    throw CancellationError()
                }
            }
        }
    }

    private func runSessionWithReconnect(
        generation: Int, initialReconnectAttempts: Int = 0) async throws {
        var reconnectAttempts = initialReconnectAttempts
        // 会话断线重连次数单独计：首次 connect 重试消耗的是
        // 重连预算，但首次会话仍无限等用户选游戏，不套 180 秒。
        var sessionReconnects = 0

        while true {
            do {
                setState(.waitingForSwitch, generation: generation)
                // 首次会话无限等用户选游戏；重连后 Switch 应很快
                // 恢复请求，180 秒无任何命令判失败，不无限等待。
                try await session.run(
                    transport: transport, fileServer: fileServer,
                    inactivityLimit: sessionReconnects > 0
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
                sessionReconnects += 1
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

                reconnectAttempts = try await connectWithReconnect(
                    generation: generation,
                    initialAttempts: reconnectAttempts)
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
            let size = Self.resolvedFileSize(url)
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
        } catch is CancellationError {
            finishClearingQueue(.idle, generation: generation)
            log(tr("安装已取消，队列已自动清空。"), level: .warning)
        } catch {
            setState(.error(error.localizedDescription + "\n" + dbiTitleModeFailureHint),
                     generation: generation)
            log(trf("错误：{0}。队列保留，可点「重试安装」。", error.localizedDescription)
                + dbiTitleModeFailureHint, level: .error)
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

        do {
            setState(.transferring, generation: generation)
            // 上传开始就计时：平均速度 = 实际已发送字节 / 真实用时，
            // 字节由原生 FTP 逐块 send() 计数，不靠百分比推算。
            progress.beginTransfer()

            for url in queuedURLs {
                try Task.checkCancellation()
                let fileName = url.lastPathComponent
                let version = FTPUploadVersion(url: url, address: ftpAddress)
                if let version, ftpCompletedUploads[fileName] == version {
                    progress.updateProgress(fileName: fileName, transferredBytes: version.size)
                    log(trf("{0} 本轮已上传成功，跳过。", fileName), level: .info)
                    continue
                }
                ftpCompletedUploads[fileName] = nil
                let fileSize = version?.size ?? 0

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

                guard generation == installGeneration else { return }
                if let version, FTPUploadVersion(url: url, address: ftpAddress) == version {
                    ftpCompletedUploads[fileName] = version
                }
                progress.updateProgress(fileName: fileName,
                                        transferredBytes: fileSize)
                log(trf("{0} 上传完成，以 Switch 显示为准。", fileName), level: .info)
            }

            finishClearingQueue(.complete, generation: generation)
            log(tr("全部文件上传完成，以 Switch 显示为准。队列已自动清空。"), level: .info)
            if generation == installGeneration {
                onNetworkTransferEnded?(true)
            }
        } catch is CancellationError {
            // reset 已作废本代次：旧任务迟到收尾不许把
            // 日志/状态写回已清空的界面（cancel 路径代次
            // 不变，照常记录）。
            guard generation == installGeneration else { return }
            finishClearingQueue(.idle, generation: generation)
            log(tr("FTP 传输已取消，队列已自动清空。已强制断开连接通知 Switch 端 DBI ")
                + tr("退出安装。若 DBI 仍停在安装界面，请在 Switch 上按 B 退出。"),
                level: .warning)
            if generation == installGeneration {
                onNetworkTransferEnded?(false)
            }
        } catch {
            guard generation == installGeneration else { return }
            setState(.error(error.localizedDescription + "\n" + dbiTitleModeFailureHint),
                     generation: generation)
            log(trf("FTP 错误：{0}。队列保留，可点「重试安装」；", error.localizedDescription)
                + tr("请在 Switch 上确认 DBI 已退出安装界面后再重试。")
                + dbiTitleModeFailureHint, level: .error)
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
