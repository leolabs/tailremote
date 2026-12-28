import test from 'node:test';
import assert from 'node:assert/strict';

import { api, authHeaders, setEmbedToken } from '../web/api.js';

function withWindow(framed, fn) {
  const win = {};
  win.top = framed ? {} : win;
  globalThis.window = win;
  const realFetch = globalThis.fetch;
  return Promise.resolve(fn(win)).finally(() => {
    delete globalThis.window;
    globalThis.fetch = realFetch;
  });
}

test('top-level pages never keep or send the token', () => withWindow(false, () => {
  setEmbedToken('A3K9M7');
  assert.deepEqual(authHeaders(), {});
}));

test('embedded pages send the token and drop it once rejected', () => withWindow(true, async () => {
  setEmbedToken('A3K9M7');
  const sent = [];
  let status = 200;
  globalThis.fetch = async (path, init) => {
    sent.push(init.headers);
    return new Response(JSON.stringify(status === 200 ? {} : { error: 'x', authRequired: true }), { status });
  };
  await api('/api/x', 'POST', {});
  assert.deepEqual(sent[0], { 'X-TailRemote-Token': 'A3K9M7', 'Content-Type': 'application/json' });
  status = 401;
  await assert.rejects(api('/api/x'));
  assert.deepEqual(authHeaders(), {});
}));
