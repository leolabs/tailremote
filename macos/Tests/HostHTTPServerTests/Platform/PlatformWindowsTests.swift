import CoreGraphics
import Foundation
import XCTest
@testable import TailRemote

final class PlatformWindowsTests: XCTestCase {
    private let frame = CGRect(x: 100, y: 200, width: 800, height: 600)
    private typealias Info = PlatformWindows.Info

    func testListKeepsRecognizableWindowsAndPutsOffScreenOnesLast() {
        let windows = [
            Info(id: 1, pid: 10, title: "Elsewhere", frame: frame, onScreen: false),
            Info(id: 2, pid: 10, title: "Front", frame: frame),
            Info(id: 3, pid: 10, title: "", frame: frame),
            Info(id: 4, pid: 11, title: "", frame: frame),
            Info(id: 5, pid: 10, layer: 25, title: "Menu bar item", frame: frame),
            Info(id: 6, pid: 10, title: "Tiny", frame: CGRect(x: 0, y: 0, width: 20, height: 20)),
            Info(id: 7, pid: 10, alpha: 0, title: "Invisible", frame: frame),
            Info(id: 8, pid: 99, title: "TailRemote itself", frame: frame),
            Info(id: 9, pid: 12, title: "Background helper", frame: frame),
            Info(id: 10, pid: 10, title: "Closed", frame: frame, onScreen: false),
            Info(id: 11, pid: 11, title: "", frame: frame, onScreen: false),
        ]
        let kept = PlatformWindows.streamable(windows, app: { pid in
            pid == 12 ? nil : PlatformWindows.App(name: "App \(pid)", bundleID: "app.\(pid)")
        }, isOpen: { $0.id != 10 }, ownPID: 99)
        XCTAssertEqual(kept.map(\.window.id), [2, 4, 1])
    }

    func testWindowIDs() {
        XCTAssertEqual(PlatformWindows.parseID(PlatformWindows.stableID(42)), 42)
        for raw in ["window-", "window--1", "window-4294967296", "window-1x", "main", "display-1"] {
            XCTAssertNil(PlatformWindows.parseID(raw), raw)
        }
        XCTAssertNil(PlatformWindows.resolve("window-4294967295"))
        XCTAssertTrue(CaptureTarget.window(4_294_967_295).bounds.isEmpty)
    }

    func testInputOnlyReachesTheWindowWhenNothingElseIsOnTop() {
        let target = Info(id: 1, pid: 10, frame: frame)
        let point = CGPoint(x: 300, y: 300)
        func inFront(_ above: [Info], sheet: CGWindowID? = nil) -> Bool {
            PlatformWindows.isInFront(target, at: point, windows: above + [target], sheet: sheet)
        }
        XCTAssertTrue(inFront([]))
        XCTAssertFalse(inFront([Info(id: 2, pid: 11, frame: frame)]))
        XCTAssertFalse(inFront([Info(id: 2, pid: 11, layer: 3, frame: frame)]), "floating panel of another app")
        XCTAssertTrue(inFront([Info(id: 2, pid: 11, frame: CGRect(x: 0, y: 0, width: 150, height: 250))]), "covers another spot")
        XCTAssertTrue(inFront([Info(id: 2, pid: 10, layer: 101, frame: frame)]), "the app's own menu")
        XCTAssertTrue(inFront([Info(id: 2, pid: 11, layer: 20, frame: frame)]), "the Dock spans the screen")
        XCTAssertFalse(inFront([Info(id: 2, pid: 10, frame: frame)]), "another window of the same app")
        XCTAssertTrue(inFront([Info(id: 2, pid: 10, frame: frame)], sheet: 2))
        XCTAssertFalse(PlatformWindows.isInFront(target, at: .zero, windows: [target]))
    }

    func testImageBoundsFollowTheCapturedArea() {
        let surface = CGSize(width: 400, height: 332)
        let plain = CaptureLayout(contentRect: CGRect(origin: .zero, size: surface), contentScale: 1, surfaceSize: surface)
        XCTAssertEqual(plain.imageBounds(contentOrigin: CGPoint(x: 200, y: 637)), CGRect(x: 200, y: 637, width: 400, height: 332))

        // Values measured with a menu sticking out below the window.
        let scale = 332.0 / 399.0
        let menu = CaptureLayout(contentRect: CGRect(x: 0, y: 0, width: 400 * scale, height: 332), contentScale: scale, surfaceSize: surface)
        let bounds = menu.imageBounds(contentOrigin: CGPoint(x: 200, y: 637))
        XCTAssertEqual(bounds.height, 399, accuracy: 0.01)
        XCTAssertEqual(bounds.minX + (400 * scale / 400) * bounds.width, 600, accuracy: 0.01, "right edge of the window")
    }

    func testContentOriginFindsMenusThatStickOut() {
        let menu = CGRect(x: 60, y: 300, width: 200, height: 700)
        let unrelated = CGRect(x: 0, y: 0, width: 50, height: 50)
        func origin(_ size: CGSize, _ others: [CGRect]) -> CGPoint {
            WindowTracker.contentOrigin(window: frame, contentSize: size) { others }
        }
        XCTAssertEqual(origin(frame.size, [menu]), frame.origin)
        XCTAssertEqual(origin(frame.union(menu).size, [unrelated, menu]), CGPoint(x: 60, y: 200))
        XCTAssertEqual(origin(CGSize(width: 1234, height: 1234), [menu]), frame.origin)
    }

    // MARK: Input

    private func button(down: Bool, x: UInt16 = 32768, y: UInt16 = 32768) throws -> Data {
        var data = Data([down ? 0x02 : 0x03, 0, 0])
        for value in [x, y] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: [0, 0, 0, 0])
        guard case .mouseButton(down, _, 0, x, y, _) = BinaryInputFrame.decode(data) else {
            throw MediaError("Unexpected mouse button layout")
        }
        return data
    }

    func testWindowBoundsMoveAndDroppedPressesStayDropped() throws {
        var posted: [CGEvent] = []
        var allowed = true
        var asked: [CGPoint?] = []
        let session = PlatformInputSession(bounds: .zero) { posted.append($0) }
        session.isSecureEventInputEnabled = { false }
        session.setWindow(bounds: CGRect(x: 100, y: 200, width: 1001, height: 501)) { point, _ in
            asked.append(point)
            return allowed
        }
        session.handle(try button(down: true, x: 0, y: 0))
        session.updateWindowBounds(CGRect(x: 500, y: 600, width: 1001, height: 501))
        session.handle(try button(down: false, x: 0, y: 0))
        XCTAssertEqual(posted.map(\.location), [CGPoint(x: 100, y: 200), CGPoint(x: 500, y: 600)])
        XCTAssertEqual(asked, [CGPoint(x: 100, y: 200)])

        posted.removeAll()
        allowed = false
        session.handle(try button(down: true))
        session.handle(try button(down: false))
        XCTAssertTrue(posted.isEmpty, "neither the press nor its release may reach another app")

        // Back to a display: no gate, and the display's own bounds.
        session.setDisplay(CGMainDisplayID())
        session.handle(try button(down: true, x: 0, y: 0))
        XCTAssertEqual(posted.map(\.location), [CGDisplayBounds(CGMainDisplayID()).origin])
        session.stop()
    }

    func testHelperMessagesCarryWindowBounds() throws {
        let frame = try button(down: true)
        func message(_ bounds: CGRect?) throws -> [String: Any] {
            let line = try XCTUnwrap(PrivilegedInputClient.buildForwardLine(sessionID: "s", display: 1, bounds: bounds, data: frame))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let bounds = CGRect(x: -20.5, y: 30, width: 400, height: 300)
        XCTAssertEqual(PrivilegedInputDaemon.windowBounds(try message(bounds)["bounds"]), bounds)
        XCTAssertNil(try message(nil)["bounds"])
        for bad: Any in [[1, 2, 3], [0, 0, 0, 10], ["a", 0, 1, 1], "x"] { XCTAssertNil(PrivilegedInputDaemon.windowBounds(bad)) }

        var posted: [CGEvent] = []
        var sessions: [String: PlatformInputSession] = [:]
        PrivilegedInputDaemon.dispatchSessionFrame(
            sessions: &sessions, sessionKey: "s", displayID: CGMainDisplayID(), bounds: CGRect(x: 10, y: 20, width: 101, height: 101),
            payloadData: try button(down: true, x: 65535, y: 65535)
        ) { _ in PlatformInputSession(bounds: .zero) { posted.append($0) } }
        XCTAssertEqual(posted.map(\.location), [CGPoint(x: 110, y: 120)])
    }

    // MARK: Routes

    @MainActor
    func testClosedWindowsAreRejected() async throws {
        let host = HostController()
        host.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: "A3K9M7")
        func send(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> HostResponse {
            await host.handle(HostRequest(
                method: method, path: path, body: try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data(),
                local: false, direct: true, directToken: "A3K9M7", clientIP: "203.0.113.5", hostHeader: "192.168.1.10:7444"
            ))
        }
        let gone = "window-4294967295"
        let offer = try await send("POST", "/api/offer", ["sdp": "v=0", "displayID": gone, "fps": 60, "audio": false])
        XCTAssertEqual(offer.status, 404)
        let drop = try await send("POST", "/api/drop-target", ["x": 0.5, "y": 0.5, "display": gone])
        XCTAssertEqual(drop.status, 404)
        let list = try await send("GET", "/api/windows")
        XCTAssertEqual(list.status, 200)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        for row in rows {
            let id = try XCTUnwrap(row["id"] as? String)
            XCTAssertNotNil(PlatformWindows.parseID(id))
            XCTAssertEqual(row["isWindow"] as? Bool, true)
        }
    }
}
