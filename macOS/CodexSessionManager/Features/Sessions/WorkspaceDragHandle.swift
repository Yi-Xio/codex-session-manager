import SwiftUI
import SessionCore

struct WorkspaceDragHandle<Preview: View>: NSViewRepresentable {
    let rowCount: Int
    var help: String = String(localized: "拖动工作区排序")
    let start: (UUID) -> Void
    let finish: (UUID) -> Void
    @ViewBuilder let preview: (Int) -> Preview

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.rowCount = rowCount
        view.toolTip = help
        view.start = start
        view.finish = finish
        view.makeImage = { width, rows, scale in
            let renderer = ImageRenderer(content: preview(rows))
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            renderer.scale = scale
            return renderer.nsImage
        }
    }

    final class DragView: NSView, NSDraggingSource {
        var rowCount = 1
        var start: ((UUID) -> Void)?
        var finish: ((UUID) -> Void)?
        var makeImage: ((CGFloat, Int, CGFloat) -> NSImage?)?
        private var mouseDownEvent: NSEvent?
        private var endSession: (() -> Void)?

        override var isFlipped: Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownEvent = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let originalEvent = mouseDownEvent, endSession == nil else { return }
            let point = event.locationInWindow
            let origin = originalEvent.locationInWindow
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return }
            mouseDownEvent = nil

            guard let preview = capturedRows() ?? renderedPreview(at: origin) else { return }

            let token = UUID()
            let item = NSPasteboardItem()
            item.setData(Data(token.uuidString.utf8), forType: WorkspaceDropTarget.pasteboardType)
            let draggingItem = NSDraggingItem(pasteboardWriter: item)
            let image = NSImage(size: preview.image.size, flipped: false) { rect in
                preview.image.draw(in: rect, from: .zero, operation: .sourceOver,
                                   fraction: WorkspaceDrag.previewOpacity, respectFlipped: true, hints: nil)
                return true
            }
            draggingItem.setDraggingFrame(preview.frame, contents: image)

            let finished = finish
            let restoreDropFeedback = suppressDropFeedback()
            endSession = {
                restoreDropFeedback()
                finished?(token)
            }
            let session = beginDraggingSession(with: [draggingItem], event: originalEvent, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = false
            start?(token)
        }

        private func suppressDropFeedback() -> () -> Void {
            guard let table = enclosingScrollView?.documentView as? NSTableView else { return {} }
            let destinationStyle = table.draggingDestinationFeedbackStyle
            table.draggingDestinationFeedbackStyle = .none
            return { [weak table] in
                table?.draggingDestinationFeedbackStyle = destinationStyle
            }
        }

        private func capturedRows() -> (image: NSImage, frame: NSRect)? {
            guard let table = enclosingScrollView?.documentView as? NSTableView else { return nil }
            let firstRow = table.row(for: self)
            guard firstRow >= 0, rowCount <= table.numberOfRows - firstRow else { return nil }
            let lastRow = firstRow + rowCount - 1
            let rows = table.rect(ofRow: firstRow).union(table.rect(ofRow: lastRow))
            let visibleRows = rows.intersection(table.visibleRect)
            guard !visibleRows.isEmpty,
                  let bitmap = table.bitmapImageRepForCachingDisplay(in: visibleRows) else { return nil }

            // Draw the dragged rows without copying their selection background into the preview.
            let highlightedRows: [(NSTableRowView, NSTableView.SelectionHighlightStyle)] =
                table.selectedRowIndexes.compactMap { rowIndex in
                    guard (firstRow ... lastRow).contains(rowIndex),
                          let row = table.rowView(atRow: rowIndex, makeIfNecessary: false) else { return nil }
                    return (row, row.selectionHighlightStyle)
                }
            let highlights = highlightedRows.flatMap { SidebarRowSelection.highlights(in: $0.0) }.filter { !$0.isHidden }
            for (row, _) in highlightedRows { row.selectionHighlightStyle = .none }
            for highlight in highlights { highlight.isHidden = true }
            defer {
                for (row, style) in highlightedRows { row.selectionHighlightStyle = style }
                for highlight in highlights { highlight.isHidden = false }
            }

            table.cacheDisplay(in: visibleRows, to: bitmap)
            bitmap.size = visibleRows.size
            let image = NSImage(size: visibleRows.size)
            image.addRepresentation(bitmap)
            return (image, convert(visibleRows, from: table))
        }

        private func renderedPreview(at origin: NSPoint) -> (image: NSImage, frame: NSRect)? {
            let viewport = enclosingScrollView?.contentSize ?? NSSize(width: 290, height: 480)
            let availableRows = max(1, Int((viewport.height - 48) / 36))
            let width = max(160, viewport.width - 16)
            var image: NSImage?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                image = makeImage?(width, availableRows, window?.backingScaleFactor ?? 1)
            }
            guard let image else { return nil }
            let anchor = convert(origin, from: nil)
            return (image, NSRect(origin: NSPoint(x: anchor.x - image.size.width + 12, y: anchor.y - 18),
                                  size: image.size))
        }

        func draggingSession(
            _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            let finished = endSession
            endSession = nil
            finished?()
        }
    }
}
