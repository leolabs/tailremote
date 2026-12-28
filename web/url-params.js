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
    display: /^[1-9]\d{0,3}$/.test(display) ? Number(display) : undefined,
    audio: bool('audio'),
    input: bool('input'),
    dataSaver: bool('datasaver'),
    hideUI: bool('hideui'),
  };
}

/** Path for a display that keeps the viewer options. Drop `display` once the user picks another one. */
export function displayPath(id, search, { keepDisplay = true } = {}) {
  let query = search;
  if (!keepDisplay) {
    const params = new URLSearchParams(search);
    params.delete('display');
    query = params.size ? '?' + params : '';
  }
  return '/display/' + encodeURIComponent(id) + query;
}
