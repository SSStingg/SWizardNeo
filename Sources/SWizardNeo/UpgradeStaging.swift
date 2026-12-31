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

    /// 双写结果（结构化）：Mac 断点与卡上标记各自成败，
    /// 调用方按阶段分级门控——删旧前任一失败中止，
    /// 删旧后（stage 5/6）只警告不中止。标记只在暂存
    /// 已建时才算应写（markerExpected），暂存未建时
    /// 不写标记不算失败，建好后调用方再存一次。
    struct JournalSaveResult: Equatable, Sendable {
        var macSaved = false
        var markerSaved = false
        var markerExpected = false
        var macError: String?
        var markerError: String?
        var isComplete: Bool {
            macSaved && (!markerExpected || markerSaved)
        }
        var failureDescription: String? {
            guard !isComplete else { return nil }
            var parts: [String] = []
            if !macSaved {
                parts.append(trf("Mac 升级记录保存失败：{0}",
                                 macError ?? tr("未知错误")))
            }
            if markerExpected, !markerSaved {
                parts.append(trf("卡上升级标记保存失败：{0}",
                                 markerError ?? tr("未知错误")))
            }
            return parts.joined(separator: "；")
        }
    }

    @discardableResult
    static func saveJournal(_ journal: Journal, backupRoot: URL,
                            volumeURL: URL?) -> JournalSaveResult {
        var result = JournalSaveResult()
        var copy = journal
        copy.updatedAt = ISO8601DateFormatter().string(from: Date())
        let staging = volumeURL.map { stagingURL(volumeURL: $0) }
        result.markerExpected = staging.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false
        let data: Data
        do {
            data = try JSONEncoder().encode(copy)
        } catch {
            result.macError = error.localizedDescription
            if result.markerExpected {
                result.markerError = error.localizedDescription
            }
            return result
        }
        let macURL = journalURL(backupRoot: backupRoot)
        do {
            try FileManager.default.createDirectory(
                at: macURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: macURL, options: [.atomic])
            result.macSaved = true
        } catch {
            result.macError = error.localizedDescription
        }
        if result.markerExpected, let staging {
            do {
                try data.write(
                    to: staging.appendingPathComponent(markerName),
                    options: [.atomic])
                result.markerSaved = true
            } catch {
                result.markerError = error.localizedDescription
            }
        }
        return result
    }

    // MARK: - 卷身份校验

    /// journal 与当前卷的身份关系：双方都有 UUID 才比得出
    /// 对错；任一缺 UUID 为 unverifiable（无 UUID 卷兼容，
    /// 靠卡上标记证明，见 validateResumeIdentity）。
    enum JournalVolumeMatch: Equatable, Sendable {
        case match, mismatch, unverifiable
    }

    static func journalVolumeMatch(journal: Journal,
                                   volumeUUID: String?)
        -> JournalVolumeMatch {
        guard let recordUUID = journal.volumeUUID,
              let volumeUUID else { return .unverifiable }
        return recordUUID == volumeUUID ? .match : .mismatch
    }

    /// 两次观测是否为同一张卡：都有 UUID 比 UUID（重挂
    /// 新路径算同一张），否则退回比路径。
    static func sameVolumeIdentity(oldURL: URL, oldUUID: String?,
                                   newURL: URL, newUUID: String?)
        -> Bool {
        if let oldUUID, let newUUID { return oldUUID == newUUID }
        return oldURL.standardizedFileURL.path
            == newURL.standardizedFileURL.path
    }

    /// 续做/回滚执行前身份校验：UUID 明确对不上直接拒；
    /// UUID 证明不了时（无 UUID 卷/旧记录无 UUID）靠卡上
    /// 暂存标记与 journal 对照证明（整合包路径+清单一致，
    /// 标记 UUID 与 journal 不冲突）。暂存不在又证明不了
    /// 身份时，继续升级（会删文件）与已删旧回滚（会把
    /// 备份写回卡）一律拒；删旧前回滚暂存不在只清 Mac
    /// 记录、不动卡，放行。返回 nil 放行，否则拒绝原因。
    static func validateResumeIdentity(journal: Journal,
                                       volumeURL: URL,
                                       volumeUUID: String?,
                                       forRollback: Bool) -> String? {
        if journalVolumeMatch(journal: journal,
                              volumeUUID: volumeUUID) == .mismatch {
            return tr("升级记录属于另一张 SD 卡，已取消，未动当前卡上任何文件。")
        }
        let staging = stagingURL(volumeURL: volumeURL)
        let stagingExists = FileManager.default.fileExists(
            atPath: staging.path)
        if stagingExists, let marker = loadMarker(volumeURL: volumeURL) {
            let markerUUIDConflict = marker.volumeUUID != nil
                && journal.volumeUUID != nil
                && marker.volumeUUID != journal.volumeUUID
            if marker.packPath != journal.packPath
                || marker.manifest != journal.manifest
                || markerUUIDConflict {
                return tr("卡上暂存标记与升级记录对不上，已取消，未动当前卡上任何文件。")
            }
            return nil
        }
        if journalVolumeMatch(journal: journal,
                              volumeUUID: volumeUUID) == .match {
            return nil
        }
        if !stagingExists, forRollback, journal.stage < 4 {
            return nil
        }
        return tr("无法确认当前 SD 卡就是上次升级那张卡，已取消，未动当前卡上任何文件。")
    }

    // MARK: - 备份记录分档

    /// journal.backupDirectory 缺失时的分档：合法空备份
    /// （无旧条目可删、本就没什么可备份）不误伤；旧文件
    /// 尚存可重新备份/安全中止并如实说未删；旧已删或
    /// 已部分删除则绝不能清暂存，保留引导继续完成升级。
    enum BackupRecordState: Equatable, Sendable {
        case recorded
        case legitEmpty
        case oldIntact
        case oldGoneOrPartial
    }

    static func backupRecordState(journal: Journal,
                                  volumeURL: URL) -> BackupRecordState {
        if journal.backupDirectory != nil { return .recorded }
        let effectiveDeleteNames = journal.deleteNames.filter { name in
            !SDCardKeepHint.folderNames.contains(name.lowercased())
                && !SDCardUpgradePlan.isSystemEntry(name)
                && name != stagingName
        }
        if effectiveDeleteNames.isEmpty, journal.backupFileCount == 0 {
            return .legitEmpty
        }
        // stage 5/6 删除阶段已过，根目录同名条目是新包的，
        // 存在也不能证明旧文件尚存。
        guard journal.stage < 5 else { return .oldGoneOrPartial }
        let fm = FileManager.default
        guard let rootEntries = try? fm.contentsOfDirectory(atPath: volumeURL.path) else {
            return .oldGoneOrPartial
        }
        let byLower = Dictionary(rootEntries.map { ($0.lowercased(), $0) },
                                 uniquingKeysWith: { first, _ in first })
        let allPresentAndNonEmpty = effectiveDeleteNames.allSatisfy { name in
            guard let actual = byLower[name.lowercased()] else { return false }
            let url = volumeURL.appendingPathComponent(actual)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
            if isDir.boolValue {
                guard let children = try? fm.contentsOfDirectory(atPath: url.path) else {
                    return false
                }
                return !children.isEmpty
            }
            return true
        }
        return allPresentAndNonEmpty ? .oldIntact : .oldGoneOrPartial
    }

    // MARK: - 删旧前中止清理

    enum AbortCleanupResult: Equatable, Sendable {
        case cleaned
        /// contents 移回失败：暂存与 journal 均保留，
        /// 金手指唯一副本还在暂存里，绝不能删。
        case moveBackFailed(String)
        /// 暂存删除失败：journal 保留，重连可再处理。
        case stagingRemovalFailed(String)
    }

    /// 删旧前中止清理：contents 移回成功才删暂存、清
    /// journal；任一步失败保留暂存与 journal 并如实
    /// 返回，调用方重弹续做/回滚。moveBack 可注入
    /// 做失败合成测试，nil 用真实移回。
    static func abortCleanup(
        volumeURL: URL, backupRoot: URL,
        newContentsPaths: [String],
        moveBack: (() throws -> Void)? = nil) -> AbortCleanupResult {
        do {
            if let moveBack {
                try moveBack()
            } else {
                try moveContentsBack(
                    volumeURL: volumeURL,
                    newContentsPaths: newContentsPaths)
            }
        } catch let error as UpgradeBackupEngine.BackupError {
            return .moveBackFailed(error.text)
        } catch {
            return .moveBackFailed(error.localizedDescription)
        }
        do {
            try FileManager.default.removeItem(
                at: stagingURL(volumeURL: volumeURL))
        } catch {
            // 暂存本就不存在不算失败（第 1 步建暂存前中止）。
            if FileManager.default.fileExists(
                atPath: stagingURL(volumeURL: volumeURL).path) {
                return .stagingRemovalFailed(
                    error.localizedDescription)
            }
        }
        syncVolume(volumeURL)
        clearJournal(backupRoot: backupRoot)
        return .cleaned
    }

    /// 有界等后台 worker 真退出：超时返回 false，调用方
    /// 保留暂存与 journal，绝不与仍在写的 worker 并发
    /// 删暂存/回滚。
    static func waitForWorkers(counter: InFlightCounter,
                               baseline: Int,
                               timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(max(timeout, 0))
        while counter.current > baseline {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// 自家临时名（拷贝半成品 .swz-partial-<UUID> 与原子替换备份 .swz-backup-<UUID>-<编码原名>）：
    /// 迁入根目录/合并时一律过滤不迁入，留暂存里随清理或 sweepResidues 处理。
    static func isPartialEntryName(_ name: String) -> Bool {
        if name.hasPrefix(".swz-partial-"),
           UUID(uuidString: String(name.dropFirst(".swz-partial-".count))) != nil {
            return true
        }
        return HekateUSBState.parseBackupResidueName(name).isResidue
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
        // 一律递归合并移回（不整棵 moveItem）：合并过程
        // 过滤 .swz-partial-* 半成品不迁入，半成品留暂存
        // 随暂存清理删除。
        try fm.createDirectory(at: target,
                               withIntermediateDirectories: true)
        try mergeMove(from: stagedContents, into: target,
                      sourceWins: true)
        try? fm.removeItem(at: stagedContents)
    }

    /// 暂存移到根目录：逐顶层条目移动，目标已存在时
    /// 文件覆盖、文件夹递归合并。幂等可重入：已移走的
    /// 条目不在暂存里，重复执行只移剩下的。
    static func moveStagingToRoot(volumeURL: URL,
                                  cancelFlag: TransferCancelFlag? = nil,
                                  onProgress: () -> Void = {}) throws {
        let fm = FileManager.default
        let staging = stagingURL(volumeURL: volumeURL)
        guard fm.fileExists(atPath: staging.path) else { return }
        for child in try fm.contentsOfDirectory(
            at: staging, includingPropertiesForKeys: nil)
        where child.lastPathComponent != markerName
            && !isPartialEntryName(child.lastPathComponent) {
            if cancelFlag?.isCancelled == true {
                throw CancellationError()
            }
            let target = volumeURL.appendingPathComponent(
                child.lastPathComponent)
            try moveEntry(from: child, to: target,
                          cancelFlag: cancelFlag, onProgress: onProgress)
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
            // 备份记录缺失分档：旧尚存退回第 3 步重新
            // 备份再删；旧已删无法回滚，弹窗明说并引导
            // 继续完成（暂存与记录保留）；合法空备份与
            // 有记录的照常续做。
            switch backupRecordState(journal: record,
                                     volumeURL: volumeURL) {
            case .oldIntact:
                return stagingComplete
                    ? .resume(stage: 3)
                    : .askUser(reason: tr("暂存文件不完整。"))
            case .oldGoneOrPartial:
                return .askUser(reason: tr(
                    "自动备份记录缺失，旧文件已删除，无法回滚到升级前。暂存与升级记录已保留，请选择继续升级完成放入新文件。"))
            case .recorded, .legitEmpty:
                break
            }
            // 已删旧或正在移动：暂存或根目录必有完整新包。
            if stagingComplete || rootHasNew {
                return .resume(stage: record.stage)
            }
            // 暂存已移空但标记还在：只剩清理。读取失败绝不能按空目录误判完成。
            let stagingChildren: [String]
            do {
                stagingChildren = try fm.contentsOfDirectory(atPath: staging.path)
            } catch {
                return .askUser(reason: trf("读取暂存目录失败：{0}", error.localizedDescription))
            }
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
    static func mergeMove(from source: URL, into target: URL,
                          sourceWins: Bool = true,
                          cancelFlag: TransferCancelFlag? = nil,
                          onProgress: () -> Void = {}) throws {
        let fm = FileManager.default
        for child in try fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.isDirectoryKey])
        where !isPartialEntryName(child.lastPathComponent) {
            if cancelFlag?.isCancelled == true {
                throw CancellationError()
            }
            let destination = target.appendingPathComponent(
                child.lastPathComponent)
            let childIsDir = try child.resourceValues(
                forKeys: [.isDirectoryKey]).isDirectory == true
            var destIsDir: ObjCBool = false
            let destExists = fm.fileExists(
                atPath: destination.path, isDirectory: &destIsDir)
            if childIsDir && destExists && destIsDir.boolValue {
                try mergeMove(from: child, into: destination,
                              sourceWins: sourceWins,
                              cancelFlag: cancelFlag,
                              onProgress: onProgress)
                try? fm.removeItem(at: child)
            } else if destExists {
                if sourceWins {
                    let backupName = HekateUSBState.backupResidueName(
                        forDestinationName: destination.lastPathComponent)
                    if HekateUSBState.parseBackupResidueName(backupName).originalName == nil {
                        NSLog("[SWizardNeo] H-12 long filename fallback backup %@ for %@",
                              backupName, destination.path)
                    }
                    let backup = destination.deletingLastPathComponent()
                        .appendingPathComponent(backupName)
                    try fm.moveItem(at: destination, to: backup)
                    do {
                        try fm.moveItem(at: child, to: destination)
                    } catch {
                        do {
                            try fm.moveItem(at: backup, to: destination)
                        } catch let restoreError {
                            NSLog("[SWizardNeo] H-12 rollback failed for %@ -> %@: %@",
                                  backup.path, destination.path, restoreError.localizedDescription)
                        }
                        throw error
                    }
                    do {
                        try fm.removeItem(at: backup)
                    } catch {
                        NSLog("[SWizardNeo] H-12 backup cleanup failed for %@: %@",
                              backup.path, error.localizedDescription)
                    }
                } else {
                    try fm.removeItem(at: child)
                }
            } else {
                try fm.moveItem(at: child, to: destination)
            }
            onProgress()
        }
    }

    static func moveEntry(from source: URL, to target: URL,
                          cancelFlag: TransferCancelFlag? = nil,
                          onProgress: () -> Void = {}) throws {
        let fm = FileManager.default
        var sourceIsDir: ObjCBool = false
        var targetIsDir: ObjCBool = false
        _ = fm.fileExists(atPath: source.path, isDirectory: &sourceIsDir)
        let targetExists = fm.fileExists(
            atPath: target.path, isDirectory: &targetIsDir)
        if sourceIsDir.boolValue && targetExists && targetIsDir.boolValue {
            try mergeMove(from: source, into: target,
                          cancelFlag: cancelFlag, onProgress: onProgress)
            try? fm.removeItem(at: source)
        } else if targetExists {
            let backupName = HekateUSBState.backupResidueName(
                forDestinationName: target.lastPathComponent)
            if HekateUSBState.parseBackupResidueName(backupName).originalName == nil {
                NSLog("[SWizardNeo] H-12 long filename fallback backup %@ for %@",
                      backupName, target.path)
            }
            let backup = target.deletingLastPathComponent()
                .appendingPathComponent(backupName)
            try fm.moveItem(at: target, to: backup)
            do {
                try fm.moveItem(at: source, to: target)
            } catch {
                do {
                    try fm.moveItem(at: backup, to: target)
                } catch let restoreError {
                    NSLog("[SWizardNeo] H-12 rollback failed for %@ -> %@: %@",
                          backup.path, target.path, restoreError.localizedDescription)
                }
                throw error
            }
            do {
                try fm.removeItem(at: backup)
            } catch {
                NSLog("[SWizardNeo] H-12 backup cleanup failed for %@: %@",
                      backup.path, error.localizedDescription)
            }
        } else {
            try fm.moveItem(at: source, to: target)
        }
    }
}

/// 旧记录兼容：格式不变（编码仍是同一组字段），解码
/// 缺字段用默认值，旧版本写的 journal/标记缺后来加的
/// 字段也能读，不因缺字段整条记录作废。
extension UpgradeStagingEngine.Journal {
    private enum CodingKeys: String, CodingKey {
        case stage, packPath, packName, volumeName, volumeUUID
        case installNames, deleteNames, keepNames, mergeContents
        case contentsMerged, manifest, directories
        case newContentsPaths, skippedContentsCount
        case backupDirectory, backupFileCount, backupBytes
        case contentsFiles, contentsDirectories, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stage = try container.decodeIfPresent(
            Int.self, forKey: .stage) ?? 1
        packPath = try container.decodeIfPresent(
            String.self, forKey: .packPath) ?? ""
        packName = try container.decodeIfPresent(
            String.self, forKey: .packName) ?? ""
        volumeName = try container.decodeIfPresent(
            String.self, forKey: .volumeName) ?? ""
        volumeUUID = try container.decodeIfPresent(
            String.self, forKey: .volumeUUID)
        installNames = try container.decodeIfPresent(
            [String].self, forKey: .installNames) ?? []
        deleteNames = try container.decodeIfPresent(
            [String].self, forKey: .deleteNames) ?? []
        keepNames = try container.decodeIfPresent(
            [String].self, forKey: .keepNames) ?? []
        mergeContents = try container.decodeIfPresent(
            Bool.self, forKey: .mergeContents) ?? false
        contentsMerged = try container.decodeIfPresent(
            Bool.self, forKey: .contentsMerged) ?? false
        manifest = try container.decodeIfPresent(
            [UpgradeStagingEngine.ManifestEntry].self,
            forKey: .manifest) ?? []
        directories = try container.decodeIfPresent(
            [String].self, forKey: .directories) ?? []
        newContentsPaths = try container.decodeIfPresent(
            [String].self, forKey: .newContentsPaths) ?? []
        skippedContentsCount = try container.decodeIfPresent(
            Int.self, forKey: .skippedContentsCount) ?? 0
        backupDirectory = try container.decodeIfPresent(
            String.self, forKey: .backupDirectory)
        backupFileCount = try container.decodeIfPresent(
            Int.self, forKey: .backupFileCount) ?? 0
        backupBytes = try container.decodeIfPresent(
            UInt64.self, forKey: .backupBytes) ?? 0
        contentsFiles = try container.decodeIfPresent(
            [String].self, forKey: .contentsFiles) ?? []
        contentsDirectories = try container.decodeIfPresent(
            [String].self, forKey: .contentsDirectories) ?? []
        updatedAt = try container.decodeIfPresent(
            String.self, forKey: .updatedAt) ?? ""
    }
}
