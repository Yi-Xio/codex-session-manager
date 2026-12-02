import SwiftUI
import SessionCore

struct WorkspaceDropTarget: NSViewRepresentable {
    static let pasteboardType = NSPasteboard.PasteboardType("local.codexsessionmanager.workspace-order")

    enum Position {
        case before, after, split
    }

    let position: Position
    let isDragging: Bool
    let accepts: (Data) -> Bool
    let hover: (WorkspaceSidebarLayout.Placement) -> Void
    var leave: () -> Void = {}
    let drop: (Data, WorkspaceSidebarLayout.Placement, CGFloat?) -> Bool

    func makeNSView(context: Context) -> DropView {
        let view = DropView()
        view.registerForDraggedTypes([Self.pasteboardType])
        return view
    }

    func updateNSView(_ view: DropView, context: Context) {
        view.target = self
    }

    final class DropView: NSView {
        var target: WorkspaceDropTarget?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            target?.isDragging == true ? super.hitTest(point) : nil
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard let target, let payload = localPayload(from: sender), target.accepts(payload) else { return [] }
            target.hover(placement(for: sender, position: target.position))
            return .move
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            target?.leave()
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let payload = localPayload(from: sender), target?.accepts(payload) == true else { return false }
            // The sidebar presents the committed order and owns the landing animation.
            sender.animatesToDestination = false
            return true
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let target, let payload = localPayload(from: sender) else { return false }
            let placement = placement(for: sender, position: target.position)
            let offset = enclosingScrollView?.documentView.map { document in
                let y = placement == .before ? bounds.minY : bounds.maxY
                return convert(NSPoint(x: bounds.midX, y: y), to: document).y - document.visibleRect.minY
            }
            return target.drop(payload, placement, offset)
        }

        private func placement(
            for sender: any NSDraggingInfo, position: Position
        ) -> WorkspaceSidebarLayout.Placement {
            switch position {
            case .before: .before
            case .after: .after
            case .split: convert(sender.draggingLocation, from: nil).y < bounds.midY ? .before : .after
            }
        }

        private func localPayload(from sender: any NSDraggingInfo) -> Data? {
            guard sender.draggingSource is NSView,
                  sender.draggingSourceOperationMask.contains(.move) else { return nil }
            return sender.draggingPasteboard.data(forType: WorkspaceDropTarget.pasteboardType)
        }
    }
}
