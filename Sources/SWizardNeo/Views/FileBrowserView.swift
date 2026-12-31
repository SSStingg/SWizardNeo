import SwiftUI
import Localization
import AppKit
import UniformTypeIdentifiers
import NativeMTPTransport

/// MTP 文件管理页：左侧存储侧边栏，中间面包屑 + 文件列表，底部进度，
/// 弹窗居中且反馈在弹窗内（不用原生 prompt/confirm）。
struct FileBrowserView: View {
    @Bindable var state: MTPFileManagerState
    @State private var isDropTargeted = false
    @State private var dropFolderID: UInt32?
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
        .animation(.spring(response: 0.32, dampingFraction: 0.86),
                   value: state.selectedStorageID)
        .animation(.spring(response: 0.3, dampingFraction: 0.85),
                   value: state.transfer == nil)
    }

    // MARK: - 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            connectionHeader
            Divider()
            if state.storages.isEmpty {
                sidebarEmptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        Text(tr("存储设备"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SWTheme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                        ForEach(state.storages) { storage in
                            storageRow(storage)
                        }
                    }
                    .padding(.bottom, 10)
                }
            }
            Spacer(minLength: 0)
            Divider()
            sidebarFooter
        }
        .background(SWTheme.panel)
    }

    private var connectionHeader: some View {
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
                    .truncationMode(.tail)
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
            if state.phase != .connected {
                Button(connectButtonTitle) {
                    Task { await state.connect() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.phase == .connecting)
            }
        }
        .padding(12)
    }

    private var connectionBadge: String {
        if state.transfer != nil { return tr("传输中") }
        switch state.phase {
        case .connected: return tr("已连接")
        case .connecting: return tr("连接中")
        case .suspended: return tr("已释放")
        case .disconnected: return tr("未连接")
        case .failed: return tr("失败")
        }
    }

    private var connectionColor: Color {
        if state.transfer != nil { return .blue }
        switch state.phase {
        case .connected: return .green
        case .connecting: return .orange
        case .suspended: return .yellow
        case .disconnected: return .secondary
        case .failed: return .red
        }
    }

    private var connectionTitle: String {
        if state.transfer != nil { return tr("正在传输…") }
        switch state.phase {
        case .connected: return tr("Switch 已连接")
        case .connecting: return tr("正在连接…")
        case .suspended: return tr("已释放设备")
        case .disconnected: return tr("未连接")
        case .failed: return tr("连接失败")
        }
    }

    private var connectionDetail: String {
        switch state.phase {
        case .connected:
            if let transfer = state.transfer {
                return transfer.title
            }
            return tr("守护进程占着 MTP 设备，其他 MTP 软件暂时连不上。")
        case .connecting:
            return tr("正在启动守护进程并打开设备…")
        case .suspended:
            return tr("设备已让给安装，点恢复不用再输密码。")
        case .disconnected:
            return tr("Switch 打开 DBI 并启动 MTP 连接（Run MTP responder）后连接。首次连接输一次管理员密码。")
        case .failed(let message):
            return message
        }
    }

    private var connectButtonTitle: String {
        switch state.phase {
        case .suspended: return tr("恢复连接")
        case .failed: return tr("重新连接")
        case .connecting: return tr("连接中…")
        default: return tr("连接 Switch")
        }
    }

    private var sidebarEmptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(tr("连接后这里会列出全部存储分区"))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(tr("没看到某个分区？去 DBI 设置里确认对应 MTP 存储分区已开启。"))
                .font(.system(size: 12.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func storageRow(_ storage: MTPDaemonStorage) -> some View {
        let isSelected = storage.id == state.selectedStorageID
        // 与网页版一致：SD 卡安装入口橙色高亮（recommended）。
        let isRecommended = storage.kind == .sdInstall
        return Button {
            Task { await state.selectStorage(storage) }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    if let number = storage.number {
                        Text("\(number)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(isRecommended ? .white
                                             : isSelected ? SWTheme.accent
                                             : SWTheme.textSecondary)
                            .frame(width: 26, height: 36)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isRecommended ? SWTheme.modeOrange
                                          : SWTheme.elevated)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(isRecommended ? SWTheme.modeOrange
                                                  : isSelected ? SWTheme.accent
                                                  : SWTheme.border, lineWidth: 1)
                            )
                    }
                    Image(systemName: storage.symbolName)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(isRecommended ? .white
                                         : storageColor(storage))
                        .frame(width: 32, height: 36)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isRecommended ? SWTheme.modeOrange
                                      : storageColor(storage).opacity(0.16))
                        )
                        .shadow(color: isRecommended
                                ? SWTheme.modeOrange.opacity(0.5) : .clear,
                                radius: isRecommended ? 5 : 0)
                    Text(storageTitle(storage))
                        .font(.system(size: isRecommended ? 14.5 : 14,
                                      weight: isRecommended ? .heavy
                                              : isSelected ? .semibold : .medium))
                        .foregroundStyle(isRecommended ? .white
                                         : SWTheme.textPrimary)
                        .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                                .foregroundStyle(isRecommended ? SWTheme.modeOrange
                                                 : SWTheme.accent)
                    }
                }
                HStack(spacing: 6) {
                    Text(storage.badgeText)
                        .font(.system(size: 11.5,
                                      weight: isRecommended ? .bold : .medium))
                        .padding(.horizontal, isRecommended ? 7 : 6)
                        .padding(.vertical, 2)
                        .background(isRecommended ? SWTheme.modeOrange
                                    : badgeColor(storage).opacity(0.16))
                        .foregroundStyle(isRecommended ? .white
                                         : badgeColor(storage))
                        .clipShape(Capsule())
                    if !isRecommended, storage.rawName != storage.displayTitle, storage.kind != .custom {
                        Text(storage.rawName)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if storage.showsCapacity {
                    ProgressView(value: storage.usedFraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .tint(storage.usedFraction > 0.9 ? SWTheme.danger
                              : SWTheme.accent)
                    Text(trf("剩余 {0} / 共 {1}", formatBytes(storage.freeSpace), formatBytes(storage.capacity)))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isRecommended
                          ? AnyShapeStyle(LinearGradient(
                                colors: [SWTheme.modeOrange.opacity(
                                             isSelected ? 0.34 : 0.24),
                                         SWTheme.accent.opacity(
                                             isSelected ? 0.16 : 0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                          : AnyShapeStyle(isSelected
                                          ? SWTheme.accent.opacity(0.14)
                                          : SWTheme.elevated.opacity(0.55)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isRecommended
                                  ? SWTheme.modeOrange.opacity(0.85)
                                  : isSelected ? SWTheme.accent : SWTheme.border,
                                  lineWidth: isRecommended || isSelected ? 1.5 : 1)
            )
            .shadow(color: isRecommended
                    ? SWTheme.modeOrange.opacity(isSelected ? 0.5 : 0.28)
                    : isSelected ? SWTheme.accent.opacity(0.30) : .clear,
                    radius: isRecommended ? 8 : isSelected ? 8 : 0)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .disabled(!state.isConnected || state.isBusyOperation
                  || state.isUploadQueueActive)
    }

    /// 参考图存储行彩色图标：每类存储一个颜色。
    private func storageColor(_ storage: MTPDaemonStorage) -> Color {
        switch storage.kind {
        case .sdCard: return SWTheme.accent
        case .nandUser, .nandSystem: return SWTheme.textSecondary
        case .installedGames: return SWTheme.modeGreen
        case .sdInstall: return SWTheme.modeOrange
        case .nandInstall: return SWTheme.danger
        case .saves: return Color(red: 0.55, green: 0.45, blue: 0.95)
        case .album: return Color(red: 0.20, green: 0.75, blue: 0.60)
        case .gamecard: return Color(red: 0.95, green: 0.45, blue: 0.65)
        case .custom: return SWTheme.folder
        }
    }

    /// 编号单独成框后，标题去掉「N · 」前缀。
    private func storageTitle(_ storage: MTPDaemonStorage) -> String {
        guard let number = storage.number else { return storage.displayTitle }
        let prefix = "\(number) · "
        return storage.displayTitle.hasPrefix(prefix)
            ? String(storage.displayTitle.dropFirst(prefix.count))
            : storage.displayTitle
    }

    private func badgeColor(_ storage: MTPDaemonStorage) -> Color {
        switch storage.kind {
        case .sdCard, .custom: return storage.accessCapability == 0 ? .green : .secondary
        case .nandSystem, .nandInstall, .saves: return .orange
        case .sdInstall: return .blue
        default: return .secondary
        }
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.phase == .connected {
                Button(tr("释放 USB 设备")) {
                    Task { await state.suspendForInstall() }
                }
                .buttonStyle(.bordered)
                .font(.system(size: 14))
                .disabled(state.isBusyOperation)
            }
            if state.daemonIsRunning {
                Button(tr("退出守护进程")) {
                    Task { await state.quitDaemon() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .disabled(state.isBusyOperation)
            }
        }
        .padding(12)
    }

    // MARK: - 主区域

    private var mainPanel: some View {
        VStack(spacing: 0) {
            breadcrumbBar
            Divider()
            toolbar
            if let hint = state.currentStorage?.restrictionHint(path: state.currentPathNames),
               state.isConnected {
                hintBanner(hint)
            }
            if let notice = state.uploadNotice {
                uploadNoticeBanner(notice)
            }
            if let error = state.errorMessage {
                errorBanner(error)
            }
            Divider()
            listHeader
            Divider()
            fileList
            if !state.uploadQueue.isEmpty {
                Divider()
                uploadQueuePanel
            }
            if let transfer = state.transfer {
                Divider()
                transferBar(transfer)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if state.isExpandingUpload {
                Divider()
                expandingUploadBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 6) {
            iconButton("chevron.left", help: tr("后退"),
                       enabled: state.canGoBack && !state.isBusyOperation) {
                Task { await state.goBack() }
            }
            iconButton("chevron.right", help: tr("前进"),
                       enabled: state.canGoForward && !state.isBusyOperation) {
                Task { await state.goForward() }
            }
            iconButton("arrow.up", help: tr("上一级"),
                       enabled: state.canGoUp && !state.isBusyOperation) {
                Task { await state.goUp() }
            }
            iconButton("arrow.clockwise", help: tr("刷新"),
                       enabled: state.isConnected && !state.isBusyOperation,
                       rotation: refreshSpin) {
                withAnimation(.easeInOut(duration: 0.6)) { refreshSpin += 360 }
                Task { await state.refresh(manual: true) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    if let storage = state.currentStorage {
                        breadcrumbButton(storage.displayTitle, isCurrent: state.path.isEmpty) {
                            Task { await state.navigateToBreadcrumb(index: nil) }
                        }
                        ForEach(Array(state.path.enumerated()), id: \.offset) { index, crumb in
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.tertiary)
                            breadcrumbButton(crumb.name,
                                             isCurrent: index == state.path.count - 1) {
                                Task { await state.navigateToBreadcrumb(index: index) }
                            }
                        }
                    } else {
                        Text(tr("未选择存储"))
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
                .truncationMode(.middle)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isCurrent ? SWTheme.accent.opacity(0.18) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .disabled(state.isBusyOperation)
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
                          enabled: state.canCreateFolderCurrent) {
                state.beginCreateFolder()
            }
            toolbarButton(tr("上传"), symbol: "arrow.up.doc",
                          enabled: state.canUploadCurrent, isPrimary: true) {
                openUploadPanel()
            }
            toolbarButton(tr("下载"), symbol: "arrow.down.doc",
                          enabled: state.canDownloadSelection) {
                openDownloadPanel(items: state.selectedItems)
            }
            toolbarButton(tr("改名"), symbol: "pencil",
                          enabled: state.canRenameSelection) {
                if let item = state.selectedItems.first {
                    state.beginRename(item)
                }
            }
            toolbarButton(tr("删除"), symbol: "trash",
                          enabled: state.canDeleteSelection, isDestructive: true) {
                let items = state.selectedItems
                Task { await state.requestDelete(items: items) }
            }
            // 横向 ScrollView 里 Spacer 会把右侧控件顶出可视区，
            // 用固定间隔代替，窄窗口靠滚动看全。
            Color.clear.frame(width: 16, height: 1)
            Toggle(tr("显示隐藏文件"), isOn: $state.showHiddenFiles)
                .toggleStyle(.switch)
                .font(.system(size: 13))
                .help(Text(tr("显示点开头的隐藏文件和文件夹（多为 Mac 留下的系统目录）")))
            if state.isListing {
                ProgressView().controlSize(.small)
                Text(trf("列举中…已 {0} 条", state.listingCount))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            } else if state.isConnected {
                Text(selectionSummary)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        }
        .frame(height: 50)
    }

    private var selectionSummary: String {
        if state.selectedVisibleCount == 0 {
            return trf("{0} 项", state.visibleItems.count)
        }
        return trf("已选 {0} 项", state.selectedVisibleCount)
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
                        .fill(isPrimary && enabled ? SWTheme.accent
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
        .foregroundStyle(isPrimary && enabled ? Color.white
                         : isDestructive && enabled ? SWTheme.danger
                         : enabled ? SWTheme.textPrimary : SWTheme.textTertiary)
        .disabled(!enabled)
    }

    private func hintBanner(_ hint: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
            Text(hint)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(SWTheme.warning.opacity(0.10))
    }

    /// 上传提示横幅：info 蓝、warning 橙，文字都不用
    /// 红色——提示不是错误，红色只留给 errorBanner。
    private func uploadNoticeBanner(
        _ notice: MTPFileManagerState.UploadNotice
    ) -> some View {
        let isWarning = notice.level == .warning
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isWarning
                  ? "exclamationmark.triangle.fill"
                  : "info.circle.fill")
                .foregroundStyle(isWarning ? .orange : SWTheme.accent)
            Text(notice.message)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                state.uploadNotice = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background((isWarning ? SWTheme.warning : SWTheme.accent)
            .opacity(0.10))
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

    /// 表头小字贴顶，列宽与文件行严格对齐，名称列弹性占满剩余宽。
    private var listHeader: some View {
        HStack(spacing: 10) {
            selectAllCheckbox
            Color.clear.frame(width: 30, height: 1)
            sortHeaderButton(tr("名称"), field: .name)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortHeaderButton(tr("大小"), field: .size)
                .frame(width: 76, alignment: .trailing)
            Text(tr("修改时间"))
                .frame(width: 118, alignment: .leading)
            Text(tr("类型"))
                .frame(width: 64, alignment: .leading)
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.secondary)
        // 文件行实际左内边距 = 列表 6 + 行内 12，表头对齐到 18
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
                                 ? SWTheme.textTertiary : SWTheme.accent)
                .font(.system(size: 16))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.selectableVisibleItems.isEmpty || state.isBusyOperation)
        .help(state.visibleSelectionState == .all ? tr("取消全选") : tr("全选"))
    }

    private func sortHeaderButton(_ title: String,
                                  field: MTPFileManagerState.SortField) -> some View {
        Button {
            state.setSort(field)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if state.sortField == field {
                    Image(systemName: state.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10))
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var fileList: some View {
        ZStack {
            if state.phase != .connected {
                disconnectedState
            } else if state.visibleItems.isEmpty && !state.isListing {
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
                .opacity(isDropTargeted && state.canUploadCurrent ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .coordinateSpace(name: "mtpFileDropArea")
        .onPreferenceChange(DropRowFramePreferenceKey.self) { frames in
            if frames != dropRowFrames { dropRowFrames = frames }
        }
        .onDrop(of: [.fileURL], delegate: FileURLDropDelegate(
            isTargeted: $isDropTargeted,
            // 只读/受限分区也接收拖放：upload() 会给出
            // 限制说明横幅，绝不拖进去没反应。
            isEnabled: { state.isConnected },
            onLocationChanged: { location in
                updateDropFolder(at: location)
            },
            makeDropHandler: { location in
                // 松手当刻快照完整目标（存储/路径/parentID/代次）：
                // 异步读 URL 期间滚动、过滤、导航都不改落点。
                let target = state.uploadTargetSnapshot(
                    toFolder: dropFolder(at: location))
                return { urls in
                    guard let target else {
                        state.logDiagnostic(tr("拖放失败：未连接 Switch。"),
                                            level: .error)
                        return
                    }
                    handleDrop(urls: urls, target: target)
                }
            },
            onDiagnostic: { message in state.logDiagnostic(message, level: .error) }) { urls in
            // 无落点信息的兜底路径同样在当刻快照当前目录目标。
            guard let target = state.uploadTargetSnapshot(toFolder: nil) else {
                state.logDiagnostic(tr("拖放失败：未连接 Switch。"),
                                    level: .error)
                return
            }
            handleDrop(urls: urls, target: target)
        })
        .contextMenu {
            Button(tr("新建文件夹")) { state.beginCreateFolder() }
                .disabled(!state.canCreateFolderCurrent)
            Button(tr("上传到此处…")) { openUploadPanel() }
                .disabled(!state.canUploadCurrent)
            Divider()
            Button(tr("刷新")) { Task { await state.refresh() } }
                .disabled(!state.isConnected || state.isBusyOperation)
        }
    }

    private var disconnectedState: some View {
        VStack(spacing: 12) {
            Image(systemName: "cable.connector")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(connectionTitle)
                .font(.system(size: 17, weight: .semibold))
            Text(dbiTitleModeSetupHint + "\n"
                + tr("在 Switch 上打开 DBI，启动 MTP 连接（Run MTP responder），\n用 USB 数据线连接后点下面的连接按钮。\n连接后可浏览全部存储分区，传金手指、存档、相册等文件。"))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if state.phase == .connecting {
                ProgressView()
            } else {
                Button(connectButtonTitle) {
                    Task { await state.connect() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            if state.canUploadCurrent {
                Text(tr("把文件拖到这里即可上传到当前目录"))
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            .strokeBorder(SWTheme.accent, lineWidth: 2)
            .background(SWTheme.accent.opacity(0.08))
            .overlay {
                let folder = dropFolderID.flatMap { id in
                    state.visibleItems.first { $0.id == id }
                }
                VStack(spacing: 8) {
                    Image(systemName: "arrow.up.doc.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(SWTheme.accent)
                    Text(trf("上传到 {0}", uploadPath(toFolder: folder)))
                        .font(.system(size: 17, weight: .semibold))
                }
                .padding(16)
                .background(SWTheme.elevated, in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(8)
            .allowsHitTesting(false)
    }

    private func isPlaceholder(_ item: MTPDaemonItem) -> Bool {
        (state.currentStorage?.isInstallEntrance ?? false)
            && item.name.hasPrefix("Place ")
    }

    private func fileRow(_ item: MTPDaemonItem, isAlternate: Bool = false) -> some View {
        let isSelected = state.selection.contains(item.id)
        let placeholder = isPlaceholder(item)
        return HStack(spacing: 10) {
            Button {
                guard !placeholder else { return }
                state.toggleCheckboxSelection(item)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? SWTheme.accent : SWTheme.textTertiary)
                    .font(.system(size: 16))
                    .frame(width: 18, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(placeholder)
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
                    .foregroundStyle(placeholder || item.name.hasPrefix(".")
                                         ? .tertiary : .primary)
                Text(item.isDirectory ? tr("文件夹") : trf("{0} 文件", typeText(item)))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) {
                // 标记右对齐靠大小列左侧，纵向成一列，不贴文件夹名；
                // 仅 SD 卡存储按相对根目录路径判定
                if state.currentStorage?.kind == .sdCard,
                   let hint = SDFolderHints.hint(
                       pathComponents: state.currentPathNames + [item.name],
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
                .fill(rowBackground(isSelected: isSelected, item: item,
                                    isAlternate: isAlternate))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(dropFolderID == item.id && item.isDirectory
                              ? SWTheme.accent : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !placeholder, !state.isBusyOperation else { return }
            if item.isDirectory {
                Task { await state.navigate(into: item) }
            } else if state.canDownloadSelection || state.currentStorage?.canDownload == true {
                state.selection = [item.id]
                openDownloadPanel(items: [item])
            }
        }
        .onTapGesture(count: 1) {
            guard !placeholder else { return }
            let extend = NSEvent.modifierFlags.contains(.command)
            state.toggleSelection(item, extend: extend)
        }
        .background {
            if item.isDirectory, state.canUpload(toFolder: item) {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: DropRowFramePreferenceKey.self,
                        value: [String(item.id):
                                    geometry.frame(in: .named("mtpFileDropArea"))])
                }
            }
        }
        .contextMenu {
            if item.isDirectory {
                Button(tr("打开")) { Task { await state.navigate(into: item) } }
                    .disabled(state.isBusyOperation || state.isUploadQueueActive)
                Button(tr("上传到此文件夹…")) { openUploadPanel(toFolder: item) }
                    .disabled(!state.canUpload(toFolder: item))
            }
            Button(tr("下载…")) {
                let items = contextMenuItems(for: item)
                openDownloadPanel(items: items)
            }
            .disabled(!(state.currentStorage?.canDownload ?? false)
                      || placeholder || state.isBusyOperation
                      || state.isUploadQueueActive)
            Button(tr("重命名")) { state.beginRename(item) }
                .disabled(!(state.currentStorage?.canRename(path: state.currentPathNames) ?? false)
                          || placeholder || state.isBusyOperation
                          || state.isUploadQueueActive)
            Divider()
            Button(tr("删除"), role: .destructive) {
                let items = contextMenuItems(for: item)
                Task { await state.requestDelete(items: items) }
            }
            .disabled(!(state.currentStorage?.canDelete(path: state.currentPathNames) ?? false)
                      || placeholder || state.isBusyOperation
                      || state.isUploadQueueActive)
        }
    }

    /// 右键菜单作用范围：只作用于右键这一项，并把它设为唯一
    /// 选中。绝不扩大到全部选中——选中里可能含已被隐藏开关/
    /// 过滤挡住看不见的条目、手动勾的 emuMMC 等保留文件夹，
    /// 右键删/下载不该连带它们。多选批量删/下载走工具栏按钮
    /// （明确作用于选中，删除弹窗逐个列名确认）。
    private func contextMenuItems(for item: MTPDaemonItem) -> [MTPDaemonItem] {
        state.selection = [item.id]
        return [item]
    }

    private func rowBackground(isSelected: Bool, item: MTPDaemonItem,
                               isAlternate: Bool = false) -> Color {
        if isSelected { return SWTheme.accent.opacity(0.18) }
        if dropFolderID == item.id, item.isDirectory {
            return SWTheme.accent.opacity(0.10)
        }
        return isAlternate ? SWTheme.rowAlternate : Color.clear
    }

    private func dropFolder(at location: CGPoint) -> MTPDaemonItem? {
        guard let key = FileURLDropDelegate.rowKey(at: location,
                                                   frames: dropRowFrames),
              let id = UInt32(key)
        else { return nil }
        return state.visibleItems.first {
            $0.isDirectory && $0.id == id && state.canUpload(toFolder: $0)
        }
    }

    private func updateDropFolder(at location: CGPoint?) {
        let folderID = location.flatMap { dropFolder(at: $0)?.id }
        if folderID != dropFolderID { dropFolderID = folderID }
    }

    private func rowSymbol(_ item: MTPDaemonItem) -> String {
        if item.isDirectory { return "folder.fill" }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "nsp", "nsz", "xci", "xcz": return "gamecontroller.fill"
        case "jpg", "jpeg", "png", "mp4", "mov": return "photo"
        case "txt", "log", "ini", "json", "xml": return "doc.text"
        case "zip", "rar", "7z": return "doc.zipper"
        default: return "doc"
        }
    }

    private func typeText(_ item: MTPDaemonItem) -> String {
        if item.isDirectory { return tr("文件夹") }
        let ext = (item.name as NSString).pathExtension
        return ext.isEmpty ? tr("文件") : ext.uppercased()
    }

    private func modificationText(_ item: MTPDaemonItem) -> String {
        guard item.modificationDate > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(item.modificationDate))
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// 上传队列：逐项显示等待/传输中/完成/失败，失败继续下一个。
    private var uploadQueuePanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(trf("上传队列（{0}）", state.uploadQueue.count))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if !state.isUploadQueueActive {
                    Button(tr("清除队列")) { state.clearUploadQueue() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.uploadQueue) { item in
                        HStack(spacing: 8) {
                            Image(systemName: queueIcon(item.status))
                                .foregroundStyle(queueColor(item.status))
                                .frame(width: 16)
                            Text(item.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if item.size > 0 {
                                Text(formatBytes(item.size))
                                    .foregroundStyle(.secondary)
                            }
                            Text(queueStatusText(item.status))
                                .foregroundStyle(queueColor(item.status))
                                .frame(width: 72, alignment: .trailing)
                        }
                        .font(.system(size: 13))
                    }
                }
            }
            .frame(maxHeight: 132)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(SWTheme.elevated.opacity(0.45))
    }

    private func queueIcon(
        _ status: MTPFileManagerState.UploadQueueItem.Status) -> String {
        switch status {
        case .waiting: return "clock"
        case .transferring: return "arrow.up.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "forward.circle.fill"
        case .cancelled: return "minus.circle.fill"
        }
    }

    private func queueColor(
        _ status: MTPFileManagerState.UploadQueueItem.Status) -> Color {
        switch status {
        case .waiting: return .secondary
        case .transferring: return SWTheme.accent
        case .done: return .green
        case .failed: return .red
        case .skipped, .cancelled: return .orange
        }
    }

    private func queueStatusText(
        _ status: MTPFileManagerState.UploadQueueItem.Status) -> String {
        switch status {
        case .waiting: return tr("等待上传")
        case .transferring: return tr("正在上传")
        case .done: return tr("上传完成")
        case .failed: return tr("上传失败")
        case .skipped: return tr("已跳过")
        case .cancelled: return tr("已取消")
        }
    }

    private var expandingUploadBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(trf("正在准备 {0}…", tr("上传")))
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(SWTheme.accent)
                    .scaleEffect(y: 1.8)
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

    private func transferBar(_ transfer: MTPFileManagerState.TransferState) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(transfer.title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: transfer.fraction)
                    .progressViewStyle(.linear)
                    .tint(SWTheme.accent)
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

    private func transferDetail(_ transfer: MTPFileManagerState.TransferState) -> String {
        // TimelineView 每秒重绘：平均速度与已用时实时走，不等进度回调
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
        if total >= 3600 {
            return trf("{0} 小时 {1} 分", total / 3600, total % 3600 / 60)
        }
        if total >= 60 {
            return trf("{0} 分 {1} 秒", total / 60, total % 60)
        }
        return trf("{0} 秒", total)
    }

    // MARK: - 文件面板与拖放

    private func uploadPath(toFolder folder: MTPDaemonItem?) -> String {
        let path = state.currentPathDisplay
        guard let folder else { return path }
        return path + (path.hasSuffix("/") ? "" : "/") + folder.name
    }

    private func openUploadPanel(toFolder folder: MTPDaemonItem? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = trf("选择要上传到 {0} 的文件或文件夹", uploadPath(toFolder: folder))
        panel.prompt = tr("上传")
        let target = state.uploadTargetSnapshot(toFolder: folder)
        presentPanel(panel) { urls in
            guard let target else { return }
            Task { await state.upload(urls: urls, target: target) }
        }
    }

    private func openDownloadPanel(items: [MTPDaemonItem]) {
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

    private func handleDrop(urls: [URL],
                            target: MTPFileManagerState.UploadTargetSnapshot) {
        Task { await state.upload(urls: urls, target: target) }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    // MARK: - 居中弹窗（反馈在弹窗内，不用原生 prompt/confirm）

    @ViewBuilder
    /// 弹窗由 ContentView 挂到主窗口层 overlay，居中于整个窗口，
    /// 不在本页内容区（日志栏左侧、标题栏下方）内居中。
    var dialogOverlay: some View {
        if state.namePrompt != nil || state.deletePrompt != nil
            || state.conflictPrompt != nil || state.confirmPrompt != nil
            || state.cancelTransferPrompt || state.uploadSummaryPrompt != nil {
            ZStack {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                dialogCard
                    .frame(width: 440)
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
                       value: state.confirmPrompt == nil)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.cancelTransferPrompt)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: state.uploadSummaryPrompt == nil)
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
        } else if let prompt = state.confirmPrompt {
            confirmDialog(prompt)
        } else if state.cancelTransferPrompt {
            cancelTransferDialog
        } else if let summary = state.uploadSummaryPrompt {
            uploadSummaryDialog(summary)
        }
    }

    private func uploadSummaryDialog(
        _ summary: MTPFileManagerState.UploadSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("上传结束"),
                  systemImage: summary.failed > 0
                      ? "exclamationmark.triangle.fill"
                      : "checkmark.circle.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(summary.failed > 0 ? .orange : .green)
            Text(trf("成功 {0} 个，失败 {1} 个，跳过 {2} 个。",
                     summary.succeeded, summary.failed, summary.skipped))
                .font(.system(size: 15))
            if summary.cancelled > 0 {
                Text(trf("已取消 {0} 个。", summary.cancelled))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            if !summary.failedNames.isEmpty {
                Text(tr("失败的文件："))
                    .font(.system(size: 15, weight: .semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(summary.failedNames.enumerated()),
                                id: \.offset) { _, name in
                            Label(name, systemImage: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(.red)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            if summary.showTitleModeHint {
                Label(dbiTitleModeFailureHint,
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("关闭")) { state.dismissUploadSummary() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }

    private func nameDialog(_ prompt: MTPFileManagerState.NamePrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.system(size: 17, weight: .semibold))
            GlowTextField(
                placeholder: prompt.title == tr("新建文件夹") ? tr("文件夹名称") : tr("新名称"),
                text: Binding(
                    get: { state.namePrompt?.text ?? "" },
                    set: { state.namePrompt?.text = $0 }),
                onSubmit: { Task { await state.submitNamePrompt() } })
            if let error = prompt.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { state.cancelNamePrompt() }
                    .disabled(prompt.isWorking)
                Button(prompt.title == tr("新建文件夹") ? tr("新建") : tr("重命名")) {
                    Task { await state.submitNamePrompt() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(prompt.isWorking
                          || prompt.text.trimmingCharacters(in: .whitespaces).isEmpty)
                if prompt.isWorking {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(20)
    }

    private func deleteDialog(_ prompt: MTPFileManagerState.DeletePrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("删除确认"))
                .font(.system(size: 17, weight: .semibold))
            switch prompt.phase {
            case .scanning:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(tr("正在统计要删除的内容…"))
                        .foregroundStyle(.secondary)
                }
            case .confirm:
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView {
                        Text(deleteSummary(prompt))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    ForEach(SDCardKeepHint.deleteWarnings(
                        names: prompt.items.map(\.name),
                        isRoot: state.path.isEmpty
                            && state.currentStorage?.kind == .sdCard),
                            id: \.self) { warning in
                        Label(warning,
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SWTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if state.currentStorage?.kind == .saves {
                        Label(tr("这是存档区：删除即删存档，游戏名与账号见上方路径。建议先下载备份。"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(tr("远程删除立即生效，没有回收站。"))
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            case .deleting:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(trf("正在删除…已删除 {0} 项", prompt.deletedCount))
                            .foregroundStyle(.secondary)
                    }
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                switch prompt.phase {
                case .confirm:
                    Button(tr("取消")) { state.cancelDeletePrompt() }
                        .keyboardShortcut(.cancelAction)
                    Button(tr("删除"), role: .destructive) {
                        Task { await state.confirmDelete() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                case .deleting:
                    Button(tr("停止删除")) { state.cancelDeletePrompt() }
                case .scanning:
                    Button(tr("取消")) { state.cancelDeletePrompt() }
                case .failed:
                    Button(tr("关闭")) { state.cancelDeletePrompt() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(20)
    }

    private func deleteSummary(_ prompt: MTPFileManagerState.DeletePrompt) -> String {
        let names = prompt.items.map(\.name).joined(separator: "、")
        var parts: [String] = []
        if prompt.fileCount > 0 { parts.append(trf("{0} 个文件", prompt.fileCount)) }
        if prompt.folderCount > 0 { parts.append(trf("{0} 个文件夹", prompt.folderCount)) }
        let counts = parts.isEmpty ? tr("0 项") : parts.joined(separator: "、")
        return trf("将删除 {0}：共 {1}，合计 {2}。", names, counts, formatBytes(prompt.totalBytes))
    }

    private func conflictDialog(_ prompt: MTPFileManagerState.ConflictPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("文件已存在"))
                .font(.system(size: 17, weight: .semibold))
            Text(trf("「{0}」在目标目录已有同名文件。DBI 不支持直接覆盖，替换会先删除旧文件再上传新文件；若上传失败，旧文件已经没了。", prompt.fileName))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                conflictInfoCard(title: tr("现有文件"), size: prompt.existingSize)
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                conflictInfoCard(title: tr("新文件"), size: prompt.newSize)
            }
            Toggle(tr("应用于本次全部冲突"), isOn: Binding(
                get: { state.conflictPrompt?.applyToAll ?? false },
                set: { state.conflictPrompt?.applyToAll = $0 }))
                .font(.system(size: 15))
            HStack {
                Button(tr("停止上传")) { state.resolveConflict(.stop) }
                Spacer()
                Button(tr("跳过")) { state.resolveConflict(.skip) }
                Button(tr("保留两者")) { state.resolveConflict(.keepBoth) }
                Button(tr("替换"), role: .destructive) { state.resolveConflict(.replace) }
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
            Text(tr("修改时间 —"))
                .font(.system(size: 14))
                .foregroundStyle(.tertiary)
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
            Text(tr("确定取消当前传输吗？Switch 那边会停止，已传的部分不保留，取消后回到正常浏览。"))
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

    private func confirmDialog(_ prompt: MTPFileManagerState.ConfirmPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title)
                .font(.system(size: 17, weight: .semibold))
            Text(prompt.message)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("取消")) { state.resolveConfirm(false) }
                Button(prompt.confirmTitle,
                       role: prompt.isDestructive ? .destructive : nil) {
                    state.resolveConfirm(true)
                }
                .buttonStyle(.borderedProminent)
                .tint(prompt.isDestructive ? .red : .accentColor)
            }
        }
        .padding(20)
    }
}

/// 圆角 + 聚焦柔光描边的输入框（深色模式跟随系统）。
struct GlowTextField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced: Bool = false
    var onSubmit: (() -> Void)?
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(monospaced ? .system(.body, design: .monospaced) : .system(size: 15))
            .foregroundStyle(SWTheme.textPrimary)
            .focused($isFocused)
            .onSubmit { onSubmit?() }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(SWTheme.panel,
                        in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(isFocused ? SWTheme.accent : SWTheme.border,
                                  lineWidth: isFocused ? 1.5 : 1)
            )
            .shadow(color: isFocused ? SWTheme.accent.opacity(0.40) : .clear,
                    radius: isFocused ? 5 : 0)
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}
