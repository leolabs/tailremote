import test from 'node:test';
import assert from 'node:assert/strict';
import { displayPath, parseViewerParams } from '../web/url-params.js';

const NONE = {
  mouse: undefined, touch: undefined, display: undefined, audio: undefined,
  input: undefined, dataSaver: undefined, hideUI: undefined,
};

test('reads every viewer option', () => {
  assert.deepEqual(
    parseViewerParams('?mouse=false&touch=direct&display=2&audio=true&input=0&datasaver=1&hideui=TRUE'),
    { mouse: false, touch: 'direct', display: 2, audio: true, input: false, dataSaver: true, hideUI: true },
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
