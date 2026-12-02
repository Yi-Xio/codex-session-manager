import SwiftUI
import SessionCore

struct BrowserDetailPane<Heading: View, Rows: View, Actions: View>: View {
    let selection: SessionCatalog.SidebarItemID
    let restriction: SessionBrowserModel.OperationRestriction?
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let rows: () -> Rows
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                heading()
                VStack(spacing: 0, content: rows)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(.quaternary)
                            .allowsHitTesting(false)
                    }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(selection)
        .background(Color(nsColor: .windowBackgroundColor))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 8) {
                    if let restriction {
                        Label {
                            Text(restriction.message)
                        } icon: {
                            Image(systemName: [.migrating, .deleting, .cleaningWorkspace].contains(restriction)
                                  ? "arrow.triangle.2.circlepath" : "lock")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    }
                    Spacer()
                    HStack(spacing: 8, content: actions)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background(.bar)
        }
    }
}

struct DetailMetadataRow<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

