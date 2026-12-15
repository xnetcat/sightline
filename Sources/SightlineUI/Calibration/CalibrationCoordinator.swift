import AppKit
import SwiftUI
import SightlineKit

final class CalibrationWindow: NSWindow {
    /// Called for key presses before normal dispatch, with the key code and modifier flags. Return true to swallow the key.
    var keyHandler: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // Never let AppKit nudge the window below the menu bar: it must cover the display exactly.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !event.isARepeat, let keyHandler, keyHandler(event.keyCode, event.modifierFlags) { return }
        super.sendEvent(event)
    }
}

/// Presents the full-screen calibration on the built-in display.
@MainActor public final class CalibrationCoordinator {
    private let engine: any GazeEngine
    private var window: CalibrationWindow?
    private var session: CalibrationSession?
    private var cursorHidden = false

    public init(engine: any GazeEngine) { self.engine = engine }

    public var isPresented: Bool { window != nil }

    /// Shows the full-screen calibration. Calls `onFinish` with the result, or nil if the user cancelled
    /// (Esc on the position check or during dots, Close on an error).
    public func present(onFinish: @escaping (CalibrationSummary?) -> Void) {
        present(mode: .full, onFinish: onFinish)
    }

    /// `.validationOnly` shows just the six validation dots and the results (an accuracy check).
    public func present(mode: CalibrationMode, onFinish: @escaping (CalibrationSummary?) -> Void) {
        guard window == nil else { return }
        guard let screen = BuiltInDisplay.screen else { onFinish(nil); return }
        let frame = screen.frame

        // View coordinates map 1:1 to display points: the window covers the display exactly, the
        // hosting view ignores safe areas (notch), and SwiftUI's origin is top-left like the engine's.
        let session = CalibrationSession(engine: engine, screenSize: frame.size, mode: mode)
        let win = CalibrationWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        win.setFrame(frame, display: false)
        win.level = .screenSaver
        win.isOpaque = true
        win.hasShadow = false
        win.backgroundColor = NSColor(srgbRed: 7 / 255, green: 9 / 255, blue: 11 / 255, alpha: 1)
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: CalibrationRootView(session: session))
        host.safeAreaRegions = []
        host.frame = NSRect(origin: .zero, size: frame.size)
        win.contentView = host
        if win.contentView?.bounds.size != frame.size || win.frame != frame {
            NSLog("Sightline calibration: window %@ does not match display %@; dot positions would be offset",
                  NSStringFromRect(win.frame), NSStringFromRect(frame))
        }

        session.onCursorHidden = { [weak self] hide in self?.setCursorHidden(hide) }
        session.onFinish = { [weak self] summary in
            self?.teardown()
            onFinish(summary)
        }
        win.keyHandler = { [weak session] code, flags in
            if session?.handleRefineKey(code, command: flags.contains(.command)) == true { return true }
            switch code {
            case 53: session?.escape(); return true
            case 49: return session?.skip() ?? false
            default: return false
            }
        }
        self.session = session
        self.window = win
        session.begin()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func setCursorHidden(_ hide: Bool) {
        guard hide != cursorHidden else { return }
        cursorHidden = hide
        if hide { NSCursor.hide() } else { NSCursor.unhide() }
    }

    private func teardown() {
        session?.tearDown()
        setCursorHidden(false)
        window?.orderOut(nil)
        window?.close()
        window = nil
        session = nil
    }
}
