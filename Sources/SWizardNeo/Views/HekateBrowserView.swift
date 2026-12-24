import SwiftUI
import Localization
import AppKit
import UniformTypeIdentifiers

/// Hekate USB 页：hekate 把 SD 卡挂成 U 盘后直接本地管理，
/// 布局与 MTP 文件管理一致（侧边栏 + 面包屑 + 列表 + 底部进度），
/// 弹窗居中且反馈在弹窗内，不用输管理员密码。
struct HekateBrowserView: View {
    @Bindable var state: HekateUSBState
    @State private var isDropTargeted = false
    @State private var dropFolderURL: URL?
    @State private var dropRowFrames: [String: CGRect] = [:]
    @State private var refreshSpin: Double = 0

    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                sidebar
                    .frame(width: WindowLayout.fileSidebarWidth)
                    .swCard()
                mainPanel
                    .frame(minWidth: WindowLayout.fileListMinWidth,
                           maxWidth: .infinity, maxHeight: .infinity)
                    .swCard()
            }
            .padding(.leading, 12)
            .padding(.bottom, 12)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: state.transfer == nil)
        .animation(.spring(response: 0.32, dampingFraction: 0.86),
                   value: state.isConnected)
    }

    // MARK: - 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(connectionColor.opacity(0.18))
                            .frame(width: 20, height: 20)
                        Circle()
                            .fill(connectionColor)
                            .frame(width: 10, height: 10)
                    }
                    Text(connectionTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(connectionBadge)
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(connectionColor.opacity(0.16))
                        .foregroundStyle(connectionColor)
                        .clipShape(Capsule())
                }
                Text(connectionDetail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            Divider()
            if let volume = state.volume {
                volumeCard(volume)
            } else {
                guideState
            }
            Spacer(minLength: 0)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if state.isConnected {
                    Button {
                        openUpgradePanel()
                    } label: {
                        Label(tr("一键升级"), systemImage: "arrow.up.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(SWTheme.modeCyan)
                            .foregroundStyle(Color.black.opacity(0.85))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isTransferring || state.isEjecting)
                    .help(Text(tr("选大气层整合包文件夹，保留 switch/Nintendo/emuMMC 与金手指，其余删旧换新")))
                    Label(tr("试验功能"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(SWTheme.warning)
                        .frame(maxWidth: .infinity)
                    Button {
                        state.requestEject()
                    } label: {
                        Text(state.isEjecting ? tr("正在弹出…") : tr("安全弹出 SD 卡"))
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(SWTheme.danger.opacity(state.isEjecting ? 0.5 : 0.9))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isEjecting)
                    .help(Text(tr("卸载 SD 卡卷，弹出后在 hekate 里退出 USB 模式")))
                }
                Text(tr("不用输管理员密码，SD 卡就是一块 U 盘。"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
        }
        .background(SWTheme.panel)
    }

    private var connectionBadge: String {
        if state.transfer != nil { return tr("传输中") }
        return state.isConnected ? tr("已连接") : tr("未连接")
    }

    private var connectionColor: Color {
        if state.transfer != nil { return .blue }
        return state.isConnected ? SWTheme.modeCyan : .secondary
    }

    private var connectionTitle: String {
        if state.transfer != nil { return tr("正在传输…") }
        return state.isConnected ? tr("SD 卡已挂载") : tr("等待 SD 卡")
    }

    private var connectionDetail: String {
        if let transfer = state.transfer { return transfer.title }
        if state.isConnected {
            return tr("hekate USB Mass Storage 直连 SD 卡，升级大气层整合包直接覆盖文件。")
        }
        return tr("在 hekate 里开启 USB Mass Storage 后，这里会自动出现 SD 卡。")
    }

    private func volumeCard(_ volume: HekateVolume) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SWTheme.modeCyan)
                    .frame(width: 32, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(SWTheme.modeCyan.opacity(0.16))
                    )
                Text(volume.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(SWTheme.modeCyan)
            }
            Text(tr("读写 · SD 卡根目录"))
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(SWTheme.modeCyan.opacity(0.16))
                .foregroundStyle(SWTheme.modeCyan)
                .clipShape(Capsule())
            if volume.totalBytes > 0 {
                ProgressView(value: volume.usedFraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(volume.usedFraction > 0.9 ? SWTheme.danger
                          : SWTheme.modeCyan)
                Text(trf("剩余 {0} / 共 {1}", formatBytes(volume.freeBytes), formatBytes(volume.totalBytes)))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(SWTheme.modeCyan.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(SWTheme.modeCyan, lineWidth: 1.5)
        )
        .padding(.horizontal, 6)
        .padding(.top, 10)
    }

    private var guideState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(SWTheme.modeCyan)
            Text(tr("还没检测到 SD 卡"))
                .font(.system(size: 14, weight: .semibold))
            VStack(alignment: .leading, spacing: 6) {
                guideStep(1, tr("Switch 进 hekate"))
                guideStep(2, "Tools → USB Mass Storage")
                guideStep(3, tr("选 SD Card，插 USB 线连电脑"))
                guideStep(4, tr("SD 卡挂载后这里自动出现"))
            }
            Text(tr("升级大气层整合包时用这个模式，不用拔卡。"))
                .font(.system(size: 12.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }

    private func guideStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number)")
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .foregroundStyle(SWTheme.modeCyan)
                .frame(width: 18, height: 18)
                .background(SWTheme.modeCyan.opacity(0.16), in: Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 主区域

    private var mainPanel: some View {
        VStack(spacing: 0) {
            breadcrumbBar
            Divider()
            toolbar
            if let error = state.errorMessage {
                errorBanner(error)
            }
            Divider()
            listHeader
            Divider()
            fileList
            if let transfer = state.transfer {
                Divider()
                transferBar(transfer)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 6) {
            iconButton("chevron.left", help: tr("后退"),
                       enabled: state.canGoBack && !state.isTransferring) {
                state.goBack()
            }
            iconButton("chevron.right", help: tr("前进"),
                       enabled: state.canGoForward && !state.isTransferring) {
                state.goForward()
            }
            iconButton("arrow.up", help: tr("上一级"),
                       enabled: state.canGoUp && !state.isTransferring) {
                state.goUp()
            }
            iconButton("arrow.clockwise", help: tr("刷新"), enabled: state.isConnected,
                       rotation: refreshSpin) {
                withAnimation(.easeInOut(duration: 0.6)) { refreshSpin += 360 }
                state.refresh(manual: true)
                state.scanVolumes()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if let volume = state.volume {
                        breadcrumbButton(volume.name,
                                         isCurrent: state.pathComponents.isEmpty) {
                            state.navigateToBreadcrumb(index: nil)
                        }
                        ForEach(Array(state.pathComponents.enumerated()),
                                id: \.offset) { index, component in
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.tertiary)
                            breadcrumbButton(
                                component,
                                isCurrent: index == state.pathComponents.count - 1) {
                                state.navigateToBreadcrumb(index: index)
                            }
                        }
                    } else {
                        Text(tr("未检测到 SD 卡"))
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            GlowTextField(placeholder: tr("过滤名称"), text: $state.filterText)
                .frame(width: 150)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func breadcrumbButton(_ title: String, isCurrent: Bool,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isCurrent ? SWTheme.modeCyan.opacity(0.18)
                              : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(state.isTransferring)
    }

    private func iconButton(_ symbol: String, help: String, enabled: Bool,
                            rotation: Double = 0,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(enabled ? SWTheme.textPrimary
                                 : SWTheme.textTertiary.opacity(0.45))
                .rotationEffect(.degrees(rotation))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help(help)
    }

    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                toolbarButton(tr("新建文件夹"), symbol: "folder.badge.plus",
                              enabled: state.isConnected && !state.isTransferring) {
                    state.beginCreateFolder()
                }
                toolbarButton(tr("上传"), symbol: "arrow.up.doc",
                              enabled: state.isConnected && !state.isTransferring,
                              isPrimary: true) {
                    openUploadPanel()
                }
                toolbarButton(tr("下载"), symbol: "arrow.down.doc",
                              enabled: !state.selectedItems.isEmpty
                                  && !state.isTransferring) {
                    openDownloadPanel(items: state.selectedItems)
                }
                toolbarButton(tr("改名"), symbol: "pencil",
                              enabled: state.selectedItems.count == 1
                                  && !state.isTransferring) {
                    if let item = state.selectedItems.first {
                        state.beginRename(item)
                    }
                }
                toolbarButton(tr("删除"), symbol: "trash",
                              enabled: !state.selectedItems.isEmpty
                                  && !state.isTransferring,
                              isDestructive: true) {
                    state.requestDelete(items: state.selectedItems)
                }
                Spacer()
                Toggle(tr("显示隐藏文件"), isOn: $state.showHiddenFiles)
                    .toggleStyle(.switch)
                    .font(.system(size: 13))
                    .help(Text(tr("显示点开头的隐藏文件和文件夹（多为 Mac 留下的系统目录）")))
                if state.isConnected {
                    Text(selectionSummary)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .frame(height: 50)
    }

    private var selectionSummary: String {
        state.selectedVisibleCount == 0
            ? trf("{0} 项", state.visibleItems.count)
            : trf("已选 {0} 项", state.selectedVisibleCount)
    }

    private func toolbarButton(_ title: String, symbol: String, enabled: Bool,
                               isDestructive: Bool = false, isPrimary: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: SWTheme.controlRadius)
                        .fill(isPrimary && enabled ? SWTheme.modeCyan
                              : SWTheme.elevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: SWTheme.controlRadius)
                        .strokeBorder(isDestructive && enabled
                                      ? SWTheme.danger.opacity(0.6)
                                      : SWTheme.border, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: SWTheme.controlRadius))
        }
        .buttonStyle(.plain)
        .foregroundStyle(isPrimary && enabled ? Color.black.opacity(0.85)
                         : isDestructive && enabled ? SWTheme.danger
                         : enabled ? SWTheme.textPrimary : SWTheme.textTertiary)
        .disabled(!enabled)
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(error)
                .font(.system(size: 14))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                state.errorMessage = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(SWTheme.danger.opacity(0.10))
    }

    private var listHeader: some View {
        HStack(spacing: 10) {
            selectAllCheckbox
            Color.clear.frame(width: 30, height: 1)
            Text(tr("名称"))
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(tr("大小"))
                .frame(width: 76, alignment: .trailing)
            Text(tr("修改时间"))
                .frame(width: 118, alignment: .leading)
            Text(tr("类型"))
                .frame(width: 64, alignment: .leading)
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .frame(height: 28)
    }

    private var selectAllCheckbox: some View {
        Button {
            state.toggleSelectAllVisible()
        } label: {
            Image(systemName: state.visibleSelectionState == .all
                  ? "checkmark.square.fill"
                  : state.visibleSelectionState == .some
                      ? "minus.square.fill" : "square")
                .foregroundStyle(state.visibleSelectionState == .none
                                 ? SWTheme.textTertiary : SWTheme.modeCyan)
                .font(.system(size: 16))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.visibleItems.isEmpty || state.isTransferring)
        .help(state.visibleSelectionState == .all ? tr("取消全选") : tr("全选"))
    }

    private var fileList: some View {
        ZStack {
            if !state.isConnected {
                disconnectedState
            } else if state.visibleItems.isEmpty {
                emptyDirectoryState
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(state.visibleItems.enumerated()),
                                id: \.element.id) { index, item in
                            fileRow(item, isAlternate: index % 2 == 1)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
            dropOverlay
                .opacity(isDropTargeted && state.isConnected ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .coordinateSpace(name: "hekateFileDropArea")
        .onPreferenceChange(DropRowFramePreferenceKey.self) { frames in
            if frames != dropRowFrames { dropRowFrames = frames }
        }
        .onDrop(of: [.fileURL], delegate: FileURLDropDelegate(
            isTargeted: $isDropTargeted,
            isEnabled: { state.isConnected && !state.isTransferring },
            onLocationChanged: { location in
                updateDropFolder(at: location)
            },
            makeDropHandler: { location in
                // 松手当刻快照完整目标目录：异步读 URL 期间
                // 滚动、过滤、导航都不改落点。
                let destination = state.dropDestinationSnapshot(
                    toFolder: dropFolder(at: location))
                return { urls in
                    guard let destination else {
                        state.logDiagnostic(tr("拖放失败：SD 卡未挂载。"),
                                            level: .error)
                        return
                    }
                    handleDrop(urls: urls, toDestination: destination)
                }
            },
            onDiagnostic: { message in state.logDiagnostic(message, level: .error) }) { urls in
            guard let destination = state.dropDestinationSnapshot(toFolder: nil) else {
                state.logDiagnostic(tr("拖放失败：SD 卡未挂载。"),
                                    level: .error)
                return
            }
            handleDrop(urls: urls, toDestination: destination)
        })
        .contextMenu {
            Button(tr("新建文件夹")) { state.beginCreateFolder() }
                .disabled(!state.isConnected || state.isTransferring)
            Button(tr("上传到此处…")) { openUploadPanel() }
                .disabled(!state.isConnected || state.isTransferring)
            Divider()
            Button(tr("刷新")) { state.refresh() }
                .disabled(!state.isConnected)
        }
    }

    private var disconnectedState: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 36))
                .foregroundStyle(SWTheme.modeCyan)
            Text(tr("等待 hekate USB 连接"))
                .font(.system(size: 17, weight: .semibold))
            Text(tr("Switch 进 hekate → Tools → USB Mass Storage → SD Card，\n插 USB 线连电脑，SD 卡挂载后自动出现。\n升级大气层整合包时用这个模式，不用拔卡。"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ProgressView()
                .controlSize(.small)
            Text(tr("正在检测已挂载的 SD 卡卷…"))
                .font(.system(size: 13.5))
                .foregroundStyle(.tertiary)
        }
        .padding(24)
    }

    private var emptyDirectoryState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(emptyDirectoryTitle)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(tr("把文件拖到这里即可传到当前目录"))
                .font(.system(size: 14))
                .foregroundStyle(.tertiary)
        }
        .padding(24)
    }

    private var emptyDirectoryTitle: String {
        if !state.filterText.isEmpty {
            return trf("没有匹配「{0}」的条目", state.filterText)
        }
        if !state.showHiddenFiles, state.hiddenItemCount > 0,
           state.hiddenItemCount == state.items.count {
            return trf("这个目录只有 {0} 个隐藏条目，打开上方「显示隐藏文件」即可看到", state.hiddenItemCount)
        }
        return tr("这个目录是空的")
    }

    private var dropOverlay: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(SWTheme.modeCyan, lineWidth: 2)
            .background(SWTheme.modeCyan.opacity(0.08))
            .overlay {
                let folder = dropFolderURL.flatMap { url in
                    state.visibleItems.first { $0.url == url }
                }
                VStack(spacing: 8) {
                    Image(systemName: "arrow.up.doc.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(SWTheme.modeCyan)
                    Text(trf("上传到 {0}", uploadPath(toFolder: folder)))
                        .font(.system(size: 17, weight: .semibold))
                }
                .padding(16)
                .background(SWTheme.elevated, in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(8)
            .allowsHitTesting(false)
    }

    private func fileRow(_ item: HekateLocalItem, isAlternate: Bool) -> some View {
        let isSelected = state.selection.contains(item.url)
        return HStack(spacing: 10) {
            Button {
                state.toggleCheckboxSelection(item)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? SWTheme.modeCyan
                                     : SWTheme.textTertiary)
                    .font(.system(size: 16))
                    .frame(width: 18, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isSelected ? tr("取消勾选") : tr("勾选（可多选）"))
            Image(systemName: rowSymbol(item))
                .font(.system(size: 22))
                .foregroundStyle(item.isDirectory ? SWTheme.folder
                                 : SWTheme.textSecondary)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(item.name.hasPrefix(".")
                                         ? .tertiary : .primary)
                Text(item.isDirectory ? tr("文件夹") : trf("{0} 文件", typeText(item)))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) {
                // 标记右对齐靠大小列左侧，纵向成一列，不贴文件夹名
                if let hint = SDFolderHints.hint(
                    pathComponents: state.pathComponents + [item.name],
                    isDirectory: item.isDirectory) {
                    Text(hint.text)
                        .font(.system(size: 11.5,
                                      weight: hint.kind == .danger
                                          ? .semibold : .medium))
                        .foregroundStyle(hint.kind == .danger
                                         ? SWTheme.danger
                                         : hint.kind == .important
                                             ? SWTheme.warning
                                             : SWTheme.modeCyan)
                        .lineLimit(1)
                        .fixedSize()
                        .allowsHitTesting(false)
                }
            }
            Text(item.isDirectory ? "—" : formatBytes(item.size))
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
            Text(modificationText(item))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .leading)
            Text(typeText(item))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 64, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? SWTheme.modeCyan.opacity(0.18)
                      : dropFolderURL == item.url && item.isDirectory
                          ? SWTheme.modeCyan.opacity(0.10)
                          : isAlternate ? SWTheme.rowAlternate : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(dropFolderURL == item.url && item.isDirectory
                              ? SWTheme.modeCyan : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !state.isTransferring else { return }
            if item.isDirectory {
                state.navigate(into: item)
            } else {
                state.selection = [item.url]
                openDownloadPanel(items: [item])
            }
        }
        .onTapGesture(count: 1) {
            let extend = NSEvent.modifierFlags.contains(.command)
            state.toggleSelection(item, extend: extend)
        }
        .background {
            if item.isDirectory {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: DropRowFramePreferenceKey.self,
                        value: [item.url.absoluteString:
                                    geometry.frame(in: .named("hekateFileDropArea"))])
                }
            }
        }
        .contextMenu {
            if item.isDirectory {
                Button(tr("打开")) { state.navigate(into: item) }
                Button(tr("上传到此文件夹…")) { openUploadPanel(toFolder: item) }
                    .disabled(state.isTransferring)
            }
            Button(tr("下载…")) {
                state.selection = [item.url]
                openDownloadPanel(items: [item])
            }
            .disabled(state.isTransferring)
            Button(tr("重命名")) { state.beginRename(item) }
                .disabled(state.isTransferring)
            Divider()
            Button(tr("删除"), role: .destructive) {
                state.selection = [item.url]
                state.requestDelete(items: [item])
            }
            .disabled(state.isTransferring)
        }
    }

    private func dropFolder(at location: CGPoint) -> HekateLocalItem? {
        guard let key = FileURLDropDelegate.rowKey(at: location,
                                                   frames: dropRowFrames)
        else { return nil }
        return state.visibleItems.first {
            $0.isDirectory && $0.url.absoluteString == key
        }
    }

    private func updateDropFolder(at location: CGPoint?) {
        let folderURL = location.flatMap { dropFolder(at: $0)?.url }
        if folderURL != dropFolderURL { dropFolderURL = folderURL }
    }

    private func rowSymbol(_ item: HekateLocalItem) -> String {
        if item.isDirectory { return "folder.fill" }
        switch (item.name as NSString).pathExtension.lowercased() {
        case "nsp", "nsz", "xci", "xcz": return "gamecontroller.fill"
        case "jpg", "jpeg", "png", "mp4", "mov": return "photo"
        case "txt", "log", "ini", "json", "xml": return "doc.text"
        case "zip", "rar", "7z": return "doc.zipper"
        case "bin": return "cpu"
        default: return "doc"
        }
    }

    private func typeText(_ item: HekateLocalItem) -> String {
        if item.isDirectory { return tr("文件夹") }
        let ext = (item.name as NSString).pathExtension
        return ext.isEmpty ? tr("文件") : ext.uppercased()
    }

    private func modificationText(_ item: HekateLocalItem) -> String {
        guard let date = item.modificationDate else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func transferBar(_ transfer: HekateUSBState.TransferState) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(transfer.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: transfer.fraction)
                    .progressViewStyle(.linear)
                    .tint(SWTheme.modeCyan)
                    .scaleEffect(y: 1.8)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(transferDetail(transfer))
                        .font(.system(size: 13.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let average = transfer.averageBytesPerSecond(at: Date())
                if average > 0 {
                    Text(String(format: "%.1f MB/s", average / 1_000_000))
                        .font(.system(size: 28, weight: .bold).monospacedDigit())
                        .foregroundStyle(SWTheme.textPrimary)
                        .fixedSize()
                }
            }
            Button(state.isCancellingTransfer ? tr("正在取消…") : tr("取消")) {
                state.requestCancelTransfer()
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .font(.system(size: 15))
            .disabled(state.isCancellingTransfer)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(SWTheme.elevated.opacity(0.7))
    }

    private func transferDetail(_ transfer: HekateUSBState.TransferState) -> String {
        let now = Date()
        var parts = ["\(formatBytes(transfer.sent)) / \(formatBytes(transfer.total))",
                     "\(Int(transfer.fraction * 100))%"]
        let average = transfer.averageBytesPerSecond(at: now)
        if average > 0 {
            parts.append(trf("平均 {0}/s", formatBytes(UInt64(average))))
            if transfer.instantBytesPerSecond > 0 {
                parts.append(trf("瞬时 {0}/s", formatBytes(UInt64(transfer.instantBytesPerSecond))))
            }
            let remaining = transfer.total > transfer.sent
                ? Double(transfer.total - transfer.sent) / average : 0
            if remaining > 1 {
                parts.append(trf("剩余约 {0}", formatDuration(remaining)))
            }
        }
        parts.append(trf("已用时 {0}", formatDuration(transfer.elapsed(at: now))))
        return parts.joined(separator: " · ")
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return trf("{0} 小时 {1} 分", total / 3600, total % 3600 / 60) }
        if total >= 60 { return trf("{0} 分 {1} 秒", total / 60, total % 60) }
        return trf("{0} 秒", total)
    }

    // MARK: - 文件面板与拖放

    private func uploadPath(toFolder folder: HekateLocalItem?) -> String {
        let path = state.currentPathDisplay
        guard let folder else { return path }
        return path + (path.hasSuffix("/") ? "" : "/") + folder.name
    }

    private func openUploadPanel(toFolder folder: HekateLocalItem? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = trf("选择要传到 {0} 的文件或文件夹", uploadPath(toFolder: folder))
        panel.prompt = tr("上传")
        let destination = state.dropDestinationSnapshot(toFolder: folder)
        presentPanel(panel) { urls in
            guard let destination else { return }
            Task { await state.upload(urls: urls, toDestination: destination) }
        }
    }

    private func openUpgradePanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = tr("选择大气层整合包文件夹（须含 atmosphere 与 bootloader）")
        panel.prompt = tr("选择整合包")
        presentPanel(panel) { urls in
            if let packURL = urls.first {
                Task { await state.prepareUpgrade(packURL: packURL) }
            }
        }
    }

    private func openDownloadPanel(items: [HekateLocalItem]) {
        guard !items.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = tr("选择下载保存位置")
        panel.prompt = tr("下载到此处")
        presentPanel(panel) { urls in
            if let destination = urls.first {
                Task { await state.download(items: items, to: destination) }
            }
        }
    }


    /// 文件面板异步呈现：有主窗口挂 sheet，没有就 begin，
    /// 都不堵主线程（runModal 同步堵主线程，慢速卷会转圈卡死）。
    private func presentPanel(_ panel: NSOpenPanel,
                              completion: @escaping ([URL]) -> Void) {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: { response in
                if response == .OK {
                    if panel.urls.isEmpty {
                        state.logDiagnostic(tr("文件面板确认了但没返回文件。"), level: .error)
                    } else {
                        completion(panel.urls)
                    }
                }
            })
        } else {
            panel.begin(completionHandler: { response in
                if response == .OK {
                    if panel.urls.isEmpty {
                        state.logDiagnostic(tr("文件面板确认了但没返回文件。"), level: .error)
                    } else {
                        completion(panel.urls)
                    }
                }
            })
        }
    }

    private func handleDrop(urls: [URL], toDestination destination: URL) {
        Task { await state.upload(urls: urls, toDestination: destination) }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(
            fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    // MARK: - 居中弹窗

    @ViewBuilder
    /// 弹窗由 ContentView 挂到主窗口层 overlay，居中于整个窗口，
    /// 不在本页内容区（日志栏左侧、标题栏下方）内居中。
    var dialogOverlay: some View {
        if state.namePrompt != nil || state.deletePrompt != nil
            || state.conflictPrompt != nil || state.replaceDirectoryPrompt != nil
            || state.cancelTransferPrompt
            || state.ejectConfirmPrompt
            || state.upgradePreview != nil
            || state.upgradeStage != nil
            || state.upgradeResumePrompt != nil
            || state.upgradeInterruptionPrompt != nil
            || state.upgradeCompletedPrompt
            || state.backupCleanupPrompt {
            ZStack {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                dialogCard
                    .frame(width: state.upgradePreview != nil ? 560 : 440)
                    .background(SWTheme.elevated,
                                in: RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(SWTheme.border, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.namePrompt == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.deletePrompt == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.conflictPrompt == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.replaceDirectoryPrompt == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.cancelTransferPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.ejectConfirmPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.upgradePreview == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.upgradeConfirmPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.upgradeDangerConfirmPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.upgradeCompletedPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.backupCleanupPrompt)
        }
    }

    @ViewBuilder
    private var dialogCard: some View {
        if let prompt = state.namePrompt {
            nameDialog(prompt)
        } else if let prompt = state.deletePrompt {
            deleteDialog(prompt)
        } else if let prompt = state.conflictPrompt {
            conflictDialog(prompt)
        } else if let prompt = state.replaceDirectoryPrompt {
            replaceDirectoryDialog(prompt)
        } else if state.cancelTransferPrompt {
            cancelTransferDialog
        } else if state.ejectConfirmPrompt {
            ejectDialog
        } else if let preview = state.upgradePreview {
            if state.upgradeDangerConfirmPrompt {
                upgradeDangerConfirmDialog
            } else if state.upgradeConfirmPrompt {
                upgradeConfirmDialog
            } else {
                upgradePreviewDialog(preview)
            }
        } else if state.upgradeStage != nil {
            upgradeProgressDialog
        } else if let prompt = state.upgradeInterruptionPrompt {
            upgradeInterruptionDialog(prompt)
        } else if let prompt = state.upgradeResumePrompt {
            upgradeResumeDialog(prompt)
        } else if state.upgradeCompletedPrompt {
            upgradeCompletedDialog
        } else if state.backupCleanupPrompt {
            backupCleanupDialog
        }
    }

    private func nameDialog(_ prompt: HekateUSBState.NamePrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.system(size: 17, weight: .semibold))
            GlowTextField(
                placeholder: prompt.title == tr("新建文件夹") ? tr("文件夹名称") : tr("新名称"),
                text: Binding(
                    get: { state.namePrompt?.text ?? "" },
                    set: { state.namePrompt?.text = $0 }),
                onSubmit: { state.submitNamePrompt() })
            if let error = prompt.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { state.cancelNamePrompt() }
                Button(prompt.title == tr("新建文件夹") ? tr("新建") : tr("重命名")) {
                    state.submitNamePrompt()
                }
                .buttonStyle(.borderedProminent)
                .disabled(prompt.text.trimmingCharacters(
                    in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }

    private func deleteDialog(_ prompt: HekateUSBState.DeletePrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("删除确认"))
                .font(.system(size: 17, weight: .semibold))
            ScrollView {
                Text(deleteSummary(prompt))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            ForEach(SDCardKeepHint.deleteWarnings(
                names: prompt.items.map(\.name),
                isRoot: state.pathComponents.isEmpty),
                    id: \.self) { warning in
                Label(warning,
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SWTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(tr("直接删 SD 卡上的文件，没有回收站。"))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(tr("取消")) { state.cancelDeletePrompt() }
                    .keyboardShortcut(.cancelAction)
                Button(tr("删除"), role: .destructive) { state.confirmDelete() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
            }
        }
        .padding(20)
    }

    private func deleteSummary(_ prompt: HekateUSBState.DeletePrompt) -> String {
        let names = prompt.items.map(\.name).joined(separator: "、")
        var parts: [String] = []
        if prompt.fileCount > 0 { parts.append(trf("{0} 个文件", prompt.fileCount)) }
        if prompt.folderCount > 0 { parts.append(trf("{0} 个文件夹", prompt.folderCount)) }
        let counts = parts.isEmpty ? tr("0 项") : parts.joined(separator: "、")
        return trf("将删除 {0}：共 {1}，合计 {2}。", names, counts, formatBytes(prompt.totalBytes))
    }

    private func conflictDialog(_ prompt: HekateUSBState.ConflictPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.existingIsDirectory ? tr("同名文件夹已存在") : tr("文件已存在"))
                .font(.system(size: 17, weight: .semibold))
            Text(prompt.existingIsDirectory
                 ? trf("「{0}」在目标目录已有同名文件夹。选替换会递归删除整个文件夹再放入新文件，删除前还会再确认一次。", prompt.fileName)
                 : trf("「{0}」在目标目录已有同名文件。新文件拷完后原子替换旧文件，中途失败旧文件完好；升级整合包一般选替换。", prompt.fileName))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                conflictInfoCard(title: prompt.existingIsDirectory ? tr("现有文件夹") : tr("现有文件"),
                                 size: prompt.existingSize)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                conflictInfoCard(title: tr("新文件"), size: prompt.newSize)
            }
            Toggle(tr("应用于本次全部冲突"), isOn: Binding(
                get: { state.conflictPrompt?.applyToAll ?? false },
                set: { state.conflictPrompt?.applyToAll = $0 }))
                .font(.system(size: 15))
            HStack {
                Button(tr("停止传输")) { state.resolveConflict(.stop) }
                Spacer()
                Button(tr("跳过")) { state.resolveConflict(.skip) }
                Button(tr("保留两者")) { state.resolveConflict(.keepBoth) }
                Button(tr("替换"), role: .destructive) {
                    state.resolveConflict(.replace)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    private func replaceDirectoryDialog(
        _ prompt: HekateUSBState.ReplaceDirectoryPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("删除整个文件夹？"), systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.red)
            Text(trf("「{0}」是文件夹，里面有 {1} 个文件、{2} 个文件夹，合计 {3}。替换会把整个文件夹删掉再放入新文件，没有回收站。", prompt.fileName, prompt.fileCount, prompt.folderCount, formatBytes(prompt.totalBytes)))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("跳过这个文件")) {
                    state.resolveReplaceDirectory(confirmed: false)
                }
                Button(tr("删除文件夹并替换"), role: .destructive) {
                    state.resolveReplaceDirectory(confirmed: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    private func conflictInfoCard(title: String, size: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(formatBytes(size))
                .font(.system(size: 17, weight: .semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(SWTheme.panel,
                    in: RoundedRectangle(cornerRadius: 10))
    }

    private var cancelTransferDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("取消传输"), systemImage: "xmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.orange)
            Text(tr("确定取消当前传输吗？已拷完的文件保留，正在拷的文件不会落位（旧文件也不动）。"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("继续传输")) { state.dismissCancelTransferPrompt() }
                Button(tr("确定取消"), role: .destructive) {
                    state.confirmCancelTransfer()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    private var ejectDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("正在传输"), systemImage: "arrow.up.arrow.down.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.orange)
            Text(tr("正在传输，弹出 SD 卡会中断当前传输任务，确定弹出吗？"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("取消")) { state.ejectConfirmPrompt = false }
                Button(tr("确定弹出"), role: .destructive) {
                    state.confirmEject()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    /// 升级窗口：警示 + 6 步状态（完成绿/进行红/未开始灰）
    /// + 总进度条。恢复续做时已完成步直接绿色。
    private var upgradeProgressDialog: some View {
        let stage = state.upgradeStage ?? 1
        let titles = [
            tr("正在传输新整合包"), tr("合并金手指"),
            tr("备份原整合包"), tr("删除原整合包"),
            tr("移动新整合包到根目录"), tr("清理并完成"),
        ]
        let stageFraction = state.transfer?.fraction ?? 0
        let overall = min(1, (Double(stage - 1) + stageFraction) / 6)
        return VStack(alignment: .leading, spacing: 14) {
            Label(tr("切勿触碰数据线，不要点击任何操作"),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(1...6, id: \.self) { step in
                    HStack(spacing: 10) {
                        Image(systemName: step < stage
                              ? "checkmark.circle.fill"
                              : step == stage
                                  ? "arrow.triangle.2.circlepath.circle.fill"
                                  : "circle")
                            .foregroundStyle(step < stage ? .green
                                             : step == stage ? .red
                                             : .gray)
                        Text("\(step). \(titles[step - 1])")
                            .font(.system(
                                size: 15,
                                weight: step == stage
                                    ? .bold : .regular))
                            .foregroundStyle(step < stage ? .green
                                             : step == stage ? .red
                                             : .gray)
                    }
                }
            }
            ProgressView(value: overall)
                .progressViewStyle(.linear)
                .tint(.red)
                .scaleEffect(y: 1.8)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let transfer = state.transfer {
                    Text(stage == 4 || stage == 5
                         ? "\(transfer.sent) / \(transfer.total)"
                         : transferDetail(transfer))
                        .font(.system(size: 13.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("\(Int(overall * 100))%")
                    .font(.system(size: 13.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(tr("取消")) {
                    state.requestCancelTransfer()
                }
                .disabled(state.isUpgradeRollingBack)
            }
        }
        .padding(20)
    }

    private func upgradeResumeDialog(
        _ prompt: HekateUSBState.UpgradeResumePrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("上次升级未完成"))
                .font(.system(size: 17, weight: .semibold))
            Text(prompt.reason
                 ?? trf("可从第 {0} 步继续升级。", prompt.stage))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(tr("回滚")) {
                    Task { await state.rollbackUpgradeResume() }
                }
                Spacer()
                Button(tr("稍后")) {
                    state.dismissUpgradeResumePrompt()
                }
                Button(tr("继续升级")) {
                    Task { await state.continueUpgradeResume() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }

    private func upgradeInterruptionDialog(
        _ prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("升级中断"),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.red)
            Text(prompt)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("知道了")) {
                    state.upgradeInterruptionPrompt = nil
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }

    private func upgradePreviewDialog(
        _ preview: HekateUSBState.UpgradePreview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("一键升级整合包"))
                .font(.system(size: 17, weight: .semibold))
            Text(trf("整合包：{0} · 放入 {1} 个文件（{2}）", preview.packURL.lastPathComponent, preview.installFileCount, formatBytes(preview.installBytes)))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    upgradeSection(
                        title: tr("将删除（卡上旧文件）"),
                        names: preview.plan.deleteNames,
                        color: SWTheme.danger)
                    upgradeSection(
                        title: tr("将放入（整合包新文件）"),
                        names: preview.plan.installNames,
                        color: SWTheme.modeCyan)
                    upgradeSection(
                        title: tr("保留不动"),
                        names: preview.plan.keepNames,
                        color: SWTheme.modeGreen)
                    if preview.plan.mergeContents {
                        Label(trf("金手指 atmosphere/contents 合并保留，旧文件不被覆盖{0}", preview.skippedContentsCount > 0 ? trf("（跳过 {0} 个同名新文件）", preview.skippedContentsCount) : ""),
                              systemImage: "checkmark.shield.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(SWTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Label(trf("升级前会自动备份将删除的旧文件到 Mac（{0} 个文件，{1}），备份校验通过才开始删除；升级失败会自动回滚到升级前状态。保留不动的 switch/Nintendo/emuMMC 不备份。",
                              preview.backupFileCount,
                              formatBytes(preview.backupBytes)),
                          systemImage: "externaldrive.fill.badge.checkmark")
                        .font(.system(size: 14))
                        .foregroundStyle(SWTheme.modeGreen)
                        .fixedSize(horizontal: false, vertical: true)
                    if !preview.plan.skippedPackKeepNames.isEmpty {
                        Text(trf("整合包内的 {0} 不放入，卡上原有保留。", preview.plan.skippedPackKeepNames.joined(separator: "、")))
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            Label(tr("试验功能，谨慎使用。升级前会自动备份，失败会自动回滚。"),
                  systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(SWTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("取消")) { state.cancelUpgradePreview() }
                Button(tr("继续升级"), role: .destructive) {
                    state.requestUpgradeConfirm()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    private func upgradeSection(title: String, names: [String],
                                color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(color)
            Text(names.isEmpty ? tr("（无）") : names.joined(separator: "、"))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var upgradeCompletedDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("一键升级完成"), systemImage: "checkmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SWTheme.modeGreen)
            VStack(alignment: .leading, spacing: 8) {
                Label(tr("必须重启 Switch，不要直接进入虚拟系统！"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(SWTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Text(tr("整合包可能已替换 hekate。安全弹出 SD 卡后，回到 hekate 首页正常重启 Switch，再进入虚拟系统。不要直接启动虚拟系统。"))
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(tr("重启步骤：回到 hekate 首页，点右下角「重启」，选择「正常重启」。"))
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(SWTheme.warning.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(SWTheme.warning.opacity(0.55), lineWidth: 1)
            }
            if let backup = state.lastUpgradeBackup {
                VStack(alignment: .leading, spacing: 6) {
                    Text(trf("旧文件已自动备份到 Mac：「{0}」（{1}）。安全弹出后会弹出备份文件夹链接，确认开机正常后可自行删除。",
                             backup.folderName,
                             formatBytes(backup.bytes)))
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        state.openUpgradeBackup()
                    } label: {
                        Label(backup.folderName,
                              systemImage: "folder.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SWTheme.modeCyan)
                }
            }
            HStack {
                Spacer()
                Button(tr("关闭")) { state.dismissUpgradeCompleted() }
                Button(tr("安全弹出 SD 卡")) {
                    state.ejectAfterUpgradeCompleted()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(state.volume == nil || state.isEjecting)
            }
        }
        .padding(20)
    }

    /// 安全弹出成功后：备份文件夹链接（Backup-日期时间），
    /// 确认开机正常后可自行删除（移到废纸篓）或保留。
    private var backupCleanupDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("升级成功，备份可自行删除"),
                  systemImage: "checkmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SWTheme.modeGreen)
            if let backup = state.lastUpgradeBackup {
                Button {
                    state.openUpgradeBackup()
                } label: {
                    Label("\(backup.folderName)（\(formatBytes(backup.bytes))）",
                          systemImage: "folder.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .underline()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .foregroundStyle(SWTheme.modeCyan)
                Text(backup.directory.path)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(tr("确认 Switch 重启后开机正常，就可以删除这个备份文件夹了。不确定就先保留。"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("必须重启 Switch，不要直接进入虚拟系统！"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(SWTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Text(tr("重启步骤：回到 hekate 首页，点右下角「重启」，选择「正常重启」。"))
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(tr("打开备份文件夹")) {
                    state.openUpgradeBackup()
                }
                Spacer()
                Button(tr("保留，关闭")) {
                    state.dismissBackupCleanup()
                }
                Button(tr("删除备份"), role: .destructive) {
                    state.deleteUpgradeBackup()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    private var upgradeConfirmDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("确认一键升级？"), systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.red)
            Text(tr("确认一键升级吗？升级前会自动备份旧文件，失败会自动回滚。"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("返回")) { state.dismissUpgradeConfirm() }
                Button(tr("确认升级"), role: .destructive) {
                    state.requestUpgradeDangerConfirm()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }

    /// 第二次确认：红底白字明说损坏系统风险，用户自行判断。
    private var upgradeDangerConfirmDialog: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Label(tr("危险：再次确认一键升级？"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                Text(tr("一键升级大气层有损坏系统的风险，请自行判断。确定要继续升级吗？"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(SWTheme.dangerBackground,
                        in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Spacer()
                Button(tr("返回")) { state.dismissUpgradeDangerConfirm() }
                Button(tr("确认升级"), role: .destructive) {
                    Task { await state.confirmUpgrade() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
    }
}
