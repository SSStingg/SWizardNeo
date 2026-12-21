import Foundation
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
    }

    struct InstallDropResult: Equatable {
        var accepted: [URL] = []
        var rejected: [Rejected] = []
        /// 拖入的文件夹里一个游戏包都没有的文件夹名。
        var emptyFolders: [String] = []
        /// 扫描文件数超上限被截断（防拖整个硬盘卡死界面）。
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
        if name.contains("汉化") || name.contains("補丁")
            || name.contains("补丁") {
            return .modPatch
        }
        if ext == "nro" { return .homebrew }
        if ["zip", "rar", "7z", "tar", "gz", "bz2", "xz"].contains(ext) {
            return .archive
        }
        return .other
    }

    /// 安装入口拖放解析：文件直接判，文件夹递归找游戏包。
    /// 隐藏文件跳过；符号链接不跟进（防环）；同路径去重；
    /// 结果按路径排序，队列顺序稳定可预期。
    static func resolveInstallDrop(_ urls: [URL]) -> InstallDropResult {
        var result = InstallDropResult()
        var seenPaths: Set<String> = []
        var scanned = 0
        let fileManager = FileManager.default

        func consider(_ url: URL) {
            guard seenPaths.insert(url.path).inserted else { return }
            scanned += 1
            if scanned > maxScannedFiles {
                result.truncated = true
                return
            }
            if isGamePackage(url) {
                result.accepted.append(url)
            } else {
                result.rejected.append(Rejected(
                    name: url.lastPathComponent, kind: classify(url)))
            }
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path,
                                         isDirectory: &isDirectory) else {
                result.rejected.append(Rejected(
                    name: url.lastPathComponent, kind: .other))
                continue
            }
            guard isDirectory.boolValue else {
                consider(url)
                continue
            }
            // 文件夹本身像补丁包（带 romfs/atmosphere 结构或
            // 名字带汉化/补丁）且里面没游戏包时，按补丁指路，
            // 不逐个文件刷屏。
            let acceptedBefore = result.accepted.count
            let rejectedBefore = result.rejected.count
            if let enumerator = fileManager.enumerator(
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
                        }
                        continue
                    }
                    if values?.isDirectory == true { continue }
                    consider(child)
                }
            }
            if result.accepted.count == acceptedBefore {
                // 整个文件夹没游戏包：收起逐文件拒绝，
                // 只报一条（补丁形态优先，其次空文件夹）。
                let folderKind = classifyFolder(url)
                result.rejected.removeSubrange(rejectedBefore...)
                if folderKind == .modPatch || folderKind == .cheat {
                    result.rejected.append(Rejected(
                        name: url.lastPathComponent, kind: folderKind))
                } else {
                    result.emptyFolders.append(url.lastPathComponent)
                }
            }
        }
        result.accepted.sort { $0.path < $1.path }
        return result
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
        queueSkippedReasons: [String] = [],
        queueBusy: Bool = false
    ) -> String? {
        var parts: [String] = []
        if queueBusy {
            parts.append(tr("正在传输，文件未加入队列。"))
        }
        // 原因完整句原样进横幅：同名在队列、主程序包
        // 已含更新等各说各的，不许一律写「已在队列中」。
        parts.append(contentsOf: queueSkippedReasons)
        // 横幅计数按实际入队对账：同名包被跳过时不许报拖入数。
        let effectiveAccepted = queuedCount ?? result.accepted.count
        if result.accepted.isEmpty {
            parts.append(tr("这里只能安装 .nsp / .nsz / .xci / .xcz 游戏包，请把游戏包（或装着游戏包的文件夹）拖进来。"))
            for folder in result.emptyFolders {
                parts.append(trf("文件夹「{0}」里没有找到游戏包。", folder))
            }
        } else if effectiveAccepted > 0,
                  !result.rejected.isEmpty || !result.emptyFolders.isEmpty {
            let ignored = result.rejected.count + result.emptyFolders.count
            parts.append(trf("已加入 {0} 个游戏包，忽略 {1} 个不相关文件。", effectiveAccepted, ignored))
            for folder in result.emptyFolders {
                parts.append(trf("文件夹「{0}」里没有找到游戏包。", folder))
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
