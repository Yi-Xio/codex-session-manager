import AppKit
import SwiftUI
import SessionCore

struct WorkspaceCategoryRenameMenu: NSViewRepresentable {
    let rename: () -> Void

    func makeNSView(context: Context) -> MenuView {
        let view = MenuView()
        let menu = NSMenu()
        let item = menu.addItem(
            withTitle: String(localized: "重命名…"), action: #selector(MenuView.renameCategory), keyEquivalent: ""
        )
        item.target = view
        view.menu = menu
        return view
    }

    func updateNSView(_ view: MenuView, context: Context) {
        view.rename = rename
    }

    final class MenuView: NSView {
        var rename: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? {
            // Let clicks and drags continue to reach the category's existing controls.
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown ||
                      (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            if let menu, event.modifierFlags.contains(.control) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
        }

        @objc func renameCategory() {
            rename()
        }
    }
}

struct WorkspaceCategoryMenuItems: View {
    let categories: [WorkspaceCategory]
    let selected: WorkspaceCategory.ID
    let assign: (WorkspaceCategory.ID) -> Void
    let create: () -> Void

    var body: some View {
        ForEach(categories) { category in
            Button { assign(category.id) } label: {
                if category.id == selected {
                    Label(category.name, systemImage: "checkmark")
                } else {
                    Text(verbatim: category.name)
                }
            }
        }
        Divider()
        Button("新建分类…", action: create)
    }
}

struct WorkspaceCategoryNameSheet: View {
    enum Edit: Identifiable {
        case create(SessionCatalog.Directory)
        case rename(WorkspaceCategory)

        var id: SidebarRow.ID {
            switch self {
            case .create(let directory): .item(.workspace(directory.id))
            case .rename(let category): .category(category.id)
            }
        }

        var originalCategory: WorkspaceCategory? {
            if case .rename(let category) = self { category } else { nil }
        }
    }

    let edit: Edit
    let layout: WorkspaceSidebarLayout
    let targetExists: Bool
    let commit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameIsFocused: Bool
    @State private var name: String

    init(edit: Edit, layout: WorkspaceSidebarLayout, targetExists: Bool, commit: @escaping (String) -> Void) {
        self.edit = edit
        self.layout = layout
        self.targetExists = targetExists
        self.commit = commit
        _name = State(initialValue: edit.originalCategory?.name ?? "")
    }

    var body: some View {
        let original = edit.originalCategory
        let isRenaming = original != nil
        let availableName = layout.availableCategoryName(name, excluding: original?.id)
        let canCommit = targetExists && availableName != nil && availableName != original?.name
        let validationMessage: LocalizedStringKey? = if !targetExists {
            isRenaming ? "分类已从列表中移除" : "工作区已从列表中移除"
        } else if availableName == nil, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            "已有同名分类"
        } else {
            nil
        }
        VStack(alignment: .leading, spacing: 12) {
            Text(isRenaming ? "重命名分类" : "新建分类")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if case .create(let directory) = edit {
                Text("将「\(directory.name)」移入新分类")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            TextField("分类名称", text: $name)
                .focused($nameIsFocused)
                .accessibilityIdentifier("workspace-category-name")
            Text(validationMessage ?? " ")
                .foregroundStyle(.secondary)
                .lineLimit(1, reservesSpace: true)
                .accessibilityHidden(validationMessage == nil)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isRenaming ? "保存" : "新建并移入") {
                    if canCommit, let availableName { commit(availableName) }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(isRenaming ? "workspace-rename-category" : "workspace-create-category")
                .disabled(!canCommit)
            }
        }
        .padding(24)
        .frame(width: 380)
        .onAppear { nameIsFocused = true }
    }
}
