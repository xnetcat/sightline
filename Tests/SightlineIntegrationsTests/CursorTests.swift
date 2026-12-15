import CoreGraphics
import Foundation
import Testing
import SightlineTypes
@testable import SightlineIntegrations

struct WarpPolicyTests {
    let p = WarpPolicy()
    let g = gaze(at: CGPoint(x: 800, y: 500), t: 10)

    @Test func teleportRequiresRecentOnScreenConfident() {
        #expect(p.teleportTarget(gaze: g, now: 10.1) == CGPoint(x: 800, y: 500))
        #expect(p.teleportTarget(gaze: g, now: 10.3) == nil)                       // stale
        #expect(p.teleportTarget(gaze: gaze(at: .zero, t: 10, onScreen: false), now: 10.1) == nil)
        #expect(p.teleportTarget(gaze: gaze(at: .zero, t: 10, confidence: 0.2), now: 10.1) == nil)
        #expect(p.teleportTarget(gaze: nil, now: 10) == nil)
        // Teleport does not need a fixation.
        #expect(p.teleportTarget(gaze: gaze(at: CGPoint(x: 5, y: 5), t: 10, fixation: false), now: 10.1) != nil)
    }

    @Test func assistWarpsAfterIdleWhenFar() {
        let t = p.assistTarget(gaze: g, pointer: CGPoint(x: 100, y: 100), now: 10.1, idleBefore: 0.5, buttonDown: false, lastWarp: nil)
        #expect(t == CGPoint(x: 800, y: 500))
        #expect(p.assistTarget(gaze: g, pointer: CGPoint(x: 100, y: 100), now: 10.1, idleBefore: nil, buttonDown: false, lastWarp: nil) != nil)
    }

    @Test func assistRefusals() {
        let far = CGPoint(x: 100, y: 100)
        #expect(p.assistTarget(gaze: g, pointer: far, now: 10.1, idleBefore: 0.1, buttonDown: false, lastWarp: nil) == nil)    // not idle
        #expect(p.assistTarget(gaze: g, pointer: far, now: 10.1, idleBefore: 1, buttonDown: true, lastWarp: nil) == nil)       // dragging
        #expect(p.assistTarget(gaze: g, pointer: far, now: 10.1, idleBefore: 1, buttonDown: false, lastWarp: 9.8) == nil)      // cooldown
        #expect(p.assistTarget(gaze: g, pointer: far, now: 10.1, idleBefore: 1, buttonDown: false, lastWarp: 9.0) != nil)
        #expect(p.assistTarget(gaze: g, pointer: CGPoint(x: 700, y: 450), now: 10.1, idleBefore: 1, buttonDown: false, lastWarp: nil) == nil) // near
        let moving = gaze(at: CGPoint(x: 800, y: 500), t: 10, fixation: false)
        #expect(p.assistTarget(gaze: moving, pointer: far, now: 10.1, idleBefore: 1, buttonDown: false, lastWarp: nil) == nil)  // saccade
        let weak = gaze(at: CGPoint(x: 800, y: 500), t: 10, confidence: 0.3)
        #expect(p.assistTarget(gaze: weak, pointer: far, now: 10.1, idleBefore: 1, buttonDown: false, lastWarp: nil) == nil)
        #expect(p.assistTarget(gaze: g, pointer: far, now: 10.5, idleBefore: 1, buttonDown: false, lastWarp: nil) == nil)      // stale gaze
    }
}

@MainActor
struct CursorControllerTests {
    @Test func hotkeyTeleport() {
        let engine = FakeEngine(), pointer = FakePointer(), keys = FakeHotKeys(), mouse = FakeMouse()
        var now = 10.1
        let c = CursorController(engine: engine, mode: .teleportOnHotkey, pointer: pointer, hotKeys: keys, mouse: mouse, clock: { now })
        #expect(keys.registered == [HotKey.default])
        #expect(c.hotKeyRegistered)
        #expect(!mouse.running)
        engine.push(snapshot(gaze(at: CGPoint(x: 640, y: 360), t: 10)))
        keys.fire?()
        #expect(pointer.warps == [CGPoint(x: 640, y: 360)])
        now = 11   // gaze now stale
        keys.fire?()
        #expect(pointer.warps.count == 1)
    }

    @Test func hotkeyFailureAndModeSwitch() {
        let engine = FakeEngine(), keys = FakeHotKeys(), mouse = FakeMouse()
        keys.fail = true
        let c = CursorController(engine: engine, mode: .teleportOnHotkey, pointer: FakePointer(), hotKeys: keys, mouse: mouse)
        #expect(!c.hotKeyRegistered)
        c.mode = .assistOnMouseMove
        #expect(mouse.running)
        c.mode = .off
        #expect(!mouse.running)
    }

    @Test func assistFlow() {
        let engine = FakeEngine(), pointer = FakePointer(), mouse = FakeMouse()
        var now = 10.0
        let controller = CursorController(engine: engine, mode: .assistOnMouseMove, pointer: pointer, hotKeys: FakeHotKeys(), mouse: mouse, clock: { now })
        engine.push(snapshot(gaze(at: CGPoint(x: 900, y: 600), t: 10)))
        // First movement after idle: warp.
        now = 10.05
        mouse.send(MouseEvent(kind: .moved, locationDisplay: CGPoint(x: 100, y: 100), timestamp: 10.05))
        #expect(pointer.warps == [CGPoint(x: 900, y: 600)])
        // Continuing movement: no second warp.
        now = 10.07
        mouse.send(MouseEvent(kind: .moved, locationDisplay: CGPoint(x: 910, y: 610), timestamp: 10.07))
        #expect(pointer.warps.count == 1)
        // Idle again, but the gaze moved far away and we are still within the cooldown: no warp.
        now = 10.55
        engine.push(snapshot(gaze(at: CGPoint(x: 100, y: 100), t: 10.5)))
        mouse.send(MouseEvent(kind: .moved, locationDisplay: CGPoint(x: 910, y: 610), timestamp: 10.55))
        #expect(pointer.warps.count == 1)
        // After the cooldown with a button held (drag): no warp.
        now = 12.0
        engine.push(snapshot(gaze(at: CGPoint(x: 100, y: 100), t: 11.95)))
        mouse.send(MouseEvent(kind: .moved, locationDisplay: CGPoint(x: 910, y: 610), timestamp: 12.0, buttonDown: true))
        #expect(pointer.warps.count == 1)
        // Released and idle: warp.
        now = 13.0
        engine.push(snapshot(gaze(at: CGPoint(x: 100, y: 100), t: 12.95)))
        mouse.send(MouseEvent(kind: .moved, locationDisplay: CGPoint(x: 910, y: 610), timestamp: 13.0))
        #expect(pointer.warps.last == CGPoint(x: 100, y: 100))
        #expect(controller.warpCount == 2)
    }
}
