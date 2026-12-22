import Foundation
import Localization

/// 表头全选勾选框状态：未选 / 部分选中 / 全部选中。
enum VisibleSelectionState: Equatable {
    case none
    case some
    case all
}

/// SD 卡根目录升级大气层时建议保留的文件夹（游戏存档/本体/虚拟系统配置）。
/// emuMMC 分区版只是配置引导、文件版是系统本体，删掉都进不了虚拟系统，红色强警告。
enum SDCardKeepHint {
    static let folderNames: Set<String> = ["switch", "nintendo", "emummc"]
    static var text: String { tr("升级大气层建议保留") }
    static var emuMMCText: String { tr("虚拟系统配置，删掉进不了虚拟系统") }

    static func isEmuMMC(name: String) -> Bool {
        name.lowercased() == "emummc"
    }

    static func shouldShow(name: String, isDirectory: Bool, isRoot: Bool) -> Bool {
        isRoot && isDirectory && folderNames.contains(name.lowercased())
    }

    static func hintText(name: String) -> String {
        isEmuMMC(name: name) ? emuMMCText : text
    }

    /// 根目录全选默认不勾的保留文件夹。全选会把可见选择重置为
    /// 全选目标（先前手动勾的保留文件夹一并取消，防全选后误删）；
    /// 要删保留文件夹须在全选之后手动勾。
    static func isKeepFolder(name: String, isDirectory: Bool,
                             isRoot: Bool) -> Bool {
        shouldShow(name: name, isDirectory: isDirectory, isRoot: isRoot)
    }

    /// 删除根目录 emuMMC / Nintendo 时的特别警告（弹窗红字）。
    static func deleteWarnings(names: [String], isRoot: Bool) -> [String] {
        guard isRoot else { return [] }
        let lowered = Set(names.map { $0.lowercased() })
        var warnings: [String] = []
        if lowered.contains("emummc") {
            warnings.append(
                tr("emuMMC 是虚拟系统配置，删掉后进不了虚拟系统，文件版虚拟系统数据全没，确认删除吗？"))
        }
        if lowered.contains("nintendo") {
            warnings.append(
                tr("Nintendo 是游戏数据，删除后已装游戏和存档数据全没，确认删除吗？"))
        }
        return warnings
    }
}

/// 文件夹行右侧标记：保留（青绿）/ 虚拟系统强警告（红）/
/// 重要文件夹（黄）。按相对 SD 卡根的完整路径判定，
/// Hekate 与 MTP 共用，右对齐同一位置显示。
struct SDFolderHint: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case keep
        case danger
        case important
    }

    var text: String
    var kind: Kind
}

enum SDFolderHints {
    /// 重要文件夹黄色标记：路径（小写分量）→ 标记文案。
    private static let importantHints: [[String]: String] = [
        ["atmosphere", "contents"]: tr("金手指和插件"),
        ["switch", "jksv"]: tr("存档备份"),
        ["switch", "dbi"]: tr("DBI 配置"),
        ["bootloader"]: tr("hekate 配置"),
        ["config"]: tr("插件配置"),
    ]

    /// pathComponents 为条目相对 SD 卡根的完整路径分量
    ///（含条目自身名），如 ["atmosphere", "contents"]。
    static func hint(pathComponents: [String],
                     isDirectory: Bool) -> SDFolderHint? {
        guard isDirectory, !pathComponents.isEmpty else { return nil }
        let lowered = pathComponents.map { $0.lowercased() }
        if lowered.count == 1,
           SDCardKeepHint.folderNames.contains(lowered[0]) {
            let isEmuMMC = SDCardKeepHint.isEmuMMC(name: lowered[0])
            return SDFolderHint(
                text: SDCardKeepHint.hintText(name: lowered[0]),
                kind: isEmuMMC ? .danger : .keep)
        }
        if let text = importantHints[lowered] {
            return SDFolderHint(text: text, kind: .important)
        }
        return nil
    }
}

/// 一键升级整合包清单：卡上已有的 switch/Nintendo/emuMMC
/// 一律不删不动；整合包的 switch/Nintendo 仅当卡上没有
/// 时放入，卡上有就跳过保留原有；整合包的 emuMMC
/// 永远不放入。其余旧条目全删，新条目全放入；
/// atmosphere/contents 旧金手指合并保留不被覆盖。
struct SDCardUpgradePlan: Equatable, Sendable {
    /// 卡上将删除的顶层条目名。
    var deleteNames: [String] = []
    /// 整合包将放入的顶层条目名（不含被跳过的保留文件夹）。
    var installNames: [String] = []
    /// 卡上保留不动的顶层条目名。
    var keepNames: [String] = []
    /// 整合包里有、但因保留规则跳过不放入的条目名。
    var skippedPackKeepNames: [String] = []
    /// 卡上隐藏/系统条目（点开头全部 + Windows 系统目录）：
    /// 不删除、不放入，预览不展示，留着不影响 Switch。
    var ignoredSystemNames: [String] = []
    /// 旧 atmosphere/contents 存在，升级时合并保留。
    var mergeContents: Bool = false

    /// 整合包校验：必须同时含 atmosphere 与 bootloader 文件夹，
    /// 防选错文件夹把卡删了。
    static func isValidPack(childDirectoryNames: [String]) -> Bool {
        let lowered = Set(childDirectoryNames.map { $0.lowercased() })
        return lowered.contains("atmosphere")
            && lowered.contains("bootloader")
    }

    /// 一键升级绝不碰的条目：点开头的隐藏条目全部跳过
    /// （.Spotlight-V100/.Trashes/.fseventsd/.DS_Store/._* 等，
    /// 不管认不认识、以后系统再生成什么新的都一样），
    /// 另加 Windows 在卷根生成的系统目录。
    /// .Spotlight-V100/.Trashes 等普通用户权限删不掉，
    /// 算进删除清单曾让升级删一半中止、大气层残缺开机
    /// fatal error；正常升级本来也不动隐藏条目，
    /// 跳过不删不放入、留着无影响。
    static let systemEntryNames: Set<String> = [
        "system volume information", "$recycle.bin", "recycler",
    ]

    static func isSystemEntry(_ name: String) -> Bool {
        name.hasPrefix(".")
            || systemEntryNames.contains(name.lowercased())
    }

    static func make(existingNames: [String], packNames: [String],
                     oldHasContents: Bool) -> SDCardUpgradePlan {
        func isKeep(_ name: String) -> Bool {
            SDCardKeepHint.folderNames.contains(name.lowercased())
        }
        func sorted(_ names: [String]) -> [String] {
            names.sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
        }
        // 整合包 switch/Nintendo 仅当卡上已有同名（大小写
        // 不敏感）才跳过，卡上没有就正常放入；emuMMC
        // 整合包里正常不会有，即使有也永远不放入。
        let existingLower = Set(existingNames.map { $0.lowercased() })
        func isSkippedPackKeep(_ name: String) -> Bool {
            let lowered = name.lowercased()
            guard isKeep(name) else { return false }
            return lowered == "emummc"
                || existingLower.contains(lowered)
        }
        return SDCardUpgradePlan(
            deleteNames: sorted(existingNames.filter {
                !isKeep($0) && !isSystemEntry($0)
            }),
            installNames: sorted(packNames.filter {
                !isSkippedPackKeep($0) && !isSystemEntry($0)
            }),
            keepNames: sorted(existingNames.filter(isKeep)),
            skippedPackKeepNames: sorted(
                packNames.filter(isSkippedPackKeep)),
            ignoredSystemNames: sorted(existingNames.filter(isSystemEntry)),
            mergeContents: oldHasContents)
    }
}
