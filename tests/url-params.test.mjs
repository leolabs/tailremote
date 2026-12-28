import test from 'node:test';
import assert from 'node:assert/strict';
import { displayPath, findWindow, parseViewerParams, windowPath, windowRef } from '../web/url-params.js';

const NONE = {
  mouse: undefined, touch: undefined, display: undefined, window: undefined, audio: undefined,
  input: undefined, dataSaver: undefined, hideUI: undefined,
};

test('reads every viewer option', () => {
  assert.deepEqual(
    parseViewerParams('?mouse=false&touch=direct&display=2&window=Safari:Inbox&audio=true&input=0&datasaver=1&hideui=TRUE'),
    { mouse: false, touch: 'direct', display: 2, window: 'Safari:Inbox', audio: true, input: false, dataSaver: true, hideUI: true },
  );
});

test('ignores absent and invalid values', () => {
  assert.deepEqual(parseViewerParams(''), NONE);
  assert.deepEqual(parseViewerParams('?mouse=&touch=pen&audio=yes&input=2&datasaver=toString&hideui=constructor'), NONE);
  for (const display of ['0', '-1', '1.5', '1e1', 'abc', '', '99999']) {
    assert.equal(parseViewerParams('?display=' + display).display, undefined, display);
  }
});

test('display paths keep the options and drop display only on request', () => {
  assert.equal(displayPath('a/b', ''), '/display/a%2Fb');
  assert.equal(displayPath('1', '?hideui=true&display=2'), '/display/1?hideui=true&display=2');
  assert.equal(displayPath('1', '?hideui=true&display=2', { keepDisplay: false }), '/display/1?hideui=true');
  assert.equal(displayPath('1', '?display=2', { keepDisplay: false }), '/display/1');
});

const mail = { id: 'window-1', app: 'Safari', bundleID: 'com.apple.Safari', title: 'Inbox (3)' };
const news = { id: 'window-2', app: 'Safari', bundleID: 'com.apple.Safari', title: 'News' };
const notes = { id: 'window-3', app: 'Notes', bundleID: 'com.apple.Notes', title: 'news: today' };
const all = [notes, mail, news];

test('windows match by app, then exact title, partial title, and front window', () => {
  assert.equal(findWindow(all, 'safari'), mail);
  assert.equal(findWindow(all, 'COM.APPLE.SAFARI:News'), news);
  assert.equal(findWindow(all, 'Safari:news'), news);
  assert.equal(findWindow(all, 'Safari:inbox'), mail);
  assert.equal(findWindow(all, 'Safari:Closed tab'), mail);
  assert.equal(findWindow([{ ...mail, title: 'News today' }, news], 'Safari:News'), news);
  assert.equal(findWindow(all, 'Notes:news: today'), notes);
  assert.equal(findWindow(all, 'Mail'), undefined);
  assert.equal(findWindow(all, ':News'), undefined);
  assert.equal(findWindow([], 'Safari'), undefined);
});

test('window paths round-trip any title and keep the other options', () => {
  for (const title of ['Zürich: a & b = 100% #1?', '日本語 + "quotes"', '']) {
    const win = { ...mail, title };
    const path = windowPath(windowRef(win), '?hideui=true&display=2');
    const url = new URL(path, 'http://host');
    assert.equal(url.pathname, '/');
    assert.equal(url.searchParams.get('hideui'), 'true');
    assert.equal(url.searchParams.get('display'), '2');
    assert.equal(findWindow([news, win], parseViewerParams(url.search).window), title ? win : news);
  }
  assert.equal(windowRef({ app: 'Tool', bundleID: '', title: 'x' }), 'Tool:x');
});

test('a display standing in for a window remembers it until the user picks a display', () => {
  assert.equal(displayPath('1', '', { window: 'Safari:A b' }), '/display/1?window=Safari%3AA%20b');
  assert.equal(displayPath('1', '?window=Notes', { window: 'Notes' }), '/display/1?window=Notes');
  assert.equal(displayPath('1', '?window=Notes&hideui=true', { keepDisplay: false }), '/display/1?hideui=true');
});
