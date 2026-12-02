import SwiftUI
import UniformTypeIdentifiers
import SessionCore

struct SessionBrowserView: View {
    private typealias TreeRow = SessionCatalog.Directory.TreeRow

    private enum SidebarAction: Equatable {
        case fold(SidebarRow.ID)
        case assign(String, WorkspaceCategory.ID)
        case newCategory(String)
        case renameCategory(WorkspaceCategory.ID)
        case moveCategory(WorkspaceCategory.ID, WorkspaceCategory.ID, WorkspaceSidebarLayout.Placement)
        case moveWorkspace(String, String)
        case reveal(TreeRow.ID)
    }

    @Bindable var model: SessionBrowserModel
    let sourceLabel: LocalizedStringKey?

    @Binding private var isWindowStowed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage private var storedWorkspaceLayout: Data
    @State private var collapsedBranches: Set<TreeRow.ID> = []
    @State private var nearbyForkWorkspaces: [String] = []
    @State private var workspaceDrag: WorkspaceDrag?
    @State private var droppedWorkspace: (id: String, token: UUID)?
    @State private var sidebarFold: SidebarFold?
    @State private var pendingSidebarActions: [SidebarAction] = []
    @State private var sidebarReveal: SidebarViewport.Reveal?
    @State private var sidebarLayoutChange: SidebarViewport.LayoutChange?
    @State private var sidebarHeight: CGFloat = 0
    @State private var categoryNameEdit: WorkspaceCategoryNameSheet.Edit?
    @State private var categoryAssignmentNotice: String?
    @State private var isChoosingMigrationDirectory = false
    @State private var migrationSession: Session?
    private let minimumSidebarWidth: CGFloat = 360
    private let preferredSidebarWidth: CGFloat = 380

    init(
        model: SessionBrowserModel, sourceLabel: LocalizedStringKey?, workspaceLayoutKey: String,
        isWindowStowed: Binding<Bool> = .constant(false)
    ) {
        self.model = model
        self.sourceLabel = sourceLabel
        _isWindowStowed = isWindowStowed
        _storedWorkspaceLayout = AppStorage(wrappedValue: Data(), workspaceLayoutKey)
    }

    var body: some View {
        let request = model.loadRequest
        let progress = model.sessionOperationProgress
        let sidebarIsEmpty = if case .loaded(let catalog) = model.content { showsEmptySidebar(catalog) } else { false }
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                sidebarHeader
                    .padding(.horizontal, 18)
                    .padding(.top, 16)
                sidebarStatus
                    .padding(.horizontal, 18)
                    .padding(.top, 5)
                    .padding(.bottom, 6)
                sidebar
                    .animation(sidebarIsEmpty ? operationLayoutAnimation : nil, value: model.operationLayoutRevision)
            }
            .frame(
                minWidth: minimumSidebarWidth, idealWidth: preferredSidebarWidth, maxWidth: .infinity,
                maxHeight: .infinity, alignment: .topLeading
            )
            .background(Color(nsColor: .underPageBackgroundColor))
            .navigationSplitViewColumnWidth(min: minimumSidebarWidth, ideal: preferredSidebarWidth, max: 520)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack {
                if case .loaded(let catalog) = model.content {
                    detail(in: catalog)
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
            .animation(operationLayoutAnimation, value: model.operationLayoutRevision)
        }
        .disabled(progress != nil)
        .allowsHitTesting(progress == nil)
        .accessibilityHidden(progress != nil)
        .overlay {
            ZStack {
                if let progress {
                    ZStack {
                        Color.black.opacity(colorScheme == .dark ? 0.36 : 0.24)
                            .accessibilityHidden(true)
                        OperationProgressView(title: Text(progress.message))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 20)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
                            .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
                    }
                    .ignoresSafeArea(.container)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: progress)
        }
        .task(id: request) {
            await model.load(request: request)
        }
        .fileImporter(
            isPresented: $isChoosingMigrationDirectory, allowedContentTypes: [.folder], allowsMultipleSelection: false
        ) { result in
            defer { migrationSession = nil }
            guard let session = migrationSession else { return }
            switch result {
            case .success(let directories):
                if let directory = directories.first { model.migrate(session, to: directory) }
            case .failure:
                model.operationNotice = .init(outcome: .failed, message: String(localized: "无法读取所选目录。请重新选择"))
            }
        } onCancellation: {
            migrationSession = nil
        }
        .fileDialogMessage("仅更改此会话使用的工作区。实际项目文件需手动迁移")
        .fileDialogConfirmationLabel("迁移会话")
        .alert(item: isWindowStowed ? .constant(nil) : operationAlert) { alert in
            switch alert {
            case .confirmDeletion(let session):
                Alert(
                    title: Text("永久删除会话？"),
                    message: Text("将永久删除该会话以及 Codex 识别出的子代理，此操作无法撤销"),
                    primaryButton: .cancel(Text("取消")),
                    secondaryButton: .destructive(Text("永久删除")) { model.delete(session) }
                )
            case .result(let notice):
                Alert(
                    title: Text(verbatim: notice.title),
                    message: notice.message.isEmpty ? nil : Text(verbatim: notice.message),
                    dismissButton: .default(Text("确定"))
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { !isWindowStowed && model.workspaceCleanup != nil },
            set: { if !$0, !isWindowStowed { model.dismissWorkspaceCleanup() } }
        )) {
            if let state = model.workspaceCleanup {
                WorkspaceCleanupSheet(
                    state: state, confirm: model.confirmWorkspaceCleanup, dismiss: model.dismissWorkspaceCleanup
                )
                .interactiveDismissDisabled(state.isRunning)
                .task(id: state.checkID) {
                    if let id = state.checkID { await model.checkWorkspaceCleanup(id: id) }
                }
            }
        }
        .sheet(item: $categoryNameEdit) { edit in
            let layout = workspaceLayout
            let targetExists = switch edit {
            case .create(let directory): currentCatalog?.workspace(withID: directory.id) != nil
            case .rename(let category): layout.categories.contains { $0.id == category.id }
            }
            WorkspaceCategoryNameSheet(edit: edit, layout: layout, targetExists: targetExists) { name in
                switch edit {
                case .create(let directory):
                    changeCategory(of: directory.id) { layout, directories in
                        layout.createCategory(named: name, assigning: directory.id, in: directories)
                    }
                case .rename(let category):
                    updateWorkspaceLayout { $0.renameCategory(category.id, to: name) }
                }
                categoryNameEdit = nil
            }
        }
        .task(id: nearbyForkWorkspaces) {
            await model.prioritizeForks(in: nearbyForkWorkspaces)
        }
        .task(id: categoryAssignmentNotice) {
            guard categoryAssignmentNotice != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { categoryAssignmentNotice = nil }
        }
        .task(id: sidebarFold?.id) {
            guard let fold = sidebarFold, fold.visibleRows != fold.destination else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            animateFold(fold)
        }
        .onChange(of: canPerformBrowserAction) {
            applyPendingSidebarActions()
        }
        .onChange(of: reduceMotion) {
            sidebarFold = nil
            droppedWorkspace = nil
            applyPendingSidebarActions()
        }
    }

    private var operationLayoutAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.20)
    }

    private func animateFold(_ fold: SidebarFold) {
        guard sidebarFold?.id == fold.id else { return }
        withAnimation(.smooth(duration: 0.18), completionCriteria: .removed) {
            sidebarFold?.visibleRows = fold.destination
        } completion: {
            guard sidebarFold?.id == fold.id else { return }
            sidebarFold = nil
            applyPendingSidebarActions()
        }
    }

    private var sidebarHeader: some View {
        let showsRefreshProgress = model.isRefreshing && !model.hasOperationPresentation
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("工作区")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)
                if model.catalogScope == .indexed {
                    Text("仅显示 Codex 可列出的已入索引会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("附属会话需要从索引中的记录追溯到所属会话 ID")
                }
            }
            Spacer(minLength: 0)
            if let sourceLabel {
                Text(sourceLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(action: model.refresh) {
                Group {
                    if showsRefreshProgress {
                        ProgressView().progressViewStyle(OperationSpinnerStyle(diameter: 14))
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .help("刷新会话列表和分叉关系")
            .accessibilityLabel(showsRefreshProgress ? Text("正在刷新会话列表") : Text("刷新"))
            .disabled(model.isRefreshing)
        }
    }

    private var sidebarStatus: some View {
        // Reserve one caption line even when there is no status to show.
        Text(verbatim: " ")
            .hidden()
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { sidebarStatusContent }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private var sidebarStatusContent: some View {
        if let warning = model.catalogWarning {
            let title: LocalizedStringKey = warning.lostConnection
                ? "连接已断开，显示上次结果" : "刷新失败，显示上次结果"
            HStack(spacing: 6) {
                Text(title).fontWeight(.semibold).layoutPriority(1)
                Text(verbatim: warning.reason)
            }
            .help(warning.reason)
            .accessibilityElement(children: .combine)
        } else if let categoryAssignmentNotice {
            Text(verbatim: categoryAssignmentNotice)
                .truncationMode(.middle)
                .help(categoryAssignmentNotice)
        } else {
            switch model.sidebarForkStatus {
            case .idle:
                EmptyView()
            case .resolving:
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(OperationSpinnerStyle(diameter: 11))
                        .accessibilityHidden(true)
                    Text("正在识别分叉…")
                }
            case .incomplete(let limitedByResources):
                let message: LocalizedStringKey = limitedByResources
                    ? "分叉关系可能不完整，临时副本超出大小或可用空间限制"
                    : "分叉关系可能不完整"
                Text(message).help(Text(message))
            }
        }
    }

    @ViewBuilder
    private var sidebar: some View {
        switch model.content {
        case .loading:
            OperationProgressView(title: Text("正在读取会话…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("无法读取会话", systemImage: "exclamationmark.triangle")
            } description: {
                if let message {
                    Text(verbatim: message)
                }
            } actions: {
                Button("重试", action: model.refresh)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let catalog) where showsEmptySidebar(catalog):
            let title: LocalizedStringKey = model.catalogScope == .indexed ? "没有可显示的会话" : "没有会话"
            ContentUnavailableView(title, systemImage: "tray")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
        case .loaded(let catalog):
            sidebarList(catalog)
                .transition(.opacity)
        }
    }

    private func showsEmptySidebar(_ catalog: SessionCatalog) -> Bool {
        catalog.directories.isEmpty && workspaceLayout.categories.count == 1
    }

    private func sidebarList(_ catalog: SessionCatalog) -> some View {
        // Keep the drag image and placeholder based on the same rows while metadata or preferences change.
        let layout = workspaceDrag?.preview ?? workspaceLayout
        let projection = sidebarRows(in: catalog, layout: layout, branches: sidebarCollapsedBranches)
        let rows = sidebarFold?.rows ?? projection.rows
        let visible = Set(projection.rows.map(\.id))
        let viewportRows = rows.map { SidebarViewportRow(id: $0.id, workspace: $0.workspace, category: $0.category) }

        return List(selection: sidebarSelection(in: catalog, visible: visible)) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let activeFold = sidebarFold.flatMap { $0.range.contains(index) ? $0 : nil }
                let isPlaceholder = row.workspace != nil && row.workspace == workspaceDrag?.workspaceID
                let isClosing = activeFold?.isCollapsing == true
                let dropToken = !reduceMotion && droppedWorkspace?.id == row.workspace ? droppedWorkspace?.token : nil
                let endsCategory = index == rows.count - 1 || rows[index + 1].category != row.category

                SidebarFoldRow(
                    visibleRows: activeFold?.visibleRows ?? 1, index: index - (activeFold?.range.lowerBound ?? index)
                ) {
                    sidebarRow(
                        row, layout: layout, projection: projection, catalog: catalog, isPlaceholder: isPlaceholder
                    )
                }
                .modifier(WorkspaceDropAppearance(token: dropToken))
                .opacity(isPlaceholder ? 0 : 1)
                .accessibilityHidden(isPlaceholder || isClosing)
                .overlay { sidebarDropTarget(for: row, endsCategory: endsCategory) }
                .allowsHitTesting(!isClosing)
                .selectionDisabled(isPlaceholder || isClosing || !row.isSelectable)
                .tag(row.id)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        // AppKit requires a positive minimum even while a row is fully clipped.
        .environment(\.defaultMinListRowHeight, 1)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sidebarHeight = $0 }
        .scrollContentBackground(.hidden)
        .contentMargins(.horizontal, 8, for: .scrollContent)
        .padding(.bottom, 12)
        .onChange(of: catalog.directories.map(\.id), initial: true) { _, workspaceIDs in
            updateWorkspaceLayout { $0.appendNewWorkspaces(workspaceIDs) }
        }
        .background {
            SidebarViewport(
                rows: viewportRows, catalogRevision: model.catalogLayoutRevision,
                operationRevision: model.operationLayoutRevision, layoutChange: sidebarLayoutChange,
                animatesOperation: !reduceMotion,
                enabled: workspaceDrag?.workspaceID == nil && sidebarFold == nil,
                reveal: sidebarReveal?.row == model.selection.map(SidebarRow.ID.item) ? sidebarReveal : nil,
                onSheetOpening: model.showOperationUpdate, onHiddenAssignment: showCategoryAssignment
            ) { workspaces in
                nearbyForkWorkspaces = workspaces
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func sidebarRow(
        _ row: SidebarRow, layout: WorkspaceSidebarLayout, projection: SidebarRows,
        catalog: SessionCatalog, isPlaceholder: Bool
    ) -> some View {
        switch row.content {
        case .category(let category):
            categoryHeader(
                category, layout: layout, hasWorkspaces: !projection.workspacesByCategory[category.id, default: []].isEmpty,
                catalog: catalog
            )
        case .workspace(let directory, let hasDivider):
            let siblings = projection.workspacesByCategory[row.category, default: []]
            let index = siblings.firstIndex { $0.id == directory.id } ?? 0
            let isCollapsed = layout.collapsed.contains(directory.id)
            VStack(alignment: .leading, spacing: 6) {
                if hasDivider {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(height: 1)
                        .padding(.vertical, 4)
                        .accessibilityHidden(true)
                }
                workspaceHeader(
                    directory, at: index, in: siblings, isCollapsed: isCollapsed,
                    rows: isCollapsed ? [] : directory.visibleTreeRows(collapsing: sidebarCollapsedBranches)
                ) { token in
                    startDrag(.workspace(directory.id), token: token, catalog: catalog)
                }
                .background {
                    if !isPlaceholder, model.selection == .workspace(directory.id) {
                        SidebarRowSelection()
                            .accessibilityHidden(true)
                    }
                }
                .sidebarContextMenu {
                    Menu("移至分类") { categoryMenu(for: directory) }
                        .disabled(!canPerformBrowserAction)
                    Divider()
                    Button("删除", systemImage: "trash", role: .destructive) {
                        requestWorkspaceCleanup(at: directory.id)
                    }
                    .disabled(!canPerformBrowserAction)
                }
            }
            .padding(.leading, 12)
        case .session(_, let tree):
            let content = treeRow(tree, toggleBranch: { requestSidebarAction(.fold(row.id)) }) { target in
                requestSidebarAction(.reveal(.session(target)))
            }
            .background {
                if !isPlaceholder, model.selection == .tree(tree.id) {
                    SidebarRowSelection()
                        .padding(.vertical, 2)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 12)
            if let session = tree.session {
                content.contentShape(Rectangle()).sidebarContextMenu {
                    SessionOperationButtons(
                        restrictions: model.operationRestrictions(for: session.id),
                        chooseMigrationDirectory: { chooseMigrationDirectory(for: session) },
                        confirmDeletion: { requestDeletion(of: session) }
                    )
                    .disabled(!canPerformBrowserAction)
                }
            } else {
                content
            }
        }
    }

    @ViewBuilder
    private func detail(in catalog: SessionCatalog) -> some View {
        if case .workspace(let id)? = model.selection, let directory = catalog.workspace(withID: id) {
            WorkspaceDetailView(
                directory: directory,
                categoryName: workspaceLayout.categoryName(for: id),
                canOpenCleanup: canPerformBrowserAction,
                openCleanup: { requestWorkspaceCleanup(at: directory.id) }
            )
            .transition(.opacity)
        } else if case .tree(let row)? = model.selection, let entry = catalog.entry(for: row) {
            SessionDetailView(
                entry: entry, catalog: catalog, activity: entry.session.map { model.activity(for: $0) } ?? .unknown,
                operationRestrictions: model.operationRestrictions(for: row),
                chooseMigrationDirectory: {
                    if let session = entry.session { chooseMigrationDirectory(for: session) }
                },
                confirmDeletion: {
                    if let session = entry.session { requestDeletion(of: session) }
                },
                selectRelatedSession: { requestSidebarAction(.reveal($0.id)) }
            )
            .transition(.opacity)
        } else {
            Color(nsColor: .windowBackgroundColor)
                .overlay {
                    if !catalog.directories.isEmpty {
                        Text("选择工作区或会话查看详情")
                            .foregroundStyle(.secondary)
                    }
                }
                .transition(.opacity)
        }
    }

    private func chooseMigrationDirectory(for session: Session) {
        guard canPerformBrowserAction, model.operationRestrictions(for: session.id).migration == nil else { return }
        model.selection = .tree(.session(session.id))
        migrationSession = session
        isChoosingMigrationDirectory = true
    }

    private func requestDeletion(of session: Session) {
        guard canPerformBrowserAction else { return }
        model.requestDeletion(session)
        if model.deletionConfirmation?.id == session.id {
            model.selection = .tree(.session(session.id))
        }
    }

    private func requestWorkspaceCleanup(at path: String) {
        guard canPerformBrowserAction, currentCatalog?.workspace(withID: path) != nil else { return }
        model.selection = .workspace(path)
        model.requestWorkspaceCleanup(at: path)
    }

    private enum OperationAlert: Identifiable {
        enum ID: Hashable {
            case confirmation(Session.ID)
            case notice(UUID)
        }

        case confirmDeletion(Session)
        case result(SessionBrowserModel.OperationNotice)

        var id: ID {
            switch self {
            case .confirmDeletion(let confirmation): .confirmation(confirmation.id)
            case .result(let notice): .notice(notice.id)
            }
        }
    }

    private var operationAlert: Binding<OperationAlert?> {
        Binding(get: {
            guard !isWindowStowed else { return nil }
            if let confirmation = model.deletionConfirmation { return .confirmDeletion(confirmation) }
            return model.operationNotice.map(OperationAlert.result)
        }, set: { value in
            guard value == nil, !isWindowStowed else { return }
            if model.deletionConfirmation != nil {
                model.deletionConfirmation = nil
            } else {
                model.showOperationUpdate()
                model.operationNotice = nil
            }
        })
    }

    private func sidebarSelection(in catalog: SessionCatalog, visible: Set<SidebarRow.ID>) -> Binding<SidebarRow.ID?> {
        Binding {
            guard let id = model.selection, let workspace = catalog.workspaceID(for: id),
                  workspace != workspaceDrag?.workspaceID, visible.contains(.item(id)) else { return nil }
            return .item(id)
        } set: { selection in
            guard !model.hasOperationPresentation, !isChoosingMigrationDirectory, categoryNameEdit == nil else {
                return
            }
            if case .item(let id)? = selection, catalog.workspaceID(for: id) != nil {
                model.selection = id
            } else if selection == nil, workspaceDrag == nil, sidebarFold == nil,
                      let current = model.selection, visible.contains(.item(current)),
                      let workspace = catalog.workspaceID(for: current),
                      !workspaceLayout.collapsedCategories.contains(workspaceLayout.categoryID(for: workspace)) {
                model.selection = nil
            }
        }
    }

    private func categoryHeader(
        _ category: WorkspaceCategory, layout: WorkspaceSidebarLayout,
        hasWorkspaces: Bool, catalog: SessionCatalog
    ) -> some View {
        let collapsed = layout.collapsedCategories.contains(category.id)
        let index = layout.categories.firstIndex { $0.id == category.id } ?? 0
        return HStack(spacing: 8) {
            Button {
                requestSidebarAction(.fold(.category(category.id)))
            } label: {
                HStack(spacing: 6) {
                    workspaceChevron(isCollapsed: collapsed)
                        .opacity(hasWorkspaces ? 1 : 0)
                    Text(verbatim: category.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .help(category.name)
                        .accessibilityAddTraits(.isHeader)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasWorkspaces)
            .accessibilityLabel(Text(verbatim: category.name))
            .accessibilityValue(hasWorkspaces ? Text(collapsed ? "已折叠" : "已展开") : Text("空分类"))

            if layout.categories.count > 1 {
                dragHandleIcon
                    .overlay {
                        WorkspaceDragHandle(
                            rowCount: 1, help: String(localized: "拖动分类排序"),
                            start: { startDrag(.category(category.id), token: $0, catalog: catalog) },
                            finish: finishWorkspaceDrag
                        ) { _ in
                            Text(verbatim: category.name)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                                .environment(\.colorScheme, colorScheme)
                        }
                        .allowsHitTesting(canPerformBrowserAction && sidebarFold == nil)
                        .accessibilityHidden(true)
                    }
                    .accessibilityLabel("调整分类顺序")
                    .accessibilityActions {
                        if canPerformBrowserAction, index > 0 {
                            Button("上移分类") {
                                requestSidebarAction(.moveCategory(category.id, layout.categories[index - 1].id, .before))
                            }
                        }
                        if canPerformBrowserAction, index + 1 < layout.categories.count {
                            Button("下移分类") {
                                requestSidebarAction(.moveCategory(category.id, layout.categories[index + 1].id, .after))
                            }
                        }
                    }
            }
        }
        .padding(.horizontal, 8)
        // Keep the heading height stable when it moves between the first slot and other slots.
        .frame(minHeight: 38)
        .overlay {
            if category.id != .standard {
                WorkspaceCategoryRenameMenu {
                    requestSidebarAction(.renameCategory(category.id))
                }
                .allowsHitTesting(canPerformBrowserAction)
                .accessibilityHidden(true)
            }
        }
        .accessibilityActions {
            if category.id != .standard, canPerformBrowserAction {
                Button("重命名…") { requestSidebarAction(.renameCategory(category.id)) }
            }
        }
    }

    private var dragHandleIcon: some View {
        Image(systemName: "line.3.horizontal")
            .font(.callout)
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .frame(width: 24, height: 24)
    }

    private func workspaceHeader(
        _ directory: SessionCatalog.Directory,
        at index: Int,
        in directories: [SessionCatalog.Directory],
        isCollapsed: Bool,
        rows: [TreeRow],
        startDrag: @escaping (UUID) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    requestSidebarAction(.fold(.item(.workspace(directory.id))))
                } label: {
                    workspaceChevron(isCollapsed: isCollapsed)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed ? Text("展开工作区") : Text("折叠工作区"))
                .accessibilityValue(Text(verbatim: directory.name))
                .help(isCollapsed ? Text("展开工作区") : Text("折叠工作区"))

                workspaceLabel(directory)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }

            if directories.count > 1 {
                dragHandleIcon
                    .overlay {
                        WorkspaceDragHandle(
                            rowCount: rows.count + 1,
                            start: startDrag,
                            finish: finishWorkspaceDrag
                        ) { visibleRows in
                            dragPreview(directory, isCollapsed: isCollapsed, rows: rows.prefix(visibleRows))
                        }
                        .allowsHitTesting(canPerformBrowserAction && sidebarFold == nil)
                        .accessibilityHidden(true)
                    }
                    .accessibilityLabel("调整工作区顺序")
                    .accessibilityActions {
                        if canPerformBrowserAction, index > 0 {
                            Button("上移工作区") {
                                requestSidebarAction(.moveWorkspace(directory.id, directories[index - 1].id))
                            }
                        }
                        if canPerformBrowserAction, index + 1 < directories.count {
                            Button("下移工作区") {
                                requestSidebarAction(.moveWorkspace(directory.id, directories[index + 1].id))
                            }
                        }
                    }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func workspaceLabel(_ directory: SessionCatalog.Directory) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: directory.name)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color(nsColor: .labelColor))
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: directory.path)
                .font(.caption)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(directory.path)
            if directory.availability == .missing {
                Label("工作区不可用", systemImage: "exclamationmark.circle")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .help("会话仍保留此工作区的路径。恢复同一路径后，刷新即可更新状态")
            }
        }
    }

    private func workspaceChevron(isCollapsed: Bool) -> some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isCollapsed)
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .frame(width: 14, height: 18)
    }

    private func dragPreview(
        _ directory: SessionCatalog.Directory, isCollapsed: Bool, rows: ArraySlice<TreeRow>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                workspaceChevron(isCollapsed: isCollapsed)
                    .accessibilityHidden(true)
                workspaceLabel(directory)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            ForEach(rows) { row in
                treeRow(row)
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor))
        }
        .environment(\.colorScheme, colorScheme)
    }

    @ViewBuilder
    private func sidebarDropTarget(for row: SidebarRow, endsCategory: Bool) -> some View {
        if let drag = workspaceDrag {
            if drag.categoryID != nil {
                let isHeader = row.id == .category(row.category)
                let target = WorkspaceDrag.Item.category(row.category)
                if (isHeader || endsCategory), target != drag.source {
                    let position: WorkspaceDropTarget.Position = isHeader
                        ? (endsCategory ? .split : .before) : .after
                    let placement = drag.insertion?.target == target ? drag.insertion?.placement : nil
                    dropTarget(target, position: position)
                        .overlay(alignment: .top) {
                            if isHeader && placement == .before { categoryInsertionLine }
                        }
                        .overlay(alignment: .bottom) {
                            if endsCategory && placement == .after { categoryInsertionLine }
                        }
                }
            } else if let workspace = row.workspace {
                let target = WorkspaceDrag.Item.workspace(workspace)
                if drag.accepts(target, in: drag.layout) {
                    let position: WorkspaceDropTarget.Position = row.id == .item(.workspace(workspace)) ? .split : .after
                    dropTarget(target, position: position)
                }
            }
        }
    }

    private var categoryInsertionLine: some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(height: 2)
            .padding(.horizontal, 8)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func dropTarget(_ target: WorkspaceDrag.Item, position: WorkspaceDropTarget.Position) -> some View {
        WorkspaceDropTarget(
            position: position, isDragging: workspaceDrag != nil,
            accepts: { workspaceDrag?.payload == $0 && !model.hasOperationPresentation },
            hover: { placement in
                guard var drag = workspaceDrag, drag.source != target else { return }
                let insertion: WorkspaceDrag.Insertion?
                if case .category(let from) = drag.source, case .category(let to) = target,
                   !drag.layout.canMoveCategory(from, to: to, placement: placement) {
                    insertion = nil
                } else {
                    insertion = WorkspaceDrag.Insertion(target: target, placement: placement)
                }
                guard drag.insertion != insertion else { return }
                drag.insertion = insertion
                let animation: Animation? = drag.workspaceID != nil && !reduceMotion ? .easeInOut(duration: 0.18) : nil
                withAnimation(animation) { workspaceDrag = drag }
            },
            leave: {
                if workspaceDrag?.categoryID != nil, let insertion = workspaceDrag?.insertion,
                   insertion.target == target,
                   position == .split || insertion.placement == (position == .before ? .before : .after) {
                    workspaceDrag?.insertion = nil
                }
            },
            drop: { payload, placement, offset in
                receiveWorkspaceDrop(payload, at: target, placement: placement, offset: offset)
            }
        )
        .accessibilityHidden(true)
    }

    private var workspaceLayout: WorkspaceSidebarLayout {
        (try? JSONDecoder().decode(WorkspaceSidebarLayout.self, from: storedWorkspaceLayout))
            ?? WorkspaceSidebarLayout()
    }

    @discardableResult
    private func updateWorkspaceLayout(_ update: (inout WorkspaceSidebarLayout) -> Void) -> Bool {
        var layout = workspaceLayout
        let previous = layout
        update(&layout)
        guard layout != previous, let data = try? JSONEncoder().encode(layout) else { return false }
        storedWorkspaceLayout = data
        return true
    }

    private func finishWorkspaceDrag(_ token: UUID) {
        guard workspaceDrag?.token == token else { return }
        workspaceDrag = nil
    }

    private func startDrag(_ source: WorkspaceDrag.Item, token: UUID, catalog: SessionCatalog) {
        guard canPerformBrowserAction, sidebarFold == nil else { return }
        droppedWorkspace = nil
        workspaceDrag = WorkspaceDrag(
            source: source, token: token, directories: catalog.directories,
            layout: workspaceLayout, collapsedBranches: collapsedBranches
        )
    }

    private func receiveWorkspaceDrop(
        _ payload: Data, at target: WorkspaceDrag.Item, placement: WorkspaceSidebarLayout.Placement,
        offset: CGFloat?
    ) -> Bool {
        let layout = workspaceLayout
        guard var drag = workspaceDrag, drag.payload == payload, !model.hasOperationPresentation,
              let catalog = currentCatalog, drag.accepts(target, in: layout) else { return false }
        if let workspace = drag.workspaceID {
            // A workspace has already been prearranged by hovering. Commit the shown boundary.
            guard layout.categoryID(for: workspace) == drag.layout.categoryID(for: workspace),
                  catalog.workspace(withID: workspace) != nil else { return false }
            if case .workspace(let hovered)? = drag.insertion?.target,
               catalog.workspace(withID: hovered) == nil || !drag.accepts(.workspace(hovered), in: layout) {
                return false
            }
        } else {
            drag.insertion = .init(target: target, placement: placement)
        }
        let moved = updateWorkspaceLayout { drag.apply(to: &$0, in: catalog.directories) }
        if moved {
            if let workspace = drag.workspaceID, !reduceMotion {
                droppedWorkspace = (workspace, drag.token)
            } else if let category = drag.categoryID {
                sidebarLayoutChange = .init(movedCategory: category, landingOffset: offset)
            }
        }
        workspaceDrag = nil
        return true
    }

    private var currentCatalog: SessionCatalog? {
        if case .loaded(let catalog) = model.content { catalog } else { nil }
    }

    private var canPerformBrowserAction: Bool {
        !model.hasOperationPresentation && !isChoosingMigrationDirectory
            && workspaceDrag == nil && categoryNameEdit == nil
    }

    private func categoryMenu(for directory: SessionCatalog.Directory) -> WorkspaceCategoryMenuItems {
        let layout = workspaceLayout
        return WorkspaceCategoryMenuItems(categories: layout.categories, selected: layout.categoryID(for: directory.id)) {
            category in
            requestSidebarAction(.assign(directory.id, category))
        } create: {
            requestSidebarAction(.newCategory(directory.id))
        }
    }

    private func changeCategory(
        of workspace: String, _ update: (inout WorkspaceSidebarLayout, [SessionCatalog.Directory]) -> Void
    ) {
        guard !model.hasOperationPresentation,
              let catalog = currentCatalog, catalog.workspace(withID: workspace) != nil else { return }
        if updateWorkspaceLayout({ update(&$0, catalog.directories) }) {
            categoryAssignmentNotice = nil
            sidebarLayoutChange = .init(assignedWorkspace: workspace)
        }
    }

    private func showCategoryAssignment(of workspace: String) {
        guard let directory = currentCatalog?.workspace(withID: workspace) else { return }
        let category = workspaceLayout.categoryName(for: workspace)
        categoryAssignmentNotice = String(localized: "已将「\(directory.name)」移至「\(category)」")
    }

    private func requestSidebarAction(_ action: SidebarAction) {
        guard canPerformBrowserAction else { return }
        let waitsForFold = sidebarFold.map { action != .fold($0.target) } ?? false
        if waitsForFold || !pendingSidebarActions.isEmpty {
            // The active fold owns the displayed snapshot until its last frame.
            pendingSidebarActions.append(action)
            applyPendingSidebarActions()
        } else {
            applySidebarAction(action)
        }
    }

    private func applyPendingSidebarActions() {
        while sidebarFold == nil, canPerformBrowserAction, !pendingSidebarActions.isEmpty {
            applySidebarAction(pendingSidebarActions.removeFirst())
        }
    }

    private func applySidebarAction(_ action: SidebarAction) {
        guard let catalog = currentCatalog else { return }
        switch action {
        case .fold(let id):
            toggleFold(id, in: catalog)
        case .assign(let workspace, let category):
            changeCategory(of: workspace) { layout, directories in
                layout.assign(workspace, to: category, in: directories)
            }
        case .newCategory(let workspace):
            if let directory = catalog.workspace(withID: workspace) {
                categoryNameEdit = .create(directory)
            }
        case .renameCategory(let id):
            if id != .standard, let category = workspaceLayout.categories.first(where: { $0.id == id }) {
                categoryNameEdit = .rename(category)
            }
        case .moveCategory(let source, let target, let placement):
            if updateWorkspaceLayout({ $0.moveCategory(source, to: target, placement: placement) }) {
                sidebarLayoutChange = .init(movedCategory: source)
            }
        case .moveWorkspace(let source, let target):
            if updateWorkspaceLayout({ $0.move(source, to: target, in: catalog.directories) }) {
                sidebarLayoutChange = .init()
            }
        case .reveal(let id):
            if let entry = catalog.entry(for: id) { selectEntry(entry, in: catalog) }
        }
    }

    private func treeRow(
        _ row: TreeRow, toggleBranch: @escaping () -> Void = {}, openLinkedSession: ((Session.ID) -> Void)? = nil
    ) -> some View {
        SessionTreeRow(
            row: row, activity: row.session.map { model.activity(for: $0) } ?? .unknown,
            isCollapsed: sidebarCollapsedBranches.contains(row.id), toggleBranch: toggleBranch,
            openLinkedSession: openLinkedSession
        )
    }

    private var sidebarCollapsedBranches: Set<TreeRow.ID> {
        workspaceDrag?.collapsedBranches ?? collapsedBranches
    }

    private func sidebarRows(
        in catalog: SessionCatalog, layout: WorkspaceSidebarLayout, branches: Set<TreeRow.ID>
    ) -> SidebarRows {
        SidebarRows(directories: workspaceDrag?.directories ?? catalog.directories, layout: layout,
                    collapsedBranches: branches)
    }

    private func toggleFold(_ id: SidebarRow.ID, in catalog: SessionCatalog) {
        let before = workspaceLayout
        var after = before
        var branches = collapsedBranches
        let isCollapsing: Bool
        switch id {
        case .category(let category):
            guard before.categories.contains(where: { $0.id == category }) else { return }
            after.toggleCategory(category)
            isCollapsing = after.collapsedCategories.contains(category)
        case .item(.workspace(let workspace)):
            guard catalog.workspace(withID: workspace) != nil else { return }
            after.toggle(workspace)
            isCollapsing = after.collapsed.contains(workspace)
        case .item(.tree(let branch)):
            guard catalog.entry(for: branch) != nil else { return }
            isCollapsing = branches.insert(branch).inserted
            if !isCollapsing { branches.remove(branch) }
        }

        let isReversing = sidebarFold?.target == id
        if reduceMotion {
            sidebarFold = nil
        } else if isReversing {
            // Keep the moving rows until the reversal finishes, even if the catalog has changed.
            sidebarFold?.reverse()
        } else {
            let previous = sidebarRows(in: catalog, layout: before, branches: collapsedBranches).rows
            let next = sidebarRows(in: catalog, layout: after, branches: branches).rows
            sidebarFold = SidebarFold(
                target: id, expanded: isCollapsing ? previous : next, collapsed: isCollapsing ? next : previous,
                isCollapsing: isCollapsing, viewportRowCount: max(1, Int(ceil(sidebarHeight / SessionTreeRow.height)))
            )
        }
        updateWorkspaceLayout { $0 = after }
        collapsedBranches = branches
        if isReversing, let fold = sidebarFold { animateFold(fold) }
    }

    private func selectEntry(_ entry: SessionCatalog.Directory.TreeRow.Entry, in catalog: SessionCatalog) {
        updateWorkspaceLayout {
            $0.expandCategory(containing: entry.workspace)
            $0.expand(entry.workspace)
        }
        if let session = entry.session, let directory = catalog.workspace(withID: entry.workspace) {
            collapsedBranches.subtract(directory.ancestorRowIDs(of: session.id))
        }
        model.selection = .tree(entry.id)
        sidebarReveal = .init(row: .item(.tree(entry.id)))
    }

}

private struct WorkspaceDropAppearance: ViewModifier {
    let token: UUID?

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: 1.0, trigger: token) { content, opacity in
            content.opacity(token == nil ? 1 : opacity)
        } keyframes: { _ in
            MoveKeyframe(token == nil ? 1 : WorkspaceDrag.previewOpacity)
            LinearKeyframe(1, duration: 0.12)
        }
    }
}

#if DEBUG
#Preview("会话浏览") {
    @Previewable @State var model = SessionBrowserModel(source: DemoSessionSource())
    @Previewable @State var preferences = UserDefaults(suiteName: "local.CodexSessionManager.Preview")

    Group {
        if let preferences {
            SessionBrowserView(model: model, sourceLabel: "演示数据", workspaceLayoutKey: "previewWorkspaceSidebarLayout")
                .defaultAppStorage(preferences)
        } else {
            ContentUnavailableView("无法打开演示预览", systemImage: "exclamationmark.triangle")
        }
    }
    .frame(width: 960, height: 620)
}
#endif
