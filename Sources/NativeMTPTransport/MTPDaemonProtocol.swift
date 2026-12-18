import Foundation
import Localization

/// DBI MTP 存储种类。按描述的 "N:" 编号前缀识别（与 DBI 语言无关），
/// 无编号的是 dbi.config 里定义的自定义存储（SD 快捷方式）。
public enum MTPStorageKind: Sendable, Equatable {
    case sdCard
    case nandUser
    case nandSystem
    case installedGames
    case sdInstall
    case nandInstall
    case saves
    case album
    case gamecard
    case custom

    public init(number: Int?) {
        switch number {
        case 1: self = .sdCard
        case 2: self = .nandUser
        case 3: self = .nandSystem
        case 4: self = .installedGames
        case 5: self = .sdInstall
        case 6: self = .nandInstall
        case 7: self = .saves
        case 8: self = .album
        case 9: self = .gamecard
        default: self = .custom
        }
    }
}

/// 守护进程 LIST_STORAGES 返回的一个存储。
public struct MTPDaemonStorage: Sendable, Equatable, Identifiable {
    public let id: UInt32
    /// MTP AccessCapability：0 读写，1 只读不可删，2 只读可删。
    public let accessCapability: UInt16
    public let capacity: UInt64
    public let freeSpace: UInt64
    public let rawDescription: String
    public let volumeIdentifier: String

    public init(id: UInt32, accessCapability: UInt16, capacity: UInt64,
                freeSpace: UInt64, rawDescription: String, volumeIdentifier: String) {
        self.id = id
        self.accessCapability = accessCapability
        self.capacity = capacity
        self.freeSpace = freeSpace
        self.rawDescription = rawDescription
        self.volumeIdentifier = volumeIdentifier
    }

    /// "5: SD Card install" -> 5；自定义存储无编号返回 nil。
    public var number: Int? {
        guard let colon = rawDescription.firstIndex(of: ":") else { return nil }
        let prefix = rawDescription[..<colon]
        guard !prefix.isEmpty, prefix.allSatisfy(\.isNumber) else { return nil }
        return Int(prefix)
    }

    public var kind: MTPStorageKind { MTPStorageKind(number: number) }

    /// 去掉编号前缀的原始名（自定义存储就是配置名）。
    public var rawName: String {
        guard number != nil, let colon = rawDescription.firstIndex(of: ":") else {
            return rawDescription
        }
        return rawDescription[rawDescription.index(after: colon)...]
            .trimmingCharacters(in: .whitespaces)
    }

    /// 中文显示名；自定义存储保留原名。
    public var displayTitle: String {
        let base: String
        switch kind {
        case .sdCard: base = tr("SD 卡")
        case .nandUser: base = tr("机身内存 USER")
        case .nandSystem: base = tr("系统分区 SYSTEM")
        case .installedGames: base = tr("已安装游戏")
        case .sdInstall: base = tr("SD 卡安装入口")
        case .nandInstall: base = tr("机身内存安装入口")
        case .saves: base = tr("存档")
        case .album: base = tr("相册")
        case .gamecard: base = tr("卡带")
        case .custom: base = rawName.isEmpty ? tr("自定义存储") : rawName
        }
        if let number { return "\(number) · \(base)" }
        return base
    }

    public var badgeText: String {
        switch kind {
        case .sdCard: return accessCapability == 0 ? tr("读写") : tr("只读")
        case .nandUser: return tr("只读 · 机身内存")
        case .nandSystem: return tr("只读 · 系统分区")
        case .installedGames: return tr("虚拟视图")
        case .sdInstall: return tr("安装入口 → SD 卡")
        case .nandInstall: return tr("安装入口 → 机身内存")
        case .saves: return tr("存档 · 可恢复")
        case .album: return tr("只读 · 相册")
        case .gamecard: return tr("只读 · 卡带")
        case .custom: return accessCapability == 0 ? tr("自定义 · SD 快捷方式") : tr("自定义 · 只读")
        }
    }

    public var symbolName: String {
        switch kind {
        case .sdCard: return "sdcard"
        case .nandUser, .nandSystem: return "internaldrive"
        case .installedGames: return "gamecontroller"
        case .sdInstall, .nandInstall: return "arrow.down.app"
        case .saves: return "externaldrive.badge.timemachine"
        case .album: return "photo.on.rectangle"
        case .gamecard: return "opticaldisc"
        case .custom: return "folder"
        }
    }

    public var isInstallEntrance: Bool { kind == .sdInstall || kind == .nandInstall }

    /// 容量条只对真实文件系统显示，虚拟存储的数字会误导。
    public var showsCapacity: Bool {
        switch kind {
        case .sdCard, .nandUser, .nandSystem, .custom: return capacity > 0
        default: return false
        }
    }

    public var usedFraction: Double {
        guard capacity > 0 else { return 0 }
        let used = capacity > freeSpace ? capacity - freeSpace : 0
        return min(1, Double(used) / Double(capacity))
    }

    /// 侧边栏排序：标准存储按编号，自定义排最后。
    public var sortRank: Int { number ?? 100 }

    // MARK: - 写权限策略（path 为当前目录的路径段）

    private func inModsAndCheats(_ path: [String]) -> Bool {
        kind == .installedGames && path.contains("Mods & Cheats")
    }

    public func canUpload(path: [String]) -> Bool {
        switch kind {
        case .sdCard, .custom: return accessCapability == 0
        case .sdInstall, .nandInstall: return path.isEmpty
        case .saves: return true
        case .installedGames: return inModsAndCheats(path)
        case .nandUser, .nandSystem, .album, .gamecard: return false
        }
    }

    public func canDelete(path: [String]) -> Bool {
        switch kind {
        case .sdCard, .custom: return accessCapability == 0
        case .saves: return true
        case .installedGames: return inModsAndCheats(path)
        default: return false
        }
    }

    public func canCreateFolder(path: [String]) -> Bool {
        switch kind {
        case .sdCard, .custom: return accessCapability == 0
        case .installedGames: return inModsAndCheats(path)
        default: return false
        }
    }

    public func canRename(path: [String]) -> Bool {
        switch kind {
        case .sdCard, .custom: return accessCapability == 0
        default: return false
        }
    }

    public var canDownload: Bool { !isInstallEntrance }

    /// 当前目录的只读/限制说明，nil 表示无限制。
    public func restrictionHint(path: [String]) -> String? {
        switch kind {
        case .nandUser: return tr("机身内存 USER 分区只读，只能浏览和下载。")
        case .nandSystem: return tr("系统分区只读，仅供查看和备份，请勿尝试修改。")
        case .album: return tr("相册只读，只能浏览和下载截图/视频。")
        case .gamecard: return tr("卡带只读，只能下载导出的游戏文件。")
        case .installedGames:
            return inModsAndCheats(path)
                ? tr("Mods & Cheats（模组与金手指）目录可写，文件会落到 SD 卡 atmosphere/contents 对应游戏目录。")
                : tr("已安装游戏是虚拟视图，只能下载；仅游戏内的 Mods & Cheats（模组与金手指）目录可写。删除这里的文件不等于卸载游戏。")
        case .sdInstall: return tr("这是安装入口：只能上传 .nsp / .nsz / .xci / .xcz 游戏包，传完即安装到 SD 卡。普通文件请传到 1 · SD 卡。")
        case .nandInstall: return tr("这是安装入口：只能上传 .nsp / .nsz / .xci / .xcz 游戏包，传完即安装到机身内存（虚拟系统下更慢、更不稳，一般建议装 SD 卡）。")
        case .saves: return tr("存档区：上传即恢复存档（覆盖同名文件），删除即删存档且无回收站。操作前请先下载备份。")
        case .sdCard, .custom:
            return accessCapability == 0 ? nil : tr("该存储报告为只读，只能浏览和下载。")
        }
    }
}

public extension Array where Element == MTPDaemonStorage {
    func sortedForDisplay() -> [MTPDaemonStorage] {
        sorted { lhs, rhs in
            if lhs.sortRank != rhs.sortRank { return lhs.sortRank < rhs.sortRank }
            return lhs.rawDescription < rhs.rawDescription
        }
    }

    /// 真实安装目标（5/6 号存储的真实 ID），供安装页选择器使用。
    var installDestinations: [MTPInstallDestination] {
        MTPInstallDestination.fromStorages(map { MTPStorageInfo(id: $0.id, name: $0.rawDescription) })
    }
}

/// 设备上的一个文件或文件夹。item_id 只在本次会话内有效，跨会话靠路径重新解析。
public struct MTPDaemonItem: Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let parentID: UInt32
    public let storageID: UInt32
    public let isDirectory: Bool
    public let size: UInt64
    /// DBI 不填修改时间（真机实测全为 0），0 时界面显示 —。
    public let modificationDate: Int64
    public let fileType: UInt16
    public let name: String

    public init(id: UInt32, parentID: UInt32, storageID: UInt32, isDirectory: Bool,
                size: UInt64, modificationDate: Int64, fileType: UInt16, name: String) {
        self.id = id
        self.parentID = parentID
        self.storageID = storageID
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        self.fileType = fileType
        self.name = name
    }
}

/// MTP 设备基本信息（DBI 经 PTP DeviceInfo 报告的字段）。
/// 大气层版本不在 MTP 协议里，拿不到就不编造；字段为空表示设备未报告。
public struct MTPDeviceInfo: Sendable, Equatable {
    public let manufacturer: String
    public let model: String
    /// 设备版本（硬件/固件版本串，DBI 报告什么显示什么）。
    public let deviceVersion: String
    public let serialNumber: String
    public let friendlyName: String

    public init(manufacturer: String, model: String, deviceVersion: String,
                serialNumber: String, friendlyName: String) {
        self.manufacturer = manufacturer
        self.model = model
        self.deviceVersion = deviceVersion
        self.serialNumber = serialNumber
        self.friendlyName = friendlyName
    }

    public var isEmpty: Bool {
        manufacturer.isEmpty && model.isEmpty && deviceVersion.isEmpty
            && serialNumber.isEmpty && friendlyName.isEmpty
    }
}

public struct MTPDaemonError: Error, Sendable, Equatable, LocalizedError {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
    public var isCancelled: Bool { code == "CANCELLED" }
    public var isDeviceGone: Bool { code == "DEVICE_GONE" || code == "NO_DEVICE" }
    /// 设备不在（Switch 按 B 退出 MTP / 未开 MTP / 线断开），守护进程本身还活着，
    /// 不应重启守护进程（重启会重复弹管理员密码）。
    public var isNoDevice: Bool { code == "NO_DEVICE" }
    /// 会话级失败：连接/守护进程本身已不可用，本批其余文件
    /// 继续传只会逐个报错，必须停批。单文件级错误
    /// （MTP_ERROR/EXISTS 等，会话已恢复）不在此列。
    public var isSessionFailure: Bool {
        ["DEVICE_GONE", "NO_DEVICE", "AUTH", "BAD_RESPONSE", "BUSY"]
            .contains(code)
    }
}

/// 同名冲突处理方式，与守护进程 UPLOAD 的 overwrite 参数对应。
public enum MTPOverwriteMode: Int, Sendable {
    case fail = 0
    /// 先删再发（DBI 拒绝直接覆盖，真机已验证）。
    case replace = 1
    case skip = 2
}

public enum MTPInstallPackage {
    public static let extensions: Set<String> = ["nsp", "nsz", "xci", "xcz"]

    public static func isPackage(fileName: String) -> Bool {
        extensions.contains((fileName as NSString).pathExtension.lowercased())
    }
}

/// 设备端文件名校验（与守护进程同一套规则，界面先拦、守护进程兜底）。
public enum MTPFileNameValidator {
    /// 合法返回 nil，否则返回中文原因。
    public static func validate(_ name: String) -> String? {
        if name.isEmpty { return tr("名称不能为空") }
        if name == "." || name == ".." { return tr("名称不能是 . 或 ..") }
        if name.utf8.count > 255 { return tr("名称太长（超过 255 字节）") }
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
        return nil
    }
}

/// 守护进程一行响应。
public enum MTPDaemonResponse: Sendable, Equatable {
    case ok(id: UInt64, fields: [String])
    case item(id: UInt64, fields: [String])
    case progress(id: UInt64, sent: UInt64, total: UInt64)
    case error(id: UInt64, code: String, message: String)
    case log(message: String)
    /// 守护进程探活发现设备消失时主动发的无主事件（id=0）。
    case deviceGone(message: String)
}

/// 行协议编解码：一行一条，字段空格分隔，字符串字段 base64（空串写 -）。
public enum MTPDaemonCodec {
    public static let protocolVersion = 1
    public static let rootParentID: UInt32 = 0xFFFF_FFFF

    public static func encodeField(_ value: String) -> String {
        if value.isEmpty { return "-" }
        return Data(value.utf8).base64EncodedString()
    }

    public static func decodeField(_ field: String) -> String? {
        if field == "-" { return "" }
        guard let data = Data(base64Encoded: field) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func request(id: UInt64, command: String, arguments: [String] = []) -> String {
        ([String(id), command] + arguments).joined(separator: " ")
    }

    public static func hello(id: UInt64, token: String) -> String {
        request(id: id, command: "HELLO", arguments: [token, String(protocolVersion)])
    }

    public static func list(id: UInt64, storageID: UInt32, parentID: UInt32) -> String {
        request(id: id, command: "LIST", arguments: [String(storageID), String(parentID)])
    }

    public static func resolve(id: UInt64, storageID: UInt32, path: String) -> String {
        request(id: id, command: "RESOLVE",
                arguments: [String(storageID), encodeField(path)])
    }

    public static func mkdir(id: UInt64, storageID: UInt32, parentID: UInt32, name: String) -> String {
        request(id: id, command: "MKDIR",
                arguments: [String(storageID), String(parentID), encodeField(name)])
    }

    public static func upload(id: UInt64, storageID: UInt32, parentID: UInt32,
                              name: String, stagingName: String, size: UInt64,
                              overwrite: MTPOverwriteMode) -> String {
        request(id: id, command: "UPLOAD",
                arguments: [String(storageID), String(parentID), encodeField(name),
                            encodeField(stagingName), String(size),
                            String(overwrite.rawValue)])
    }

    public static func download(id: UInt64, itemID: UInt32, stagingName: String) -> String {
        request(id: id, command: "DOWNLOAD",
                arguments: [String(itemID), encodeField(stagingName)])
    }

    public static func delete(id: UInt64, itemID: UInt32, recursive: Bool) -> String {
        request(id: id, command: "DELETE",
                arguments: [String(itemID), recursive ? "1" : "0"])
    }

    public static func rename(id: UInt64, itemID: UInt32, newName: String) -> String {
        request(id: id, command: "RENAME",
                arguments: [String(itemID), encodeField(newName)])
    }

    public static func cancel(id: UInt64, targetID: UInt64) -> String {
        request(id: id, command: "CANCEL", arguments: [String(targetID)])
    }

    public static func parse(line: String) -> MTPDaemonResponse? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, let id = UInt64(parts[0]) else { return nil }
        switch parts[1] {
        case "OK":
            return .ok(id: id, fields: Array(parts.dropFirst(2)))
        case "ITEM":
            return .item(id: id, fields: Array(parts.dropFirst(2)))
        case "ERR":
            guard parts.count >= 4 else {
                return .error(id: id, code: parts.count >= 3 ? parts[2] : "MTP_ERROR",
                              message: tr("守护进程返回了无法解析的错误"))
            }
            return .error(id: id, code: parts[2],
                          message: decodeField(parts[3]) ?? tr("守护进程错误"))
        case "EVT":
            guard parts.count >= 3 else { return nil }
            if parts[2] == "PROGRESS", parts.count >= 5,
               let sent = UInt64(parts[3]), let total = UInt64(parts[4]) {
                return .progress(id: id, sent: sent, total: total)
            }
            if parts[2] == "LOG", parts.count >= 4 {
                return .log(message: decodeField(parts[3]) ?? "")
            }
            if parts[2] == "DEVICE_GONE" {
                return .deviceGone(message: parts.count >= 4
                    ? (decodeField(parts[3]) ?? "") : "")
            }
            return nil
        default:
            return nil
        }
    }

    /// ITEM 字段：sid 读写 容量 剩余 描述 卷标
    public static func parseStorage(fields: [String]) -> MTPDaemonStorage? {
        guard fields.count >= 6,
              let id = UInt32(fields[0]),
              let capability = UInt16(fields[1]),
              let capacity = UInt64(fields[2]),
              let free = UInt64(fields[3]),
              let description = decodeField(fields[4]),
              let volume = decodeField(fields[5]) else { return nil }
        return MTPDaemonStorage(id: id, accessCapability: capability,
                                capacity: capacity, freeSpace: free,
                                rawDescription: description, volumeIdentifier: volume)
    }

    /// DEVICE_INFO 的 OK 字段：制造商 型号 设备版本 序列号 友好名（均 base64）。
    /// 逐字段容错：缺字段或单个字段 base64/UTF-8 解不开时，该字段按
    /// 未报告（空串）处理，其余字段照常返回，不整包丢弃；
    /// 只有一个字段都没有时才返回 nil（响应本身坏了）。
    public static func parseDeviceInfo(fields: [String]) -> MTPDeviceInfo? {
        guard !fields.isEmpty else { return nil }
        func field(_ index: Int) -> String {
            guard index < fields.count else { return "" }
            return decodeField(fields[index]) ?? ""
        }
        return MTPDeviceInfo(manufacturer: field(0), model: field(1),
                             deviceVersion: field(2), serialNumber: field(3),
                             friendlyName: field(4))
    }

    /// ITEM 字段：id parent sid is_dir size mtime type 名
    public static func parseItem(fields: [String]) -> MTPDaemonItem? {
        guard fields.count >= 8,
              let id = UInt32(fields[0]),
              let parentID = UInt32(fields[1]),
              let storageID = UInt32(fields[2]),
              let size = UInt64(fields[4]),
              let mtime = Int64(fields[5]),
              let fileType = UInt16(fields[6]),
              let name = decodeField(fields[7]) else { return nil }
        return MTPDaemonItem(id: id, parentID: parentID, storageID: storageID,
                             isDirectory: fields[3] == "1", size: size,
                             modificationDate: mtime, fileType: fileType, name: name)
    }
}
