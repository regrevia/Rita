const assert = require('node:assert/strict');
const source = require('node:fs').readFileSync(process.argv[2] || 'web/app.js', 'utf8');
const state = {
  activeThreadId: 'room', apiBots: [],
  workspace: { threads: [{ id: 'room', title: 'Claude Code' }], thread_participants: { room: ['claude', 'dsh', 'codex'] } },
  engines: [{ id: 'claude', display_name: 'Claude Code' }, { id: 'dsh' }, { id: 'workbuddy' }].map(e => ({ ...e, status: 'ready' })),
  messages: [{ role: 'assistant', author_id: 'workbuddy' }],
  modelChoices: new Map([[JSON.stringify(['room', null, 'dsh']), 'chosen']]),
};
const parse = require('node:vm').runInNewContext(
  source.slice(source.indexOf('function isDirectBotThread('), source.indexOf('function renderWorkspaces(')) +
  source.slice(source.indexOf('const ENGINE_ORDER ='), source.indexOf('function renderRoomParticipants(')) +
  '\nparseMentionedTargets', { state });
const ids = text => Array.from(parse(text), t => t.engine_id);
assert.deepEqual(ids('联系 a@example.com'), ['claude']);
assert.deepEqual(ids('你是啥模型@DeepSeek Harness @Claude @DSH'), ['dsh', 'claude']);
assert.equal(parse('@DSH')[0].model, 'chosen');
assert.deepEqual(ids('@所有人 请报数'), ['claude', 'dsh']);
assert.deepEqual(ids('@WorkBuddy'), ['workbuddy']); // Explicit invitation only.
assert.throws(() => parse('@DSH @Codex'));
assert.throws(() => parse('@未知'));
state.engines.push({ id: 'codex', status: 'ready' });
assert.deepEqual(ids('@GPT @ChatGPT @Codex'), ['codex']);
state.workspace.thread_participants.room = ['antigravity', 'dsh', 'codex'];
assert.deepEqual(ids('按记忆发版'), ['dsh']);
state.workspace.threads[0].worktree_path = '__direct_bot__';
assert.deepEqual(ids('@all'), []);
state.workspace.threads[0].worktree_path = null;
state.engines = [];
assert.throws(() => parse('@all'));
