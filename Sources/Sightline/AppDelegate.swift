import AppKit
import Combine
import SwiftUI
import SightlineIntegrations
import SightlineKit
import SightlineUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model: AppModel
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    private let trackingItem = NSMenuItem()
    private let overlayItem = NSMenuItem()
    private var cursorItems: [(CursorMode, NSMenuItem)] = []
    private let calibrateItem = NSMenuItem()

    init(model: AppModel) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMainMenu()
        buildStatusItem()
        showMainWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    // Closing the window keeps tracking, the overlay and cursor control running from the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }

    // MARK: window

    @objc func showMainWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Sightline"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .darkAqua)
            w.backgroundColor = NSColor(srgbRed: 7 / 255, green: 9 / 255, blue: 11 / 255, alpha: 1)
            w.minSize = NSSize(width: 900, height: 600)
            w.contentView = NSHostingView(rootView: MainView(model: model))
            w.delegate = self
            if !w.setFrameUsingName("SightlineMainWindow") { w.center() }
            w.setFrameAutosaveName("SightlineMainWindow")
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: w)
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.windowVisibilityChanged(true)
    }

    @objc private func occlusionChanged() {
        model.windowVisibilityChanged(window?.occlusionState.contains(.visible) ?? false)
    }
    func windowWillClose(_ notification: Notification) { model.windowVisibilityChanged(false) }
    func windowDidMiniaturize(_ notification: Notification) { model.windowVisibilityChanged(false) }
    func windowDidDeminiaturize(_ notification: Notification) { model.windowVisibilityChanged(true) }

    // MARK: main menu

    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "About Sightline", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Sightline", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Sightline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let windowItem = NSMenuItem(); main.addItem(windowItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(.separator())
        let open = win.addItem(withTitle: "Sightline", action: #selector(showMainWindow), keyEquivalent: "0")
        open.target = self
        win.addItem(.separator())
        win.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = win
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }

    // MARK: status item

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        let menu = NSMenu()
        menu.delegate = self

        trackingItem.action = #selector(toggleTracking); trackingItem.target = self
        menu.addItem(trackingItem)
        calibrateItem.title = "Calibrate…"; calibrateItem.action = #selector(calibrate); calibrateItem.target = self
        menu.addItem(calibrateItem)
        menu.addItem(.separator())
        overlayItem.title = "Gaze Overlay"; overlayItem.action = #selector(toggleOverlay); overlayItem.target = self
        menu.addItem(overlayItem)
        let cursorParent = NSMenuItem(title: "Cursor Control", action: nil, keyEquivalent: "")
        let cursorMenu = NSMenu()
        for mode in CursorMode.allCases {
            let title: String
            switch mode {
            case .off: title = "Off"
            case .teleportOnHotkey: title = "Jump on Shortcut"
            case .assistOnMouseMove: title = "Assist When Mouse Moves"
            }
            let mi = NSMenuItem(title: title, action: #selector(setCursorMode(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = mode.rawValue
            cursorMenu.addItem(mi)
            cursorItems.append((mode, mi))
        }
        cursorParent.submenu = cursorMenu
        menu.addItem(cursorParent)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Sightline", action: #selector(showMainWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(withTitle: "Quit Sightline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        updateStatusIcon()

        model.live.$snap.map { StatusIconState(phase: StatusPhase(status: $0.status, engineError: nil, calibrated: true)) }
            .removeDuplicates()
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        trackingItem.title = model.isTrackingActive ? "Pause Tracking" : "Start Tracking"
        trackingItem.isEnabled = model.engineError == nil
        calibrateItem.isEnabled = model.canCalibrate
        overlayItem.state = model.overlayOn ? .on : .off
        for (mode, item) in cursorItems { item.state = model.cursorMode == mode ? .on : .off }
    }

    @objc private func toggleTracking() { model.toggleTracking() }
    @objc private func calibrate() { model.calibrate() }
    @objc private func toggleOverlay() { model.toggleOverlay() }
    @objc private func setCursorMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = CursorMode(rawValue: raw) { model.cursorMode = mode }
    }

    private func updateStatusIcon() {
        let state: StatusIconState
        if model.engineError != nil { state = .attention }
        else { state = StatusIconState(phase: model.phase) }
        statusItem?.button?.image = StatusIcon.image(for: state)
        statusItem?.button?.toolTip = "Sightline: " + model.phase.pillText
    }
}

enum StatusIconState: Equatable {
    case tracking, paused, attention
    init(phase: StatusPhase) {
        switch phase {
        case .stopped: self = .paused
        case .needsCameraPermission, .cameraUnavailable, .displayUnavailable, .engineFailed: self = .attention
        default: self = .tracking
        }
    }
}

/// Template reticle icons: a ring with four ticks. Centre dot = tracking, two bars = paused, a mark = needs attention.
enum StatusIcon {
    static func image(for state: StatusIconState) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
            NSColor.black.setStroke(); NSColor.black.setFill()
            let c = NSPoint(x: r.midX, y: r.midY)
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 5.5, y: c.y - 5.5, width: 11, height: 11))
            ring.lineWidth = 1.2
            if state == .attention { ring.setLineDash([2, 2], count: 2, phase: 0) }
            ring.stroke()
            let ticks = NSBezierPath()
            for (dx, dy) in [(0.0, 1.0), (0, -1), (1, 0), (-1, 0)] {
                ticks.move(to: NSPoint(x: c.x + dx * 6.5, y: c.y + dy * 6.5))
                ticks.line(to: NSPoint(x: c.x + dx * 8.5, y: c.y + dy * 8.5))
            }
            ticks.lineWidth = 1.2; ticks.stroke()
            switch state {
            case .tracking: NSBezierPath(ovalIn: NSRect(x: c.x - 1.8, y: c.y - 1.8, width: 3.6, height: 3.6)).fill()
            case .paused:
                NSBezierPath(rect: NSRect(x: c.x - 2.4, y: c.y - 2.2, width: 1.5, height: 4.4)).fill()
                NSBezierPath(rect: NSRect(x: c.x + 0.9, y: c.y - 2.2, width: 1.5, height: 4.4)).fill()
            case .attention:
                NSBezierPath(rect: NSRect(x: c.x - 0.7, y: c.y - 0.5, width: 1.4, height: 3.2)).fill()
                NSBezierPath(ovalIn: NSRect(x: c.x - 0.8, y: c.y - 2.8, width: 1.6, height: 1.6)).fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
