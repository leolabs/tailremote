const BOOLEANS = { true: true, 1: true, false: false, 0: false };

/** Viewer options from the page URL. Absent or invalid values are undefined, so callers keep their defaults. */
export function parseViewerParams(search) {
  const query = new URLSearchParams(search);
  const text = (name) => query.get(name)?.trim().toLowerCase() ?? '';
  const bool = (name) => (Object.hasOwn(BOOLEANS, text(name)) ? BOOLEANS[text(name)] : undefined);
  const touch = text('touch');
  const display = text('display');
  return {
    mouse: bool('mouse'),
    touch: touch === 'direct' || touch === 'mouse' ? touch : undefined,
    window: query.get('window')?.trim() || undefined,
    display: /^[1-9]\d{0,3}$/.test(display) ? Number(display) : undefined,
    audio: bool('audio'),
    input: bool('input'),
    dataSaver: bool('datasaver'),
    hideUI: bool('hideui'),
  };
}

/**
 * Path for a display that keeps the viewer options. Drop `display` and `window` once the user picks another one.
 * `window` is the window that this display stands in for, so that a reload looks for it again.
 */
export function displayPath(id, search, { keepDisplay = true, window } = {}) {
  let query = search;
  const params = new URLSearchParams(search);
  if (!keepDisplay || (window && !params.has('window'))) {
    if (keepDisplay) {
      params.set('window', window);
    } else {
      params.delete('display');
      params.delete('window');
    }
    query = params.size ? '?' + queryString(params) : '';
  }
  return '/display/' + encodeURIComponent(id) + query;
}

// `+` for a space would not survive every redirect.
const queryString = (params) => String(params).replaceAll('+', '%20');

/** Path for a window. Its ID changes when the app restarts, so the URL holds the app and title instead. */
export function windowPath(ref, search) {
  const params = new URLSearchParams(search);
  params.set('window', ref);
  return '/?' + queryString(params);
}

/** How a window is saved: `app` or `app:title`. */
export function windowRef({ bundleID, app, title }) {
  const name = bundleID || app;
  return title ? `${name}:${title}` : name;
}

/** Finds a saved window: exact title, then part of the title, then the app's front window. */
export function findWindow(windows, ref) {
  const split = ref.indexOf(':');
  const fold = (value) => (value ?? '').trim().toLowerCase();
  const app = fold(split < 0 ? ref : ref.slice(0, split));
  const title = split < 0 ? '' : ref.slice(split + 1).trim();
  if (!app) return undefined;
  const candidates = windows.filter((w) => fold(w.bundleID) === app || fold(w.app) === app);
  if (!title) return candidates[0];
  return candidates.find((w) => w.title === title)
    ?? candidates.find((w) => fold(w.title) === fold(title))
    ?? candidates.find((w) => fold(w.title).includes(fold(title)))
    ?? candidates[0];
}
