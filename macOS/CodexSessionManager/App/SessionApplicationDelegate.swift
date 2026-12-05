import AppKit

@MainActor
final class SessionApplicationDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var windows: [SessionWindowRegistration.WindowView] = []
    private var pendingActivation: (id: UUID, registration: SessionWindowRegistration.WindowView)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }

        let name = String(localized: "CodeX 会话管理")
        button.image = Self.statusImage()
        button.setAccessibilityLabel(name)
        button.toolTip = name
        button.target = self
        button.action = #selector(statusButtonPressed(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let menu = NSMenu()
        let open = menu.addItem(withTitle: String(localized: "打开会话管理"),
                                action: #selector(openFromStatusBar), keyEquivalent: "")
        let exit = menu.addItem(withTitle: String(localized: "退出"),
                                action: #selector(quit), keyEquivalent: "")
        open.target = self
        exit.target = self
        statusItem = item
        statusMenu = menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if let pendingActivation {
            self.pendingActivation = nil
            let registration = pendingActivation.registration
            // The user may have closed the window while Launch Services was activating the app.
            if !registration.isStowed, windows.contains(where: { $0 === registration }) {
                show(registration, refresh: false)
            } else {
                // A delayed reopen can restore the regular activation policy of the stowed app.
                stowApplicationIfNeeded()
            }
            return false
        }

        guard let registration = windows.last else { return true }
        show(registration, refresh: registration.isStowed)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        revealCompletingOperation() ? .terminateCancel : .terminateNow
    }

    func applicationDidResignActive(_ notification: Notification) {
        stowApplicationIfNeeded()
    }

    func register(_ window: SessionWindowRegistration.WindowView) {
        windows.append(window)
    }

    func unregister(_ window: SessionWindowRegistration.WindowView) {
        windows.removeAll { $0 === window }
    }

    func windowBecameMain(_ window: SessionWindowRegistration.WindowView) {
        guard let index = windows.firstIndex(where: { $0 === window }) else { return }
        windows.remove(at: index)
        windows.append(window)
    }

    func allowsClose(of registration: SessionWindowRegistration.WindowView) -> Bool {
        guard let window = registration.window else { return true }
        guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }

        if windows.contains(where: { $0 !== registration && !$0.isStowed }) {
            // Keep the window available until its submitted operation has a result.
            return !registration.model.isCompletingOperation
        }
        guard statusItem?.isVisible == true else { return !registration.model.isCompletingOperation }

        registration.isStowed = true
        window.orderOut(nil)
        stowApplicationIfNeeded()
        return false
    }

    private func stowApplicationIfNeeded() {
        // Wait for an in-flight Launch Services reopen before changing the Dock policy it can restore.
        guard pendingActivation == nil, NSApp.activationPolicy() == .regular, statusItem?.isVisible == true,
              !windows.isEmpty, windows.allSatisfy(\.isStowed) else { return }

        // Let AppKit relinquish the foreground before removing the app from the Dock.
        if NSApp.isActive {
            NSApp.hide(nil)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    @objc private func statusButtonPressed(_ button: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || (event.type == .leftMouseUp && event.modifierFlags.contains(.control)) {
            let y = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            button.highlight(true)
            statusMenu?.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: y), in: button)
            button.highlight(false)
        } else {
            openFromStatusBar()
        }
    }

    @objc private func openFromStatusBar() {
        guard let registration = windows.last, registration.window != nil else { return }
        show(registration, refresh: true)

        if let pendingActivation {
            self.pendingActivation = (pendingActivation.id, registration)
            return
        }
        guard !NSApp.isActive else { return }

        // AppKit can restore the window while another app still owns the foreground.
        let requestID = UUID()
        pendingActivation = (requestID, registration)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor [weak self] in
                guard self?.pendingActivation?.id == requestID else { return }
                self?.pendingActivation = nil
                self?.stowApplicationIfNeeded()
            }
        }
    }

    @objc func quit() {
        guard !revealCompletingOperation() else { return }
        // AppKit can postpone termination while a native sheet is still attached.
        for registration in windows {
            if let window = registration.window, let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
            }
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private func revealCompletingOperation() -> Bool {
        guard let working = windows.last(where: { $0.model.isCompletingOperation }) else { return false }
        show(working, refresh: false)
        return true
    }

    private func show(_ registration: SessionWindowRegistration.WindowView, refresh: Bool) {
        guard let window = registration.window else { return }
        if registration.isStowed, !window.isOnActiveSpace,
           !window.collectionBehavior.contains(.canJoinAllSpaces) {
            // Keep the stowed window eligible to move through asynchronous app activation.
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        registration.isStowed = false
        if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }

        let modal = NSApp.modalWindow ?? window.attachedSheet
        if let modal {
            window.orderFront(nil)
            modal.makeKey()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
        if refresh, modal == nil {
            registration.model.refreshForOpening()
        }
    }

    private static func statusImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            NSColor.black.set()
            let branch = NSBezierPath()
            branch.move(to: NSPoint(x: 4.5, y: 13))
            branch.line(to: NSPoint(x: 4.5, y: 4))
            branch.line(to: NSPoint(x: 9, y: 4))
            branch.move(to: NSPoint(x: 4.5, y: 8.5))
            branch.line(to: NSPoint(x: 9, y: 8.5))
            branch.lineWidth = 1.4
            branch.lineCapStyle = .round
            branch.lineJoinStyle = .round
            branch.stroke()
            for bar in [NSRect(x: 2, y: 12, width: 10, height: 3),
                        NSRect(x: 8, y: 7, width: 8, height: 3),
                        NSRect(x: 8, y: 2.5, width: 7, height: 3)] {
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
