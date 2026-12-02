import SwiftUI
import SessionCore

struct SessionDetailView: View {
    let entry: SessionCatalog.Directory.TreeRow.Entry
    let catalog: SessionCatalog
    let activity: Session.Activity
    let operationRestrictions: SessionBrowserModel.OperationRestrictions
    let chooseMigrationDirectory: () -> Void
    let confirmDeletion: () -> Void
    let selectRelatedSession: (SessionCatalog.Directory.TreeRow.Entry) -> Void

    var body: some View {
        let session = entry.session
        let restriction: SessionBrowserModel.OperationRestriction? = if session == nil {
            operationRestrictions.deletion
        } else if operationRestrictions.migration == .migrating || operationRestrictions.deletion == .deleting {
            nil
        } else if let deletion = operationRestrictions.deletion, deletion != .readOnly {
            deletion
        } else if let migration = operationRestrictions.migration, migration != .archived || operationRestrictions.deletion != nil {
            migration
        } else {
            nil
        }
        return BrowserDetailPane(selection: .tree(entry.id), restriction: restriction) {
            VStack(alignment: .leading, spacing: 10) {
                if session == nil || session?.isArchived == true {
                    Text(session == nil ? "不在索引中" : "已归档")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Text(verbatim: session?.displayTitle ?? entry.id.sessionID)
                        .font(session == nil ? .title2.monospaced().weight(.semibold) : .largeTitle.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    if session != nil {
                        SessionInUseIndicator()
                            .opacity(activity.isInUse ? 1 : 0)
                            .accessibilityHidden(!activity.isInUse)
                            .allowsHitTesting(activity.isInUse)
                    }
                }
            }
        } rows: {
            DetailMetadataRow(session == nil ? "所在分组" : "工作区") {
                Text(verbatim: entry.workspace)
                    .contentTransition(.opacity)
                    .textSelection(.enabled)
            }
            if let session {
                Divider()
                DetailMetadataRow("最近更新") {
                    Text(session.updatedAt, format: .dateTime.year().month().day().hour().minute())
                }
            }
            Divider()
            DetailMetadataRow("会话 ID") {
                Text(verbatim: entry.id.sessionID)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            if let session {
                relationRows(for: session)
            } else {
                let children = catalog.directChildren(of: entry.id, in: entry.workspace)
                relatedSessions("分叉会话", children.filter { $0.forkTreeParentID == entry.id.sessionID })
                relatedSessions("附属会话", children.filter { $0.attachedToID == entry.id.sessionID })
            }
        } actions: {
            SessionOperationButtons(
                restrictions: operationRestrictions,
                chooseMigrationDirectory: session == nil ? nil : chooseMigrationDirectory,
                confirmDeletion: confirmDeletion
            )
        }
    }

    @ViewBuilder
    private func relationRows(for session: Session) -> some View {
        if let source = session.forkTreeParentID, catalog.showsReference(to: source) {
            Divider()
            DetailMetadataRow("分叉自") { relatedSession(source) }
        }
        relatedSessions("分叉会话", catalog.forkChildrenByID[session.id] ?? [])
        if let ownerID = session.attachedToID, catalog.showsReference(to: ownerID) {
            Divider()
            DetailMetadataRow("所属会话") { relatedSession(ownerID) }
        }
    }

    @ViewBuilder
    private func relatedSessions(_ title: LocalizedStringKey, _ sessions: [Session]) -> some View {
        if !sessions.isEmpty {
            Divider()
            DetailMetadataRow(title) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sessions) { session in
                        relatedSession(session.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func relatedSession(_ id: Session.ID) -> some View {
        if let session = catalog.sessionsByID[id] {
            Button {
                selectRelatedSession(.session(session))
            } label: {
                if session.directory != entry.workspace {
                    Label {
                        Text(verbatim: session.displayTitle)
                    } icon: {
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .accessibilityHidden(true)
                    }
                    .help(session.directory)
                    .accessibilityHint(Text(verbatim: session.directory))
                } else {
                    Text(verbatim: session.displayTitle)
                }
            }
            .buttonStyle(.link)
        } else if let parent = catalog.entry(for: .missingParent(workspace: entry.workspace, parent: id)) {
            Button {
                selectRelatedSession(parent)
            } label: {
                Text(verbatim: id)
                    .font(.callout.monospaced())
            }
            .buttonStyle(.link)
        } else {
            Text(verbatim: id)
                .textSelection(.enabled)
        }
    }
}

struct SessionOperationButtons: View {
    let restrictions: SessionBrowserModel.OperationRestrictions
    let chooseMigrationDirectory: (() -> Void)?
    let confirmDeletion: () -> Void

    var body: some View {
        if let chooseMigrationDirectory {
            let hint = restrictions.migration?.message ?? "选择会话的新工作区"
            Button("迁移工作区", systemImage: "folder", action: chooseMigrationDirectory)
                .disabled(restrictions.migration != nil)
                .help(Text(hint))
                .accessibilityHint(Text(hint))
        }
        let hint = restrictions.deletionHint
        Button("删除", systemImage: "trash", role: .destructive, action: confirmDeletion)
            .disabled(restrictions.deletion != nil)
            .help(Text(hint))
            .accessibilityHint(Text(hint))
    }
}
