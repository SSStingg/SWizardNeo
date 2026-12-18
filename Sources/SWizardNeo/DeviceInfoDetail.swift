import Foundation
import Localization
import NativeMTPTransport

/// Switch 序列号公开规则解码（无官方 API，仅供参考）。
/// 形如 XJW：第二字母判机型，第三字母判销售地区；生产年份无法可靠判定。
/// 第三位 J 为日版或港版，两者序列号区分不了（公开资料核对）。
struct SwitchSerialDecoding: Equatable {
    let modelName: String?
    let regionName: String?

    static func decode(serialNumber: String) -> SwitchSerialDecoding {
        let serial = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let chars = Array(serial)
        // Switch 序列号固定 14 位字母数字（如 XAW10000000000）；
        // 长度不对的一律不解码，避免把截断/拼接的串误判机型地区。
        guard chars.count == 14, chars[0] == "X",
              chars.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            return SwitchSerialDecoding(modelName: nil, regionName: nil)
        }
        let model: String?
        switch chars[1] {
        case "A": model = tr("Switch 初代版")
        case "K": model = tr("Switch 续航版")
        case "J": model = "Switch Lite"
        case "T": model = "Switch OLED"
        default: model = nil
        }
        let region: String?
        switch chars[2] {
        case "W": region = tr("美版")
        case "J": region = tr("日版 / 港版（序列号无法区分）")
        case "K": region = tr("韩版")
        case "E": region = tr("欧版")
        case "C": region = tr("国行")
        default: region = nil
        }
        return SwitchSerialDecoding(modelName: model, regionName: region)
    }
}

enum SwitchDeviceNaming {
    /// 设备名称：优先型号串映射，其次序列号机型，最后原始型号/友好名。
    static func displayName(info: MTPDeviceInfo?) -> String {
        guard let info else { return "Nintendo Switch" }
        let model = info.model.trimmingCharacters(in: .whitespaces)
        let lower = model.lowercased()
        if lower.contains("lite") { return "Switch Lite" }
        if lower.contains("oled") { return "Switch OLED" }
        if let decoded = SwitchSerialDecoding.decode(
            serialNumber: info.serialNumber).modelName {
            return decoded
        }
        if !model.isEmpty { return model }
        let friendly = info.friendlyName.trimmingCharacters(in: .whitespaces)
        if !friendly.isEmpty { return friendly }
        return "Nintendo Switch"
    }
}

enum StorageUsageText {
    static func summary(capacity: UInt64, freeSpace: UInt64) -> String {
        let used = capacity > freeSpace ? capacity - freeSpace : 0
        return trf("已用 {0} / 共 {1} · 剩余 {2}", bytes(used), bytes(capacity), bytes(freeSpace))
    }

    static func bytes(_ value: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(
            fromByteCount: Int64(min(value, UInt64(Int64.max))))
    }
}

/// 大气层版本获取：先解析设备版本串里的 AMS x.y.z；
/// 拿不到再读 SD 卡候选文件。package3 无明文版本串（官方包实测），
/// 版本在文件头二进制字段：PK31/FSS0 魔数，偏移 56 起
/// relstep/micro/minor/major 四字节（build_package3.py write_header）。
enum AtmosphereVersion {
    static let candidatePaths = [
        "atmosphere/package3",
        "atmosphere/package/package3",
        "fusee.bin",
        "atmosphere/reboot_payload.bin",
        "bootloader/payloads/fusee.bin",
    ]

    static func fromDeviceVersion(_ version: String) -> String? {
        // \b 词边界：XAMS / AMSX 之类的串不算；分量上限在 versionMatch 里验。
        versionMatch(in: version,
                     pattern: #"\bAMS\b\s*v?(\d+)\.(\d+)\.(\d+)(?![0-9.])"#)
    }

    /// 解析 package3 文件头 release_version（偏移 56: relstep, micro, minor, major）。
    static func fromPackage3Header(_ data: Data) -> String? {
        guard data.count >= 60,
              data.prefix(4) == Data("PK31".utf8),
              data[32..<36] == Data("FSS0".utf8) else { return nil }
        let micro = data[57], minor = data[58], major = data[59]
        guard major > 0, major < 10, minor < 100, micro < 100 else { return nil }
        return "\(major).\(minor).\(micro)"
    }

    /// 扫描二进制：先 package3 文件头，再明文版本串
    /// （AMS x.y.z / Atmosphere x.y.z / Atmosphère x.y.z），避免误报随机数字。
    static func scanBinary(_ data: Data) -> String? {
        if let v = fromPackage3Header(data) { return v }
        let text = String(decoding: data, as: UTF8.self)
        if let v = fromDeviceVersion(text) { return v }
        return versionMatch(
            in: text,
            pattern: #"\bAtmosph(?:ere|ère)\b[^0-9]{0,24}?(\d+)\.(\d+)\.(\d+)(?![0-9.])"#)
    }

    /// 逐个候选匹配验分量上限（主版本 1–9、次/修订 0–99，与
    /// package3 文件头校验一致），超限的跳过继续找下一个，
    /// 避免二进制垃圾里的 999.999.999 之类误报或挡住真版本。
    static func versionMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let fullRange = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: fullRange) {
            guard match.numberOfRanges > 3,
                  let majorRange = Range(match.range(at: 1), in: text),
                  let minorRange = Range(match.range(at: 2), in: text),
                  let microRange = Range(match.range(at: 3), in: text),
                  let major = Int(text[majorRange]),
                  let minor = Int(text[minorRange]),
                  let micro = Int(text[microRange]),
                  (1...9).contains(major), minor <= 99, micro <= 99 else {
                continue
            }
            return "\(major).\(minor).\(micro)"
        }
        return nil
    }
}

/// 硬件规格：机身/TF 卡标称容量由分区总量向上匹配常见标称推算，
/// 运行内存为机型规格值（Switch 全系 4 GB LPDDR4），非实测。
enum HardwareSpecs {
    static let nominalSizesGB = [32, 64, 128, 256, 512, 1024]

    /// 分区总量向上匹配标称容量（GB，十进制）。
    /// 例：128 GB 卡分 29 GB 虚拟系统后 FAT32 分区约 96.7 GB，向上匹配 128。
    static func nominalGB(partitionBytes: UInt64) -> Int? {
        guard partitionBytes > 0 else { return nil }
        return nominalSizesGB.first {
            partitionBytes <= UInt64($0) * 1_000_000_000
        }
    }

    static func internalStorageText(userBytes: UInt64,
                                    systemBytes: UInt64) -> String {
        let total = userBytes + systemBytes
        guard total > 0 else { return "" }
        let base = trf("分区共 {0}", StorageUsageText.bytes(total))
        guard let nominal = nominalGB(partitionBytes: total) else {
            return base
        }
        return trf("{0} GB（标称，{1}）", nominal, base)
    }

    static func tfCardText(partitionBytes: UInt64) -> String {
        guard partitionBytes > 0 else { return "" }
        let base = trf("分区 {0}", StorageUsageText.bytes(partitionBytes))
        guard let nominal = nominalGB(partitionBytes: partitionBytes) else {
            return base
        }
        return trf("约 {0} GB（标称推算，{1}）", nominal, base)
    }

    static var ramText: String { tr("4 GB LPDDR4（规格值，非实测）") }
}

/// hekate 版本：bootloader/update.bin 即 hekate 本体（官方发布包实测），
/// 内含明文版本串如 "nv6.5.6"，且全文件仅此一处 vX.Y.Z 形态。
/// 只认 update.bin：根目录 payload.bin 是通用注入载荷名，可能是
/// fusee 或其他 payload，里面的版本串不能算 hekate 版本（误报源）。
enum HekateVersion {
    static let candidatePaths = [
        "bootloader/update.bin",
    ]

    static func scanBinary(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        // 身份校验：文件里必须有 hekate 自身标识串，才认它的版本串；
        // 别的 payload 就算含 vX.Y.Z 也不冒充 hekate。
        guard text.range(of: "hekate", options: .caseInsensitive) != nil else {
            return nil
        }
        // 不加 \b：实测版本串形如 "nv6.5.6"，v 前紧贴字母 n。
        return AtmosphereVersion.versionMatch(
            in: text, pattern: #"v(\d+)\.(\d+)\.(\d+)(?![0-9.])"#)
    }
}

/// 已装游戏一条（4 号 Installed games 分区根目录条目）。
struct InstalledGame: Equatable, Identifiable {
    let name: String
    let size: UInt64
    var storageID: UInt32 = 0
    var entryID: UInt32 = 0
    /// 复合键：同名游戏（本体/更新同名等）id 不能撞。
    var id: String { "\(storageID)-\(entryID)-\(name)" }
}
