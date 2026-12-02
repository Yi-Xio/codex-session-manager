import SwiftUI
import SessionCore

struct SessionTreeRow: View {
    private static let contentHeight: CGFloat = 26
    private static let verticalPadding: CGFloat = 5
    private static let jumpLabelInset: CGFloat = 8
    static let height = contentHeight + 2 * verticalPadding

    let row: SessionCatalog.Directory.TreeRow
    let activity: Session.Activity
    let isCollapsed: Bool
    let toggleBranch: () -> Void
    let openLinkedSession: ((Session.ID) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isForkLinkHovered = false

    var body: some View {
        let guides = TreeGuides(row: row, showsChildren: !isCollapsed && row.childCount > 0)
        return HStack(spacing: 4) {
            disclosure
            switch row.entry {
            case .session(let session):
                sessionContent(session)
            case .missingParent(_, let parent):
                missingParentContent(parent)
            case .forkLink(_, let target):
                forkLink(to: target)
            }
        }
        .padding(.leading, guides.leadingInset)
        .padding(.trailing, 12)
        .padding(.vertical, Self.verticalPadding)
        .background {
            guides.stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var disclosure: some View {
        Group {
            if row.childCount > 0 {
                Button(action: toggleBranch) {
                    branchChevron
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed ? Text("展开子会话") : Text("折叠子会话"))
                .accessibilityValue(Text(verbatim: row.session?.displayTitle ?? row.id.sessionID))
                .help(isCollapsed ? Text("展开子会话") : Text("折叠子会话"))
            } else {
                Color.clear.accessibilityHidden(true)
            }
        }
        .frame(width: 18, height: Self.contentHeight)
    }

    private func sessionContent(_ session: Session) -> some View {
        HStack(spacing: 7) {
            if row.crossWorkspaceForkSource != nil, let openLinkedSession {
                Button {
                    openLinkedSession(session.id)
                } label: {
                    sessionSummary(session).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                sessionSummary(session)
            }
            if let source = row.crossWorkspaceForkSource {
                forkSourceLink(to: source)
                    .padding(.trailing, Self.jumpLabelInset)
            }
        }
        .accessibilityElement(children: row.crossWorkspaceForkSource == nil ? .combine : .contain)
    }

    private func sessionSummary(_ session: Session) -> some View {
        HStack(spacing: 7) {
            Text(verbatim: session.displayTitle)
                .font(.body.weight(row.childCount > 0 ? .medium : .regular))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
            Spacer(minLength: 4)
            if isCollapsed, row.childCount > 0 {
                branchCount(row.childCount)
            }
            if session.isArchived { Text("已归档") }
            if session.attachedToID != nil { Text("附属会话") }
            if activity.isInUse { SessionInUseIndicator() }
        }
        .font(.caption)
        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        .accessibilityElement(children: .combine)
    }

    private func missingParentContent(_ parent: Session.ID) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: parent)
                .font(.callout.monospaced().weight(.medium))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text("不在索引中")
                .font(.caption)
                .fixedSize()
            if isCollapsed {
                branchCount(row.childCount)
            }
        }
        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        .help("父会话 ID \(parent)")
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func forkSourceLink(to source: Session) -> some View {
        if let openLinkedSession {
            Button {
                openLinkedSession(source.id)
            } label: {
                workspaceJumpLabel(source.directory)
            }
            .buttonStyle(.plain)
            .help("前往分叉来源 \(source.directory)")
            .accessibilityLabel(Text("跳转到分叉来源 \(source.displayTitle)"))
            .accessibilityHint(Text(verbatim: source.directory))
        } else {
            workspaceJumpLabel(source.directory)
        }
    }

    @ViewBuilder
    private func forkLink(to target: Session) -> some View {
        if let openLinkedSession {
            Button {
                openLinkedSession(target.id)
            } label: {
                forkLinkLabel(target)
            }
            .buttonStyle(.plain)
            .onHover { isForkLinkHovered = $0 }
            .help("前往 \(target.directory)")
            .accessibilityLabel(Text("跳转到分叉会话 \(target.displayTitle)"))
            .accessibilityHint(Text(verbatim: target.directory))
        } else {
            forkLinkLabel(target)
        }
    }

    private func forkLinkLabel(_ target: Session) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: target.displayTitle)
                .font(.callout)
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            workspaceJumpLabel(target.directory)
        }
        .padding(.horizontal, Self.jumpLabelInset)
        .frame(maxWidth: .infinity, minHeight: Self.contentHeight, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .labelColor).opacity(isForkLinkHovered ? 0.09 : 0.055))
        }
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    private func workspaceJumpLabel(_ path: String) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: (path as NSString).lastPathComponent)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 76, alignment: .leading)
            Image(systemName: "arrow.up.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .fixedSize(horizontal: true, vertical: false)
    }

    private var branchChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isCollapsed)
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .frame(width: 18, height: Self.contentHeight)
            .contentShape(Rectangle())
    }

    private func branchCount(_ count: Int) -> some View {
        Text(count, format: .number)
            .font(.caption2.monospacedDigit().weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.5), in: Capsule())
            .accessibilityLabel(Text("\(count) 个直接子会话"))
    }
}

private struct TreeGuides: Shape {
    let row: SessionCatalog.Directory.TreeRow
    let showsChildren: Bool

    private let step: CGFloat = 15
    private let maxVisibleDepth = 5
    private var depth: Int { min(row.depth, maxVisibleDepth) }
    var leadingInset: CGFloat { 4 + CGFloat(depth) * step }

    func path(in rect: CGRect) -> Path {
        func lane(_ level: Int) -> CGFloat { rect.minX + 13 + CGFloat(level) * step }
        var lines = Path()
        for level in row.continuingLevels.prefix(while: { $0 < depth - 1 }) {
            lines.move(to: CGPoint(x: lane(level), y: rect.minY))
            lines.addLine(to: CGPoint(x: lane(level), y: rect.maxY))
        }
        if depth > 0 {
            let x = lane(depth - 1)
            let end = lane(depth) + (row.childCount > 0 ? -5 : 8)
            lines.move(to: CGPoint(x: x, y: rect.minY))
            lines.addLine(to: CGPoint(x: x, y: row.hasNextSibling ? rect.maxY : rect.midY))
            lines.move(to: CGPoint(x: x, y: rect.midY))
            lines.addLine(to: CGPoint(x: end, y: rect.midY))
        }
        if showsChildren, row.depth < maxVisibleDepth {
            let x = lane(depth)
            lines.move(to: CGPoint(x: x, y: rect.midY + 8))
            lines.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        return lines
    }
}

struct SessionInUseIndicator: View {
    var body: some View {
        Image(systemName: "circle.fill")
            .font(.system(size: 7))
            .foregroundStyle(Color(nsColor: .systemGreen))
            .accessibilityLabel("会话使用中")
            .help("会话使用中")
    }
}
