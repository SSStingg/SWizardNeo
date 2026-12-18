import SwiftUI
import Localization
import Installer

struct FileListView: View {
    let files: [TransferProgress.FileProgress]

    var body: some View {
        if files.isEmpty {
            ContentUnavailableView(
                tr("队列中没有文件"),
                systemImage: "tray",
                description: Text(tr("把游戏文件拖到上方开始"))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(files) { file in
                        FileRowView(file: file)
                    }
                }
                .padding(10)
            }
        }
    }
}
