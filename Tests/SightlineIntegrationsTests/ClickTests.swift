import CoreGraphics
import Testing
@testable import SightlineIntegrations

@MainActor
struct ClickRefinementTests {
    @Test func clicksFeedEngine() {
        let engine = FakeEngine(), mouse = FakeMouse()
        let c = ClickRefinement(engine: engine, mouse: mouse)
        #expect(!mouse.running)
        c.isEnabled = true
        #expect(mouse.running)
        func down(_ x: Double, _ y: Double, count: Int = 1) -> MouseEvent {
            MouseEvent(kind: .leftDown, locationDisplay: CGPoint(x: x, y: y), timestamp: 1, clickCount: count, buttonDown: true)
        }
        mouse.send(down(300, 200))
        #expect(engine.refinements == [CGPoint(x: 300, y: 200)])
        mouse.send(down(300, 200, count: 2))            // second click of a double click
        mouse.send(down(5000, 200))                      // off the built-in display
        mouse.send(down(-10, 20))
        #expect(engine.refinements.count == 1)
        mouse.send(MouseEvent(kind: .dragged, locationDisplay: .zero, timestamp: 2, buttonDown: true))
        mouse.send(down(400, 400))                       // click while a drag is in progress
        #expect(engine.refinements.count == 1)
        mouse.send(MouseEvent(kind: .leftUp, locationDisplay: .zero, timestamp: 3))
        mouse.send(down(400, 400))
        #expect(engine.refinements.count == 2)
        c.isEnabled = false
        #expect(!mouse.running)
    }
}
