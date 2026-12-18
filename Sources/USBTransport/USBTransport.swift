import Foundation
import CLibUSB
import DBIProtocol

/// 任务取消标志：libusb 同步调用打不断，靠排队前/分块间检查响应取消。
private final class USBCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// Adapter: wraps libusb's blocking C API into Swift async TransportProtocol.
/// All libusb calls run on a dedicated serial DispatchQueue to avoid blocking
/// the Swift cooperative thread pool.
public final class USBTransport: TransportProtocol, @unchecked Sendable {
    private let usbQueue = DispatchQueue(label: "com.swizardneo.usb.\(UUID().uuidString)", qos: .userInitiated)

    // Nintendo Switch USB identifiers (DBI backend mode)
    static let vendorID = NintendoSwitchUSB.vendorID
    static let productID = NintendoSwitchUSB.backendProductID

    private var context: OpaquePointer?
    private var handle: OpaquePointer?
    /// forceDisconnect 要在 usbQueue 之外拿 handle 做 reset
    /// （排队等在途 bulk 就不叫立即），handle 读写加锁。
    private let handleLock = NSLock()
    private var inEndpoint: UInt8 = 0x81
    private var outEndpoint: UInt8 = 0x01
    /// 单次 bulk 上限 1 秒：取消标志最迟 1 秒被看见（旧版 5 秒，
    /// 点取消像没反应、要连点）。写超时带部分字节时续写，不误判失败。
    private let timeout: UInt32 = 1000

    public init() {}

    public func connect() async throws {
        let flag = USBCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                self.usbQueue.async { [self] in
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try self.initializeAndOpen()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    public func disconnect() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.usbQueue.async { [self] in
                self.cleanup()
                continuation.resume()
            }
        }
    }

    /// 取消专用：普通 release+close 对端感知不到，单纯 reset
    /// macOS 自动恢复配置 DBI 也感知不到（真机反复实测）。
    /// 必须去配置+reset 拆除 gadget，DBI 才收到断开。
    /// 不排 usbQueue：在途 bulk 阻塞时排队就不是立即通知。
    public func forceDisconnect() async -> Bool {
        let resetOK = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(returning: self.resetDevice())
            }
        }
        // reset 后 handle 可能已失效，仍须 release+close 释放；
        // 在途 bulk 被 reset 打断后队列很快让路。
        try? await disconnect()
        return resetOK
    }

    /// 强制拆除 gadget：先 SET_CONFIGURATION 0 去配置
    /// （端点消失，最接近拔线；单纯 reset 在 macOS 上
    /// 系统自动恢复配置，DBI 感知不到断开、继续等
    /// 数据，真机反复卡住），再 reset。reset 返回
    /// NOT_FOUND 表示设备已重新枚举，同样算通知成功。
    /// 失败再开独立 context 重试，共 3 次。
    private func resetDevice() -> Bool {
        if let current = handleLock.withLock({ handle }) {
            let unconfigure = libusb_set_configuration(current, 0)
            let reset = libusb_reset_device(current)
            if unconfigure == 0 || reset == 0
                || reset == LIBUSB_ERROR_NOT_FOUND.rawValue {
                return true
            }
        }
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.3) }
            var ctx: OpaquePointer?
            guard libusb_init(&ctx) == 0, let ctx else { continue }
            defer { libusb_exit(ctx) }
            guard let dev = libusb_open_device_with_vid_pid(
                ctx, Self.vendorID, Self.productID) else { continue }
            let unconfigure = libusb_set_configuration(dev, 0)
            let reset = libusb_reset_device(dev)
            libusb_close(dev)
            if unconfigure == 0 || reset == 0
                || reset == LIBUSB_ERROR_NOT_FOUND.rawValue {
                return true
            }
        }
        return false
    }

    public func read(maxLength: Int) async throws -> Data {
        let flag = USBCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            self.usbQueue.async { [self] in
                if flag.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let handle = self.handle else {
                    continuation.resume(throwing: USBError.notConnected)
                    return
                }

                var buffer = [UInt8](repeating: 0, count: maxLength)
                var transferred: Int32 = 0

                let result = libusb_bulk_transfer(
                    handle,
                    self.inEndpoint,
                    &buffer,
                    Int32(maxLength),
                    &transferred,
                    self.timeout
                )

                if flag.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if result == LIBUSB_ERROR_TIMEOUT.rawValue {
                    continuation.resume(throwing: USBError.timeout)
                } else if result == LIBUSB_ERROR_NO_DEVICE.rawValue {
                    continuation.resume(throwing: USBError.disconnected)
                } else if result < 0 {
                    continuation.resume(throwing: USBError.transferFailed(result))
                } else {
                    let count = max(0, min(Int(transferred), maxLength))
                    continuation.resume(returning: Data(buffer[0..<count]))
                }
            }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    public func write(_ data: Data) async throws {
        let flag = USBCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            self.usbQueue.async { [self] in
                if flag.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard let handle = self.handle else {
                    continuation.resume(throwing: USBError.notConnected)
                    return
                }

                var bytes = [UInt8](data)
                var offset = 0
                var stallCount = 0

                // Write in chunks to handle large transfers
                while offset < bytes.count {
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let remaining = bytes.count - offset
                    let chunkSize = min(remaining, DBIConstants.chunkSize)
                    var transferred: Int32 = 0

                    let result = bytes.withUnsafeMutableBufferPointer { buffer in
                        libusb_bulk_transfer(
                            handle,
                            self.outEndpoint,
                            buffer.baseAddress! + offset,
                            Int32(chunkSize),
                            &transferred,
                            self.timeout
                        )
                    }

                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if result == LIBUSB_ERROR_TIMEOUT.rawValue {
                        // 超时可能已写出一部分：推进偏移续写；
                        // 零进展连续 30 秒才判真超时（Switch 解压暂停不误杀）。
                        if transferred > 0 {
                            offset += Int(transferred)
                            stallCount = 0
                            continue
                        }
                        stallCount += 1
                        if stallCount >= 30 {
                            continuation.resume(throwing: USBError.timeout)
                            return
                        }
                        continue
                    } else if result == LIBUSB_ERROR_NO_DEVICE.rawValue {
                        continuation.resume(throwing: USBError.disconnected)
                        return
                    } else if result < 0 {
                        continuation.resume(throwing: USBError.transferFailed(result))
                        return
                    }

                    // transferred==0 且无错误：再循环也是原地打转，必须判错
                    guard transferred > 0 else {
                        continuation.resume(throwing: USBError.transferFailed(result))
                        return
                    }
                    stallCount = 0
                    offset += Int(transferred)
                }

                continuation.resume()
            }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    // MARK: - Stall Recovery

    /// Clears a stalled endpoint. Called by RetryableTransport on PIPE errors.
    public func clearHalt(endpoint: UInt8) {
        // 异步入队即可：串行队列保证它排在下一次重试读写之前，
        // sync 等待反而可能被在途传输堵住（甚至同队列死锁）。
        self.usbQueue.async { [self] in
            guard let handle else { return }
            libusb_clear_halt(handle, endpoint)
        }
    }

    /// Creates a RetryableTransport wrapping this transport with stall recovery wired up.
    public func withRetry(policy: RetryPolicy = .default) -> RetryableTransport {
        RetryableTransport(inner: self, policy: policy) { [weak self] in
            guard let self else { return }
            self.clearHalt(endpoint: self.inEndpoint)
            self.clearHalt(endpoint: self.outEndpoint)
        }
    }

    // MARK: - Private

    private func initializeAndOpen() throws {
        if handle != nil { return }
        cleanup()
        do {
            try openDevice()
        } catch {
            // 打开一半失败必须清干净，否则 context/handle 泄漏且
            // 设备被占着，下次连接 claim 必失败。
            cleanup()
            throw error
        }
    }

    private func openDevice() throws {
        var ctx: OpaquePointer?
        let initResult = libusb_init(&ctx)
        guard initResult == 0 else {
            throw USBError.initializationFailed(initResult)
        }
        self.context = ctx

        let dev = libusb_open_device_with_vid_pid(ctx, Self.vendorID, Self.productID)
        guard let dev else {
            throw USBError.deviceNotFound
        }
        handleLock.withLock { self.handle = dev }

        // Detach kernel driver if active
        if libusb_kernel_driver_active(dev, 0) == 1 {
            libusb_detach_kernel_driver(dev, 0)
        }

        let claimResult = libusb_claim_interface(dev, 0)
        guard claimResult == 0 else {
            throw USBError.claimFailed(claimResult)
        }

        // Discover endpoints from the device descriptor
        try discoverEndpoints(device: dev)
    }

    private func discoverEndpoints(device: OpaquePointer) throws {
        guard let rawDevice = libusb_get_device(device) else { return }

        var config: UnsafeMutablePointer<libusb_config_descriptor>?
        guard libusb_get_active_config_descriptor(rawDevice, &config) == 0,
              let config else { return }
        defer { libusb_free_config_descriptor(config) }

        // Find the first interface's endpoints
        guard config.pointee.bNumInterfaces > 0 else { return }
        let interface = config.pointee.interface[0]
        guard interface.num_altsetting > 0 else { return }
        let altsetting = interface.altsetting[0]

        for i in 0..<Int(altsetting.bNumEndpoints) {
            let endpoint = altsetting.endpoint[i]
            let address = endpoint.bEndpointAddress

            if address & 0x80 != 0 {
                self.inEndpoint = address  // IN endpoint
            } else {
                self.outEndpoint = address // OUT endpoint
            }
        }
    }

    private func cleanup() {
        let (oldHandle, oldContext) = handleLock.withLock {
            () -> (OpaquePointer?, OpaquePointer?) in
            defer { handle = nil; context = nil }
            return (handle, context)
        }
        if let oldHandle {
            libusb_release_interface(oldHandle, 0)
            libusb_close(oldHandle)
        }
        if let oldContext {
            libusb_exit(oldContext)
        }
    }

    deinit {
        cleanup()
    }
}
