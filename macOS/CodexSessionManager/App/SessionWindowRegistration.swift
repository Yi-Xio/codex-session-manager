import AppKit
import SwiftUI
import SessionCore

struct SessionWindowRegistration: NSViewRepresentable {
    let applicationDelegate: SessionApplicationDelegate
    let model: SessionBrowserModel
    @Binding var isStowed: Bool

    func makeNSView(context: Context) -> WindowView {
        WindowView(applicationDelegate: applicationDelegate, model: model, isStowed: $isStowed)
    }

    func updateNSView(_ view: WindowView, context: Context) {}

    static func dismantleNSView(_ view: WindowView, coordinator: Void) {
        view.detach()
    }

    final class WindowView: NSView, NSWindowDelegate {
        let model: SessionBrowserModel
        @Binding var isStowed: Bool
        private weak var applicationDelegate: SessionApplicationDelegate?
        private weak var registeredWindow: NSWindow?
        // AppKit queries the delegate through NSObject's nonisolated forwarding methods.
        nonisolated(unsafe) private weak var previousDelegate: (any NSWindowDelegate)?

        init(applicationDelegate: SessionApplicationDelegate, model: SessionBrowserModel, isStowed: Binding<Bool>) {
            self.applicationDelegate = applicationDelegate
            self.model = model
            _isStowed = isStowed
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("Session windows are registered from SwiftUI")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== registeredWindow else { return }
            detach()
            guard let window else { return }
            registeredWindow = window
            previousDelegate = window.delegate
            window.delegate = self
            applicationDelegate?.register(self)
        }

        func detach() {
            if let registeredWindow, registeredWindow.delegate === self {
                registeredWindow.delegate = previousDelegate
            }
            registeredWindow = nil
            previousDelegate = nil
            applicationDelegate?.unregister(self)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard applicationDelegate?.allowsClose(of: self) != false else { return false }
            return previousDelegate?.windowShouldClose?(sender) ?? true
        }

        func windowWillClose(_ notification: Notification) {
            applicationDelegate?.unregister(self)
            previousDelegate?.windowWillClose?(notification)
        }

        func windowDidBecomeMain(_ notification: Notification) {
            applicationDelegate?.windowBecameMain(self)
            previousDelegate?.windowDidBecomeMain?(notification)
        }

        override nonisolated func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || previousDelegate?.responds(to: selector) == true
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
            if let previousDelegate, previousDelegate.responds(to: selector) {
                return previousDelegate
            }
            return super.forwardingTarget(for: selector)
        }
    }
}
