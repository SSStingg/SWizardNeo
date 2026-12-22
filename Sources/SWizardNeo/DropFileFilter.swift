import Foundation
import Installer
import Localization

/// 拖放智能识别：安装入口（DBIbackend / FTP / MTP 5·6 号）只收
/// 游戏包；拖文件夹时递归找出里面的游戏包，其余文件丢弃并
/// 按类型告诉用户该放哪（金手指/汉化补丁/自制程序/压缩包）。
/// SD 卡等普通目录不走这里，什么文件都能传。
enum DropFileFilter {
    static let supportedExtensions: Set<String> = ["nsp", "nsz", "xci", "xcz"]

    enum Kind: Equatable, Hashable {
        case gamePackage
        case cheat
        case modPatch
        case homebrew
        case archive
        case other
    }

    struct Rejected: Equatable {
        let name: String
        let kind: Kind
        /// 这条代表的真实文件数：无包文件夹折叠成一条时
        /// 是文件夹里的文件总数，忽略计数按它对账，
        /// 不能拿折叠后的条数冒充。
        var fileCount = 1
    }

    struct EmptyFolder: Equatable {
        let name: String
        /// 文件夹里的真实文件数（折叠前逐个数的）。
        let fileCount: Int
    }

    struct InstallDropResult: Equatable {
        var accepted: [URL] = []
        var rejected: [Rejected] = []
        /// 拖入的文件夹里一个游戏包都没有的文件夹。
        var emptyFolders: [EmptyFolder] = []
        /// 扫描条目数超上限被截断（防拖整个硬盘卡死界面）。
        var truncated = false
    }

    static let maxScannedFiles = 10_000

    static func isGamePackage(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// 按扩展名 + 路径结构识别文件类型。只认确凿特征，
    /// 认不准归 other，绝不把普通文件误报成金手指/补丁。
    static func classify(_ url: URL) -> Kind {
        if isGamePackage(url) { return .gamePackage }
        let ext = url.pathExtension.lowercased()
        if ["zip", "rar", "7z", "tar", "gz", "bz2", "xz"].contains(ext) {
            return .archive
        }
        let components = url.pathComponents.map { $0.lowercased() }
        let name = url.lastPathComponent.lowercased()
        // 金手指：.pchtxt 是金手指专用格式；cheats 目录下的
        // .txt 是大气层金手指（文件名多为 build ID）。
        if ext == "pchtxt" { return .cheat }
        if ext == "txt", components.dropLast().contains("cheats") {
            return .cheat
        }
        if ext == "txt",
           name.contains("金手指") || name.contains("cheat") {
            return .cheat
        }
        // 模组/汉化补丁：romfs/exefs 目录结构、atmosphere/contents
        // 结构、.ips 补丁，都是 LayeredFS 模组形态。
        if ext == "ips" { return .modPatch }
        let dirs = components.dropLast()
        if dirs.contains("romfs") || dirs.contains("exefs") {
            return .modPatch
        }
        if let index = dirs.firstIndex(of: "atmosphere"),
           dirs[dirs.index(after: index)...].contains("contents") {
            return .modPatch
        }
        // 扩展名是确凿特征，优先于名字启发：「汉化补丁.zip」
        // 先指路解压、「汉化.nro」是自制程序，不能被名字
        // 带偏成模组补丁。
        if ext == "nro" { return .homebrew }
        if name.contains("汉化") || name.contains("補丁")
            || name.contains("补丁") {
            return .modPatch
        }
        return .other
    }

    /// 队列安装顺序档位（本体→更新→DLC），与安装队列
    /// 同一口径，只看文件名。
    static func installRank(_ url: URL) -> Int {
        InstallationCoordinator.installOrderRank(
            fileName: url.lastPathComponent)
    }

    /// 安装入口拖放解析：文件直接判，文件夹递归找游戏包。
    /// 隐藏文件跳过；符号链接不跟进（防环）；同路径去重；
    /// 结果按本体→更新→DLC 档位、再按路径排序，队列
    /// 顺序稳定可预期。文件与目录都计入扫描上限，空
    /// 目录树同样截断，不卡死界面。
    static func resolveInstallDrop(
        _ urls: [URL],
        maxScannedEntries: Int = maxScannedFiles
    ) -> InstallDropResult {
        var result = InstallDropResult()
        var seenPaths: Set<String> = []
        var visitedFolders: Set<String> = []
        var scanned = 0
        let fileManager = FileManager.default

        // 去重键规范化：枚举器给的子路径是解析过符号链接的
        // 形态（/private/var/...），顶层拖入保留原样
        // （/var/...），原始路径字符串对不上，同一文件会
        // 重复入队。键统一 resolvingSymlinks + standardized；
        // 按原始路径缓存，重复拖入不重复解析，唯一路径至多
        // 解析一次（扫描上限内）。不存在的路径解析最近的
        // 已存在祖先再拼回剩余段，不依赖 resolvingSymlinks
        // 对不存在路径的行为。
        var canonicalKeyCache: [String: String] = [:]
        func canonicalKey(_ url: URL, exists: Bool) -> String {
            let standardized = url.absoluteURL.standardizedFileURL
            if let cached = canonicalKeyCache[standardized.path] {
                return cached
            }
            let key: String
            if exists {
                key = standardized.resolvingSymlinksInPath()
                    .standardizedFileURL.path
            } else {
                var ancestor = standardized
                var suffix: [String] = []
                while !fileManager.fileExists(atPath: ancestor.path) {
                    let parent = ancestor.deletingLastPathComponent()
                    if parent.path == ancestor.path { break }
                    suffix.append(ancestor.lastPathComponent)
                    ancestor = parent
                }
                var resolved = ancestor.resolvingSymlinksInPath()
                    .standardizedFileURL
                for component in suffix.reversed() {
                    resolved = resolved.appendingPathComponent(component)
                }
                key = resolved.standardizedFileURL.path
            }
            canonicalKeyCache[standardized.path] = key
            return key
        }

        func countScannedEntry() {
            scanned += 1
            if scanned > maxScannedEntries {
                result.truncated = true
            }
        }

        // 返回是否游戏包（已去重的也算）：重叠文件夹里的包
        // 已被先拖的文件夹收走时，凭它判断「有包」，
        // 不误报没有游戏包。
        @discardableResult
        func consider(_ url: URL) -> Bool {
            let isPackage = isGamePackage(url)
            guard seenPaths.insert(
                canonicalKey(url, exists: true)).inserted else {
                return isPackage
            }
            countScannedEntry()
            if result.truncated { return isPackage }
            if isPackage {
                result.accepted.append(url)
            } else {
                result.rejected.append(Rejected(
                    name: url.lastPathComponent, kind: classify(url)))
            }
            return isPackage
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path,
                                         isDirectory: &isDirectory) else {
                if seenPaths.insert(
                    canonicalKey(url, exists: false)).inserted {
                    result.rejected.append(Rejected(
                        name: url.lastPathComponent, kind: .other))
                }
                continue
            }
            guard isDirectory.boolValue else {
                consider(url)
                continue
            }
            // 已访问过的文件夹（包括作为别的拖入文件夹的
            // 子目录扫过的）整段跳过：重复/重叠拖入不
            // 重复报「没有游戏包」。
            let folderKey = canonicalKey(url, exists: true)
            if visitedFolders.contains(folderKey) { continue }
            // 文件夹本身像补丁包（带 romfs/atmosphere 结构或
            // 名字带汉化/补丁）且里面没游戏包时，按补丁指路，
            // 不逐个文件刷屏。
            let rejectedBefore = result.rejected.count
            var foundPackage = false
            var folderFileCount = 0
            var scannedFolders: Set<String> = [folderKey]
            countScannedEntry()
            if !result.truncated,
               let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey,
                                             .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]) {
                for case let child as URL in enumerator {
                    if result.truncated { break }
                    let values = try? child.resourceValues(
                        forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if values?.isSymbolicLink == true {
                        if values?.isDirectory == true {
                            enumerator.skipDescendants()
                        } else {
                            folderFileCount += 1
                        }
                        countScannedEntry()
                        continue
                    }
                    if values?.isDirectory == true {
                        countScannedEntry()
                        scannedFolders.insert(
                            canonicalKey(child, exists: true))
                        continue
                    }
                    folderFileCount += 1
                    if consider(child) { foundPackage = true }
                }
            }
            // 截断时没扫完，不标记已访问，也不下「没有
            // 游戏包」的结论——横幅已有截断提示。
            if !result.truncated {
                visitedFolders.formUnion(scannedFolders)
            }
            if !foundPackage, !result.truncated {
                // 整个文件夹没游戏包：收起逐文件拒绝，只报
                // 一条。文件夹整体形态（补丁/金手指）优先，
                // 其次保留里面最高优先级的被拒类型指路
                // （压缩包先解压、自制程序去 switch/ 等），
                // 都认不准才报空文件夹。fileCount 记真实
                // 文件数，忽略计数按它对账。
                let folderRejected = Array(
                    result.rejected[rejectedBefore...])
                result.rejected.removeSubrange(rejectedBefore...)
                let folderKind = classifyFolder(url)
                if folderKind == .modPatch || folderKind == .cheat {
                    result.rejected.append(Rejected(
                        name: url.lastPathComponent, kind: folderKind,
                        fileCount: max(folderFileCount, 1)))
                } else if let best = folderRejected.reduce(
                    nil as Rejected?,
                    { current, item in
                        guard let current else { return item }
                        return guidancePriority(item.kind)
                            > guidancePriority(current.kind)
                            ? item : current
                    }), best.kind != .other {
                    result.rejected.append(Rejected(
                        name: best.name, kind: best.kind,
                        fileCount: max(folderFileCount, 1)))
                } else {
                    result.emptyFolders.append(EmptyFolder(
                        name: url.lastPathComponent,
                        fileCount: folderFileCount))
                }
            }
        }
        result.accepted.sort {
            let rankL = installRank($0)
            let rankR = installRank($1)
            if rankL != rankR { return rankL < rankR }
            return $0.path < $1.path
        }
        return result
    }

    /// 无包文件夹折叠时保留哪类指路：补丁/金手指形态
    /// 最确凿，其次压缩包（解压后可能有游戏包），
    /// 再自制程序，认不准的 other 不指路。
    private static func guidancePriority(_ kind: Kind) -> Int {
        switch kind {
        case .cheat, .modPatch: 3
        case .archive: 2
        case .homebrew: 1
        case .gamePackage, .other: 0
        }
    }

    /// 文件夹整体形态：含 cheats 目录判金手指包，含
    /// romfs/exefs/atmosphere 结构或名字带汉化/补丁判补丁包。
    private static func classifyFolder(_ url: URL) -> Kind {
        let name = url.lastPathComponent.lowercased()
        if name.contains("金手指") || name.contains("cheat") {
            return .cheat
        }
        if name.contains("汉化") || name.contains("补丁")
            || name.contains("補丁") {
            return .modPatch
        }
        let fileManager = FileManager.default
        let probes = ["atmosphere", "romfs", "exefs", "cheats"]
        for probe in probes {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(
                atPath: url.appendingPathComponent(probe).path,
                isDirectory: &isDirectory), isDirectory.boolValue {
                return probe == "cheats" ? .cheat : .modPatch
            }
        }
        // atmosphere/contents/<游戏ID>/cheats 形态在下一层
        let contents = url.appendingPathComponent("atmosphere/contents")
        if let children = try? fileManager.contentsOfDirectory(
            atPath: contents.path) {
            for child in children {
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(
                    atPath: contents.appendingPathComponent(child)
                        .appendingPathComponent("cheats").path,
                    isDirectory: &isDirectory), isDirectory.boolValue {
                    return .cheat
                }
            }
            if !children.isEmpty { return .modPatch }
        }
        return .other
    }

    /// 一类被拒文件的一句指路（每类取第一个文件名举例）。
    static func guidance(for rejected: [Rejected]) -> [String] {
        var lines: [String] = []
        var seenKinds: Set<Kind> = []
        for item in rejected where seenKinds.insert(item.kind).inserted {
            switch item.kind {
            case .cheat:
                lines.append(trf("「{0}」像是金手指文件，应放到 MTP 的 4 · 已安装游戏 → 对应游戏 → Mods & Cheats，或 SD 卡 atmosphere/contents/游戏ID/cheats/。", item.name))
            case .modPatch:
                lines.append(trf("「{0}」像是模组/汉化补丁，应放到 MTP 的 4 · 已安装游戏 → 对应游戏 → Mods & Cheats，或按补丁说明把 atmosphere 文件夹合并到 SD 卡根目录。", item.name))
            case .homebrew:
                lines.append(trf("「{0}」是自制程序（.nro），应放到 SD 卡 switch/ 文件夹，不要放安装入口。", item.name))
            case .archive:
                lines.append(trf("「{0}」是压缩包，请先解压，再把里面的游戏包拖进来。", item.name))
            case .gamePackage:
                lines.append(trf("「{0}」是游戏包，应放到安装入口（MTP 的 5 · SD 卡安装入口，或 DBIbackend / FTP 安装页）。", item.name))
            case .other:
                lines.append(trf("「{0}」不是游戏包，已忽略。", item.name))
            }
        }
        return lines
    }

    /// 安装入口拖放的用户提示：无可提示返回 nil。
    /// 有游戏包入队时只报忽略了什么；一个都没入队时明说
    /// 这里只能装什么 + 被拒文件该去哪，绝不无声无息。
    static func installDropNotice(
        _ result: InstallDropResult,
        queuedCount: Int? = nil,
        queueSkippedNames: [String] = [],
        queueBusy: Bool = false
    ) -> String? {
        var parts: [String] = []
        if queueBusy {
            parts.append(tr("正在传输，文件未加入队列。"))
        }
        for name in queueSkippedNames {
            parts.append(trf("已跳过 {0}：已在队列中", name))
        }
        // 横幅计数按实际入队对账：同名包被跳过时不许报拖入数。
        let effectiveAccepted = queuedCount ?? result.accepted.count
        if result.accepted.isEmpty {
            parts.append(tr("这里只能安装 .nsp / .nsz / .xci / .xcz 游戏包，请把游戏包（或装着游戏包的文件夹）拖进来。"))
            for folder in result.emptyFolders {
                parts.append(trf("文件夹「{0}」里没有找到游戏包。", folder.name))
            }
        } else if effectiveAccepted > 0,
                  !result.rejected.isEmpty || !result.emptyFolders.isEmpty {
            // 忽略计数用真实文件数：无包文件夹折叠成一条
            // 时按文件夹里的文件总数算，不拿条数冒充；
            // 真空文件夹至少算 1，不报「忽略 0 个」。
            let ignored = result.rejected.reduce(0) { $0 + $1.fileCount }
                + result.emptyFolders.reduce(0) { $0 + max($1.fileCount, 1) }
            parts.append(trf("已加入 {0} 个游戏包，忽略 {1} 个不相关文件。", effectiveAccepted, ignored))
            for folder in result.emptyFolders {
                parts.append(trf("文件夹「{0}」里没有找到游戏包。", folder.name))
            }
        }
        parts.append(contentsOf: guidance(for: result.rejected))
        if result.truncated {
            parts.append(tr("文件太多，只扫描了前一部分，如有遗漏请分批拖入。"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func resolveSupportedURL(fromFileURLData data: Data) -> URL? {
        guard let url = URL(dataRepresentation: data, relativeTo: nil) else {
            return nil
        }
        guard supportedExtensions.contains(url.pathExtension.lowercased()) else {
            return nil
        }
        return url
    }
}
