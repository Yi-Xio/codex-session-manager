import AppKit
import SwiftUI

extension View {
    func sidebarContextMenu<MenuItems: View>(@ViewBuilder _ menuItems: @escaping () -> MenuItems) -> some View {
        contextMenu(menuItems: menuItems)
            .overlay {
                if #available(macOS 14.4, *) {
                    SidebarMenuTarget { NSHostingMenu(rootView: menuItems()) }
                        .accessibilityHidden(true)
                }
            }
    }
}

struct SidebarMenuTarget: NSViewRepresentable {
    let makeMenu: () -> NSMenu

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.makeMenu = makeMenu
    }

    @MainActor
    static func monitorControlClicks(in table: NSTableView) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak table] event in
            guard let table, event.window === table.window, event.modifierFlags.contains(.control) else { return event }
            let location = event.locationInWindow
            let point = table.convert(location, from: nil)
            let index = table.row(at: point)
            guard index >= 0, table.visibleRect.contains(point),
                  let row = table.rowView(atRow: index, makeIfNecessary: false),
                  let target = menuTarget(in: row, at: location) else { return event }
            // AppKit can handle Control-click as a contextual menu before delivering mouseDown to the row.
            target.openMenu(with: event)
            return nil
        }
    }

    @MainActor
    private static func menuTarget(in view: NSView, at location: NSPoint) -> MenuView? {
        guard !view.isHidden, view.bounds.contains(view.convert(location, from: nil)) else { return nil }
        if let target = view as? MenuView { return target }
        for child in view.subviews.reversed() {
            if let target = menuTarget(in: child, at: location) { return target }
        }
        return nil
    }

    final class MenuView: NSView {
        var makeMenu: (() -> NSMenu)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown ||
                      (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            openMenu(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { openMenu(with: event) }
        }

        fileprivate func openMenu(with event: NSEvent) {
            // Present the menu directly so the table doesn't draw a context-menu outline around the row.
            makeMenu?().popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
        }
    }
}
