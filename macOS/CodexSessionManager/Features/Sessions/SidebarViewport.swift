import AppKit
import QuartzCore
import SwiftUI
import SessionCore

struct SidebarViewportRow: Hashable {
    typealias ID = SidebarRow.ID

    let id: ID
    let workspace: String?
    let category: WorkspaceCategory.ID
}

struct SidebarViewport: NSViewRepresentable {
    struct LayoutChange: Equatable {
        let id = UUID()
        var movedCategory: WorkspaceCategory.ID?
        var landingOffset: CGFloat?
        var assignedWorkspace: String?
    }

    struct Reveal: Equatable {
        let row: SidebarViewportRow.ID
        private let token = UUID()

        init(row: SidebarViewportRow.ID) {
            self.row = row
        }
    }

    let rows: [SidebarViewportRow]
    let catalogRevision: Int
    let operationRevision: Int
    let layoutChange: LayoutChange?
    let animatesOperation: Bool
    let enabled: Bool
    let reveal: Reveal?
    let onSheetOpening: () -> Void
    let onHiddenAssignment: (String) -> Void
    let onWorkspaces: ([String]) -> Void

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.update(
            rows: rows, catalogRevision: catalogRevision, operationRevision: operationRevision,
            layoutChange: layoutChange, animatesOperation: animatesOperation,
            enabled: enabled, reveal: reveal, onSheetOpening: onSheetOpening,
            onHiddenAssignment: onHiddenAssignment, onWorkspaces: onWorkspaces
        )
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: Void) {
        view.disconnect()
    }

    final class MonitorView: NSView {
        private struct Anchor {
            let id: SidebarViewportRow.ID
            let offset: CGFloat
            var keepsRowVisible = false
        }

        private weak var table: NSTableView?
        private var originalHighlightStyle: NSTableView.SelectionHighlightStyle?
        private var controlClickMonitor: Any?
        private var rows: [SidebarViewportRow] = []
        private var catalogRevision: Int?
        private var operationRevision: Int?
        private var layoutChange: LayoutChange?
        private var enabled = false
        private var reportScheduled = false
        private var isLiveScrolling = false
        private var lastTopRow: Int?
        private var scrollsUp = false
        private var visibleAnchors: [Anchor] = []
        private var pendingAnchor: Anchor?
        private var pendingOperationOffsets: [Anchor] = []
        private var reveal: Reveal?
        private var pendingReveal: SidebarViewportRow.ID?
        private var pendingAssignedWorkspace: String?
        private var workspaces: [String] = []
        private var onSheetOpening: (() -> Void)?
        private var onHiddenAssignment: ((String) -> Void)?
        private var onWorkspaces: (([String]) -> Void)?

        func update(
            rows: [SidebarViewportRow], catalogRevision: Int, operationRevision: Int,
            layoutChange: LayoutChange?, animatesOperation: Bool, enabled: Bool,
            reveal: Reveal?, onSheetOpening: @escaping () -> Void, onHiddenAssignment: @escaping (String) -> Void,
            onWorkspaces: @escaping ([String]) -> Void
        ) {
            self.onSheetOpening = onSheetOpening
            self.onHiddenAssignment = onHiddenAssignment
            self.onWorkspaces = onWorkspaces
            let layoutChanged = layoutChange != self.layoutChange
            if layoutChanged { pendingAssignedWorkspace = layoutChange?.assignedWorkspace }
            if !animatesOperation { pendingOperationOffsets.removeAll() }
            if !enabled {
                pendingAnchor = nil
                pendingOperationOffsets.removeAll()
                lastTopRow = nil
            } else if rows != self.rows {
                // Keep the viewport for background changes. Scroll gestures, folding and reordering own their position.
                if isLiveScrolling {
                    pendingAnchor = nil
                    pendingOperationOffsets.removeAll()
                } else if operationRevision != self.operationRevision || layoutChanged {
                    // Use rows that stay in their group as anchors and animation sources.
                    let updatedRows = Set(rows)
                    let change = layoutChanged ? layoutChange : nil
                    let movedCategory = change?.movedCategory
                    let stationaryIDs = Set(self.rows.lazy.filter {
                        $0.category != movedCategory && updatedRows.contains($0)
                    }.map(\.id))
                    if let movedCategory, let offset = change?.landingOffset,
                       rows.contains(where: { $0.id == .category(movedCategory) }) {
                        pendingAnchor = Anchor(id: .category(movedCategory), offset: -offset, keepsRowVisible: true)
                    } else {
                        pendingAnchor = survivingAnchor(surviving: stationaryIDs)
                    }
                    pendingOperationOffsets = animatesOperation
                        ? visibleAnchors.filter { stationaryIDs.contains($0.id) } : []
                } else if catalogRevision != self.catalogRevision {
                    let ids = Set(rows.map(\.id))
                    if pendingAnchor.map({ ids.contains($0.id) }) != true {
                        pendingAnchor = survivingAnchor(surviving: ids)
                    }
                } else {
                    pendingAnchor = nil
                    pendingOperationOffsets.removeAll()
                }
            }
            self.rows = rows
            // Folding and drag previews can hold old rows while the catalog changes.
            if enabled {
                self.catalogRevision = catalogRevision
                self.operationRevision = operationRevision
            }
            self.layoutChange = layoutChange
            self.enabled = enabled
            if reveal != self.reveal {
                self.reveal = reveal
                pendingReveal = reveal?.row
            }
            scheduleReport()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { disconnectTable() }
            scheduleReport()
        }

        override func layout() {
            super.layout()
            scheduleReport()
        }

        func disconnect() {
            disconnectTable()
            onSheetOpening = nil
            onHiddenAssignment = nil
            onWorkspaces = nil
        }

        private func disconnectTable() {
            NotificationCenter.default.removeObserver(self)
            if let controlClickMonitor { NSEvent.removeMonitor(controlClickMonitor) }
            controlClickMonitor = nil
            if let table, let originalHighlightStyle, table.selectionHighlightStyle == .none {
                table.selectionHighlightStyle = originalHighlightStyle
            }
            table = nil
            originalHighlightStyle = nil
            visibleAnchors.removeAll()
            pendingAnchor = nil
            pendingOperationOffsets.removeAll()
            lastTopRow = nil
            isLiveScrolling = false
        }

        private func scheduleReport() {
            guard window != nil, !reportScheduled else { return }
            reportScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                reportScheduled = false
                report()
            }
        }

        private func report() {
            guard window != nil else { return }
            if table?.window != window { attachToTable() }
            guard let table else { return }
            if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
            guard table.numberOfRows == rows.count, !rows.isEmpty else { return }

            if enabled, let pendingReveal, let index = rows.firstIndex(where: { $0.id == pendingReveal }) {
                self.pendingReveal = nil
                pendingAnchor = nil
                pendingOperationOffsets.removeAll()
                table.scrollRowToVisible(index)
            } else if enabled {
                restoreAnchor(in: table)
                animateOperationRows(in: table)
            }

            let visible = table.rows(in: table.visibleRect)
            guard visible.location < rows.count, visible.length > 0 else { return }
            let first = visible.location
            let last = min(NSMaxRange(visible), rows.count)
            let top = table.visibleRect.minY
            visibleAnchors = (first..<last).map {
                Anchor(id: rows[$0].id, offset: top - table.rect(ofRow: $0).minY)
            }
            guard enabled else { return }
            if let workspace = pendingAssignedWorkspace {
                pendingAssignedWorkspace = nil
                if !rows[first..<last].contains(where: { $0.id == .item(.workspace(workspace)) }) {
                    onHiddenAssignment?(workspace)
                }
            }
            if let lastTopRow, first != lastTopRow { scrollsUp = first < lastTopRow }
            lastTopRow = first
            let ahead = scrollsUp ? max(0, first - visible.length)..<first : last..<min(rows.count, last + visible.length)
            var seen: Set<String> = []
            let nearby = (rows[first..<last].compactMap(\.workspace) + rows[ahead].compactMap(\.workspace))
                .filter { seen.insert($0).inserted }
            if nearby != workspaces {
                workspaces = nearby
                onWorkspaces?(nearby)
            }
        }

        private func restoreAnchor(in table: NSTableView) {
            guard let saved = pendingAnchor else { return }
            pendingAnchor = nil
            if !isLiveScrolling, let index = rows.firstIndex(where: { $0.id == saved.id }) {
                let row = table.rect(ofRow: index)
                let offset = saved.keepsRowVisible
                    ? min(0, max(saved.offset, row.height - table.visibleRect.height)) : saved.offset
                let y = row.minY + offset
                table.scroll(NSPoint(x: table.visibleRect.minX, y: y))
            }
        }

        private func animateOperationRows(in table: NSTableView) {
            guard !isLiveScrolling, !pendingOperationOffsets.isEmpty else { return }
            let previous = Dictionary(uniqueKeysWithValues: pendingOperationOffsets.map { ($0.id, $0.offset) })
            pendingOperationOffsets.removeAll()
            let top = table.visibleRect.minY
            let visible = table.rows(in: table.visibleRect)
            guard visible.location < rows.count else { return }
            for index in visible.location..<min(NSMaxRange(visible), rows.count) {
                guard let previousOffset = previous[rows[index].id],
                      let row = table.rowView(atRow: index, makeIfNecessary: false) else { continue }
                let distance = top - table.rect(ofRow: index).minY - previousOffset
                guard abs(distance) > 0.5, let layer = row.layer else { continue }
                let animation = CABasicAnimation(keyPath: "transform.translation.y")
                animation.fromValue = distance
                animation.toValue = 0
                animation.duration = 0.20
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(animation, forKey: "sessionOperation")
            }
        }

        private func survivingAnchor(surviving: Set<SidebarViewportRow.ID>) -> Anchor? {
            guard let first = visibleAnchors.first else { return nil }
            if let visible = visibleAnchors.first(where: { surviving.contains($0.id) }) { return visible }
            guard let index = rows.firstIndex(where: { $0.id == first.id }),
                  let nearest = rows[index...].first(where: { surviving.contains($0.id) })
                    ?? rows[..<index].last(where: { surviving.contains($0.id) }) else { return nil }
            return Anchor(id: nearest.id, offset: first.offset)
        }

        private func attachToTable() {
            disconnectTable()
            var ancestor = superview
            while let candidate = ancestor {
                if let table = findTable(in: candidate), let scrollView = table.enclosingScrollView {
                    self.table = table
                    originalHighlightStyle = table.selectionHighlightStyle
                    if #available(macOS 14.4, *) {
                        controlClickMonitor = SidebarMenuTarget.monitorControlClicks(in: table)
                    }
                    let clip = scrollView.contentView
                    clip.postsBoundsChangedNotifications = true
                    clip.postsFrameChangedNotifications = true
                    table.postsFrameChangedNotifications = true
                    let notifications = NotificationCenter.default
                    notifications.addObserver(self, selector: #selector(viewportChanged),
                                              name: NSView.boundsDidChangeNotification, object: clip)
                    notifications.addObserver(self, selector: #selector(viewportChanged),
                                              name: NSView.frameDidChangeNotification, object: clip)
                    notifications.addObserver(self, selector: #selector(viewportChanged),
                                              name: NSView.frameDidChangeNotification, object: table)
                    notifications.addObserver(self, selector: #selector(liveScrollStarted),
                                              name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
                    notifications.addObserver(self, selector: #selector(liveScrollEnded),
                                              name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
                    notifications.addObserver(self, selector: #selector(sheetWillOpen),
                                              name: NSWindow.willBeginSheetNotification, object: window)
                    return
                }
                ancestor = candidate.superview
            }
        }

        private func findTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let match = findTable(in: child) { return match }
            }
            return nil
        }

        @objc private func viewportChanged() {
            scheduleReport()
        }

        @objc private func sheetWillOpen() {
            // AppKit attaches the sheet synchronously. Start both content transitions once it is visible.
            DispatchQueue.main.async { [weak self] in self?.onSheetOpening?() }
        }

        @objc private func liveScrollStarted() {
            isLiveScrolling = true
            pendingAnchor = nil
            pendingOperationOffsets.removeAll()
        }

        @objc private func liveScrollEnded() {
            isLiveScrolling = false
            scheduleReport()
        }
    }
}
