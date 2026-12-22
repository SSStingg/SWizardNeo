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
                     cancelFlag: TransferCancelFlag,
                     onProgress: () -> Void = {}) -> ScanResult {
        var result = ScanResult()
        for url in deleteURLs {
            if cancelFlag.isCancelled { return result }
            scanItem(url, relativePath: url.lastPathComponent,
                     isTopLevel: true, mergeContents: mergeContents,
                     cancelFlag: cancelFlag, onProgress: onProgress,
                     into: &result)
        }
        return result
    }

    private static func scanItem(
        _ url: URL, relativePath: String, isTopLevel: Bool,
        mergeContents: Bool, cancelFlag: TransferCancelFlag,
        onProgress: () -> Void,
        into result: inout ScanResult) {
        if cancelFlag.isCancelled { return }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(
                atPath: url.path)
            onProgress()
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
                onProgress()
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
                         cancelFlag: cancelFlag, onProgress: onProgress,
                         into: &result)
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
        var readError: String? = nil
    }

    static func contentsSnapshot(volumeURL: URL) -> ContentsSnapshot {
        var snapshot = ContentsSnapshot()
        func walk(_ url: URL, _ relative: String) throws {
            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey])
            for child in children {
                let path = relative.isEmpty
                    ? child.lastPathComponent
                    : relative + "/" + child.lastPathComponent
                guard let isDirectory = try child.resourceValues(
                    forKeys: [.isDirectoryKey]).isDirectory else {
                    throw CocoaError(.fileReadUnknown)
                }
                if isDirectory {
                    snapshot.directories.insert(path)
                    try walk(child, path)
                } else {
                    snapshot.files.insert(path)
                }
            }
        }
        do {
            guard let atmosphere = try childURL(of: volumeURL, named: "atmosphere"),
                  let contents = try childURL(of: atmosphere, named: "contents")
            else { return snapshot }
            try walk(contents, "")
        } catch {
            snapshot.readError = error.localizedDescription
        }
        return snapshot
    }

    private static func childURL(of directory: URL,
                                 named name: String) throws -> URL? {
        let children = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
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
        onChunk: @Sendable (UInt64) -> Void,
        onHeartbeat: @Sendable () -> Void = {}) throws -> UpgradeBackupInfo {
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
            // 校验期同样查取消并报心跳：大目录校验慢时看门狗
            // 不误判卡死；校验中取消就按取消收尾删半成品备份，
            // 绝不让取消拖到删除阶段再走完整回滚（卡还没动）。
            if cancelFlag.isCancelled { throw CancellationError() }
            let verified = enumerateTree(cardRoot, onProgress: onHeartbeat)
            if cancelFlag.isCancelled { throw CancellationError() }
            guard verified.count == scan.fileCount,
                  verified.values.reduce(0, +) == scan.bytes else {
                throw BackupError.message(trf(
                    "备份校验不一致：{0}",
                    "\(verified.count)/\(scan.fileCount)"))
            }
            if cancelFlag.isCancelled { throw CancellationError() }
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
        let backupScan = try scanTree(cardRoot)
        var expected: [String: UInt64] = [:]
        for entry in backupScan where !entry.isDirectory {
            expected[entry.relativePath] = entry.size
        }
        guard expected.count == backup.fileCount,
              expected.values.reduce(0, +) == backup.bytes else {
            throw BackupError.message(trf("备份校验不一致：{0}",
                                          "\(expected.count)/\(backup.fileCount)"))
        }

        // 1. 删新条目：放入的 + 原删除清单的顶层条目，
        //    系统条目绝不碰；保留三文件夹卡上原有的绝不碰，
        //    但卡上原本没有、这次从整合包放入的（在
        //    installNames 里）回滚时必须删掉恢复原状；
        //    atmosphere 只删 contents/点开头以外。
        let targets = Set((installNames + deleteNames)
            .map { $0.lowercased() })
        let installedKeepNames = Set(installNames.map { $0.lowercased() })
            .intersection(SDCardKeepHint.folderNames)
        func isProtectedKeep(_ name: String) -> Bool {
            SDCardKeepHint.folderNames.contains(name.lowercased())
                && !installedKeepNames.contains(name.lowercased())
        }
        func cleanupChildren(_ url: URL,
                             keys: [URLResourceKey]? = nil) -> [URL] {
            do {
                return try FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: keys)
            } catch {
                problems.append(error.localizedDescription)
                return []
            }
        }
        for child in cleanupChildren(volumeURL) {
            let name = child.lastPathComponent
            guard targets.contains(name.lowercased()),
                  !isProtectedKeep(name),
                  !SDCardUpgradePlan.isSystemEntry(name) else { continue }
            if mergeContents, name.lowercased() == "atmosphere" {
                for sub in cleanupChildren(child)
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

        // 2. 删升级中新放入的金手指文件与新目录（旧金手指不动）。
        // 入口枚举失败绝不静默跳过：记入 problems 使回滚判定
        // 失败并警告，备份保留供手动恢复。快照里有金手指而
        // contents 已不在，同样算回滚不完整。
        if mergeContents {
            let contents: URL?
            do {
                if let atmosphere = try childURL(
                    of: volumeURL, named: "atmosphere") {
                    contents = try childURL(
                        of: atmosphere, named: "contents")
                } else {
                    contents = nil
                }
            } catch {
                problems.append(trf(
                    "atmosphere/contents 读不到：{0}",
                    error.localizedDescription))
                contents = nil
            }
            if contents == nil,
               !contentsSnapshot.files.isEmpty
                || !contentsSnapshot.directories.isEmpty {
                problems.append("atmosphere/contents")
            }
            if let contents {
            // 快照条目回滚后必须仍以原类型存在：目录变文件
            // （或文件变目录）说明原金手指已被替换/丢失，
            // 新条目保留未删并记入 problems，绝不静默报
            // 回滚成功。seen 记录实际见到的类型，供剪枝后
            // 核对快照条目是否缺失（只报最上层，防刷屏）。
            var seenDirectories: Set<String> = []
            var seenFiles: Set<String> = []
            var reportedMismatch: Set<String> = []
            func prune(_ url: URL, _ relative: String) {
                for child in cleanupChildren(url, keys: [.isDirectoryKey]) {
                    let path = relative.isEmpty
                        ? child.lastPathComponent
                        : relative + "/" + child.lastPathComponent
                    guard let isDirectory = try? child.resourceValues(
                        forKeys: [.isDirectoryKey]).isDirectory else {
                        problems.append(path)
                        continue
                    }
                    if isDirectory {
                        seenDirectories.insert(path)
                        if contentsSnapshot.files.contains(path) {
                            reportedMismatch.insert(path)
                            problems.append(trf(
                                "atmosphere/contents/{0} 原为金手指文件、现为文件夹，该文件夹已保留未删，原金手指可能已丢失",
                                path))
                            continue
                        }
                        prune(child, path)
                        if !contentsSnapshot.directories.contains(path) {
                            do {
                                if try FileManager.default.contentsOfDirectory(
                                    atPath: child.path).isEmpty {
                                    try FileManager.default.removeItem(at: child)
                                }
                            } catch {
                                problems.append(path)
                            }
                        }
                    } else {
                        seenFiles.insert(path)
                        if contentsSnapshot.directories.contains(path) {
                            reportedMismatch.insert(path)
                            problems.append(trf(
                                "atmosphere/contents/{0} 原为金手指文件夹、现为文件，该新文件已保留未删，原金手指可能已丢失",
                                path))
                        } else if !contentsSnapshot.files.contains(path) {
                            do {
                                try FileManager.default.removeItem(at: child)
                            } catch {
                                problems.append(path)
                            }
                        }
                    }
                }
            }
                prune(contents, "")
                // 快照里有、剪枝时没以原类型见到的条目：
                // 已不在或类型已变（类型已变的上面已报）。
                // 只报最上层缺失根，子条目不逐个刷屏。
                var missingRoots: [String] = []
                let missing = (
                    contentsSnapshot.directories
                        .subtracting(seenDirectories)
                        .union(contentsSnapshot.files
                            .subtracting(seenFiles)))
                    .subtracting(reportedMismatch)
                for path in missing.sorted(by: {
                    $0.split(separator: "/").count
                        < $1.split(separator: "/").count
                        || ($0.split(separator: "/").count
                            == $1.split(separator: "/").count
                            && $0 < $1)
                }) where !reportedMismatch.contains(where: {
                    path.hasPrefix($0 + "/")
                }) && !missingRoots.contains(where: {
                    path.hasPrefix($0 + "/")
                }) {
                    missingRoots.append(path)
                }
                for path in missingRoots.prefix(5) {
                    problems.append(trf(
                        "atmosphere/contents/{0} 原金手指已不在",
                        path))
                }
                if missingRoots.count > 5 {
                    problems.append(trf(
                        "atmosphere/contents 另有 {0} 处原金手指已不在",
                        missingRoots.count - 5))
                }
            }
        }

        // 3. 备份旧文件拷回（同名残留直接覆盖替换）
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
        var restored: [String: UInt64] = [:]
        let backupNames = Set(backupScan.map {
            $0.relativePath.split(separator: "/").first.map(String.init)
                ?? $0.relativePath
        })
        let originalNames = Set(backupNames.map { $0.lowercased() })
        for child in cleanupChildren(volumeURL) {
            let name = child.lastPathComponent
            let key = name.lowercased()
            guard targets.contains(key), !originalNames.contains(key),
                  !isProtectedKeep(name),
                  !SDCardUpgradePlan.isSystemEntry(name),
                  !(mergeContents && key == "atmosphere") else { continue }
            problems.append(name)
        }
        for name in backupNames {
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
    /// onProgress 每枚举一项回调一次，供大目录扫描/校验
    /// 心跳，看门狗据此区分「慢」与「卡死」。
    static func enumerateTree(
        _ root: URL, onProgress: () -> Void = {}) -> [String: UInt64] {
        var files: [String: UInt64] = [:]
        func walk(_ url: URL, _ relative: String) {
            onProgress()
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

    private static func scanTree(_ root: URL) throws -> [Entry] {
        var entries: [Entry] = []
        func walk(_ url: URL, _ relative: String) throws {
            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)
            for child in children.sorted(by: {
                $0.lastPathComponent < $1.lastPathComponent
            }) {
                let path = relative.isEmpty
                    ? child.lastPathComponent
                    : relative + "/" + child.lastPathComponent
                let attributes = try FileManager.default.attributesOfItem(
                    atPath: child.path)
                guard let type = attributes[.type] as? FileAttributeType else {
                    throw CocoaError(.fileReadUnknown)
                }
                if type == .typeDirectory {
                    entries.append(Entry(source: child, relativePath: path,
                                         isDirectory: true, size: 0))
                    try walk(child, path)
                } else if type == .typeRegular,
                          let size = attributes[.size] as? NSNumber {
                    entries.append(Entry(
                        source: child, relativePath: path,
                        isDirectory: false, size: size.uint64Value))
                } else {
                    throw CocoaError(.fileReadUnknown)
                }
            }
        }
        try walk(root, "")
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
