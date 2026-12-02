import SwiftUI
import SessionCore

struct WorkspaceDetailView: View {
    let directory: SessionCatalog.Directory
    let categoryName: String
    let canOpenCleanup: Bool
    let openCleanup: () -> Void

    var body: some View {
        BrowserDetailPane(selection: .workspace(directory.id), restriction: nil) {
            VStack(alignment: .leading, spacing: 10) {
                if directory.availability == .missing {
                    Text("工作区不可用")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: directory.name)
                    .font(.largeTitle.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
        } rows: {
            DetailMetadataRow("分类") {
                Text(verbatim: categoryName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(categoryName)
            }
            Divider()
            DetailMetadataRow("工作区") {
                Text(verbatim: directory.path)
                    .textSelection(.enabled)
            }
            Divider()
            DetailMetadataRow("会话数") {
                Text(directory.sessions.count, format: .number)
            }
        } actions: {
            Button("删除", systemImage: "trash", role: .destructive, action: openCleanup)
                .disabled(!canOpenCleanup)
                .help("删除工作区的 Codex 会话")
                .accessibilityLabel("删除工作区的 Codex 会话")
        }
    }
}
