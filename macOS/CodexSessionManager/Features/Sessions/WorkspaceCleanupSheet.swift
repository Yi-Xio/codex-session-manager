import SwiftUI
import SessionCore

struct WorkspaceCleanupSheet: View {
    private enum Phase { case checking, confirming, blocked, running, finished }

    let state: SessionBrowserModel.WorkspaceCleanupPresentation
    let confirm: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsProjects = false

    var body: some View {
        let (phase, title, path) = heading
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: path)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(path)
            }
            .frame(height: 62, alignment: .topLeading)

            ZStack(alignment: .topLeading) {
                content
                    .id(phase)
                    .transition(.opacity)
            }
            .frame(height: 188, alignment: .topLeading)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: phase)

            actions
                .frame(maxWidth: .infinity, alignment: .trailing)
                .frame(height: 26)
        }
        .padding(24)
        .frame(width: 560)
    }

    private var heading: (Phase, LocalizedStringKey, String) {
        switch state {
        case .checking(let path, _):
            (.checking, "删除工作区会话", path)
        case .confirming(let request):
            (.confirming, "永久删除工作区会话？", request.path)
        case .blocked(let path, _, _):
            (.blocked, "无法删除工作区会话", path)
        case .running(let path):
            (.running, "删除工作区会话", path)
        case .finished(let path, let result, _):
            (.finished, result.stopReason == nil ? "工作区会话已删除"
                : result.items.isEmpty ? "工作区清理未执行" : "工作区清理已停止", path)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .checking:
            progress("正在核对会话…")
        case .confirming(let request):
            confirmation(request)
        case .blocked(let path, let reasons, let preview):
            blocked(at: path, reasons: reasons, preview: preview)
        case .running:
            progress("正在清理工作区会话…")
        case .finished(_, let result, let catalogRefreshFailed):
            outcome(result, catalogRefreshFailed: catalogRefreshFailed)
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .checking:
            cancelButton
        case .confirming:
            HStack {
                cancelButton
                Button(role: .destructive, action: confirm) {
                    Text("永久删除").foregroundStyle(Color(nsColor: .systemRed))
                }
            }
        case .blocked:
            closeButton
        case .running:
            Color.clear.accessibilityHidden(true)
        case .finished(_, let result, _) where result.stopReason != nil && result.items.isEmpty:
            closeButton
        case .finished:
            Button("确定", action: dismiss).keyboardShortcut(.defaultAction)
        }
    }

    private func progress(_ title: LocalizedStringKey) -> some View {
        OperationProgressView(title: Text(title))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cancelButton: some View {
        Button("取消", role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
    }

    private func confirmation(_ request: WorkspaceCleanupRequest) -> some View {
        let preview = request.preview
        let subAgentCount = preview.subAgentCount
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("将删除的会话（\(preview.sessions.count)）")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if subAgentCount > 0 {
                    Text("另有子代理 \(subAgentCount) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            details { scope(preview) }
                .frame(maxHeight: .infinity, alignment: .topLeading)

            VStack(alignment: .leading, spacing: 4) {
                Text("删除后无法撤销").fontWeight(.medium)
                Text("Codex 项目记录、工作区目录和文件会保留")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func blocked(
        at path: String, reasons: [SessionBrowserModel.WorkspaceCleanupBlocker], preview: WorkspaceCleanupPreview?
    ) -> some View {
        details {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(reasons) { reason in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: reason.message).fontWeight(.medium)
                            ForEach(reason.sessions) { session in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: session.displayTitle).lineLimit(2)
                                    if session.directory != path {
                                        Text(verbatim: session.directory)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .accessibilityElement(children: .combine)
                                .help(Text(verbatim: "\(session.directory)\n\(session.id)"))
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let preview {
                scope(preview, sessionTitle: "涉及的会话（\(preview.sessions.count)）")
            }
        }
    }

    private func details<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let content = VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
    }

    @ViewBuilder
    private func scope(_ preview: WorkspaceCleanupPreview, sessionTitle: LocalizedStringKey? = nil) -> some View {
        if !preview.sessions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let sessionTitle {
                    Text(sessionTitle).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                }
                sessionRows(preview)
            }
        }
        if !preview.projects.isEmpty {
            DisclosureGroup("保留的 Codex 项目（\(preview.projects.count)）", isExpanded: $showsProjects) {
                projectRows(preview.projects)
            }
            .font(.callout)
        }
        if preview.issues.contains(.projectsUnconfirmed) {
            Text(verbatim: WorkspaceCleanupPreview.Issue.projectsUnconfirmed.message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func sessionRows(_ preview: WorkspaceCleanupPreview) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(preview.sessions) { session in
                if session.id != preview.sessions.first?.id {
                    Divider().padding(.horizontal, 12)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: session.displayTitle)
                        .lineLimit(2)
                    let children = preview.descendants[session.id, default: []].count
                    if session.isArchived || session.attachedToID != nil || children > 0 {
                        HStack(spacing: 8) {
                            if session.isArchived { Text("已归档") }
                            if session.attachedToID != nil { Text("附属会话") }
                            if children > 0 { Text("关联子代理 \(children) 个") }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .help(session.displayTitle)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
    }

    private func projectRows(_ projects: [WorkspaceCleanupPreview.Project]) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(projects) { project in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: project.name).lineLimit(1)
                    Text(project.disposition.message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 6)
        .padding(.leading, 14)
    }

    private func outcome(_ result: WorkspaceCleanupResult, catalogRefreshFailed: Bool) -> some View {
        let removed = result.items.filter { $0.status == .removed }
        let remaining = result.items.filter { $0.status == .remaining }
        let unconfirmed = result.items.filter { $0.status == .unconfirmed }
        let disambiguatingIDs = result.disambiguatingIDs
        return VStack(alignment: .leading, spacing: 8) {
            if !result.items.isEmpty {
                HStack(spacing: 12) {
                    Text("已删除 \(removed.count) 条")
                    if result.stopReason != nil {
                        Text("仍保留 \(remaining.count) 条")
                        Text("待确认 \(unconfirmed.count) 条")
                    }
                }
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                if result.items.contains(where: { $0.session.isSubAgentSession }) {
                    Text("数量包含子代理").font(.caption).foregroundStyle(.secondary)
                }
            }
            details {
                if let reason = result.stopReason { Text(verbatim: reason) }
                if catalogRefreshFailed {
                    Text(verbatim: SessionBrowserModel.operationRefreshWarning)
                        .foregroundStyle(.secondary)
                }
                items(removed, titled: result.stopReason == nil ? nil : "已删除", ids: disambiguatingIDs)
                items(remaining, titled: "仍保留", ids: disambiguatingIDs)
                items(unconfirmed, titled: "待确认", ids: disambiguatingIDs)
            }
        }
    }

    private var closeButton: some View {
        Button("关闭", role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
    }

    @ViewBuilder
    private func items(
        _ items: [WorkspaceCleanupResult.Item], titled title: LocalizedStringKey?, ids: [Session.ID: String]
    ) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let title { Text(title).fontWeight(.semibold) }
                ForEach(items.filter { !$0.session.isSubAgentSession }) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.session.displayTitle)
                        if let id = ids[item.id] {
                            Text(verbatim: id)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Text(verbatim: item.id))
                                .help(Text(verbatim: item.id))
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                let children = items.count(where: { $0.session.isSubAgentSession })
                if children > 0 {
                    Text("子代理 \(children) 个").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private extension WorkspaceCleanupPreview.Project.Disposition {
    var message: LocalizedStringKey {
        switch self {
        case .outsideRoot: "包含其他工作区的根路径"
        case .outsideMember: "包含其他工作区的会话"
        case .retainedMember: "包含清理范围以外的会话"
        case .unconfirmed: "项目归属无法确认"
        }
    }
}
