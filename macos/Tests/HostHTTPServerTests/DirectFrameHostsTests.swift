import Foundation
import XCTest
@testable import TailRemote

final class DirectFrameHostsTests: XCTestCase {
    private let token = "A3K9M7"
    private var root: URL!
    private var server: HostHTTPServer!
    private var runTask: Task<Void, Error>!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TailRemote-frame-hosts-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><html><body>ok</body></html>".utf8).write(to: root.appendingPathComponent("index.html"))
        server = HostHTTPServer(
            webRoot: root,
            port: 0,
            handler: { _ in try .json(["ok": true]) },
            createUpload: { _, _, _, _, _, _ in throw PlatformError("unused", status: 500) },
            downloadLookup: { _ in nil }
        )
        let instance = server!
        runTask = Task { try await instance.run() }
        try await instance.waitUntilListening()
    }

    override func tearDown() async throws {
        await server?.stop()
        runTask?.cancel()
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    private func unusedPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 ? getsockname(fd, $0, &len) : -1
            }
        }
        XCTAssertEqual(result, 0)
        return UInt16(bigEndian: addr.sin_port)
    }

    private func get(_ path: String, on port: UInt16, headers: [String: String] = [:]) throws -> WireResponse {
        let client = try TCPClient(host: "127.0.0.1", port: port)
        var lines = ["GET \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)", "Connection: close"]
        for (key, value) in headers { lines.append("\(key): \(value)") }
        try client.write(lines.joined(separator: "\r\n") + "\r\n\r\n")
        return try client.response()
    }

    func testParseNormalizesAndDeduplicates() {
        let parsed = DirectNetworkConfig.parseFrameHosts(
            " HomeAssistant.local, 192.168.1.10:8123,, https://dash.example.com/ ,*.lan.example,homeassistant.local, "
        )
        XCTAssertEqual(parsed.hosts, ["homeassistant.local", "192.168.1.10:8123", "dash.example.com", "*.lan.example"])
        XCTAssertEqual(parsed.invalid, [])
        XCTAssertNil(DirectNetworkConfig().frameAncestorsPolicy)
        XCTAssertEqual(
            DirectNetworkConfig(frameHosts: parsed.hosts).frameAncestorsPolicy,
            "frame-ancestors homeassistant.local:* 192.168.1.10:8123 dash.example.com:* *.lan.example:*"
        )
    }

    func testParseRejectsUnsafeEntries() {
        for entry in [
            "*", "*.", "*:80", "a.*.b", "a..b", "a.local/path", "http://a.local/path", "ftp://a.local", "[::1]", "::1",
            "a b", "a;script-src", "'self'", "a\r\nx-evil: 1", "a:0", "a:65536", "a:+80", "a:", "a:*", "bücher.example"
        ] {
            let parsed = DirectNetworkConfig.parseFrameHosts("ok.local,\(entry)")
            XCTAssertEqual(parsed.hosts, ["ok.local"], entry)
            XCTAssertEqual(parsed.invalid, [entry], entry)
        }
    }

    func testSettingsPersistence() throws {
        let file = root.appendingPathComponent("settings.json")
        let config = DirectNetworkConfig(enabled: true, port: 7444, token: token, frameHosts: ["a.local", "b.local:81"])
        try SettingsStore.saveDirectNetwork(config, to: file)
        XCTAssertEqual(SettingsStore.loadDirectNetwork(from: file), config)

        // Settings written before this option existed.
        try SettingsStore.update(at: file) { $0["directNetwork"] = ["enabled": true, "port": 7444, "token": "A3K9M7"] }
        XCTAssertEqual(SettingsStore.loadDirectNetwork(from: file), DirectNetworkConfig(enabled: true, port: 7444, token: token))

        // Partial, hand-edited settings keep only valid hosts.
        try SettingsStore.update(at: file) { $0["directNetwork"] = ["enabled": true, "frameHosts": ["a.local", "x; y"]] }
        XCTAssertEqual(SettingsStore.loadDirectNetwork(from: file).frameHosts, ["a.local"])
    }

    func testFrameHeadersFollowAllowlist() async throws {
        let port = try unusedPort()
        let pages = ["/", "/?token=\(token)", "/t/\(token)"]

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token))
        for path in pages {
            let response = try get(path, on: port)
            XCTAssertEqual(response.headers["x-frame-options"], "DENY", path)
            XCTAssertNil(response.headers["content-security-policy"], path)
        }

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token, frameHosts: ["dash.local"]))
        for path in pages {
            let response = try get(path, on: port)
            XCTAssertNil(response.headers["x-frame-options"], path)
            XCTAssertEqual(response.headers["content-security-policy"], "frame-ancestors dash.local:*", path)
        }
        XCTAssertNotNil(try get("/t/\(token)", on: port).headers["set-cookie"])

        let api = try get("/api/status", on: port)
        XCTAssertEqual(api.status, 401)
        XCTAssertEqual(api.headers["x-frame-options"], "DENY")

        let listening = await server.listeningPort
        let loopback = try get("/", on: XCTUnwrap(listening), headers: [LocalKeyStore.headerName: server.localKey])
        XCTAssertEqual(loopback.status, 200)
        XCTAssertEqual(loopback.headers["x-frame-options"], "DENY")
        XCTAssertNil(loopback.headers["content-security-policy"])
    }

    func testEmbedTokenHeaderSignsInOnlyWithAllowlist() async throws {
        let port = try unusedPort()
        let header = "X-TailRemote-Token"

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token))
        XCTAssertEqual(try get("/api/status", on: port, headers: [header: token]).status, 401)
        XCTAssertEqual(try get("/api/files/download?token=x", on: port).status, 401)
        XCTAssertEqual(try get("/t/\(token)", on: port).headers["location"], "/")

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token, frameHosts: ["dash.local"]))
        XCTAssertEqual(try get("/t/\(token)", on: port).headers["location"], "/#t=\(token)")
        XCTAssertEqual(try get("/t/WRONG1", on: port).headers["location"], "/")
        XCTAssertEqual(try get("/api/status", on: port).status, 401)
        XCTAssertEqual(try get("/api/status", on: port, headers: [header: token.lowercased()]).status, 200)
        // Unknown file tokens are refused by the lookup, not by sign-in.
        XCTAssertEqual(try get("/api/files/download?token=x", on: port).status, 404)

        // A stale cookie or stale header next to a valid credential isn't a failed attempt.
        for _ in 0..<6 {
            XCTAssertEqual(try get("/api/status", on: port, headers: [header: token, "Cookie": "tr_direct=OLD123"]).status, 200)
            XCTAssertEqual(try get("/api/status", on: port, headers: [header: "OLD123", "Cookie": "tr_direct=\(token)"]).status, 200)
        }
    }

    func testEmbedTokenHeaderIsRateLimited() async throws {
        let port = try unusedPort()
        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token, frameHosts: ["dash.local"]))
        let statuses = try (0..<6).map { _ in
            try get("/api/status", on: port, headers: ["X-TailRemote-Token": "WRONG1"]).status
        }
        XCTAssertEqual(statuses, [401, 401, 401, 401, 429, 429])
        XCTAssertEqual(try get("/api/status", on: port, headers: ["X-TailRemote-Token": token]).status, 429)
    }

    func testWindowTitlesNeedTheAccessCode() async throws {
        let port = try unusedPort()
        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token))
        XCTAssertEqual(try get("/api/windows", on: port).status, 401)
    }

    func testShortLinkKeepsViewerOptions() async throws {
        let port = try unusedPort()
        let query = "?hideui=true&display=2&token=\(token)&x=a%0D%0ASet-Cookie:b%26c%23d"
        let options = "/?display=2&hideui=true&x=a%0D%0ASet%2DCookie%3Ab%26c%23d"

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token))
        let plain = try get("/t/\(token)\(query)", on: port)
        XCTAssertEqual(plain.status, 302)
        XCTAssertEqual(plain.headers["location"], options)
        XCTAssertTrue(try XCTUnwrap(plain.headers["set-cookie"]).hasPrefix("tr_direct=\(token);"))
        // A wrong code still opens the passcode prompt with the same options.
        XCTAssertEqual(try get("/t/WRONG1?hideui=true", on: port).headers["location"], "/?hideui=true")

        try await server.configureDirect(DirectNetworkConfig(enabled: true, port: port, token: token, frameHosts: ["dash.local"]))
        XCTAssertEqual(try get("/t/\(token)\(query)", on: port).headers["location"], options + "#t=\(token)")
    }
}
