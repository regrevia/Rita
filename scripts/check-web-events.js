const assert = require('node:assert/strict');
const source = require('node:fs').readFileSync('web/app.js', 'utf8');
const state = { quotas: [{ engineID: 'codex', remainingRatio: 1, accountLabel: 'test' }], activeThreadId: 'a' };
const requests = [], timers = [];
let snapshot = { revision: 2 };
let messages = 0, renders = 0;
const frame = require('node:vm').runInNewContext(
  source.slice(source.indexOf('let refreshPending'), source.indexOf('async function connectEventsSSE')) + '\nhandleRuntimeFrame',
  { state, renderQuotaPill() {}, renderAll() { renders++; }, loadMessages() { messages++; },
    setTimeout(fn) { timers.push(fn); },
    apiFetch(path) { requests.push(path); return snapshot; } });

async function check() {
  for (const engine_id of ['codex', 'antigravity']) {
    frame('event: quota.updated\ndata: ' + JSON.stringify({ payload: { engine_id, remaining_ratio: 0.4 } }));
  }
  assert.equal(state.quotas.length, 2);
  assert.equal(state.quotas[0].remainingRatio, 0.4);
  assert.equal(state.quotas[0].accountLabel, 'test');
  assert.deepEqual(requests, []);
  assert.equal(timers.length, 0);
  for (let i = 0; i < 5; i++) frame('event: run.completed');
  assert.equal(timers.length, 1);
  timers.shift()();
  await new Promise(setImmediate);
  assert.deepEqual(requests, ['/v1/state']);
  assert.equal(messages, 1);
  assert.equal(renders, 1);
  state.messages = ['deleted'];
  state.activeProjectId = 'gone';
  snapshot = { revision: 3, threads: [], projects: [] };
  frame('event: state.updated');
  timers.shift()();
  await new Promise(setImmediate);
  assert.equal(state.activeThreadId, null);
  assert.equal(state.activeProjectId, null);
  assert.equal(state.messages.length, 0);
  assert.equal(messages, 1);
  assert.equal(timers.length, 0);
}
check().catch(error => { console.error(error); process.exitCode = 1; });
