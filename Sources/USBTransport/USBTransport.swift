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

/// 已连接设备的物理身份：总线号 + 端口路径（拓扑位置，
/// 重新枚举后不变、不同插口必不同）。只有双方端口路径
/// 都拿不到时才退回总线号 + 设备地址（重新枚举后地址
/// 会变，匹配不上就拒绝，绝不猜）；单侧有端口路径、
/// 单侧没有时无法证明是同一插口，直接不匹配——地址
/// 相同也可能是另一台顶了同一地址。reset 重试只认
/// 身份完全对上的那台，多台 Switch 同时插着也不会
/// 碰另一台。
struct USBDeviceIdentity: Equatable, Sendable {
    let busNumber: UInt8
    let deviceAddress: UInt8
    let portPath: [UInt8]

    func matches(_ other: USBDeviceIdentity) -> Bool {
        guard busNumber == other.busNumber else { return false }
        if portPath.isEmpty, other.portPath.isEmpty {
            return deviceAddress == other.deviceAddress
        }
        guard !portPath.isEmpty, !other.portPath.isEmpty else {
            return false
        }
        return portPath == other.portPath
    }

    /// 从候选里挑身份对上的那台：没有已连接身份、没对上、
    /// 或对上不止一台，一律返回 nil（宁可不 reset 也不误伤）。
    static func selectIndex(candidates: [USBDeviceIdentity],
                            target: USBDeviceIdentity?) -> Int? {
        guard let target else { return nil }
        let matched = candidates.indices.filter { candidates[$0].matches(target) }
        return matched.count == 1 ? matched[0] : nil
    }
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
    /// （排队等在途 bulk 就不叫立即），handle/context/端点
    /// 读写全走 handleLock。只锁指针读写不够：reset 线程
    /// 拿出 handle 后、bulk 线程用 handle 期间，cleanup
    /// 可能 libusb_close 掉它，之后就是 use-after-close
    /// （fd/设备号复用还会误伤别的设备）。故 handle 借用
    /// 走引用计数：acquireHandle 借出、releaseHandle 归还，
    /// cleanup 只把 handle 退役，借用清零才真 close/exit。
    private let handleLock = NSLock()
    private var handleUsers = 0
    private var retired: [(handle: OpaquePointer?, context: OpaquePointer?)] = []
    private var inEndpoint: UInt8 = 0x81
    private var outEndpoint: UInt8 = 0x01
    /// openDevice 时记下的已连接设备身份，reset 重试按它
    /// 认设备；cleanup 时清除（断开后不再碰任何设备）。
    private var connectedIdentity: USBDeviceIdentity?

    /// 借用当前 handle（引用计数 +1），用完必须 releaseHandle。
    private func acquireHandle() -> OpaquePointer? {
        handleLock.withLock {
            guard let handle else { return nil }
            handleUsers += 1
            return handle
        }
    }

    private func releaseHandle() {
        let toClose: [(handle: OpaquePointer?, context: OpaquePointer?)] =
            handleLock.withLock {
                handleUsers -= 1
                guard handleUsers == 0, !retired.isEmpty else { return [] }
                let drained = retired
                retired = []
                return drained
            }
        Self.closeRetired(toClose)
    }

    private static func closeRetired(
        _ pairs: [(handle: OpaquePointer?, context: OpaquePointer?)]) {
        for pair in pairs {
            if let handle = pair.handle {
                libusb_release_interface(handle, 0)
                libusb_close(handle)
            }
            if let context = pair.context {
                libusb_exit(context)
            }
        }
    }

    private var endpoints: (inEndpoint: UInt8, outEndpoint: UInt8) {
        handleLock.withLock { (inEndpoint, outEndpoint) }
    }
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
    /// 数据，真机反复卡住），再 reset。成功判据只认去配置
    /// 成功或 reset 返回 NOT_FOUND（设备已重新枚举）：
    /// reset 单独成功不算——macOS 会自动恢复配置，DBI
    /// 感知不到，报成功就是假通知。失败再开独立
    /// context 重试，共 3 次。
    private func resetDevice() -> Bool {
        let identity = handleLock.withLock { connectedIdentity }
        if let current = acquireHandle() {
            // 借用期间 cleanup 只退役不 close，reset 不会
            // 用到已关闭的 handle。
            defer { releaseHandle() }
            let unconfigure = libusb_set_configuration(current, 0)
            let reset = libusb_reset_device(current)
            if unconfigure == 0
                || reset == LIBUSB_ERROR_NOT_FOUND.rawValue {
                return true
            }
        }
        // 重试只开身份对上的那台。旧版按 VID/PID 盲开第一台，
        // 多台 Switch 同时插着时可能去配置/reset 另一台；
        // 没有已连接身份（从未连上/已断开）直接放弃，不碰设备。
        guard identity != nil else { return false }
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.3) }
            var ctx: OpaquePointer?
            guard libusb_init(&ctx) == 0, let ctx else { continue }
            defer { libusb_exit(ctx) }
            guard let dev = openIdentityMatchedDevice(ctx: ctx,
                                                      identity: identity)
            else { continue }
            let unconfigure = libusb_set_configuration(dev, 0)
            let reset = libusb_reset_device(dev)
            libusb_close(dev)
            if unconfigure == 0
                || reset == LIBUSB_ERROR_NOT_FOUND.rawValue {
                return true
            }
        }
        return false
    }

    /// 枚举 VID/PID 候选，只打开身份唯一对上的那台；
    /// 对不上/对上多台返回 nil。
    private func openIdentityMatchedDevice(
        ctx: OpaquePointer, identity: USBDeviceIdentity?) -> OpaquePointer? {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(ctx, &list)
        guard count >= 0, let list else { return nil }
        defer { libusb_free_device_list(list, 1) }

        var devices: [OpaquePointer] = []
        var identities: [USBDeviceIdentity] = []
        for index in 0..<count {
            guard let device = list[index] else { continue }
            var descriptor = libusb_device_descriptor()
            guard libusb_get_device_descriptor(device, &descriptor) == 0,
                  descriptor.idVendor == Self.vendorID,
                  descriptor.idProduct == Self.productID else { continue }
            devices.append(device)
            identities.append(Self.identity(of: device))
        }
        guard let selected = USBDeviceIdentity.selectIndex(
            candidates: identities, target: identity) else { return nil }
        var devHandle: OpaquePointer?
        guard libusb_open(devices[selected], &devHandle) == 0 else { return nil }
        return devHandle
    }

    /// 端口路径截取：libusb 返回值异常（负数错误码或超过
    /// 缓冲长度）时绝不越界切片，负数/零按拿不到处理，
    /// 超长只取缓冲内前 7 个。
    static func portPath(from ports: [UInt8], count: Int32) -> [UInt8] {
        guard count > 0 else { return [] }
        return Array(ports[0..<min(Int(count), ports.count)])
    }

    /// 半截读失败分类：已消费字节 >0 时整段重读必错位，
    /// 必须报不可重试的 partialReadTransferFailed，
    /// 不能报零进展才可重试的 transferFailed。
    static func readFailure(consumed: Int, code: Int32) -> USBError {
        consumed > 0 ? .partialReadTransferFailed(code)
                     : .transferFailed(code)
    }

    /// 写超时分类：已写出字节 >0 时整段重发必错位，
    /// 报不可重试的 partialWriteTimeout；零进展才是
    /// 可重试的 timeout。
    static func writeTimeoutFailure(written: Int) -> USBError {
        written > 0 ? .partialWriteTimeout : .timeout
    }

    /// 半截写失败分类：与 readFailure 同理。
    static func writeFailure(written: Int, code: Int32) -> USBError {
        written > 0 ? .partialWriteTransferFailed(code)
                    : .transferFailed(code)
    }

    private static func identity(of device: OpaquePointer) -> USBDeviceIdentity {
        var ports = [UInt8](repeating: 0, count: 7)
        let portCount = ports.withUnsafeMutableBufferPointer { buffer in
            libusb_get_port_numbers(device, buffer.baseAddress,
                                    Int32(buffer.count))
        }
        return USBDeviceIdentity(
            busNumber: libusb_get_bus_number(device),
            deviceAddress: libusb_get_device_address(device),
            portPath: portPath(from: ports, count: portCount)
        )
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
                guard let handle = self.acquireHandle() else {
                    continuation.resume(throwing: USBError.notConnected)
                    return
                }
                defer { self.releaseHandle() }
                guard maxLength > 0 else {
                    continuation.resume(returning: Data())
                    return
                }
                let inEndpoint = self.endpoints.inEndpoint

                // 累积读满 maxLength 才返回：单次 bulk 只回一部分
                // 是常态，旧版把短读直接交上层，头部/载荷被截断
                // 后协议流错位。已收字节绝不丢弃重读——丢了下一
                // 次读就从半截头部中间开始，再也对不齐。
                var buffer = [UInt8](repeating: 0, count: maxLength)
                var offset = 0
                var stallCount = 0
                var pipeCount = 0

                while offset < maxLength {
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var transferred: Int32 = 0
                    let remaining = maxLength - offset
                    let result = buffer.withUnsafeMutableBufferPointer { buf in
                        libusb_bulk_transfer(
                            handle,
                            inEndpoint,
                            buf.baseAddress! + offset,
                            Int32(remaining),
                            &transferred,
                            self.timeout
                        )
                    }
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    // 超时/PIPE 也可能已收一部分，先记账再判去留。
                    let count = max(0, min(Int(transferred), remaining))
                    offset += count

                    if result == LIBUSB_ERROR_TIMEOUT.rawValue {
                        if count > 0 {
                            // 有进展续读剩余部分，不整段重来。
                            stallCount = 0
                            pipeCount = 0
                            continue
                        }
                        if offset == 0 {
                            // 零进展超时：一个字节没消费，上层
                            // （会话空等循环）可安全重试。
                            continuation.resume(throwing: USBError.timeout)
                            return
                        }
                        // 已收半截又停滞：丢弃必错位，只能继续等；
                        // 连续约 30 秒零进展才放弃（取消标志
                        // 每轮都查，用户取消不等满）。放弃时抛
                        // partialReadTimeout 而非 timeout：已收
                        // 字节被丢弃，上层若按零进展重试同一读，
                        // 剩余字节会被当新头部，协议流错位。
                        stallCount += 1
                        if stallCount >= 30 {
                            continuation.resume(
                                throwing: USBError.partialReadTimeout)
                            return
                        }
                        continue
                    }
                    if result == LIBUSB_ERROR_PIPE.rawValue {
                        // 端点 stall：就地 clearHalt 后续读剩余，
                        // 不抛给上层整段重试（已收部分会错位）。
                        // 已在 usbQueue 上，直接调 libusb，
                        // 不能走异步入队的 clearHalt()。
                        if count > 0 {
                            stallCount = 0
                            pipeCount = 0
                        }
                        pipeCount += 1
                        guard pipeCount <= 3 else {
                            // 已收半截时报不可重试的半截失败，
                            // 不报零进展才可重试的 transferFailed。
                            continuation.resume(throwing: Self.readFailure(
                                consumed: offset, code: result))
                            return
                        }
                        libusb_clear_halt(handle, inEndpoint)
                        continue
                    }
                    if result == LIBUSB_ERROR_NO_DEVICE.rawValue {
                        continuation.resume(throwing: USBError.disconnected)
                        return
                    }
                    if result < 0 {
                        continuation.resume(throwing: Self.readFailure(
                            consumed: offset, code: result))
                        return
                    }
                    // 成功但零进展：原地续读只会打转，按超时抛；
                    // 已收半截时同停滞处理，连续 30 次才放弃，
                    // 且同样抛 partialReadTimeout 防上层误重试。
                    guard count > 0 else {
                        if offset == 0 {
                            continuation.resume(throwing: USBError.timeout)
                            return
                        }
                        stallCount += 1
                        if stallCount >= 30 {
                            continuation.resume(
                                throwing: USBError.partialReadTimeout)
                            return
                        }
                        continue
                    }
                    stallCount = 0
                    pipeCount = 0
                }
                continuation.resume(returning: Data(buffer))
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
                guard let handle = self.acquireHandle() else {
                    continuation.resume(throwing: USBError.notConnected)
                    return
                }
                defer { self.releaseHandle() }
                let outEndpoint = self.endpoints.outEndpoint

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
                            outEndpoint,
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
                    // transferred 钳到本块长度内，异常返回值
                    // 不许把偏移推进到缓冲外。
                    let written = max(0, min(Int(transferred), chunkSize))
                    if result == LIBUSB_ERROR_TIMEOUT.rawValue {
                        // 超时可能已写出一部分：推进偏移续写；
                        // 零进展连续 30 秒才判真超时（Switch 解压暂停不误杀）。
                        // 已写半截又停滞报 partialWriteTimeout：
                        // 整段重发必错位，绝不能报可重试的 timeout。
                        if written > 0 {
                            offset += written
                            stallCount = 0
                            continue
                        }
                        stallCount += 1
                        if stallCount >= 30 {
                            continuation.resume(throwing:
                                Self.writeTimeoutFailure(written: offset))
                            return
                        }
                        continue
                    } else if result == LIBUSB_ERROR_NO_DEVICE.rawValue {
                        continuation.resume(throwing: USBError.disconnected)
                        return
                    } else if result < 0 {
                        continuation.resume(throwing: Self.writeFailure(
                            written: offset + written, code: result))
                        return
                    }

                    // transferred==0 且无错误：零进展，再循环也是
                    // 原地打转，按超时判错；已写半截时同停滞
                    // 处理，报不可重试的 partialWriteTimeout。
                    guard written > 0 else {
                        continuation.resume(throwing:
                            Self.writeTimeoutFailure(written: offset))
                        return
                    }
                    stallCount = 0
                    offset += written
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
            guard let handle = self.acquireHandle() else { return }
            defer { self.releaseHandle() }
            libusb_clear_halt(handle, endpoint)
        }
    }

    /// Creates a RetryableTransport wrapping this transport with stall recovery wired up.
    public func withRetry() -> RetryableTransport {
        RetryableTransport(inner: self) { [weak self] in
            guard let self else { return }
            let endpoints = self.endpoints
            self.clearHalt(endpoint: endpoints.inEndpoint)
            self.clearHalt(endpoint: endpoints.outEndpoint)
        }
    }

    // MARK: - Private

    private func initializeAndOpen() throws {
        if handleLock.withLock({ handle != nil }) { return }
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
        handleLock.withLock { self.context = ctx }

        let dev = libusb_open_device_with_vid_pid(ctx, Self.vendorID, Self.productID)
        guard let dev else {
            throw USBError.deviceNotFound
        }
        let identity = libusb_get_device(dev).map { Self.identity(of: $0) }
        handleLock.withLock {
            self.handle = dev
            self.connectedIdentity = identity
        }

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

        var discoveredIn: UInt8?
        var discoveredOut: UInt8?
        for i in 0..<Int(altsetting.bNumEndpoints) {
            let endpoint = altsetting.endpoint[i]
            let address = endpoint.bEndpointAddress

            if address & 0x80 != 0 {
                discoveredIn = address  // IN endpoint
            } else {
                discoveredOut = address // OUT endpoint
            }
        }
        handleLock.withLock {
            if let discoveredIn { self.inEndpoint = discoveredIn }
            if let discoveredOut { self.outEndpoint = discoveredOut }
        }
    }

    private func cleanup() {
        // 退役而非立即 close：还有线程借着 handle 做 bulk/
        // reset 时，等最后一个 releaseHandle 再真关，
        // 杜绝 use-after-close。无借用时立即关。
        let toClose: [(handle: OpaquePointer?, context: OpaquePointer?)] =
            handleLock.withLock {
                if handle != nil || context != nil {
                    retired.append((handle, context))
                    handle = nil
                    context = nil
                }
                connectedIdentity = nil
                guard handleUsers == 0, !retired.isEmpty else { return [] }
                let drained = retired
                retired = []
                return drained
            }
        Self.closeRetired(toClose)
    }

    deinit {
        cleanup()
    }
}
