import AppKit
import ApplicationServices
import CoreGraphics

/// What a session captures: a whole display, or one window wherever it is on screen.
enum CaptureTarget: Equatable, Sendable {
    case display(CGDirectDisplayID)
    case window(CGWindowID)

    /// Current position in global screen coordinates. Empty when the window is gone.
    var bounds: CGRect {
        switch self {
        case .display(let id): return CGDisplayBounds(id)
        case .window(let id): return PlatformWindows.info(id)?.frame ?? .zero
        }
    }
}

/// Describes how ScreenCaptureKit placed the captured content inside a frame. All sizes are in points.
struct CaptureLayout: Equatable, Sendable {
    var contentRect: CGRect
    var contentScale: CGFloat
    var surfaceSize: CGSize

    /// Unscaled size of the captured content. Larger than the window while one of its menus sticks out.
    var contentSize: CGSize {
        CGSize(width: contentRect.width / contentScale, height: contentRect.height / contentScale)
    }

    /// The screen area that the whole frame stands for, given where the content's top left corner is on screen.
    func imageBounds(contentOrigin: CGPoint) -> CGRect {
        CGRect(x: contentOrigin.x - contentRect.minX / contentScale,
               y: contentOrigin.y - contentRect.minY / contentScale,
               width: surfaceSize.width / contentScale, height: surfaceSize.height / contentScale)
    }
}

/// Lists, looks up and raises other apps' windows. Everything here can block briefly, and is safe off the main thread.
enum PlatformWindows {
    struct Info: Equatable, Sendable {
        var id: CGWindowID
        var pid: pid_t
        var layer: Int
        var alpha: Double
        var title: String
        var owner: String
        var frame: CGRect
        var onScreen: Bool

        init(id: CGWindowID, pid: pid_t, layer: Int = 0, alpha: Double = 1, title: String = "",
             owner: String = "", frame: CGRect, onScreen: Bool = true) {
            self.id = id
            self.pid = pid
            self.layer = layer
            self.alpha = alpha
            self.title = title
            self.owner = owner
            self.frame = frame
            self.onScreen = onScreen
        }

        init?(_ info: [String: Any]) {
            guard let number = info[kCGWindowNumber as String] as? Int, let id = CGWindowID(exactly: number),
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            func text(_ key: CFString) -> String {
                (info[key as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            self.init(id: id, pid: pid, layer: info[kCGWindowLayer as String] as? Int ?? 0,
                      alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                      title: text(kCGWindowName), owner: text(kCGWindowOwnerName), frame: frame,
                      onScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    struct App: Equatable, Sendable {
        var name: String
        var bundleID: String
    }

    private static let idPrefix = "window-"
    private static let minimumSize = CGSize(width: 80, height: 60)
    private static let axTimeout: Float = 0.15

    // MARK: Lookup

    static func stableID(_ id: CGWindowID) -> String { idPrefix + String(id) }

    static func parseID(_ raw: String) -> CGWindowID? {
        guard raw.hasPrefix(idPrefix) else { return nil }
        return CGWindowID(raw.dropFirst(idPrefix.count))
    }

    /// Returns the window only when viewers may stream it.
    static func resolve(_ raw: String) -> CGWindowID? {
        guard let id = parseID(raw), let window = info(id), window.layer == 0, window.pid != getpid(),
              app(for: window.pid) != nil, isOpen(window) else { return nil }
        return id
    }

    static func info(_ id: CGWindowID) -> Info? {
        var values: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: UInt(id))]
        guard id != kCGNullWindowID, let ids = CFArrayCreate(nil, &values, 1, nil),
              let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return nil }
        return list.first.flatMap(Info.init)
    }

    private static func windows(_ options: CGWindowListOption) -> [Info] {
        (CGWindowListCopyWindowInfo(options.union(.excludeDesktopElements), kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap(Info.init)
    }

    /// On-screen windows, front to back.
    static func onScreenWindows() -> [Info] { windows(.optionOnScreenOnly) }

    private static func app(for pid: pid_t) -> App? {
        guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { return nil }
        let bundleID = app.bundleIdentifier ?? ""
        return App(name: app.localizedName ?? bundleID, bundleID: bundleID)
    }

    /// Apps often keep closed windows around, so an existing window ID doesn't mean that the window is open.
    static func isOpen(_ window: Info, accessibleIDs: ((pid_t) -> Set<CGWindowID>?)? = nil) -> Bool {
        if window.onScreen { return true }
        if let all = spaceCount(window.id, mask: 7) {
            if all == 0 { return false }
            // Open on a Space that isn't showing.
            if spaceCount(window.id, mask: 5) == 0 { return true }
        }
        // Off screen on the current Space: minimized and hidden windows are still listed by Accessibility.
        guard let ids = accessibleIDs?(window.pid) ?? accessibleWindowIDs(window.pid) else { return true }
        return ids.contains(window.id)
    }

    static func isOpen(_ id: CGWindowID) -> Bool { info(id).map { isOpen($0) } ?? false }

    // MARK: List

    static func list() -> [[String: Any]] {
        let front = onScreenWindows()
        let frontIDs = Set(front.map(\.id))
        let candidates = front + windows(.optionAll).filter { !frontIDs.contains($0.id) }
        var apps: [pid_t: App?] = [:]
        var accessible: [pid_t: Set<CGWindowID>?] = [:]
        return streamable(candidates, app: { pid in
            if let known = apps[pid] { return known }
            let found = app(for: pid)
            apps[pid] = .some(found)
            return found
        }, isOpen: { window in
            isOpen(window) { pid in
                if let known = accessible[pid] { return known }
                let ids = accessibleWindowIDs(pid)
                accessible[pid] = .some(ids)
                return ids
            }
        }).map { row($0.window, app: $0.app) }
    }

    /// Keeps the windows a person would recognize, in the given order but with off-screen ones last.
    static func streamable(_ windows: [Info], app: (pid_t) -> App?, isOpen: (Info) -> Bool,
                           ownPID: pid_t = getpid()) -> [(window: Info, app: App)] {
        let kept = windows.compactMap { window -> (window: Info, app: App)? in
            guard window.layer == 0, window.alpha > 0.01, window.pid != ownPID,
                  window.frame.width >= minimumSize.width, window.frame.height >= minimumSize.height,
                  window.onScreen || !window.title.isEmpty,
                  let app = app(window.pid), isOpen(window) else { return nil }
            return (window, app)
        }
        // Untitled windows next to titled ones are usually helpers such as toolbars and shadows.
        let titled = Set(kept.filter { !$0.window.title.isEmpty }.map(\.window.pid))
        let shown = kept.filter { !$0.window.title.isEmpty || !titled.contains($0.window.pid) }
        return shown.filter(\.window.onScreen) + shown.filter { !$0.window.onScreen }
    }

    private static func row(_ window: Info, app: App) -> [String: Any] {
        let mode = CGDisplayCopyDisplayMode(display(for: window.frame))
        let scale = scale(of: mode)
        let width = Int(window.frame.width.rounded()), height = Int(window.frame.height.rounded())
        return [
            "id": stableID(window.id), "isWindow": true,
            "name": window.title.isEmpty ? app.name : window.title,
            "title": window.title, "app": app.name, "bundleID": app.bundleID,
            "width": width, "height": height,
            "pixelWidth": Int((CGFloat(width) * scale).rounded()), "pixelHeight": Int((CGFloat(height) * scale).rounded()),
            "refreshRate": mode?.refreshRate ?? 0,
        ]
    }

    // MARK: Displays

    /// The display showing the middle of `frame`, or else any display it touches.
    static func display(for frame: CGRect) -> CGDirectDisplayID {
        var id = kCGNullDirectDisplay
        var count: UInt32 = 0
        let middle = CGPoint(x: frame.midX, y: frame.midY)
        if CGGetDisplaysWithPoint(middle, 1, &id, &count) == .success, count > 0 { return id }
        if CGGetDisplaysWithRect(frame, 1, &id, &count) == .success, count > 0 { return id }
        return CGMainDisplayID()
    }

    static func scale(for frame: CGRect) -> CGFloat {
        scale(of: CGDisplayCopyDisplayMode(display(for: frame)))
    }

    private static func scale(of mode: CGDisplayMode?) -> CGFloat {
        guard let mode, mode.width > 0 else { return 1 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    // MARK: Raising

    /// Whether input at `point` reaches the window. `sheet` is a window of the same app known to stay above it.
    static func isInFront(_ target: Info, at point: CGPoint, windows: [Info], sheet: CGWindowID? = nil) -> Bool {
        guard let top = topWindow(at: point, windows: windows, pid: target.pid) else { return false }
        return top.id == target.id || (top.pid == target.pid && (top.layer > 0 || top.id == sheet))
    }

    /// The Dock and similar use layers from 20 up and can span the whole screen, so their frames mean nothing.
    /// Menus use high layers too, but those of the app itself (`pid`) count.
    static func topWindow(at point: CGPoint, windows: [Info], pid: pid_t) -> Info? {
        windows.first {
            $0.alpha > 0.01 && $0.frame.contains(point) && $0.layer >= 0 && ($0.layer < 20 || $0.pid == pid)
        }
    }

    /// Brings back a minimized window or hidden app without activating it.
    static func restoreIfMinimized(_ id: CGWindowID) {
        guard let window = info(id), !window.onScreen else { return }
        if let app = NSRunningApplication(processIdentifier: window.pid), app.isHidden { app.unhide() }
        guard let element = accessibleWindow(id, pid: window.pid),
              boolAttribute(element, kAXMinimizedAttribute) == true else { return }
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    /// Restores the window and waits for the animation, which would otherwise be captured at a fraction of its size.
    static func restoreAndSettle(_ id: CGWindowID) {
        guard let window = info(id), !window.onScreen else { return }
        // A window on another Space is already drawn, and must not be waited for.
        guard spaceCount(id, mask: 5) != 0 else { return }
        restoreIfMinimized(id)
        var last: CGRect?
        var steady = 0
        for _ in 0..<30 where steady < 4 {
            usleep(50_000)
            guard let now = info(id) else { return }
            steady = now.onScreen && now.frame == last ? steady + 1 : 0
            last = now.frame
        }
    }

    static func raise(_ window: Info) {
        restoreIfMinimized(window.id)
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        if let element = accessibleWindow(window.id, pid: window.pid) {
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: window.pid)?.activate()
    }

    private static func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    static func isFrontmostApp(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        return boolAttribute(app, kAXFrontmostAttribute) ?? false
    }

    private static func accessibleWindows(_ pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else { return nil }
        return value as? [AXUIElement]
    }

    /// Nil when Accessibility can't answer.
    private static func accessibleWindowIDs(_ pid: pid_t) -> Set<CGWindowID>? {
        guard axWindowID != nil else { return nil }
        return accessibleWindows(pid).map { Set($0.compactMap(windowID)) }
    }

    private static func accessibleWindow(_ id: CGWindowID, pid: pid_t) -> AXUIElement? {
        accessibleWindows(pid)?.first { windowID($0) == id }
    }

    // MARK: Private system functions, looked up at run time like the cursor seed

    private typealias AXWindowIDFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias ConnectionFunction = @convention(c) () -> Int32
    private typealias SpacesFunction = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
    }

    private static let axWindowID = symbol("_AXUIElementGetWindow", as: AXWindowIDFunction.self)
    private static let connection = symbol("CGSMainConnectionID", as: ConnectionFunction.self)
    private static let copySpaces = symbol("CGSCopySpacesForWindows", as: SpacesFunction.self)

    private static func windowID(_ element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard let axWindowID, axWindowID(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// Mask 7 counts all Spaces the window is on, 5 only the visible one.
    private static func spaceCount(_ id: CGWindowID, mask: Int32) -> Int? {
        guard let connection, let copySpaces else { return nil }
        return (copySpaces(connection(), mask, [id] as CFArray)?.takeRetainedValue()).map(CFArrayGetCount)
    }
}

/// Carries the JSON rows out of a detached task.
struct UncheckedRows: @unchecked Sendable {
    let rows: [[String: Any]]
    init(_ rows: [[String: Any]]) { self.rows = rows }
}

/// Makes sure that input meant for a streamed window reaches it, and not whatever covers it.
final class WindowInputGate: @unchecked Sendable {
    private let id: CGWindowID
    private let lock = NSLock()
    private var sheet: CGWindowID?
    private var verifiedAt: TimeInterval = 0
    private var verifiedPoint: CGPoint?

    init(id: CGWindowID) { self.id = id }

    /// Brings the window forward if needed. `point` is nil for keyboard input. Returns false if the input must be dropped.
    func allow(at point: CGPoint?, reuseRecent: Bool = false) -> Bool {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if reuseRecent, now - verifiedAt < 0.2, verifiedPoint == point { return true }
            guard let target = PlatformWindows.info(id) else { return false }
            var allowed = isReady(target, point)
            if !allowed {
                PlatformWindows.raise(target)
                let deadline = now + 0.4
                repeat {
                    usleep(15_000)
                    allowed = isReady(target, point)
                } while !allowed && ProcessInfo.processInfo.systemUptime < deadline
                // A sheet or dialog of the same app stays above its window. Raising again would not change that.
                if !allowed, let top = blockingWindow(target, point), top.pid == target.pid,
                   point != nil || PlatformWindows.isFrontmostApp(target.pid) {
                    sheet = top.id
                    allowed = true
                }
            }
            if allowed {
                verifiedAt = ProcessInfo.processInfo.systemUptime
                verifiedPoint = point
            }
            return allowed
        }
    }

    private func blockingWindow(_ target: PlatformWindows.Info, _ point: CGPoint?) -> PlatformWindows.Info? {
        let windows = PlatformWindows.onScreenWindows()
        if let point { return PlatformWindows.topWindow(at: point, windows: windows, pid: target.pid) }
        return windows.first { $0.pid == target.pid && $0.layer == 0 && $0.alpha > 0.01 }
    }

    private func isReady(_ target: PlatformWindows.Info, _ point: CGPoint?) -> Bool {
        if let point {
            return PlatformWindows.isInFront(target, at: point, windows: PlatformWindows.onScreenWindows(), sheet: sheet)
        }
        guard PlatformWindows.isFrontmostApp(target.pid), let top = blockingWindow(target, nil) else { return false }
        return top.id == target.id || top.id == sheet
    }
}

/// Follows a streamed window as it moves, resizes and closes. Callbacks arrive on a private queue.
final class WindowTracker: @unchecked Sendable {
    private struct Geometry: Equatable {
        var size: CGSize
        var scale: CGFloat
    }

    private let id: CGWindowID
    private let queue = DispatchQueue(label: "com.reddawn.tailremote.window", qos: .userInitiated)
    private let onBounds: @Sendable (CGRect) -> Void
    private let onResize: @Sendable () -> Void
    private let onClose: @Sendable () -> Void
    private var timer: DispatchSourceTimer?
    private var layout: CaptureLayout?
    private var bounds: CGRect?
    private var settled: Geometry?
    private var pending: (geometry: Geometry, since: TimeInterval)?
    private var missedChecks = 0

    init(id: CGWindowID, onBounds: @escaping @Sendable (CGRect) -> Void,
         onResize: @escaping @Sendable () -> Void, onClose: @escaping @Sendable () -> Void) {
        self.id = id
        self.onBounds = onBounds
        self.onResize = onResize
        self.onClose = onClose
    }

    deinit { timer?.cancel() }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    func setLayout(_ next: CaptureLayout) {
        queue.async { [self] in
            layout = next
            if timer != nil, let window = PlatformWindows.info(id) { updateBounds(window) }
        }
    }

    private func tick() {
        guard timer != nil else { return }
        guard let window = PlatformWindows.info(id), PlatformWindows.isOpen(window) else {
            // Windows are briefly in between states while they animate.
            missedChecks += 1
            if missedChecks == 3 {
                timer?.cancel()
                timer = nil
                onClose()
            }
            return
        }
        missedChecks = 0
        updateBounds(window)

        let geometry = Geometry(size: window.frame.size, scale: PlatformWindows.scale(for: window.frame))
        let now = ProcessInfo.processInfo.systemUptime
        guard let settled else { self.settled = geometry; return }
        if geometry == settled {
            pending = nil
        } else if pending?.geometry != geometry {
            pending = (geometry, now)
        } else if let pending, now - pending.since >= 0.25 {
            self.settled = geometry
            self.pending = nil
            onResize()
        }
    }

    private func updateBounds(_ window: PlatformWindows.Info) {
        var next = window.frame
        if let layout, layout.contentScale > 0, layout.surfaceSize.width > 0 {
            let origin = Self.contentOrigin(window: window.frame, contentSize: layout.contentSize) {
                PlatformWindows.onScreenWindows().filter { $0.pid == window.pid && $0.id != window.id }.map(\.frame)
            }
            next = layout.imageBounds(contentOrigin: origin)
        }
        guard next != bounds else { return }
        bounds = next
        onBounds(next)
    }

    /// Menus and popovers that stick out enlarge the captured area. Finds which ones explain its size,
    /// because the capture doesn't report where the enlarged area starts.
    static func contentOrigin(window: CGRect, contentSize: CGSize, others: () -> [CGRect]) -> CGPoint {
        func matches(_ rect: CGRect) -> Bool {
            abs(rect.width - contentSize.width) < 2 && abs(rect.height - contentSize.height) < 2
        }
        if matches(window) { return window.origin }
        var all = window
        for other in others() {
            let single = window.union(other)
            if matches(single) { return single.origin }
            all = all.union(other)
            if matches(all) { return all.origin }
        }
        return window.origin
    }
}
