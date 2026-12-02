import SwiftUI
import SessionCore

struct SidebarFold {
    private(set) var id = UUID()
    let target: SidebarRow.ID
    let rows: [SidebarRow]
    let range: Range<Int>
    private(set) var isCollapsing: Bool
    var visibleRows: CGFloat

    var destination: CGFloat { isCollapsing ? 0 : CGFloat(range.count) }

    init?(
        target: SidebarRow.ID, expanded: [SidebarRow], collapsed: [SidebarRow],
        isCollapsing: Bool, viewportRowCount: Int
    ) {
        let removedCount = expanded.count - collapsed.count
        guard removedCount > 0 else { return nil }
        let first = zip(expanded, collapsed).prefix(while: { $0.id == $1.id }).count
        let range = first..<(first + removedCount)
        guard expanded[..<first].map(\.id) + expanded[range.upperBound...].map(\.id)
                == collapsed.map(\.id) else { return nil }
        // Only retain rows that can be revealed within one viewport during the transition.
        let end = first + min(removedCount, viewportRowCount)
        self.target = target
        rows = Array(expanded[..<end]) + expanded[range.upperBound...]
        self.range = first..<end
        self.isCollapsing = isCollapsing
        visibleRows = isCollapsing ? CGFloat(end - first) : 0
    }

    mutating func reverse() {
        id = UUID()
        isCollapsing.toggle()
    }
}

struct SidebarFoldRow<Content: View>: View {
    let visibleRows: CGFloat
    let index: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        ClippedRowLayout(visibleRows: visibleRows, index: index) {
            content()
        }
            .clipped()
            .contentShape(Rectangle())
    }
}

private struct ClippedRowLayout: Layout {
    var visibleRows: CGFloat
    let index: Int

    nonisolated var animatableData: CGFloat {
        get { visibleRows }
        set { visibleRows = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Reveal the row's measured height without changing its content size.
        let size = subviews.first?.sizeThatFits(.init(width: proposal.width, height: nil)) ?? .zero
        let fraction = min(1, max(0, visibleRows - CGFloat(index)))
        return CGSize(width: size.width, height: size.height * fraction)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
    }
}
