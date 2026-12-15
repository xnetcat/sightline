import Testing
@testable import SightlineIntegrations

@Test func originPolicyAllowsOnlyLocalPagesByDefault() {
    #expect(GazeServer.isAllowed(origin: nil, policy: .localOnly))
    #expect(GazeServer.isAllowed(origin: "http://localhost:8000", policy: .localOnly))
    #expect(GazeServer.isAllowed(origin: "http://127.0.0.1:5173", policy: .localOnly))
    #expect(!GazeServer.isAllowed(origin: "https://example.com", policy: .localOnly))
    #expect(!GazeServer.isAllowed(origin: "null", policy: .localOnly))
    #expect(!GazeServer.isAllowed(origin: "https://localhost.evil.example", policy: .localOnly))
    #expect(GazeServer.isAllowed(origin: "https://example.com", policy: .any))
}
