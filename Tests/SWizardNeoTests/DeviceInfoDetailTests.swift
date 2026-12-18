import XCTest
@testable import SWizardNeo
import NativeMTPTransport

final class DeviceInfoDetailTests: XCTestCase {
    func testSerialDecodingModelsAndRegions() {
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAW10000000000").modelName,
                       "Switch 初代版")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XKW10000000000").modelName,
                       "Switch 续航版")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XJW10000000000").modelName,
                       "Switch Lite")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XTJ10000000000").modelName,
                       "Switch OLED")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAW10000000000").regionName, "美版")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAJ10000000000").regionName, "日版 / 港版（序列号无法区分）")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAK10000000000").regionName, "韩版")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAE10000000000").regionName, "欧版")
        XCTAssertEqual(SwitchSerialDecoding.decode(serialNumber: "XAC10000000000").regionName, "国行")
    }

    func testSerialDecodingUnknown() {
        XCTAssertNil(SwitchSerialDecoding.decode(serialNumber: "").modelName)
        XCTAssertNil(SwitchSerialDecoding.decode(serialNumber: "ABC123").modelName)
        XCTAssertNil(SwitchSerialDecoding.decode(serialNumber: "XZZ10000000000").modelName)
        XCTAssertNil(SwitchSerialDecoding.decode(serialNumber: "XAZ10000000000").regionName)
        // 小写与空格容错（长度仍须 14 位）
        XCTAssertEqual(SwitchSerialDecoding.decode(
            serialNumber: " xjw10000000000 ").modelName, "Switch Lite")
        // 长度不对不解码：截断、过长、带符号
        XCTAssertNil(SwitchSerialDecoding.decode(serialNumber: "XJW100").modelName)
        XCTAssertNil(SwitchSerialDecoding.decode(
            serialNumber: "XJW100000000000").modelName)
        XCTAssertNil(SwitchSerialDecoding.decode(
            serialNumber: "XJW1000000000-").modelName)
    }

    func testDisplayNameMapping() {
        func info(model: String, serial: String = "", friendly: String = "") -> MTPDeviceInfo {
            MTPDeviceInfo(manufacturer: "Nintendo", model: model,
                          deviceVersion: "", serialNumber: serial,
                          friendlyName: friendly)
        }
        XCTAssertEqual(SwitchDeviceNaming.displayName(
            info: info(model: "Nintendo Switch Lite")), "Switch Lite")
        XCTAssertEqual(SwitchDeviceNaming.displayName(
            info: info(model: "Nintendo Switch OLED Model")), "Switch OLED")
        XCTAssertEqual(SwitchDeviceNaming.displayName(
            info: info(model: "Nintendo Switch", serial: "XKW10000000000")),
            "Switch 续航版")
        XCTAssertEqual(SwitchDeviceNaming.displayName(
            info: info(model: "未知型号")), "未知型号")
        XCTAssertEqual(SwitchDeviceNaming.displayName(
            info: info(model: "", friendly: "我的 Switch")), "我的 Switch")
        XCTAssertEqual(SwitchDeviceNaming.displayName(info: nil), "Nintendo Switch")
    }

    func testStorageUsageSummary() {
        let text = StorageUsageText.summary(capacity: 100, freeSpace: 40)
        XCTAssertTrue(text.contains("已用"))
        XCTAssertTrue(text.contains("剩余"))
        // freeSpace 大于 capacity 时已用不为负
        XCTAssertTrue(StorageUsageText.summary(capacity: 100, freeSpace: 200)
            .contains("已用"))
    }
}

extension DeviceInfoDetailTests {
    func testAtmosphereVersionFromDeviceVersion() {
        XCTAssertEqual(AtmosphereVersion.fromDeviceVersion("23.6.0|AMS 1.12.3|E"),
                       "1.12.3")
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion("23.6.0"))
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion(""))
        // 词边界：XAMS / AMSX 不是 AMS 标记
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion("XAMS 1.12.3"))
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion("AMSX 1.12.3"))
        // 分量超限不认，跳过后继续找真版本
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion("AMS 999.12.3"))
        XCTAssertNil(AtmosphereVersion.fromDeviceVersion("AMS 1.100.3"))
        XCTAssertEqual(AtmosphereVersion.fromDeviceVersion(
            "AMS 999.1.1 AMS 1.12.3"), "1.12.3")
    }

    func testAtmosphereVersionScanBinary() {
        let data = Data([0x00, 0x01]) + Data("Atmosphere 1.12.3".utf8)
        XCTAssertEqual(AtmosphereVersion.scanBinary(data), "1.12.3")
        XCTAssertEqual(AtmosphereVersion.scanBinary(
            Data("Atmosphère 1.12.3".utf8)), "1.12.3")
        XCTAssertEqual(AtmosphereVersion.scanBinary(
            Data("23.6.0|AMS 1.12.3|S".utf8)), "1.12.3")
        XCTAssertNil(AtmosphereVersion.scanBinary(Data("random 9.9.9".utf8)))
    }

    func testAtmosphereVersionPackage3Header() {
        // 官方 1.12.3 package3 文件头实测：PK31@0、FSS0@32、
        // supported@52 [0,0,6,23]、release@56 [0,3,12,1]
        var header = Data(count: 64)
        header.replaceSubrange(0..<4, with: Data("PK31".utf8))
        header.replaceSubrange(32..<36, with: Data("FSS0".utf8))
        header.replaceSubrange(52..<56, with: Data([0, 0, 6, 23]))
        header.replaceSubrange(56..<60, with: Data([0, 3, 12, 1]))
        XCTAssertEqual(AtmosphereVersion.fromPackage3Header(header), "1.12.3")
        XCTAssertEqual(AtmosphereVersion.scanBinary(header), "1.12.3")
        XCTAssertNil(AtmosphereVersion.fromPackage3Header(Data(count: 64)))
        XCTAssertNil(AtmosphereVersion.fromPackage3Header(Data("PK31".utf8)))
    }
}

extension DeviceInfoDetailTests {
    func testNominalCapacityInference() {
        let gb: UInt64 = 1_000_000_000
        // 128 GB 卡分虚拟系统后分区约 96.7 GB，推算 128
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 96_700_000_000), 128)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 119 * gb), 128)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 59 * gb), 64)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 29_800_000_000), 32)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 238 * gb), 256)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 477 * gb), 512)
        XCTAssertEqual(HardwareSpecs.nominalGB(partitionBytes: 954 * gb), 1024)
        XCTAssertNil(HardwareSpecs.nominalGB(partitionBytes: 0))
        XCTAssertNil(HardwareSpecs.nominalGB(partitionBytes: 2000 * gb))
    }

    func testHardwareSpecsText() {
        // 机身 USER 27.9 + SYSTEM 2.68，标称 32 GB
        let internalText = HardwareSpecs.internalStorageText(
            userBytes: 27_900_000_000, systemBytes: 2_680_000_000)
        XCTAssertTrue(internalText.contains("32 GB"))
        let tf = HardwareSpecs.tfCardText(partitionBytes: 96_700_000_000)
        XCTAssertTrue(tf.contains("128 GB"))
        XCTAssertTrue(tf.contains("推算"))
        XCTAssertEqual(HardwareSpecs.tfCardText(partitionBytes: 0), "")
        XCTAssertTrue(HardwareSpecs.ramText.contains("4 GB"))
    }
}

extension DeviceInfoDetailTests {
    func testHekateVersionScanBinary() {
        // 官方 update.bin 实测形态：明文 "nv6.5.6"，全文件仅一处，
        // 且文件含 hekate 身份串
        let data = Data([0x00, 0x01]) + Data("hekate - IPL".utf8)
            + Data([0x00]) + Data("nv6.5.6".utf8) + Data([0x00])
        XCTAssertEqual(HekateVersion.scanBinary(data), "6.5.6")
        XCTAssertNil(HekateVersion.scanBinary(Data("hekate no version".utf8)))
        XCTAssertNil(HekateVersion.scanBinary(Data("hekate v6.5".utf8)))
        // 无 hekate 身份串的 payload 版本串不冒充 hekate
        XCTAssertNil(HekateVersion.scanBinary(Data("fusee nv6.5.6".utf8)))
        // 分量超限不认
        XCTAssertNil(HekateVersion.scanBinary(Data("hekate v999.5.6".utf8)))
        // 候选路径只认 update.bin，不读通用 payload.bin
        XCTAssertEqual(HekateVersion.candidatePaths, ["bootloader/update.bin"])
    }
}
