import Foundation
import Localization
import Network

/// FTP 可达性探测结果。unreachable 的文案直接给用户看。
public enum FTPProbeResult: Equatable, Sendable {
    case reachable
    case unreachable(String)
}

/// 连接阶段的轻量探测：真连一次 TCP。
/// 目的有二：一是「已就绪」必须名副其实；二是让 macOS 本地网络权限弹窗
/// 在连接阶段就出现，而不是等首次传输失败了才弹。
public protocol FTPReachabilityProbing: Sendable {
    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult
}

/// 用 NWConnection 做一次 TCP 连接探测，连上立即断开，不发任何 FTP 命令。
public struct NWFTPReachabilityProbe: FTPReachabilityProbing {
    /// 等待上限。首次连接 macOS 会弹本地网络权限，连接会挂起等用户点允许，
    /// 所以要给足时间；超时未通按连不上处理并提示去系统设置放行。
    public var timeout: TimeInterval

    public init(timeout: TimeInterval = 10) {
        self.timeout = timeout
    }

    public func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        if Task.isCancelled { return .unreachable(tr("连接已取消")) }
        guard let port = NWEndpoint.Port(rawValue: connection.port) else {
            return .unreachable(trf("端口无效：{0}", connection.port))
        }
        let host = NWEndpoint.Host(connection.host)
        let nwConnection = NWConnection(host: host, port: port, using: .tcp)
        let queue = DispatchQueue(label: "com.swizardneo.ftp-probe")
        let gate = ProbeGate()

        let attempt: @Sendable (CheckedContinuation<FTPProbeResult, Never>) -> Void = { [timeout] continuation in
            @Sendable func finish(_ result: FTPProbeResult) {
                guard gate.claim() else { return }
                nwConnection.stateUpdateHandler = nil
                nwConnection.cancel()
                continuation.resume(returning: result)
            }

            nwConnection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.reachable)
                case .failed(let error):
                    finish(.unreachable(Self.message(for: error, connection: connection)))
                case .waiting(let error):
                    // 权限弹窗未决或网络暂不可达时 NWConnection 会停在 waiting
                    // 等待恢复，不立即判死；记下原因，超时再用它解释。
                    gate.recordWaitingError(error)
                case .cancelled:
                    finish(.unreachable(tr("连接已取消")))
                default:
                    break
                }
            }
            // 取消可能先于 attempt 执行到达（onCancel 只 cancel
            // 了未启动的连接）：gate 记下的取消标志在这里兜底，
            // 绝不把已取消的连接又 start 起来等超时。
            if Task.isCancelled || gate.isCancelRequested {
                finish(.unreachable(tr("连接已取消")))
                return
            }
            nwConnection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if let error = gate.waitingError {
                    finish(.unreachable(Self.message(for: error, connection: connection, timedOut: true)))
                } else {
                    finish(.unreachable(Self.timeoutMessage(connection: connection)))
                }
            }
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation(attempt)
        } onCancel: {
            gate.requestCancel()
            nwConnection.cancel()
        }
        if Task.isCancelled { return .unreachable(tr("连接已取消")) }
        return result
    }

    private static func timeoutMessage(connection: FTPConnectionInfo) -> String {
        trf("连不上 {0}：确认 Switch 已启动 FTP 服务（Start FTP）、", connection.displayString)
            + tr("与 Mac 在同一 Wi-Fi；若刚拒绝了本地网络权限，去「系统设置 → 隐私与安全性 → 本地网络」允许 SWizardNeo 后再点连接。")
    }

    private static func message(for error: NWError, connection: FTPConnectionInfo, timedOut: Bool = false) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return trf("连不上 {0}：Switch 拒绝了连接，确认 DBI 已启动 FTP 服务（Start FTP）且端口无误。", connection.displayString)
            case .EPERM, .EACCES:
                return tr("本地网络权限未允许：去「系统设置 → 隐私与安全性 → 本地网络」允许 SWizardNeo 后再点连接。")
            case .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN:
                return trf("连不上 {0}：确认 Switch 与 Mac 在同一 Wi-Fi；", connection.displayString)
                    + tr("若本地网络权限被拒，去「系统设置 → 隐私与安全性 → 本地网络」允许 SWizardNeo。")
            case .ETIMEDOUT:
                return timeoutMessage(connection: connection)
            default:
                return timedOut ? timeoutMessage(connection: connection)
                    : trf("连不上 {0}：{1}", connection.displayString, error.localizedDescription)
            }
        case .dns(_):
            return trf("地址解析不了：{0}，检查 IP 是否填对。", connection.host)
        default:
            return timedOut ? timeoutMessage(connection: connection)
                : trf("连不上 {0}：{1}", connection.displayString, error.localizedDescription)
        }
    }
}

/// 保证 continuation 只 resume 一次，并暂存 waiting 阶段的错误。
/// 取消标志独立于 claim：取消先于 attempt 到达时也能被查到。
final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var cancelRequested = false
    private var storedWaitingError: NWError?

    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }

    func requestCancel() {
        lock.withLock { cancelRequested = true }
    }

    var isCancelRequested: Bool {
        lock.withLock { cancelRequested }
    }

    func recordWaitingError(_ error: NWError) {
        lock.withLock { storedWaitingError = error }
    }

    var waitingError: NWError? {
        lock.withLock { storedWaitingError }
    }
}
