"""Real-browser checks for the viewer URL parameters."""

from __future__ import annotations

import json
import time
from contextlib import contextmanager
from typing import Any

from .web_checks import _desktop_status
from .web_desktop_checks import DIRECT_TOUCH_INIT_SCRIPT
from .web_harness import close_cdp_target, open_cdp_target

_RECORD_REQUESTS = """(() => {
  window.__offers = [];
  window.__uploads = [];
  const next = window.fetch;
  window.fetch = (input, init) => {
    const url = typeof input === 'string' ? input : (input?.url || '');
    if (url.endsWith('/api/offer')) window.__offers.push(JSON.parse(init.body));
    if (/drop-target|upload|clipboard/.test(url)) window.__uploads.push(url);
    return next(input, init);
  };
})()"""

_CONTROLS = ["toolbar", "revealBar", "statsHud", "mouseDock", "dockKeyboard", "keyBar", "panel", "dropDock", "dropCursorBadge"]

_START_VIDEO = """(async () => {
  const canvas = document.createElement('canvas');
  canvas.width = 1920;
  canvas.height = 1080;
  canvas.getContext('2d').fillRect(0, 0, 1920, 1080);
  const video = document.getElementById('screen');
  video.srcObject = canvas.captureStream(5);
  await video.play();
  video.dispatchEvent(new Event('resize'));
})()"""


def _check(condition: Any, message: str) -> None:
    if not condition:
        raise RuntimeError(f"URL parameters: {message}")


class _Viewer:
    def __init__(self, cdp: Any, sid: str, base_url: str, wait_until: Any) -> None:
        self.cdp, self.sid, self.base_url, self.wait_until = cdp, sid, base_url, wait_until

    def js(self, expression: str) -> Any:
        return self.cdp.evaluate(expression, self.sid)

    def wait(self, expression: str, message: str) -> None:
        self.wait_until(lambda: self.js(expression), f"URL parameters: {message}")

    def init(self, source: str) -> None:
        self.cdp.call("Page.addScriptToEvaluateOnNewDocument", {"source": source}, session_id=self.sid)

    def open(self, path: str, *, video: bool = True) -> None:
        self.cdp.call("Page.navigate", {"url": self.base_url + path}, session_id=self.sid)
        if video:
            self.wait("window.__directInputOpen === true && window.__offers?.length > 0", f"{path} did not connect")
            self.js(_START_VIDEO)

    def visible(self, element_id: str) -> bool:
        return self.js(f"document.getElementById({json.dumps(element_id)}).checkVisibility({{ visibilityProperty: true, opacityProperty: true }})")

    def saved(self, display_id: str) -> dict[str, Any]:
        return self.js(f"JSON.parse(localStorage.getItem('tailremote.display.{display_id}') || '{{}}')")

    def ops(self) -> list[int]:
        return [event["op"] for event in self.js("window.__directInputEvents")]

    def touch(self, kind: str, *points: tuple[int, int]) -> None:
        self.cdp.call("Input.dispatchTouchEvent", {
            "type": kind, "touchPoints": [{"x": x, "y": y, "id": i} for i, (x, y) in enumerate(points)],
        }, session_id=self.sid)

    def drag(self) -> None:
        self.touch("touchStart", (150, 400))
        for step in range(1, 8):
            self.touch("touchMove", (150 + step * 12, 400))
            time.sleep(0.01)
        self.touch("touchEnd")

    def key(self) -> None:
        for kind in ("keyDown", "keyUp"):
            self.cdp.call("Input.dispatchKeyEvent", {
                "type": kind, "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65,
            }, session_id=self.sid)


@contextmanager
def _viewer(cdp: Any, base_url: str, wait_until: Any, *, touch: bool = False, mock: bool = True):
    target_id, sid = open_cdp_target(cdp)
    try:
        if touch:
            cdp.call("Emulation.setDeviceMetricsOverride",
                     {"width": 400, "height": 800, "deviceScaleFactor": 2, "mobile": True}, session_id=sid)
            cdp.call("Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 5}, session_id=sid)
        viewer = _Viewer(cdp, sid, base_url, wait_until)
        if mock:
            viewer.init(DIRECT_TOUCH_INIT_SCRIPT)
            viewer.init(_RECORD_REQUESTS)
        yield viewer
    finally:
        close_cdp_target(cdp, target_id, sid, clear_touch=touch)


def _check_touch_options(viewer: _Viewer) -> None:
    viewer.open("/display/param-1?mouse=false")
    viewer.wait("!document.getElementById('touchCursor').hidden", "mouse=false hid the cursor arrow")
    time.sleep(0.4)
    _check(not viewer.visible("mouseDock"), "mouse=false left the on-screen mouse visible")
    viewer.js("window.__directInputEvents = []")
    viewer.drag()
    viewer.wait("window.__directInputEvents.some((e) => e.op === 1)", "mouse=false drag did not move the cursor")
    viewer.js("document.getElementById('mouseButton').click()")
    time.sleep(0.4)
    _check(viewer.visible("mouseDock"), "the Mouse button did not bring the on-screen mouse back")

    viewer.open("/display/param-1?touch=direct&mouse=true")
    viewer.wait("document.getElementById('mouseButton').getAttribute('aria-pressed') === 'false'", "touch=direct did not start direct")
    time.sleep(0.4)
    _check(viewer.js("document.getElementById('touchCursor').hidden") and not viewer.visible("mouseDock"),
           "touch=direct shows the cursor or on-screen mouse")
    _check(viewer.saved("param-1").get("touch") == "mouse", "touch=direct was saved")

    # A saved direct mode must not defeat mouse=true.
    viewer.js("document.getElementById('mouseButton').click(); document.getElementById('mouseButton').click()")
    _check(viewer.saved("param-1").get("touch") == "direct", "the user's own touch choice was not saved")
    viewer.open("/display/param-1?mouse=true")
    viewer.wait("!document.getElementById('touchCursor').hidden", "mouse=true did not use trackpad mode")
    time.sleep(0.4)
    _check(viewer.visible("mouseDock"), "mouse=true did not show the on-screen mouse")
    _check(viewer.saved("param-1").get("touch") == "direct", "mouse=true overwrote the saved touch mode")


def _check_watch_only(viewer: _Viewer, *, touch: bool) -> None:
    viewer.open("/display/param-1?input=false&mouse=true&touch=mouse")
    time.sleep(0.4)
    viewer.js("window.__directInputEvents = []; window.__uploads = []")
    if touch:
        _check(viewer.js("document.getElementById('touchCursor').hidden"), "input=false shows a cursor arrow")
        for control in ("mouseDock", "dockKeyboard", "mouseButton"):
            _check(not viewer.visible(control), f"input=false shows {control}")
        viewer.drag()
        viewer.touch("touchStart", (200, 400))
        time.sleep(0.9)
        viewer.touch("touchEnd")
        width = "document.getElementById('screen').getBoundingClientRect().width"
        before = viewer.js(width)
        viewer.touch("touchStart", (180, 400), (220, 400))
        for step in range(1, 9):
            viewer.touch("touchMove", (180 - step * 10, 400), (220 + step * 10, 400))
            time.sleep(0.01)
        viewer.touch("touchEnd")
        _check(viewer.js(width) > before * 1.25, "input=false blocked pinch zoom")
    else:
        for kind in ("mouseMoved", "mousePressed", "mouseReleased"):
            viewer.cdp.call("Input.dispatchMouseEvent", {
                "type": kind, "x": 400, "y": 300, "button": "none" if kind == "mouseMoved" else "left", "clickCount": 1,
            }, session_id=viewer.sid)
        viewer.cdp.call("Input.dispatchMouseEvent", {
            "type": "mouseWheel", "x": 400, "y": 300, "deltaX": 0, "deltaY": 120,
        }, session_id=viewer.sid)
    viewer.js("document.getElementById('stage').focus()")
    viewer.key()
    result = viewer.js("""(() => {
      const stage = document.getElementById('stage');
      const mod = /Mac/.test(navigator.platform) ? { metaKey: true } : { ctrlKey: true };
      const free = ['KeyR', 'KeyV'].every((code) => stage.dispatchEvent(new KeyboardEvent('keydown', {
        code, key: code.at(-1).toLowerCase(), bubbles: true, cancelable: true, ...mod })));
      const data = new DataTransfer();
      data.setData('text/plain', 'secret');
      stage.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
      const files = new DataTransfer();
      files.items.add(new File(['x'], 'x.txt'));
      const blocked = ['dragenter', 'dragover', 'drop'].every((type) => !stage.dispatchEvent(
        new DragEvent(type, { dataTransfer: files, bubbles: true, cancelable: true })));
      return { free, blocked };
    })()""")
    _check(result == {"free": True, "blocked": True}, f"input=false key or drop handling is wrong: {result!r}")
    time.sleep(0.4)
    _check(viewer.ops() == [] and viewer.js("window.__uploads") == [],
           f"input=false sent something: {viewer.ops()!r} {viewer.js('window.__uploads')!r}")


def _check_stream_options(viewer: _Viewer) -> None:
    viewer.open("/?display=2&audio=false&datasaver=true")
    offer = viewer.js("window.__offers[0]")
    _check(offer["displayID"] == "param-2", f"display=2 opened {offer['displayID']}")
    _check(offer["audio"] is False, "audio=false still asked for audio")
    _check(offer["fps"] <= 30 and offer.get("maxBitrateMbps") == 3, f"datasaver=true offer was {offer['fps']} fps, {offer.get('maxBitrateMbps')} Mbps")
    saved = viewer.saved("param-2")
    _check(saved.get("audio") is True and saved.get("dataSaver") is False, f"URL values were saved: {saved!r}")

    # Picking another display drops `display`, keeps the other options, and survives a reload.
    viewer.js("document.querySelector('#displaySwitcherItems button').click()")
    viewer.wait("location.pathname === '/display/param-1'", "could not switch displays")
    _check(viewer.js("location.search") == "?audio=false&datasaver=true", f"query after switching: {viewer.js('location.search')!r}")
    viewer.js("window.__stale = true")
    viewer.cdp.call("Page.reload", session_id=viewer.sid)
    viewer.wait("!window.__stale && window.__offers?.length > 0", "did not reconnect after reload")
    _check(viewer.js("window.__offers[0].displayID") == "param-1", "reload jumped back to display 2")

    viewer.open("/display/param-1?display=9")
    _check(viewer.js("window.__offers[0].displayID") == "param-1", "an out-of-range display was not ignored")


_WINDOWS = """(() => {
  const base = { isWindow: true, app: 'Safari', bundleID: 'com.apple.Safari', width: 800, height: 600,
    pixelWidth: 1600, pixelHeight: 1200, refreshRate: 60 };
  const win = (id, title, more = {}) => ({ ...base, id, title, name: title || base.app, ...more });
  const saved = sessionStorage.getItem('windows');
  window.__windows = saved ? JSON.parse(saved) : [win('window-9', 'News'), win('window-7', 'Inbox: Zürich & co')];
  window.__setWindows = (list) => { window.__windows = list; sessionStorage.setItem('windows', JSON.stringify(list)); };
  window.__win = win;
  window.__windowRequests = 0;
  const next = window.fetch;
  window.fetch = (input, init) => {
    if (input !== '/api/windows') return next(input, init);
    window.__windowRequests++;
    return Promise.resolve(new Response(JSON.stringify(window.__windows), { headers: { 'Content-Type': 'application/json' } }));
  };
})()"""


def _check_windows(viewer: _Viewer) -> None:
    offer = "window.__offers.at(-1).displayID"
    param = "new URLSearchParams(location.search).get('window')"
    toast = "document.body.innerText.includes('isn’t open. Showing')"

    # Pick a window in the panel.
    viewer.open("/display/param-1?hideui=false")
    viewer.js("document.getElementById('displayMoreButton').click()")
    viewer.wait("document.querySelectorAll('.windowList .displayRow').length === 2", "the panel does not list windows")
    viewer.js("[...document.querySelectorAll('.windowList button')].find((b) => b.textContent.includes('Inbox')).click()")
    viewer.wait(f"{offer} === 'window-7'", "picking a window did not stream it")
    _check(viewer.js(param) == "com.apple.Safari:Inbox: Zürich & co", f"window URL is {viewer.js('location.href')!r}")
    _check(viewer.js("location.pathname + new URLSearchParams(location.search).get('hideui')") == "/false", "picking a window lost the other options")
    _check(viewer.js("document.getElementById('displayMismatchDot').hidden"), "a window shows the resolution mismatch dot")
    viewer.js("document.getElementById('displayMoreButton').click(); document.getElementById('displayButton').click()")
    viewer.js("document.getElementById('panel').open || document.getElementById('displayButton').click()")
    _check(viewer.js("!!document.querySelector('.windowList .active') && !document.querySelector('.modeHost')"),
           "a streamed window is not marked, or offers display resolutions")

    # Its ID changes when the app restarts. A plain visit finds it again by title.
    viewer.js("window.__setWindows([window.__win('window-20', 'News'), window.__win('window-21', 'Inbox: Zürich & co')])")
    viewer.open("/")
    _check(viewer.js(offer) == "window-21", f"the saved window was not found again: {viewer.js(offer)}")

    # Neither title nor window: the app's front window, then the fallback display.
    viewer.open("/?window=safari:Closed%20tab")
    _check(viewer.js(offer) == "window-20", "an unknown title did not use the front window")
    viewer.open("/?window=Mail&display=2")
    _check(viewer.js(offer) == "param-2", "a missing window did not fall back to display=2")
    _check(viewer.js(param) == "Mail" and viewer.js(toast), "a missing window was forgotten or not mentioned")

    # A window that closes while it is streamed.
    viewer.open("/?window=Safari:News&display=2")
    _check(viewer.js(offer) == "window-20", "window did not win over display")
    viewer.js("window.__setWindows([]); void window.__directInputCh.onmessage({ data: 'display-configuration-changed' })")
    viewer.wait("location.pathname === '/display/param-2'", "a closed window did not fall back to a display")
    _check(viewer.js(param) == "Safari:News" and viewer.js(toast), "a closed window was forgotten or not mentioned")

    # Saved window that is closed on a plain visit: still remembered after the fallback and a reload.
    viewer.js("window.__setWindows([])")
    viewer.open("/")
    viewer.wait(f"{param} !== null", "the fallback display forgot the saved window")
    viewer.js("window.__setWindows([window.__win('window-30', 'News')])")
    viewer.js("window.__stale = true")
    viewer.cdp.call("Page.reload", session_id=viewer.sid)
    viewer.wait("!window.__stale && window.__offers?.length > 0", "did not reconnect after reload")
    _check(viewer.js(offer) == "window-30", "a reopened window was not streamed after a reload")

    # Picking a display forgets the window.
    viewer.js("document.querySelector('#displaySwitcherItems button').click()")
    viewer.wait("location.pathname === '/display/param-1'", "could not switch from a window to a display")
    _check(viewer.js(param) is None and viewer.js("localStorage.getItem('tailremote.lastWindow')") is None,
           "picking a display kept the window")


def _check_hidden_ui(viewer: _Viewer) -> None:
    # Trackpad mode explicitly: an earlier check saved direct touch, where a drag only pans.
    viewer.open("/display/param-1?hideui=true&touch=mouse")
    viewer.js("""(() => {
      for (const id of ['qualityButton', 'displayButton', 'revealBar']) document.getElementById(id)?.click();
    })()""")
    viewer.drag()
    viewer.key()
    time.sleep(0.4)
    shown = [control for control in _CONTROLS if viewer.visible(control)]
    _check(not shown, f"hideui=true shows {shown!r}")
    _check(1 in viewer.ops(), "hideui=true blocked input")


def run_url_param_checks(cdp: Any, base_url: str, status_state: dict[str, Any], wait_until: Any, handler: Any) -> None:
    previous = dict(status_state)
    status = _desktop_status("param-1")
    status["displays"].append({**status["displays"][0], "id": "param-2", "name": "Second", "isMain": False})
    status_state.clear()
    status_state.update(status)
    try:
        with _viewer(cdp, base_url, wait_until, touch=True) as viewer:
            _check_touch_options(viewer)
            _check_watch_only(viewer, touch=True)
            _check_hidden_ui(viewer)
        with _viewer(cdp, base_url, wait_until) as viewer:
            _check_watch_only(viewer, touch=False)
            _check_stream_options(viewer)
        with _viewer(cdp, base_url, wait_until) as viewer:
            viewer.init(_WINDOWS)
            viewer.open("/?window=Safari")
            _check(viewer.js("window.__windowRequests") == 0, "asked for windows on a host without them")
            status_state["windowCapture"] = True
            _check_windows(viewer)
            status_state.pop("windowCapture")
        with _viewer(cdp, base_url, wait_until, mock=False) as viewer:
            viewer.init("delete window.RTCPeerConnection; delete window.webkitRTCPeerConnection;")
            viewer.open("/display/param-1?hideui=true", video=False)
            viewer.wait("document.getElementById('connection')?.checkVisibility() && "
                        "document.getElementById('connection').textContent.includes('cannot show the remote desktop')",
                        "hideui=true hid the error screen")
            _check(not viewer.visible("toolbar"), "hideui=true shows the toolbar on the error screen")
            # The 401 behind the passcode prompt is expected, so keep it out of the shared diagnostics.
            cdp.call("Network.disable", session_id=viewer.sid)
            handler.auth_active, handler.auth_accepted = True, False
            try:
                viewer.open("/?hideui=true", video=False)
                viewer.wait("document.getElementById('authForm')?.checkVisibility()", "hideui=true hid the passcode prompt")
            finally:
                handler.auth_active = False
    finally:
        status_state.clear()
        status_state.update(previous)
