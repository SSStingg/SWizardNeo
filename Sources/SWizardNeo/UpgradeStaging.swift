import Foundation
import Localization
#if canImport(Darwin)
import Darwin
#endif

/// 一键升级暂存法引擎（PAPA 设计）：新整合包先完整拷进卡上
/// 暂存文件夹并校验，金手指合并进暂存，备份旧文件到 Mac，
/// 再删旧、把暂存移到根目录、清理。任何一步中断，旧系统
/// 或完整暂存必有一份在卡上；Mac 断点记录 + 卡上状态标记
/// 双记，重连自动判断从第几步续做，每步幂等可重入。
enum UpgradeStagingEngine {
    static let stagingName = ".swizardneo-upgrade-staging"
    static let markerName = ".swizardneo-upgrade-state.json"

    struct ManifestEntry: Codable, Equatable, Sendable {
        var relativePath: String
        var size: UInt64
    }

    /// 断点记录：Mac 上一份、卡上暂存内一份，内容一致。
    struct Journal: Codable, Equatable, Sendable {
        var stage: Int = 1
        var packPath: String = ""
        var packName: String = ""
        var volumeName: String = ""
        var volumeUUID: String?
        var installNames: [String] = []
        var deleteNames: [String] = []
        var keepNames: [String] = []
        var mergeContents: Bool = false
        var contentsMerged: Bool = false
        var manifest: [ManifestEntry] = []
        var directories: [String] = []
        var newContentsPaths: [String] = []
        var skippedContentsCount: Int = 0
        var backupDirectory: String?
        var backupFileCount: Int = 0
        var backupBytes: UInt64 = 0
        var contentsFiles: [String] = []
        var contentsDirectories: [String] = []
        var updatedAt: String = ""
    }

    enum ResumeDecision: Equatable, Sendable {
        /// 从该步续做（1-6）。
        case resume(stage: Int)
        /// 状态对不上，让用户选继续或回滚。
        case askUser(reason: String)
        /// 无残留。
        case none
    }

    static func stagingURL(volumeURL: URL) -> URL {
        volumeURL.appendingPathComponent(stagingName, isDirectory: true)
    }

    static func journalURL(backupRoot: URL) -> URL {
        backupRoot.deletingLastPathComponent()
            .appendingPathComponent("upgrade-journal.json")
    }

    static func saveJournal(_ journal: Journal, backupRoot: URL,
                            volumeURL: URL?) {
        var copy = journal
        copy.updatedAt = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONEncoder().encode(copy) else { return }
        let macURL = journalURL(backupRoot: backupRoot)
        try? FileManager.default.createDirectory(
            at: macURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? data.write(to: macURL, options: [.atomic])
        if let volumeURL {
            let staging = stagingURL(volumeURL: volumeURL)
            if FileManager.default.fileExists(atPath: staging.path) {
                try? data.write(
                    to: staging.appendingPathComponent(markerName),
                    options: [.atomic])
            }
        }
    }

    static func loadJournal(backupRoot: URL) -> Journal? {
        guard let data = try? Data(
            contentsOf: journalURL(backupRoot: backupRoot)) else {
            return nil
        }
        return try? JSONDecoder().decode(Journal.self, from: data)
    }

    static func loadMarker(volumeURL: URL) -> Journal? {
        let url = stagingURL(volumeURL: volumeURL)
            .appendingPathComponent(markerName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Journal.self, from: data)
    }

    static func clearJournal(backupRoot: URL) {
        try? FileManager.default.removeItem(
            at: journalURL(backupRoot: backupRoot))
    }

    /// 阶段落盘：同步卷目录 + 全局 sync，断线不丢已写部分。
    static func syncVolume(_ volumeURL: URL) {
        #if canImport(Darwin)
        let fd = open(volumeURL.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
        sync()
        #endif
    }

    static func freeBytes(volumeURL: URL) -> UInt64? {
        if let value = (try? volumeURL.resourceValues(
            forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity {
            return UInt64(max(value, 0))
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(
            forPath: volumeURL.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.uint64Value
        }
        return nil
    }

    /// 校验暂存完整：清单每个文件存在且大小一致。
    /// 返回不一致的相对路径（空 = 完整）。
    static func verifyStaging(volumeURL: URL,
                              manifest: [ManifestEntry]) -> [String] {
        let staging = stagingURL(volumeURL: volumeURL)
        var bad: [String] = []
        for entry in manifest {
            let url = staging.appendingPathComponent(entry.relativePath)
            let size = (try? FileManager.default.attributesOfItem(
                atPath: url.path))?[.size] as? NSNumber
            if size?.uint64Value != entry.size {
                bad.append(entry.relativePath)
            }
        }
        return bad
    }

    /// 金手指合并：旧 atmosphere/contents 移入暂存
    /// atmosphere/contents，卡上已有优先（同名文件旧的
    /// 覆盖暂存新文件），新包只补没有的。幂等：旧
    /// contents 已不在且暂存已有 contents 视为已合并。
    /// 返回是否真移动过。
    @discardableResult
    static func mergeContentsIntoStaging(volumeURL: URL) throws -> Bool {
        let fm = FileManager.default
        let staging = stagingURL(volumeURL: volumeURL)
        guard let oldAtmosphere = try child(of: volumeURL,
                                            named: "atmosphere"),
              let oldContents = try child(of: oldAtmosphere,
                                          named: "contents") else {
            return false
        }
        guard let stagingAtmosphere = try child(of: staging,
                                                named: "atmosphere")
        else {
            throw UpgradeBackupEngine.BackupError.message(
                tr("暂存里没有 atmosphere 文件夹，无法合并金手指。"))
        }
        let target = stagingAtmosphere.appendingPathComponent(
            "contents", isDirectory: true)
        try fm.createDirectory(at: target,
                               withIntermediateDirectories: true)
        try mergeMove(from: oldContents, into: target)
        // 旧 contents 移空后删掉空壳；删不掉不致命，
        // 删除阶段会整棵删旧 atmosphere。
        try? fm.removeItem(at: oldContents)
        return true
    }

    /// contents 移回旧 atmosphere（中断回滚）：先删暂存里
    /// 新包新增的金手指文件，再把 contents 移回原位。
    /// 幂等：暂存无 contents 视为已移回。
    static func moveContentsBack(volumeURL: URL,
                                 newContentsPaths: [String]) throws {
        let fm = FileManager.default
        let staging = stagingURL(volumeURL: volumeURL)
        guard let stagingAtmosphere = try child(of: staging,
                                                named: "atmosphere"),
              let stagedContents = try child(of: stagingAtmosphere,
                                             named: "contents") else {
            return
        }
        for relative in newContentsPaths {
            // relative 形如 atmosphere/contents/...
            let parts = relative.split(separator: "/").map(String.init)
            guard parts.count > 2 else { continue }
            let url = stagedContents.appendingPathComponent(
                parts.dropFirst(2).joined(separator: "/"))
            try? fm.removeItem(at: url)
        }
        let oldAtmosphere = try child(of: volumeURL,
                                      named: "atmosphere")
            ?? volumeURL.appendingPathComponent(
                stagingAtmosphere.lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: oldAtmosphere,
                               withIntermediateDirectories: true)
        let target = oldAtmosphere.appendingPathComponent(
            "contents", isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            try mergeMove(from: stagedContents, into: target,
                          sourceWins: true)
            try? fm.removeItem(at: stagedContents)
        } else {
            try fm.moveItem(at: stagedContents, to: target)
        }
    }

    /// 暂存移到根目录：逐顶层条目移动，目标已存在时
    /// 文件覆盖、文件夹递归合并。幂等可重入：已移走的
    /// 条目不在暂存里，重复执行只移剩下的。
    static func moveStagingToRoot(volumeURL: URL,
                                  onProgress: () -> Void = {}) throws {
        let fm = FileManager.default
        let staging = stagingURL(volumeURL: volumeURL)
        guard fm.fileExists(atPath: staging.path) else { return }
        for child in try fm.contentsOfDirectory(
            at: staging, includingPropertiesForKeys: nil)
        where child.lastPathComponent != markerName {
            let target = volumeURL.appendingPathComponent(
                child.lastPathComponent)
            try moveEntry(from: child, to: target)
            onProgress()
        }
    }

    /// 删除旧文件（阶段 4）：排除保留三文件夹、暂存、
    /// 系统条目。幂等：已删的不在清单里。单项失败记
    /// 警告跳过（与旧流程同口径），返回警告。
    static func deleteOldEntries(volumeURL: URL,
                                 deleteNames: [String],
                                 cancelFlag: TransferCancelFlag,
                                 onProgress: () -> Void = {})
        -> [String] {
        let fm = FileManager.default
        var warnings: [String] = []
        guard let children = try? fm.contentsOfDirectory(
            at: volumeURL, includingPropertiesForKeys: nil) else {
            return [tr("读不到 SD 卡根目录")]
        }
        for child in children {
            if cancelFlag.isCancelled { break }
            onProgress()
            let name = child.lastPathComponent
            if name == stagingName
                || !deleteNames.contains(where: {
                    $0.lowercased() == name.lowercased() })
                || SDCardKeepHint.folderNames.contains(name.lowercased())
                || SDCardUpgradePlan.isSystemEntry(name) {
                continue
            }
            do {
                try fm.removeItem(at: child)
            } catch {
                warnings.append(trf(
                    "删除「{0}」失败：{1}。已跳过，继续放入新文件，旧条目残留不影响升级。",
                    name, error.localizedDescription))
            }
        }
        return warnings
    }

    /// 重连检测：结合 Mac 断点、卡上标记与实际文件状态，
    /// 判断从第几步续做。判断不了返回 askUser，绝不瞎猜。
    static func detectResume(volumeURL: URL, volumeUUID: String?,
                             backupRoot: URL) -> ResumeDecision {
        let fm = FileManager.default
        let staging = stagingURL(volumeURL: volumeURL)
        let stagingExists = fm.fileExists(atPath: staging.path)
        let journal = loadJournal(backupRoot: backupRoot)
        let marker = stagingExists ? loadMarker(volumeURL: volumeURL) : nil
        if !stagingExists && journal == nil { return .none }
        guard stagingExists else {
            // 暂存不在：只有断点明确属于这张卡才提示，
            // 别的卡的旧断点不打扰当前卡。
            if let journal, let recordUUID = journal.volumeUUID,
               let volumeUUID, recordUUID == volumeUUID {
                return .askUser(reason: tr(
                    "检测到上次升级未完成，但卡上暂存文件不在。"))
            }
            return .none
        }
        guard let record = marker ?? journal else {
            return .askUser(reason: tr(
                "卡上有上次升级的暂存文件，但找不到升级记录。"))
        }
        if let recordUUID = record.volumeUUID,
           let volumeUUID, recordUUID != volumeUUID {
            return .askUser(reason: tr(
                "升级记录与当前 SD 卡对不上。"))
        }
        if let journal, let marker,
           journal.packPath != marker.packPath
            || journal.manifest != marker.manifest {
            return .askUser(reason: tr(
                "升级记录与卡上标记对不上。"))
        }
        // 暂存完整性决定能否跳过第 1 步。
        let bad = verifyStaging(volumeURL: volumeURL,
                                manifest: record.manifest)
        let stagingComplete = bad.isEmpty && !record.manifest.isEmpty
        let oldContentsExists = (try? child(of: volumeURL,
                                            named: "atmosphere"))
            .flatMap { try? child(of: $0, named: "contents") } != nil
        let rootHasNew = record.installNames.contains { name in
            fm.fileExists(atPath: volumeURL
                .appendingPathComponent(name).path)
                && !record.deleteNames.contains {
                    $0.lowercased() == name.lowercased()
                }
        }
        switch record.stage {
        case 1:
            // 第 1 步中断：旧系统完好。暂存完整可从第 2 步，
            // 不完整从第 1 步重拷（需整合包还在 Mac 上）。
            if stagingComplete { return .resume(stage: 2) }
            return fm.fileExists(atPath: record.packPath)
                ? .resume(stage: 1)
                : .askUser(reason: tr(
                    "暂存文件不完整，整合包也不在原位置。"))
        case 2:
            if !stagingComplete {
                return .askUser(reason: tr("暂存文件不完整。"))
            }
            return .resume(stage: oldContentsExists ? 2 : 3)
        case 3:
            if !stagingComplete {
                return .askUser(reason: tr("暂存文件不完整。"))
            }
            return .resume(stage: 3)
        case 4, 5, 6:
            // 已删旧或正在移动：暂存或根目录必有完整新包。
            if stagingComplete || rootHasNew {
                return .resume(stage: record.stage)
            }
            // 暂存已移空但标记还在：只剩清理。
            let stagingChildren = (try? fm.contentsOfDirectory(
                atPath: staging.path)) ?? []
            if stagingChildren.allSatisfy({ $0 == markerName }) {
                return .resume(stage: 6)
            }
            return .askUser(reason: tr("暂存文件不完整。"))
        default:
            return .askUser(reason: tr("升级记录损坏。"))
        }
    }

    /// 中断原因分类（只分类不编造根因）。
    enum Interruption: Equatable, Sendable {
        case connection, slow, writeError, filesystem, space
        var prompt: String {
            switch self {
            case .connection:
                return tr("连接已断开。不要拔卡，重新插上数据线后可接着升级。")
            case .slow:
                return tr("长时间无响应，升级已中断。不要拔卡，重新插上数据线后可接着升级；请检查 SD 卡和数据线。")
            case .writeError, .filesystem:
                return tr("写入出错。请检查 SD 卡和数据线，不要继续硬写。")
            case .space:
                return tr("空间不足，升级已中止。")
            }
        }
    }

    static func classify(errorText: String,
                         volumeExists: Bool) -> Interruption {
        if !volumeExists { return .connection }
        let text = errorText.lowercased()
        if text.contains("no space") || text.contains("空间不足")
            || text.contains("disk full") {
            return .space
        }
        if text.contains("无进展") || text.contains("无响应") {
            return .slow
        }
        if text.contains("input/output") || text.contains("i/o")
            || text.contains("文件系统") {
            return .filesystem
        }
        return .writeError
    }

    // MARK: - 内部

    static func child(of directory: URL, named name: String) throws -> URL? {
        guard FileManager.default.fileExists(
            atPath: directory.path) else { return nil }
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.lowercased() == name }
    }

    /// 递归合并移动：source 条目移入 target 目录，
    /// 同名文件 source 覆盖（sourceWins）或保留 target。
    private static func mergeMove(from source: URL, into target: URL,
                                  sourceWins: Bool = true) throws {
        let fm = FileManager.default
        for child in try fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.isDirectoryKey]) {
            let destination = target.appendingPathComponent(
                child.lastPathComponent)
            let childIsDir = (try? child.resourceValues(
                forKeys: [.isDirectoryKey]))?.isDirectory == true
            var destIsDir: ObjCBool = false
            let destExists = fm.fileExists(
                atPath: destination.path, isDirectory: &destIsDir)
            if childIsDir && destExists && destIsDir.boolValue {
                try mergeMove(from: child, into: destination,
                              sourceWins: sourceWins)
                try? fm.removeItem(at: child)
            } else if destExists {
                if sourceWins {
                    try fm.removeItem(at: destination)
                    try fm.moveItem(at: child, to: destination)
                } else {
                    try fm.removeItem(at: child)
                }
            } else {
                try fm.moveItem(at: child, to: destination)
            }
        }
    }

    private static func moveEntry(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        var sourceIsDir: ObjCBool = false
        var targetIsDir: ObjCBool = false
        _ = fm.fileExists(atPath: source.path, isDirectory: &sourceIsDir)
        let targetExists = fm.fileExists(
            atPath: target.path, isDirectory: &targetIsDir)
        if sourceIsDir.boolValue && targetExists && targetIsDir.boolValue {
            try mergeMove(from: source, into: target)
            try? fm.removeItem(at: source)
        } else {
            if targetExists { try fm.removeItem(at: target) }
            try fm.moveItem(at: source, to: target)
        }
    }
}
