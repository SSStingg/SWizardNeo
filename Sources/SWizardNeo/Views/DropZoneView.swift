import SwiftUI
import Localization
import AppKit
import UniformTypeIdentifiers

struct DropZoneView: View {
    let onDrop: ([URL]) -> Void
    @State private var isTargeted = false

    var body: some View {
        dropArea
            .contentShape(Rectangle())
            .onTapGesture { openFilePicker() }
            .onDrop(of: [.fileURL],
                    delegate: FileURLDropDelegate(isTargeted: $isTargeted) { urls in
                        handleDrop(urls: urls)
                    })
    }

    private var dropArea: some View {
        RoundedRectangle(cornerRadius: SWTheme.cardRadius)
            .strokeBorder(
                isTargeted ? SWTheme.accent : SWTheme.border,
                style: StrokeStyle(lineWidth: 2, dash: [8, 4])
            )
            .background(
                RoundedRectangle(cornerRadius: SWTheme.cardRadius)
                    .fill(isTargeted ? SWTheme.accent.opacity(0.10) : SWTheme.panel)
            )
            .overlay { dropLabel }
            .shadow(color: isTargeted ? SWTheme.accent.opacity(0.35) : .clear,
                    radius: isTargeted ? 12 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.85),
                       value: isTargeted)
    }

    private var dropLabel: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(isTargeted ? SWTheme.accent
                                 : SWTheme.textSecondary)
                .frame(width: 72, height: 72)
                .background(
                    (isTargeted ? SWTheme.accent : SWTheme.textSecondary)
                        .opacity(0.14),
                    in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        (isTargeted ? SWTheme.accent : SWTheme.border)
                            .opacity(0.5),
                        lineWidth: 1)
                )
                .scaleEffect(isTargeted ? 1.08 : 1)
            Text(tr("把 .nsp / .xci 文件拖到这里"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(SWTheme.textPrimary)
            Button(tr("或浏览选择…")) { openFilePicker() }
                .buttonStyle(.plain)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(SWTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(SWTheme.accent.opacity(0.12), in: Capsule())
                .overlay(Capsule().strokeBorder(
                    SWTheme.accent.opacity(0.4), lineWidth: 1))
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = DropFileFilter.supportedExtensions.compactMap {
            UTType(filenameExtension: $0)
        }
        panel.message = tr("选择要安装的游戏文件")

        let handler = onDrop
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            let urls = panel.urls.filter {
                DropFileFilter.supportedExtensions.contains($0.pathExtension.lowercased())
            }
            if !urls.isEmpty { handler(urls) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func handleDrop(urls: [URL]) {
        let supported = urls.filter {
            DropFileFilter.supportedExtensions.contains($0.pathExtension.lowercased())
        }
        if !supported.isEmpty { onDrop(supported) }
    }
}

/// 访达拖放统一代理。
///
/// 根因：简化版 `onDrop(of:isTargeted:perform:)` 只接受拷贝操作；
/// 从访达拖同一卷内的文件时系统默认提出「移动」，目标直接拒绝，
/// 表现为拖过去没高亮、没反应（Hekate SD 卡卷内拖文件必现）。
/// DropDelegate 在 dropUpdated 明确按拷贝接受，移动/拷贝都收，
/// 源文件不会被移走。
struct FileURLDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    var isEnabled: @MainActor @Sendable () -> Bool = { true }
    /// 拖拽位置变化（进入/移动传坐标，离开传 nil），
    /// 列表用它判断悬停在哪个文件夹行上。
    var onLocationChanged: @MainActor @Sendable (CGPoint?) -> Void = { _ in }
    /// 带落点坐标的放下回调；设置后优先于 onDropURLs。
    var onDropURLsAtLocation: (@MainActor @Sendable ([URL], CGPoint) -> Void)? = nil
    /// 拖放诊断（读不到 URL 等），接活动日志，绝不无声失败。
    var onDiagnostic: @MainActor @Sendable (String) -> Void = { _ in }
    let onDropURLs: @MainActor @Sendable ([URL]) -> Void

    /// 落点命中的行键（行框字典由列表上报），纯逻辑可测。
    static func rowKey(at location: CGPoint,
                       frames: [String: CGRect]) -> String? {
        frames.first { $0.value.contains(location) }?.key
    }

    /// 拖拽操作提案：可用时一律按拷贝接受。
    static func proposal(enabled: Bool) -> DropProposal {
        DropProposal(operation: enabled ? .copy : .forbidden)
    }

    func validateDrop(info: DropInfo) -> Bool {
        isEnabled() && info.hasItemsConforming(to: [.fileURL])
    }

    func dropEntered(info: DropInfo) {
        if isEnabled() {
            isTargeted = true
            onLocationChanged(info.location)
        }
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
        onLocationChanged(nil)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let enabled = isEnabled()
            && info.hasItemsConforming(to: [.fileURL])
        if enabled { onLocationChanged(info.location) }
        return Self.proposal(enabled: enabled)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard isEnabled() else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else {
            onDiagnostic(tr("拖放失败：没有读到文件（providers 为空）。"))
            return false
        }
        let handler = onDropURLs
        let diagnostic = onDiagnostic
        let locationHandler = onDropURLsAtLocation
        let location = info.location
        onLocationChanged(nil)
        // 松手当场从拖拽剪贴板同步读 file URL，不走
        // loadObject/loadDataRepresentation 异步承诺：访达拖放的
        // NSItemProvider 加载回调在真机上会一直不回来，拖拽影像
        // 飘在原地、程序转圈卡死。剪贴板里就是现成的 URL。
        let pasteboardURLs = Self.fileURLsFromDragPasteboard()
        if !pasteboardURLs.isEmpty {
            // 下一轮 runloop 再回调，让拖拽会话先结束、影像先消失，
            // 上传拷贝随后在后台跑，界面不卡。
            Task { @MainActor in
                if let locationHandler {
                    locationHandler(pasteboardURLs, location)
                } else {
                    handler(pasteboardURLs)
                }
            }
            return true
        }
        // 剪贴板读不到才退回 provider 加载，带超时兜底：
        // 回调不回来也绝不挂死，超时按失败复位。
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await Self.loadURL(from: provider) {
                    urls.append(url)
                }
            }
            guard !urls.isEmpty else {
                diagnostic(tr("拖放失败：剪贴板和 provider 都没读到文件路径，请改用「上传」按钮选择。"))
                return
            }
            if let locationHandler {
                locationHandler(urls, location)
            } else {
                handler(urls)
            }
        }
        return true
    }

    /// 从拖拽剪贴板同步读文件 URL（performDrop 当场可用）。
    static func fileURLsFromDragPasteboard() -> [URL] {
        let pasteboard = NSPasteboard(name: .drag)
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls
        }
        // 退回逐项解析 public.file-url 数据
        var urls: [URL] = []
        for item in pasteboard.pasteboardItems ?? [] {
            guard let data = item.data(
                forType: NSPasteboard.PasteboardType(UTType.fileURL.identifier)),
                  let url = parseFileURLData(data)
            else { continue }
            urls.append(url)
        }
        return urls
    }

    /// public.file-url 数据解析：可能是 URL 数据表示，也可能是
    /// 纯文本 file:// 串，两种都认。纯逻辑可测。
    static func parseFileURLData(_ data: Data) -> URL? {
        if let url = URL(dataRepresentation: data, relativeTo: nil),
           url.isFileURL {
            return url
        }
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text), url.isFileURL
        else { return nil }
        return url
    }

    /// provider 加载带 3 秒超时：回调不回来按失败返回，
    /// continuation 只 resume 一次，绝不挂死拖放。
    @MainActor
    static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce<URL?>(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                once.resume(nil)
            }
            _ = provider.loadDataRepresentation(
                forTypeIdentifier: UTType.fileURL.identifier,
                completionHandler: { data, _ in
                    once.resume(data.flatMap { parseFileURLData($0) })
                })
        }
    }
}

/// continuation 只 resume 一次的线程安全守卫（超时与回调竞速）。
final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// 文件夹行框上报：整个文件区只有一个拖放目标，
/// 靠落点坐标与行框求交判断拖到哪个文件夹。
/// 每行各挂 onDrop 会互相抢拖拽会话：文件行禁用时吞掉拖拽
/// 且不回退父级，表现为高亮闪 0.1 秒、基本识别不到。
struct DropRowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect],
                       nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
