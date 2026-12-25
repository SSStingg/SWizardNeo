import XCTest
@testable import SWizardNeo
import Localization
import Installer
import NetworkTransport

/// 07 模块（AppState/在线更新/本地化）+ 09-11 生产防护回归测试。
@MainActor
final class FinalAppStateTests: XCTestCase {

    // MARK: - 07-6 删除最后一个 FTP 档案重启不复活、迁移只跑一次

    func testDeleteLastFTPProfileDoesNotResurrectOnRelaunch() {
        let store = FinalPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        state.coordinator.ftpAddress = "192.168.1.100:5000"
        XCTAssertNil(state.saveCurrentFTPProfile(name: "Switch"))
        XCTAssertEqual(state.ftpProfiles.count, 1)
        XCTAssertNotNil(store.string(forKey: "swizard.ftp.lastAddress"))

        state.deleteFTPProfile(state.selectedFTPProfile!)
        XCTAssertTrue(state.ftpProfiles.isEmpty)
        XCTAssertNil(store.string(forKey: "swizard.ftp.lastAddress"),
                     "删空档案必须清旧地址，否则重启迁移复活")
        XCTAssertTrue(store.bool(
            forKey: "swizard.ftp.profilesMigrationDone"))

        let relaunched = AppState(preferences: store,
                                  ftpProbe: FinalFTPProbe())
        XCTAssertTrue(relaunched.ftpProfiles.isEmpty,
                      "已删档案重启后不许复活")
        XCTAssertNil(relaunched.selectedFTPProfile)
        XCTAssertEqual(relaunched.coordinator.ftpAddress, "")
    }

    func testLegacyAddressMigrationRunsOnlyOnce() {
        let store = FinalPreferencesStore()
        store.setString("10.0.0.5:6000",
                        forKey: "swizard.ftp.lastAddress")

        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        XCTAssertEqual(state.ftpProfiles.count, 1, "旧地址首次迁移成档案")
        XCTAssertTrue(store.bool(
            forKey: "swizard.ftp.profilesMigrationDone"))

        state.deleteFTPProfile(state.selectedFTPProfile!)
        let relaunched = AppState(preferences: store,
                                  ftpProbe: FinalFTPProbe())
        XCTAssertTrue(relaunched.ftpProfiles.isEmpty,
                      "迁移只跑一次，删掉后不许再迁移回来")
    }

    // MARK: - 07-3 FTP 档案解码失败保留原始数据、不覆盖

    func testCorruptFTPProfilesPreservedNotOverwritten() {
        let store = FinalPreferencesStore()
        let corrupt = Data(
            #"[{"id":"not-a-uuid","name":"A","address":"192.168.1.100:5000"}]"#
                .utf8)
        store.setData(corrupt, forKey: "swizard.ftp.profiles")
        store.setString("192.168.1.100:5000",
                        forKey: "swizard.ftp.lastAddress")

        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        XCTAssertTrue(state.ftpProfiles.isEmpty)
        XCTAssertEqual(state.coordinator.ftpAddress, "192.168.1.100:5000",
                       "解码失败仍按旧地址预填")
        XCTAssertEqual(store.data(forKey: "swizard.ftp.profiles"), corrupt,
                       "解码失败不许覆盖档案键原始数据")
        XCTAssertEqual(
            store.data(forKey: "swizard.ftp.profilesCorruptBackup"),
            corrupt, "原始数据必须另存备份键")

        // 重启仍不覆盖、不迁移复活
        let relaunched = AppState(preferences: store,
                                  ftpProbe: FinalFTPProbe())
        XCTAssertTrue(relaunched.ftpProfiles.isEmpty)
        XCTAssertEqual(store.data(forKey: "swizard.ftp.profiles"), corrupt)
        XCTAssertEqual(
            store.data(forKey: "swizard.ftp.profilesCorruptBackup"),
            corrupt)

        // 用户重新保存档案后，原始数据仍在备份键
        XCTAssertNil(relaunched.saveCurrentFTPProfile(name: "New"))
        XCTAssertEqual(relaunched.ftpProfiles.count, 1)
        XCTAssertEqual(
            store.data(forKey: "swizard.ftp.profilesCorruptBackup"),
            corrupt)
    }

    func testCorruptFTPProfilesBackupOverwrittenWithLatest() {
        let store = FinalPreferencesStore()
        let oldCorrupt = Data("old-corrupt".utf8)
        let newCorrupt = Data(
            #"[{"id":"not-a-uuid","name":"B","address":"10.0.0.9:5000"}]"#
                .utf8)
        store.setData(oldCorrupt,
                      forKey: "swizard.ftp.profilesCorruptBackup")
        store.setData(newCorrupt, forKey: "swizard.ftp.profiles")

        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        XCTAssertTrue(state.ftpProfiles.isEmpty)
        XCTAssertEqual(
            store.data(forKey: "swizard.ftp.profilesCorruptBackup"),
            newCorrupt, "已有旧备份时必须覆盖为最新原始数据，只留最新一份")
        XCTAssertEqual(store.data(forKey: "swizard.ftp.profiles"),
                       newCorrupt, "档案键原始数据仍不覆盖")

        // 再次损坏（又一份新数据）重启，备份继续跟最新走
        let thirdCorrupt = Data("third-corrupt".utf8)
        store.setData(thirdCorrupt, forKey: "swizard.ftp.profiles")
        let relaunched = AppState(preferences: store,
                                  ftpProbe: FinalFTPProbe())
        XCTAssertTrue(relaunched.ftpProfiles.isEmpty)
        XCTAssertEqual(
            store.data(forKey: "swizard.ftp.profilesCorruptBackup"),
            thirdCorrupt, "备份始终保留最新一份原始数据")
    }

    // MARK: - 07-7 重启监控后断开不残留已连接

    func testRestartMonitoringReconcilesDisconnectedState() async {
        let store = FinalPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        state.coordinator.transportMode = .network
        state.ftpAddressValidated = true
        state.startMonitoring()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(state.isDeviceConnected)
        state.stopMonitoring()

        // 监控停止期间设备断开，重启监控必须修正残留的 true
        state.ftpAddressValidated = false
        state.startMonitoring()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(state.isDeviceConnected,
                       "重启监控后已断开不许仍显示已连接")
        state.stopMonitoring()
    }

    // MARK: - 07-5 / 09-11 Hekate 后台写入拦截切换、确认等待收尾

    func testHekateBlocksSwitchPredicate() {
        XCTAssertFalse(AppState.hekateBlocksSwitch(
            isTransferring: false, writeInFlight: 0, isEjecting: false))
        XCTAssertTrue(AppState.hekateBlocksSwitch(
            isTransferring: true, writeInFlight: 0, isEjecting: false))
        XCTAssertTrue(AppState.hekateBlocksSwitch(
            isTransferring: false, writeInFlight: 1, isEjecting: false),
            "后台写未收尾（writeInFlight>0）必须拦截")
        XCTAssertTrue(AppState.hekateBlocksSwitch(
            isTransferring: false, writeInFlight: 0, isEjecting: true),
            "弹出中必须拦截")
    }

    func testHekateTransferInterceptsAndConfirmWaitsForFinish() async {
        let store = FinalPreferencesStore()
        let state = AppState(preferences: store, ftpProbe: FinalFTPProbe())
        XCTAssertEqual(state.coordinator.transportMode, .mtp)
        state.hekateUSB.transfer = HekateUSBState.TransferState(
            title: "test", sent: 0, total: 1, startedAt: Date())
        XCTAssertTrue(state.isHekateBusyBlockingSwitch)

        state.setTransportMode(.dbiBackend)
        XCTAssertEqual(state.coordinator.transportMode, .mtp,
                       "hekate 忙碌时切换应被拦截")
        XCTAssertNotNil(state.pendingSwitch)

        state.confirmPendingSwitch()
        XCTAssertTrue(state.isSwitchingMode)
        XCTAssertEqual(state.coordinator.transportMode, .mtp,
                       "确认后等收尾期间模式不变")
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(state.pendingSwitch)
        XCTAssertFalse(state.isSwitchingMode)
        XCTAssertEqual(state.coordinator.transportMode, .dbiBackend)
    }

    // MARK: - 07-11 / 07-12 语言标签完整匹配、Hans 优先

    func testSystemDefaultLanguageMatching() {
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["kok-IN", "en-US"]),
            .en, "kok 不许截断成 ko 误判韩语")
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["kok-IN"]), .en)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["ko-KR"]), .ko)
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["zh-Hans-HK"]), .zhHans,
            "显式 Hans 优先于香港地区标记")
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["zh-Hans-TW"]), .zhHans)
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["zh-Hans-MO"]), .zhHans)
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["zh-Hant-CN"]), .zhHant)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["zh-HK"]), .zhHant)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["zh-CN"]), .zhHans)
        XCTAssertEqual(AppLanguage.systemDefault(preferred: ["en-US"]), .en)
        XCTAssertEqual(
            AppLanguage.systemDefault(preferred: ["fil-PH", "ja-JP"]), .ja)
    }

    // MARK: - 07-1 更新目标选择与目标版本守卫

    func testResolveInstallTargetPrefersRunningCopy() {
        let downloads = URL(fileURLWithPath:
            "/Users/test/Downloads/SWizardNeo.app")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: downloads, parentWritable: true),
            downloads, "优先更新当前运行副本")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: downloads, parentWritable: false),
            AppVersionInfo.installedAppURL, "父目录只读落到 /Applications")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: URL(fileURLWithPath:
                    "/Volumes/SWizardNeo/SWizardNeo.app"),
                parentWritable: false, volumeIsReadOnly: true),
            AppVersionInfo.installedAppURL,
            "只读挂载 DMG 里运行不更新挂载副本")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: URL(fileURLWithPath:
                    "/Volumes/SWizardNeo/SWizardNeo.app"),
                parentWritable: true, volumeIsReadOnly: true),
            AppVersionInfo.installedAppURL,
            "卷只读时哪怕父目录报可写也不更新挂载副本")
        let external = URL(fileURLWithPath:
            "/Volumes/Disk/Applications/SWizardNeo.app")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: external,
                parentWritable: true, volumeIsReadOnly: false),
            external, "可写外置卷上的安装副本更新自身，不落 /Applications")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: external,
                parentWritable: false, volumeIsReadOnly: false),
            AppVersionInfo.installedAppURL,
            "外置卷父目录只读时落到 /Applications")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: external,
                parentWritable: true, volumeIsReadOnly: nil),
            external, "卷属性查不到时以父目录可写为准")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: URL(fileURLWithPath:
                    "/Volumes/Disk/.Trashes/501/SWizardNeo.app"),
                parentWritable: true, volumeIsReadOnly: false),
            AppVersionInfo.installedAppURL,
            "外置卷废纸篓里的副本不更新自身")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: downloads,
                parentWritable: true, volumeIsReadOnly: true),
            AppVersionInfo.installedAppURL,
            "只读卷（不限 /Volumes）一律落到 /Applications")
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: URL(fileURLWithPath:
                    "/private/var/folders/x/AppTranslocation/y/SWizardNeo.app"),
                parentWritable: true),
            AppVersionInfo.installedAppURL)
        XCTAssertEqual(
            AppUpdateState.resolveInstallTarget(
                runningBundleURL: URL(fileURLWithPath:
                    "/Users/test/project/.build/debug/SWizardNeo"),
                parentWritable: true),
            AppVersionInfo.installedAppURL, "非 .app 落到 /Applications")
    }

    func testVolumeIsReadOnlyQueryForWritableTempDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(AppUpdateState.volumeIsReadOnly(at: root), false,
                       "可写临时目录所在卷不应报只读")
    }

    func testReplaceRefusesToDowngradeNewerTarget() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFakeApp(
            in: root, version: "1.0.4-beta.1", marker: "newer")
        let pkg = root.appendingPathComponent("pkg", isDirectory: true)
        let newApp = try makeFakeApp(
            in: pkg, version: "1.0.3", marker: "update")

        XCTAssertThrowsError(try AppUpdateState.replaceInstalledApp(
            with: newApp, targetAppURL: target,
            expectedVersion: SemanticVersion("1.0.3"))) { error in
            guard case .installedVersionNotOlder(_, _)? =
                    (error as? AppUpdateError) else {
                return XCTFail("应抛 installedVersionNotOlder，实际 \(error)")
            }
        }
        XCTAssertEqual(marker(of: target), "newer",
                       "目标已有更新版本时绝不降级覆盖")
        let leftovers = try FileManager.default
            .contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".SWizardNeo.app.") }
        XCTAssertTrue(leftovers.isEmpty, "中止时不留暂存/备份残留")
    }

    func testReplaceAbortsWhenTargetVersionUnreadable() throws {
        let fm = FileManager.default
        // 变体一：Info.plist 缺失；变体二：版本串非法
        for variant in ["missing-plist", "bad-version"] {
            let root = try makeTempDirectory()
            defer { try? fm.removeItem(at: root) }
            let target = try makeFakeApp(
                in: root,
                version: variant == "bad-version" ? "not-a-version" : "9.9.9",
                marker: "existing")
            if variant == "missing-plist" {
                try fm.removeItem(at: target.appendingPathComponent(
                    "Contents/Info.plist"))
            }
            let pkg = root.appendingPathComponent("pkg", isDirectory: true)
            let newApp = try makeFakeApp(
                in: pkg, version: "1.0.3", marker: "update")

            XCTAssertThrowsError(try AppUpdateState.replaceInstalledApp(
                with: newApp, targetAppURL: target,
                expectedVersion: SemanticVersion("1.0.3"))) { error in
                guard case .targetVersionUnreadable(_)? =
                        (error as? AppUpdateError) else {
                    return XCTFail(
                        "\(variant) 应抛 targetVersionUnreadable，实际 \(error)")
                }
            }
            // 不传 expectedVersion 也同样中止，不靠调用方自觉
            XCTAssertThrowsError(try AppUpdateState.replaceInstalledApp(
                with: newApp, targetAppURL: target)) { error in
                guard case .targetVersionUnreadable(_)? =
                        (error as? AppUpdateError) else {
                    return XCTFail(
                        "\(variant) 无 expectedVersion 应抛 targetVersionUnreadable，实际 \(error)")
                }
            }
            XCTAssertEqual(marker(of: target), "existing",
                           "\(variant)：版本读不到绝不放行降级守卫替换")
            let leftovers = try fm.contentsOfDirectory(atPath: root.path)
                .filter { $0.hasPrefix(".SWizardNeo.app.") }
            XCTAssertTrue(leftovers.isEmpty,
                          "\(variant)：中止时不留暂存/备份残留")
        }
    }

    func testCheckTargetVersionGuardOutcomes() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = SemanticVersion("1.0.3")!
        // 目标不存在：放行
        XCTAssertNoThrow(try AppUpdateState.checkTargetVersion(
            targetAppURL: root.appendingPathComponent("SWizardNeo.app"),
            expectedVersion: expected))
        // 目标更旧：放行
        let older = try makeFakeApp(in: root, version: "1.0.2",
                                    marker: "old")
        XCTAssertNoThrow(try AppUpdateState.checkTargetVersion(
            targetAppURL: older, expectedVersion: expected))
        // 目标存在但版本读不到：中止
        try FileManager.default.removeItem(
            at: older.appendingPathComponent("Contents/Info.plist"))
        XCTAssertThrowsError(try AppUpdateState.checkTargetVersion(
            targetAppURL: older, expectedVersion: expected)) { error in
            guard case .targetVersionUnreadable(_)? =
                    (error as? AppUpdateError) else {
                return XCTFail("应抛 targetVersionUnreadable，实际 \(error)")
            }
        }
        // 不传 expectedVersion 时版本读不到同样中止
        XCTAssertThrowsError(try AppUpdateState.checkTargetVersion(
            targetAppURL: older, expectedVersion: nil)) { error in
            guard case .targetVersionUnreadable(_)? =
                    (error as? AppUpdateError) else {
                return XCTFail("应抛 targetVersionUnreadable，实际 \(error)")
            }
        }
    }

    // MARK: - 07-2 备份保留到启动确认、失败回滚、架构校验

    func testReplaceKeepsBackupAndRollbackRestoresOld() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFakeApp(
            in: root, version: "1.0.2", marker: "old")
        let pkg = root.appendingPathComponent("pkg", isDirectory: true)
        let newApp = try makeFakeApp(
            in: pkg, version: "1.0.3", marker: "new")

        let replacement = try AppUpdateState.replaceInstalledApp(
            with: newApp, targetAppURL: target,
            expectedVersion: SemanticVersion("1.0.3"))
        XCTAssertEqual(marker(of: target), "new")
        let backup = try XCTUnwrap(replacement.backupAppURL,
                                   "替换成功后备份必须保留到启动确认")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(marker(of: backup), "old")

        try AppUpdateState.rollbackReplacement(replacement)
        XCTAssertEqual(marker(of: target), "old",
                       "新版启动失败回滚必须恢复旧版")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    /// 原子交换：两路径任一时刻都存在，内容互换；
    /// 替换后不留 .update- 暂存残留，旧版只在备份名下。
    func testAtomicSwapAndReplaceLeavesNoStagingResidue() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        try fm.createDirectory(at: first, withIntermediateDirectories: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: first.appendingPathComponent("m"))
        try Data("b".utf8).write(to: second.appendingPathComponent("m"))
        if AppUpdateState.atomicSwapItems(first, second) {
            XCTAssertEqual(
                try String(contentsOf: first.appendingPathComponent("m"),
                           encoding: .utf8), "b")
            XCTAssertEqual(
                try String(contentsOf: second.appendingPathComponent("m"),
                           encoding: .utf8), "a")
        }
        // 不支持交换的文件系统上 atomicSwapItems 返回
        // false 且两边不动，replaceInstalledApp 改走
        // replaceItemAt——两种路径下替换结果都须一致。
        let target = try makeFakeApp(
            in: root, version: "1.0.2", marker: "old")
        let pkg = root.appendingPathComponent("pkg", isDirectory: true)
        let newApp = try makeFakeApp(
            in: pkg, version: "1.0.3", marker: "new")
        let replacement = try AppUpdateState.replaceInstalledApp(
            with: newApp, targetAppURL: target,
            expectedVersion: SemanticVersion("1.0.3"))
        XCTAssertEqual(marker(of: target), "new")
        let backup = try XCTUnwrap(replacement.backupAppURL)
        XCTAssertEqual(marker(of: backup), "old")
        let residues = try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.contains(".update-") || $0.contains(".failed-") }
        XCTAssertTrue(residues.isEmpty,
                      "替换后不留暂存残留：\(residues)")
    }

    /// 交换后改名前被杀留下的 .update- 残留（旧版）：
    /// 版本+年龄双守卫齐了才清；进行中更新的暂存
    /// （版本高于当前运行版）与刚生成的残留不许清。
    func testCleanupStaleUpdateResidueGuards() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let now = Date()
        let oldEpoch = Int(now.addingTimeInterval(-3600)
            .timeIntervalSince1970)
        func residue(_ name: String, version: String) throws -> URL {
            let holder = root.appendingPathComponent(
                "holder-\(name)", isDirectory: true)
            let app = try makeFakeApp(in: holder, version: version,
                                      marker: name)
            let url = root.appendingPathComponent(name)
            try fm.moveItem(at: app, to: url)
            try fm.removeItem(at: holder)
            return url
        }
        let staleOld = try residue(
            ".SWizardNeo.app.update-t\(oldEpoch)-stale", version: "1.0.2")
        let freshOld = try residue(
            ".SWizardNeo.app.update-t\(Int(now.timeIntervalSince1970))-fresh",
            version: "1.0.2")
        // 进行中更新的暂存：新版高于当前运行版，哪怕
        // 名字时间已过年龄守卫也不许清。
        let inProgress = try residue(
            ".SWizardNeo.app.update-t\(oldEpoch)-inprogress",
            version: "1.0.4")
        AppUpdateState.cleanupStaleBackups(
            currentVersion: SemanticVersion("1.0.3")!,
            directories: [root], now: now, minimumAge: 300)
        XCTAssertFalse(fm.fileExists(atPath: staleOld.path),
                       "旧版暂存残留过年龄守卫应清理")
        XCTAssertTrue(fm.fileExists(atPath: freshOld.path),
                      "刚生成的残留不许在启动确认窗口内删")
        XCTAssertTrue(fm.fileExists(atPath: inProgress.path),
                      "进行中更新的暂存（更高版本）绝不误删")
    }

    func testRollbackWithMissingBackupKeepsTargetAndThrows() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFakeApp(
            in: root, version: "1.0.3", marker: "new")
        let missingBackup = root.appendingPathComponent(
            ".SWizardNeo.app.backup-t1700000000-missing")
        let replacement = InstallReplacement(
            targetAppURL: target, backupAppURL: missingBackup)

        XCTAssertThrowsError(
            try AppUpdateState.rollbackReplacement(replacement)) { error in
            guard case .backupMissing(_)? = (error as? AppUpdateError)
            else {
                return XCTFail("应抛 backupMissing，实际 \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path),
                      "备份丢失时绝不删新版目标")
        XCTAssertEqual(marker(of: target), "new",
                       "备份丢失时目标原样保留")
    }

    func testRollbackWithoutBackupRemovesNewApp() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeFakeApp(
            in: root, version: "1.0.3", marker: "new")
        // backupAppURL=nil 是本来就没有旧版，与备份丢失严格区分
        try AppUpdateState.rollbackReplacement(InstallReplacement(
            targetAppURL: target, backupAppURL: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path),
                       "本来无旧版时回滚删掉启动不了的新版")
    }

    func testExecutableArchitectureParsingAndCompatibility() {
        // Fat: arm64 + x86_64
        var fat = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2])
        for cpuType: UInt32 in [0x0100_000C, 0x0100_0007] {
            fat.append(Data([
                UInt8((cpuType >> 24) & 0xFF),
                UInt8((cpuType >> 16) & 0xFF),
                UInt8((cpuType >> 8) & 0xFF),
                UInt8(cpuType & 0xFF),
            ]))
            fat.append(Data(repeating: 0, count: 16))
        }
        XCTAssertEqual(
            AppUpdateState.executableArchitectures(header: fat),
            ["arm64", "x86_64"])
        // Thin 小端 arm64
        let thinARM = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 0x01]
            + [UInt8](repeating: 0, count: 24))
        XCTAssertEqual(
            AppUpdateState.executableArchitectures(header: thinARM),
            ["arm64"])
        // Thin 大端 x86_64
        let thinX86 = Data([0xFE, 0xED, 0xFA, 0xCF, 0x01, 0, 0, 0x07]
            + [UInt8](repeating: 0, count: 24))
        XCTAssertEqual(
            AppUpdateState.executableArchitectures(header: thinX86),
            ["x86_64"])
        // 非 Mach-O 返回 nil；头损坏返回空集合
        XCTAssertNil(AppUpdateState.executableArchitectures(
            header: Data("#!/bin/sh\n".utf8)))
        XCTAssertEqual(
            AppUpdateState.executableArchitectures(
                header: Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2, 0, 0])),
            Set<String>())

        XCTAssertFalse(AppUpdateState.isArchitectureCompatible(
            ["arm64"], machineIsAppleSilicon: false),
            "arm64-only 包在 Intel 机上不兼容")
        XCTAssertTrue(AppUpdateState.isArchitectureCompatible(
            ["arm64"], machineIsAppleSilicon: true))
        XCTAssertTrue(AppUpdateState.isArchitectureCompatible(
            ["x86_64"], machineIsAppleSilicon: false))
        XCTAssertTrue(AppUpdateState.isArchitectureCompatible(
            ["x86_64"], machineIsAppleSilicon: true),
            "Apple Silicon 可经 Rosetta 跑 x86_64")
        XCTAssertFalse(AppUpdateState.isArchitectureCompatible(
            [], machineIsAppleSilicon: true))
    }

    func testCleanupStaleBackupsVersionAndAgeGuards() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func backup(_ name: String, version: String,
                    modified: Date) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            let app = try makeFakeApp(in: dir, version: version,
                                      marker: name)
            // makeFakeApp 在 dir 下建 SWizardNeo.app，挪成备份名
            let backupURL = root.appendingPathComponent(name)
            try fm.moveItem(at: app, to: root.appendingPathComponent(
                name + ".tmp"))
            try fm.removeItem(at: dir)
            try fm.moveItem(at: root.appendingPathComponent(name + ".tmp"),
                            to: backupURL)
            try fm.setAttributes([.modificationDate: modified],
                                 ofItemAtPath: backupURL.path)
            return backupURL
        }
        let now = Date()
        let oldBackup = try backup(".SWizardNeo.app.backup-old",
                                   version: "1.0.2",
                                   modified: now.addingTimeInterval(-3600))
        let recentBackup = try backup(".SWizardNeo.app.backup-recent",
                                      version: "1.0.2", modified: now)
        let newerBackup = try backup(".SWizardNeo.app.backup-newer",
                                     version: "1.0.4",
                                     modified: now.addingTimeInterval(-3600))
        // 名字像备份但不是本应用备份前缀：哪怕版本旧、年龄够也不许删
        let otherAppBackup = try backup(".Other.app.backup-old",
                                        version: "1.0.2",
                                        modified: now.addingTimeInterval(-3600))
        let junkPrefixBackup = try backup(
            ".junk.SWizardNeo.app.backup-old",
            version: "1.0.2", modified: now.addingTimeInterval(-3600))
        // 旧格式备份名（UUID 首段全数字）不许误解析成 epoch，
        // 年龄回落 mtime：刚生成的必须保留
        let legacyRecentBackup = try backup(
            ".SWizardNeo.app.backup-12345678-1234-1234-1234-123456789abc",
            version: "1.0.2", modified: now)

        AppUpdateState.cleanupStaleBackups(
            currentVersion: SemanticVersion("1.0.3")!,
            directories: [root], now: now, minimumAge: 300)
        XCTAssertFalse(fm.fileExists(atPath: oldBackup.path),
                       "旧版备份且已过年龄守卫应清理")
        XCTAssertTrue(fm.fileExists(atPath: recentBackup.path),
                      "刚生成的备份不许在启动确认窗口内被删")
        XCTAssertTrue(fm.fileExists(atPath: newerBackup.path),
                      "版本不低于当前版本的备份不许删")
        XCTAssertTrue(fm.fileExists(atPath: otherAppBackup.path),
                      "非本应用备份名前缀不许删")
        XCTAssertTrue(fm.fileExists(atPath: junkPrefixBackup.path),
                      "仅包含备份子串、非本应用前缀不许删")
        XCTAssertTrue(fm.fileExists(atPath: legacyRecentBackup.path),
                      "旧格式数字 UUID 不许误解析成生成时间提前删")
    }

    func testRealMoveBackupAgeCountsFromCreationNotOldMtime() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let target = try makeFakeApp(
            in: root, version: "1.0.2", marker: "old")
        // 旧 app 目录 mtime 设成 30 天前：move 改名成备份后
        // 若不刷新 mtime/不编码生成时间，年龄守卫会被虚高
        // 的年龄提前放行，刚生成的备份立刻被清理删掉。
        try fm.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86400)],
            ofItemAtPath: target.path)
        let pkg = root.appendingPathComponent("pkg", isDirectory: true)
        let newApp = try makeFakeApp(
            in: pkg, version: "1.0.3", marker: "new")

        let before = Date()
        let replacement = try AppUpdateState.replaceInstalledApp(
            with: newApp, targetAppURL: target,
            expectedVersion: SemanticVersion("1.0.3"))
        let backup = try XCTUnwrap(replacement.backupAppURL)
        XCTAssertTrue(
            backup.lastPathComponent.hasPrefix(
                ".SWizardNeo.app.backup-t"),
            "备份名必须编码生成时间，实际 \(backup.lastPathComponent)")
        let backupModified = try XCTUnwrap(
            backup.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate)
        XCTAssertGreaterThanOrEqual(
            backupModified.timeIntervalSince1970,
            before.timeIntervalSince1970 - 5,
            "备份目录 mtime 必须刷新到生成时刻，不保留旧 app 的旧 mtime")

        // 新版刚启动就跑清理：备份生成未满 minimumAge，不许删
        AppUpdateState.cleanupStaleBackups(
            currentVersion: SemanticVersion("1.0.3")!,
            directories: [root], now: Date(), minimumAge: 300)
        XCTAssertTrue(fm.fileExists(atPath: backup.path),
                      "刚 move 生成的备份不许因旧 mtime 被年龄守卫提前删")
        XCTAssertEqual(marker(of: backup), "old")

        // 生成满 minimumAge 后（以未来时刻模拟）才清理
        AppUpdateState.cleanupStaleBackups(
            currentVersion: SemanticVersion("1.0.3")!,
            directories: [root],
            now: Date().addingTimeInterval(3600), minimumAge: 300)
        XCTAssertFalse(fm.fileExists(atPath: backup.path),
                       "备份生成超过年龄守卫后应清理")
    }

    // MARK: - 07-4 回滚失败文案分流

    func testReplaceErrorWordingSplitsRestoreOutcome() {
        let restored = AppUpdateError.replaceFailed(detail: "boom")
            .localizedDescription
        let kept = AppUpdateError.replaceFailedBackupKept(
            detail: "boom;/Applications/.SWizardNeo.app.backup-x")
            .localizedDescription
        XCTAssertNotEqual(restored, kept)
        XCTAssertTrue(kept.contains(".SWizardNeo.app.backup-x"),
                      "回滚失败文案必须带备份路径")
        let notOlder = AppUpdateError.installedVersionNotOlder(
            installed: "1.0.4", update: "1.0.3").localizedDescription
        XCTAssertTrue(notOlder.contains("1.0.4"))
        XCTAssertTrue(notOlder.contains("1.0.3"))
    }

    // MARK: - 07-8 跳过重启后不可重复装同版

    func testMarkInstalledPendingRestartClearsAvailableUpdate() throws {
        let json = """
        {"tag_name": "v1.0.3", "assets": [
          {"name": "SWizardNeo-v1.0.3-macos.zip",
           "browser_download_url": "https://example.com/x.zip"}]}
        """
        let release = try JSONDecoder().decode(
            GitHubRelease.self, from: Data(json.utf8))
        let state = AppUpdateState(
            currentVersion: SemanticVersion("1.0.2")!)
        state.setAvailableUpdate(release: release,
                                 version: SemanticVersion("1.0.3")!)
        XCTAssertEqual(state.availableVersion, SemanticVersion("1.0.3"))

        state.markInstalledPendingRestart(
            version: SemanticVersion("1.0.3")!)
        XCTAssertNil(state.availableVersion,
                     "已安装待重启必须清可用更新，防重复装同版")
        XCTAssertEqual(state.installedPendingRestartVersion,
                       SemanticVersion("1.0.3"))
        state.performUpdate()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertNil(state.updateError)
    }

    // MARK: - 07-9 启动新版失败不退出旧版

    func testLaunchConfirmFailsForMissingApp() async {
        let missing = URL(fileURLWithPath:
            "/tmp/SWizardNeo-missing-\(UUID().uuidString).app")
        let launched = await AppUpdateState.launchAndConfirmNewApp(
            at: missing)
        XCTAssertFalse(launched,
                       "启动失败必须返回 false，调用方回滚且不退出旧版")
    }

    // MARK: - 07-10 DMG 卸载兜底后仍 detach

    func testDetachRetriesAfterDiskutilUnmount() {
        let recorder = FinalDetachRecorder()
        AppUpdateState.detachMountPoint(
            URL(fileURLWithPath: "/tmp/mount")) { executable, _ in
            recorder.calls.append(executable)
            if executable == "/usr/bin/hdiutil",
               recorder.calls.filter({ $0 == "/usr/bin/hdiutil" }).count == 1 {
                throw NSError(domain: "test", code: 1)
            }
        }
        XCTAssertEqual(recorder.calls,
                       ["/usr/bin/hdiutil", "/usr/sbin/diskutil",
                        "/usr/bin/hdiutil"],
                       "diskutil 强卸成功后仍须再 detach 分离映像")

        let okRecorder = FinalDetachRecorder()
        AppUpdateState.detachMountPoint(
            URL(fileURLWithPath: "/tmp/mount")) { executable, _ in
            okRecorder.calls.append(executable)
        }
        XCTAssertEqual(okRecorder.calls, ["/usr/bin/hdiutil"])
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "FinalAppStateTests-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root
    }

    /// 在 directory 下建假 SWizardNeo.app（Info.plist 版本 + marker）。
    private func makeFakeApp(in directory: URL, version: String,
                             marker: String) throws -> URL {
        let fm = FileManager.default
        let app = directory.appendingPathComponent("SWizardNeo.app")
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.swizardneo.app",
            "CFBundleShortVersionString": version,
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(
            to: contents.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(
            to: contents.appendingPathComponent("marker.txt"))
        return app
    }

    private func marker(of app: URL) -> String? {
        let url = app.appendingPathComponent("Contents/marker.txt")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

final class FinalPreferencesStore: PreferencesStore {
    private var boolValues: [String: Bool] = [:]
    private var stringValues: [String: String] = [:]
    private var dataValues: [String: Data] = [:]

    func bool(forKey defaultName: String) -> Bool {
        boolValues[defaultName] ?? false
    }

    func set(_ value: Bool, forKey defaultName: String) {
        boolValues[defaultName] = value
    }

    func string(forKey defaultName: String) -> String? {
        stringValues[defaultName]
    }

    func setString(_ value: String, forKey defaultName: String) {
        stringValues[defaultName] = value
    }

    func data(forKey defaultName: String) -> Data? {
        dataValues[defaultName]
    }

    func setData(_ value: Data, forKey defaultName: String) {
        dataValues[defaultName] = value
    }

    func removeObject(forKey defaultName: String) {
        boolValues[defaultName] = nil
        stringValues[defaultName] = nil
        dataValues[defaultName] = nil
    }
}

final class FinalFTPProbe: FTPReachabilityProbing, @unchecked Sendable {
    func probe(_ connection: FTPConnectionInfo) async -> FTPProbeResult {
        .reachable
    }
}

final class FinalDetachRecorder: @unchecked Sendable {
    var calls: [String] = []
}
