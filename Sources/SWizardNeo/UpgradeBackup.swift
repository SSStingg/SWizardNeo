import Foundation
import Localization

/// 一键升级自动备份信息：备份文件夹在 Mac 上，
/// 文件夹名 Backup-日期时间，弹出后弹窗里给链接打开。
struct UpgradeBackupInfo: Equatable, Sendable {
    var directory: URL
    var fileCount: Int
    var bytes: UInt64
    var folderName: String { directory.lastPathComponent }
}

/// 一键升级备份/回滚引擎（纯文件操作，后台线程跑）：
/// 升级前把将删除的旧文件全部备份到 Mac 并校验，
/// 校验通过才许删；升级任何一步失败自动回滚到
/// 升级前状态。保留不动的 switch/Nintendo/emuMMC
/// 不备份（升级根本不碰它们，备份了也只是占几十 GB），
/// atmosphere/contents 金手指不备份不删除，只记清单，
/// 回滚时删掉升级中新放入的金手指文件。
enum UpgradeBackupEngine {
    /// 备份根目录：~/Library/Application Support/SWizardNeo/Backups
    static func defaultBackupRoot() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SWizardNeo/Backups",
                                           isDirectory: true)
    }

    /// 备份文件夹名：Backup-20261221-213800，同名已存在加 -2/-3。
    static func backupDirectory(root: URL, date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "Backup-\(formatter.string(from: date))"
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent(
                "\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    struct Entry: Sendable {
        var source: URL
        /// 相对 SD 卡根的路径（备份里 card-root 下同路径）。
        var relativePath: String
        var isDirectory: Bool
        var size: UInt64
    }

    struct ScanResult: Sendable {
        var entries: [Entry] = []
        var errors: [String] = []
        var fileCount: Int { entries.filter { !$0.isDirectory }.count }
        var bytes: UInt64 {
            entries.filter { !$0.isDirectory }.reduce(0) { $0 + $1.size }
        }
    }

    /// 枚举将删除旧条目的全部文件（与删除阶段同口径）：
    /// atmosphere 合并金手指时不含 contents、不含点开头子项；
    /// 其余条目整棵含隐藏文件（删除时整棵删，备份必须整棵）。
    static func scan(deleteURLs: [URL], mergeContents: Bool,
                     cancelFlag: TransferCancelFlag) -> ScanResult {
        var result = ScanResult()
        for url in deleteURLs {
            if cancelFlag.isCancelled { return result }
            scanItem(url, relativePath: url.lastPathComponent,
                     isTopLevel: true, mergeContents: mergeContents,
                     cancelFlag: cancelFlag, into: &result)
        }
        return result
    }

    private static func scanItem(
        _ url: URL, relativePath: String, isTopLevel: Bool,
        mergeContents: Bool, cancelFlag: TransferCancelFlag,
        into result: inout ScanResult) {
        if cancelFlag.isCancelled { return }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(
                atPath: url.path)
        } catch {
            result.errors.append(trf("「{0}」不存在或读不到",
                                     url.lastPathComponent))
            return
        }
        var type = attributes[.type] as? FileAttributeType
        var size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        var resolved = url
        if type == .typeSymbolicLink {
            resolved = url.resolvingSymlinksInPath()
            guard let target = try? FileManager.default.attributesOfItem(
                atPath: resolved.path) else {
                result.errors.append(trf("「{0}」不存在或读不到",
                                         url.lastPathComponent))
                return
            }
            type = target[.type] as? FileAttributeType
            size = (target[.size] as? NSNumber)?.uint64Value ?? 0
        }
        if type == .typeDirectory {
            result.entries.append(Entry(
                source: url, relativePath: relativePath,
                isDirectory: true, size: 0))
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(
                    at: resolved, includingPropertiesForKeys: nil)
            } catch {
                result.errors.append(trf(
                    "文件夹「{0}」读不到：{1}", url.lastPathComponent,
                    error.localizedDescription))
                return
            }
            let isAtmosphere = isTopLevel
                && url.lastPathComponent.lowercased() == "atmosphere"
            for child in children.sorted(by: {
                $0.lastPathComponent < $1.lastPathComponent
            }) {
                if isAtmosphere && mergeContents
                    && (child.lastPathComponent.lowercased() == "contents"
                        || SDCardUpgradePlan.isSystemEntry(
                            child.lastPathComponent)) {
                    // contents 金手指保留不删不备份；
                    // atmosphere 内点开头条目删除阶段跳过，
                    // 备份同样跳过，回滚不碰。
                    continue
                }
                scanItem(child,
                         relativePath: relativePath + "/"
                             + child.lastPathComponent,
                         isTopLevel: false, mergeContents: mergeContents,
                         cancelFlag: cancelFlag, into: &result)
                if cancelFlag.isCancelled { return }
            }
        } else if type == .typeRegular {
            result.entries.append(Entry(
                source: url, relativePath: relativePath,
                isDirectory: false, size: size))
        } else {
            result.errors.append(trf("「{0}」是特殊文件，无法拷贝",
                                     url.lastPathComponent))
        }
    }

    /// atmosphere/contents 升级前清单（相对 contents 的路径）：
    /// 回滚时删掉不在清单里的新文件/新目录，金手指原样。
    struct ContentsSnapshot: Sendable {
        var files: Set<String> = []
        var directories: Set<String> = []
    }

    static func contentsSnapshot(volumeURL: URL) -> ContentsSnapshot {
        var snapshot = ContentsSnapshot()
        guard let atmosphere = childURL(of: volumeURL, named: "atmosphere"),
              let contents = childURL(of: atmosphere, named: "contents")
        else { return snapshot }
        func walk(_ url: URL, _ relative: String) {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey]))
                ?? []
            for child in children {
                let path = relative.isEmpty
                    ? child.lastPathComponent
                    : relative + "/" + child.lastPathComponent
                let isDirectory = (try? child.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
                if isDirectory {
                    snapshot.directories.insert(path)
                    walk(child, path)
                } else {
                    snapshot.files.insert(path)
                }
            }
        }
        walk(contents, "")
        return snapshot
    }

    private static func childURL(of directory: URL,
                                 named name: String) -> URL? {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return children.first {
            $0.lastPathComponent.lowercased() == name
        }
    }

    enum BackupError: Error {
        case message(String)
        var text: String {
            switch self { case .message(let text): return text }
        }
    }

    /// 执行备份：建 Backup-日期时间/card-root，逐文件拷贝，
    /// 写说明与清单，最后枚举校验文件数与总字节一致才算成功。
    /// 任一步失败抛错，调用方删掉半成品备份并中止升级
    /// （此时卡上还没删任何文件）。
    static func performBackup(
        scan: ScanResult, backupRoot: URL, volumeName: String,
        cancelFlag: TransferCancelFlag,
        onChunk: @Sendable (UInt64) -> Void) throws -> UpgradeBackupInfo {
        let directory = backupDirectory(root: backupRoot)
        let cardRoot = directory.appendingPathComponent(
            "card-root", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: cardRoot, withIntermediateDirectories: true)
        } catch {
            throw BackupError.message(error.localizedDescription)
        }
        do {
            for entry in scan.entries {
                if cancelFlag.isCancelled { throw CancellationError() }
                let destination = cardRoot.appendingPathComponent(
                    entry.relativePath)
                if entry.isDirectory {
                    try FileManager.default.createDirectory(
                        at: destination, withIntermediateDirectories: true)
                } else {
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try copyFile(entry.source, to: destination,
                                 cancelFlag: cancelFlag, onChunk: onChunk)
                }
            }
            // 校验：备份树文件数/总字节必须与扫描一致
            let verified = enumerateTree(cardRoot)
            guard verified.count == scan.fileCount,
                  verified.values.reduce(0, +) == scan.bytes else {
                throw BackupError.message(trf(
                    "备份校验不一致：{0}",
                    "\(verified.count)/\(scan.fileCount)"))
            }
            let note = """
            SWizardNeo 一键升级自动备份
            备份时间：\(directory.lastPathComponent)
            SD 卡：\(volumeName)
            文件：\(scan.fileCount) 个，共 \(scan.bytes) 字节

            card-root 文件夹里是升级前 SD 卡根目录将被删除/替换的旧文件
            （switch/Nintendo/emuMMC 保留不动，未备份；
            atmosphere/contents 金手指保留不动，未备份）。
            升级失败程序会自动回滚；手动恢复时把 card-root 里的
            文件拷回 SD 卡根目录覆盖即可。
            确认 Switch 开机正常后，这个备份文件夹可以自行删除。
            """
            try? note.write(
                to: directory.appendingPathComponent("备份说明.txt"),
                atomically: true, encoding: .utf8)
            let manifest: [String: Any] = [
                "created": ISO8601DateFormatter().string(from: Date()),
                "volume": volumeName,
                "fileCount": scan.fileCount,
                "bytes": scan.bytes,
                "entries": scan.entries.filter { !$0.isDirectory }
                    .map(\.relativePath),
            ]
            if let data = try? JSONSerialization.data(
                withJSONObject: manifest, options: [.prettyPrinted]) {
                try? data.write(to: directory.appendingPathComponent(
                    "manifest.json"))
            }
        } catch {
            // 半成品备份不留：留着会误以为备份完整。
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return UpgradeBackupInfo(directory: directory,
                                 fileCount: scan.fileCount,
                                 bytes: scan.bytes)
    }

    /// 自动回滚：删掉升级放入的新条目、删掉新放入的金手指，
    /// 把备份旧文件拷回卡根，最后枚举校验与备份一致。
    /// 回滚不可取消（cancelFlag 传永不取消的标志）。
    static func performRollback(
        backup: UpgradeBackupInfo, volumeURL: URL,
        installNames: [String], deleteNames: [String],
        mergeContents: Bool, contentsSnapshot: ContentsSnapshot,
        onChunk: @Sendable (UInt64) -> Void) throws {
        let cardRoot = backup.directory.appendingPathComponent(
            "card-root", isDirectory: true)
        let neverCancel = TransferCancelFlag()
        var problems: [String] = []

        // 1. 删新条目：放入的 + 原删除清单的顶层条目，
        //    保留三文件夹与系统条目绝不碰；
        //    atmosphere 只删 contents/点开头以外。
        let targets = Set((installNames + deleteNames)
            .map { $0.lowercased() })
        let rootChildren = (try? FileManager.default.contentsOfDirectory(
            at: volumeURL, includingPropertiesForKeys: nil)) ?? []
        for child in rootChildren {
            let name = child.lastPathComponent
            guard targets.contains(name.lowercased()),
                  !SDCardKeepHint.folderNames.contains(name.lowercased()),
                  !SDCardUpgradePlan.isSystemEntry(name) else { continue }
            if mergeContents, name.lowercased() == "atmosphere" {
                let children = (try? FileManager.default
                    .contentsOfDirectory(at: child,
                                         includingPropertiesForKeys: nil))
                    ?? []
                for sub in children
                where sub.lastPathComponent.lowercased() != "contents"
                    && !SDCardUpgradePlan.isSystemEntry(
                        sub.lastPathComponent) {
                    do {
                        try FileManager.default.removeItem(at: sub)
                    } catch {
                        problems.append(sub.lastPathComponent)
                    }
                }
            } else {
                do {
                    try FileManager.default.removeItem(at: child)
                } catch {
                    problems.append(name)
                }
            }
        }

        // 2. 删升级中新放入的金手指文件与新目录（旧金手指不动）
        if mergeContents,
           let atmosphere = childURL(of: volumeURL, named: "atmosphere"),
           let contents = childURL(of: atmosphere, named: "contents") {
            func prune(_ url: URL, _ relative: String) {
                let children = (try? FileManager.default
                    .contentsOfDirectory(
                        at: url, includingPropertiesForKeys: [.isDirectoryKey]))
                    ?? []
                for child in children {
                    let path = relative.isEmpty
                        ? child.lastPathComponent
                        : relative + "/" + child.lastPathComponent
                    let isDirectory = (try? child.resourceValues(
                        forKeys: [.isDirectoryKey]))?.isDirectory == true
                    if isDirectory {
                        prune(child, path)
                        if !contentsSnapshot.directories.contains(path),
                           ((try? FileManager.default.contentsOfDirectory(
                               atPath: child.path)) ?? []).isEmpty {
                            try? FileManager.default.removeItem(at: child)
                        }
                    } else if !contentsSnapshot.files.contains(path) {
                        do {
                            try FileManager.default.removeItem(at: child)
                        } catch {
                            problems.append(path)
                        }
                    }
                }
            }
            prune(contents, "")
        }

        // 3. 备份旧文件拷回（同名残留直接覆盖替换）
        let backupScan = scanTree(cardRoot)
        for entry in backupScan {
            let destination = volumeURL.appendingPathComponent(
                entry.relativePath)
            if entry.isDirectory {
                try FileManager.default.createDirectory(
                    at: destination, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try copyFile(entry.source, to: destination,
                             cancelFlag: neverCancel, onChunk: onChunk)
            }
        }

        // 4. 校验：卡上恢复范围与备份逐文件一致
        //    （路径+大小），多一个少一个都算回滚不完整。
        let expected = enumerateTree(cardRoot)
        var restored: [String: UInt64] = [:]
        for name in Set(backupScan.map {
            $0.relativePath.split(separator: "/").first.map(String.init)
                ?? $0.relativePath
        }) {
            let url = volumeURL.appendingPathComponent(name)
            if name.lowercased() == "atmosphere", mergeContents {
                // atmosphere 只比 contents 以外
                for (path, size) in enumerateTree(url)
                where !path.lowercased().hasPrefix("contents/")
                    && !path.hasPrefix(".") {
                    restored[name + "/" + path] = size
                }
            } else {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(
                    atPath: url.path, isDirectory: &isDirectory),
                   !isDirectory.boolValue {
                    let size = (try? FileManager.default.attributesOfItem(
                        atPath: url.path))?[.size] as? NSNumber
                    restored[name] = size?.uint64Value ?? 0
                } else {
                    for (path, size) in enumerateTree(url) {
                        restored[name + "/" + path] = size
                    }
                }
            }
        }
        // 备份里 atmosphere 的点开头子项本就没备份，
        // 恢复范围同口径排除，避免误报不一致。
        let expectedFiltered = expected.filter { path, _ in
            let parts = path.split(separator: "/").map(String.init)
            guard mergeContents,
                  parts.first?.lowercased() == "atmosphere",
                  parts.count > 1 else { return true }
            return !parts[1].hasPrefix(".")
        }
        guard restored == expectedFiltered, problems.isEmpty else {
            var detail = problems.joined(separator: "、")
            if restored != expectedFiltered {
                let missing = Set(expectedFiltered.keys)
                    .subtracting(restored.keys).sorted()
                let extra = Set(restored.keys)
                    .subtracting(expectedFiltered.keys).sorted()
                detail += " missing:\(missing.prefix(5).joined(separator: ","))"
                detail += " extra:\(extra.prefix(5).joined(separator: ","))"
            }
            throw BackupError.message(trf("回滚校验不一致：{0}", detail))
        }
    }

    /// 枚举一棵树全部文件：相对路径 -> 大小。
    static func enumerateTree(_ root: URL) -> [String: UInt64] {
        var files: [String: UInt64] = [:]
        func walk(_ url: URL, _ relative: String) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory) else { return }
            if !isDirectory.boolValue {
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: url.path))?[.size] as? NSNumber
                files[relative] = size?.uint64Value ?? 0
                return
            }
            let children = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)) ?? []
            for child in children {
                walk(child, relative.isEmpty
                    ? child.lastPathComponent
                    : relative + "/" + child.lastPathComponent)
            }
        }
        // 根是文件时相对路径用文件名，调用方口径一致
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path,
                                          isDirectory: &isDirectory),
           !isDirectory.boolValue {
            let size = (try? FileManager.default.attributesOfItem(
                atPath: root.path))?[.size] as? NSNumber
            return [root.lastPathComponent: size?.uint64Value ?? 0]
        }
        walk(root, "")
        return files
    }

    private static func scanTree(_ root: URL) -> [Entry] {
        var entries: [Entry] = []
        func walk(_ url: URL, _ relative: String) {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey]))
                ?? []
            for child in children.sorted(by: {
                $0.lastPathComponent < $1.lastPathComponent
            }) {
                let path = relative.isEmpty
                    ? child.lastPathComponent
                    : relative + "/" + child.lastPathComponent
                let isDirectory = (try? child.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
                if isDirectory {
                    entries.append(Entry(source: child, relativePath: path,
                                         isDirectory: true, size: 0))
                    walk(child, path)
                } else {
                    let size = (try? FileManager.default.attributesOfItem(
                        atPath: child.path))?[.size] as? NSNumber
                    entries.append(Entry(
                        source: child, relativePath: path,
                        isDirectory: false, size: size?.uint64Value ?? 0))
                }
            }
        }
        walk(root, "")
        return entries
    }

    /// 分块拷贝 + 落盘同步，目标已存在先写临时名再原子替换，
    /// 取消/失败不留半成品、不先删旧文件。
    private static func copyFile(
        _ source: URL, to destination: URL,
        cancelFlag: TransferCancelFlag,
        onChunk: @Sendable (UInt64) -> Void) throws {
        let directory = destination.deletingLastPathComponent()
        var temporary = directory.appendingPathComponent(
            ".swz-partial-\(UUID().uuidString)")
        while FileManager.default.fileExists(atPath: temporary.path) {
            temporary = directory.appendingPathComponent(
                ".swz-partial-\(UUID().uuidString)")
        }
        do {
            let reader = try FileHandle(forReadingFrom: source)
            defer { try? reader.close() }
            guard FileManager.default.createFile(
                atPath: temporary.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let writer = try FileHandle(forWritingTo: temporary)
            do {
                while true {
                    if cancelFlag.isCancelled {
                        throw CancellationError()
                    }
                    let data = try reader.read(upToCount: 262_144) ?? Data()
                    if data.isEmpty { break }
                    try writer.write(contentsOf: data)
                    onChunk(UInt64(data.count))
                }
                if let modified = (try? FileManager.default
                    .attributesOfItem(atPath: source.path))?[
                        .modificationDate] {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: modified],
                        ofItemAtPath: temporary.path)
                }
                try writer.synchronize()
                try writer.close()
            } catch {
                try? writer.close()
                throw error
            }
            if cancelFlag.isCancelled { throw CancellationError() }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(
                    destination, withItemAt: temporary,
                    backupItemName: nil, options: [.usingNewMetadataOnly])
            } else {
                try FileManager.default.moveItem(
                    at: temporary, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

/// 备份/回滚后台结果盒：worker 写，主线程轮询读。
enum UpgradeBackupOutcome: Sendable {
    case success(UpgradeBackupInfo)
    case rolledBack
    case cancelled
    case failure(String)
}

final class UpgradeBackupOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: UpgradeBackupOutcome?
    func set(_ outcome: UpgradeBackupOutcome) {
        lock.lock(); self.outcome = outcome; lock.unlock()
    }
    var value: UpgradeBackupOutcome? {
        lock.lock(); defer { lock.unlock() }
        return outcome
    }
}
