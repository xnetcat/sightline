import Foundation
import Testing
import SightlineKit
import SightlineTypes
@testable import SightlineIntegrations

@MainActor
struct GazeServerTests {
    func receive(_ task: URLSessionWebSocketTask) async throws -> [String: Any] {
        let msg = try await task.receive()
        guard case .string(let s) = msg else { Issue.record("expected text frame"); return [:] }
        return try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
    }

    @Test func helloAndGazeMessages() async throws {
        let engine = FakeEngine()
        let server = GazeServer(engine: engine, port: 0)
        try server.start()
        defer { server.stop() }
        #expect(server.isRunning && server.port != 0)

        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
        task.resume()
        let hello = try await receive(task)
        #expect(hello["type"] as? String == "hello")
        #expect(hello["version"] as? Int == 1)
        let screen = try #require(hello["screen"] as? [String: Double])
        #expect(screen["widthPoints"] == 1512 && screen["heightMM"] == 196)

        // Wait for the server to register the client, then push gaze updates.
        for _ in 0..<50 where server.clientCount == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(server.clientCount == 1)
        engine.push(snapshot(gaze(at: CGPoint(x: 756, y: 491), t: 42)))
        let g = try await receive(task)
        #expect(g["type"] as? String == "gaze" && g["status"] as? String == "tracking")
        #expect(g["x"] as? Double == 756 && g["y"] as? Double == 491)
        #expect(g["xNorm"] as? Double == 0.5 && g["yNorm"] as? Double == 0.5)
        #expect(g["fixation"] as? Bool == true && g["onScreen"] as? Bool == true)
        #expect(g["rawX"] as? Double == 759 && g["confidence"] as? Double == 0.9 && g["t"] as? Double == 42)
        let head = try #require(g["head"] as? [String: Double])
        #expect(head["yaw"] == 1 && head["distanceMM"] == 550 && g["lidAngle"] as? Double == 110)

        engine.push(snapshot(nil, status: .searching))
        let s = try await receive(task)
        #expect(s["status"] as? String == "searching" && s["x"] == nil)

        task.cancel(with: .goingAway, reason: nil)
        for _ in 0..<100 where server.clientCount > 0 {
            engine.push(snapshot(gaze(at: CGPoint(x: 1, y: 1), t: 43)))
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(server.clientCount == 0)
    }

    /// The hello describes the display as it is now, and connected clients get a new one when the display mode changes.
    @Test func helloFollowsTheDisplayMode() async throws {
        let engine = FakeEngine()
        let server = GazeServer(engine: engine, port: 0)
        try server.start()
        defer { server.stop() }
        // Changed after the server started: a new client still gets the current geometry.
        engine.screen.sizePoints = Vec2(1800, 1169)
        server.refreshHello()
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        let first = try await receive(task)
        #expect((first["screen"] as? [String: Double])?["widthPoints"] == 1800)
        for _ in 0..<50 where server.clientCount == 0 { try await Task.sleep(nanoseconds: 20_000_000) }

        // Mode change while connected: the next snapshot brings an updated hello before the gaze message.
        engine.screen.sizePoints = Vec2(1352, 878)
        engine.push(snapshot(gaze(at: CGPoint(x: 676, y: 439), t: 1)))
        let updated = try await receive(task)
        #expect(updated["type"] as? String == "hello")
        #expect((updated["screen"] as? [String: Double])?["widthPoints"] == 1352)
        let g = try await receive(task)
        #expect(g["type"] as? String == "gaze" && g["xNorm"] as? Double == 0.5)
        // No change, no repeat.
        engine.push(snapshot(gaze(at: CGPoint(x: 676, y: 439), t: 2)))
        #expect(try await receive(task)["type"] as? String == "gaze")
    }

    @Test func portInUseThrowsAndStopFrees() throws {
        let a = GazeServer(engine: FakeEngine(), port: 0)
        try a.start()
        let b = GazeServer(engine: FakeEngine(), port: a.port)
        #expect(throws: (any Error).self) { try b.start() }
        a.stop()
        #expect(!a.isRunning)
    }

    @Test func worksWithMockEngine() async throws {
        let engine = MockEngine()
        let server = GazeServer(engine: engine, port: 0)
        try server.start()
        defer { server.stop(); engine.stop() }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
        task.resume()
        _ = try await receive(task)
        engine.start()
        var gotGaze = false
        for _ in 0..<60 where !gotGaze {
            let m = try await receive(task)
            gotGaze = m["type"] as? String == "gaze" && m["x"] != nil
        }
        #expect(gotGaze)
        task.cancel(with: .goingAway, reason: nil)
    }
}

/// A plain TCP connection to the loopback port that never starts the WebSocket handshake.
private final class RawSocket {
    let fd: Int32
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(fd); return nil }
    }
    deinit { close(fd) }

    /// Sends a WebSocket upgrade request and returns the first line of the response ("" when none within `seconds`).
    func handshakeStatusLine(within seconds: Double) -> String {
        let request = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        _ = request.withCString { send(fd, $0, strlen($0), 0) }
        var received = Data()
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !received.contains(0x0A) {
            guard poll(&pfd, 1, 100) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            received.append(contentsOf: buffer.prefix(n))
        }
        let text = String(decoding: received, as: UTF8.self)
        return text.components(separatedBy: "\r\n").first ?? ""
    }

    /// Whether the server closed the connection within `seconds` (EOF or reset on read).
    func closedByPeer(within seconds: Double) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let n = poll(&pfd, 1, 100)
            if n > 0 {
                var byte: UInt8 = 0
                let r = recv(fd, &byte, 1, 0)
                if r <= 0 { return true }
            }
        }
        return false
    }
}

@MainActor
struct GazeServerLimitTests {
    @Test func connectionsThatNeverHandshakeAreClosed() async throws {
        let server = GazeServer(engine: FakeEngine(), port: 0, handshakeTimeout: 1)
        try server.start()
        defer { server.stop() }
        let sockets = (0..<5).compactMap { _ in RawSocket(port: server.port) }
        #expect(sockets.count == 5)
        var seen = 0
        for _ in 0..<100 where seen < 5 {
            seen = max(seen, server.pendingHandshakeCount)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(seen > 0)  // they were accepted (and held) before timing out
        for s in sockets { #expect(s.closedByPeer(within: 10)) }
        for _ in 0..<100 where server.pendingHandshakeCount > 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.pendingHandshakeCount == 0)
        #expect(server.clientCount == 0)
    }

    @Test func pendingHandshakesAreCappedAndRealClientsStillGetIn() async throws {
        let server = GazeServer(engine: FakeEngine(), port: 0, maxClients: 4, handshakeTimeout: 0.5)
        try server.start()
        defer { server.stop() }
        let flood = (0..<10).compactMap { _ in RawSocket(port: server.port) }
        for _ in 0..<100 where server.pendingHandshakeCount < 4 { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(server.pendingHandshakeCount <= 4)
        // Beyond the cap, connections are closed straight away.
        #expect(flood.filter { $0.closedByPeer(within: 0.3) }.count >= 6)
        // Once the stalled ones time out, a real client connects.
        for s in flood { _ = s.closedByPeer(within: 5) }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        let hello = try await task.receive()
        guard case .string(let text) = hello else { Issue.record("expected text"); return }
        #expect(text.contains("\"hello\""))
    }

    /// A client beyond the limit is refused during the handshake, not upgraded ("101") and then dropped in silence.
    @Test func clientBeyondTheLimitIsRefusedBeforeTheUpgrade() async throws {
        let server = GazeServer(engine: FakeEngine(), port: 0, maxClients: 2)
        try server.start()
        defer { server.stop() }
        var tasks: [URLSessionWebSocketTask] = []
        for _ in 0..<2 {
            let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
            task.resume()
            _ = try await task.receive()
            tasks.append(task)
        }
        defer { for t in tasks { t.cancel(with: .goingAway, reason: nil) } }
        for _ in 0..<100 where server.clientCount < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.clientCount == 2)
        let third = try #require(RawSocket(port: server.port))
        let status = third.handshakeStatusLine(within: 5)
        #expect(status.hasPrefix("HTTP/1.1 ") && !status.hasPrefix("HTTP/1.1 101"), "got \(status)")
        #expect(server.clientCount == 2)
        // A place frees up: the next client gets in.
        tasks.removeLast().cancel(with: .goingAway, reason: nil)
        for _ in 0..<200 where server.clientCount > 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        let fourth = try #require(RawSocket(port: server.port))
        #expect(fourth.handshakeStatusLine(within: 5).hasPrefix("HTTP/1.1 101"))
    }

    @Test func oversizedClientMessageClosesTheConnection() async throws {
        let server = GazeServer(engine: FakeEngine(), port: 0)
        try server.start()
        defer { server.stop() }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(server.port)")!)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        _ = try await task.receive()
        for _ in 0..<100 where server.clientCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.clientCount == 1)

        // Small messages are allowed (and ignored).
        try await task.send(.string("hi"))
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(server.clientCount == 1)

        // One over the limit is not buffered: the server drops the client.
        try? await task.send(.data(Data(count: GazeServer.maxInboundMessageBytes + 1)))
        for _ in 0..<300 where server.clientCount > 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.clientCount == 0)
    }
}
