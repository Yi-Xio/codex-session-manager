import AppKit
import SwiftUI

struct SidebarRowSelection: NSViewRepresentable {
    func makeNSView(context: Context) -> HighlightView {
        HighlightView()
    }

    func updateNSView(_ view: HighlightView, context: Context) {}

    final class HighlightView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard bounds.width > 1, bounds.height > 1 else { return }
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let accent = NSColor.controlAccentColor
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)

            accent.withAlphaComponent(dark ? 0.23 : 0.12).setFill()
            outline.fill()
            accent.withAlphaComponent(dark ? 0.38 : 0.25).setStroke()
            outline.lineWidth = 1
            outline.stroke()
        }
    }

    static func highlights(in view: NSView) -> [HighlightView] {
        if let highlight = view as? HighlightView { return [highlight] }
        return view.subviews.flatMap { highlights(in: $0) }
    }
}
