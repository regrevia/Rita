// Rita Cross-Platform Web Client (macOS / Windows / Linux)
// Communicates with LocalServer over loopback HTTP + SSE using ephemeral <meta name="rita-token">

let TOKEN = document.querySelector('meta[name="rita-token"]')?.content || '';

// Official v1 i18n dictionary: zh-CN (default) & en (secondary)
const I18N = {
  'zh-CN': {
    newChat: '新建对话',
    automations: '自动化',
    plugins: '插件',
    agents: 'Agents',
    pinned: '置顶',
    workspaces: '工作区',
    filesTab: '文件',
    gitTab: 'Git 变更',
    gitContext: 'Git 状态',
    defaultModel: '默认模型',
    followDefault: '跟随默认',
    composerPlaceholder: '输入指令，支持 @Claude @DSH 并行协作，Enter 发送',
    cmdPlaceholder: '搜索会话、工作区、Agent 或快捷动作…',
    deleteProjectTitle: '移除工作区',
    deleteThreadTitle: '删除会话',
    deleteConfirmBtn: '确认删除',
    cancelBtn: '取消',
    deletedToast: '已确认删除',
    takeoverBtn: '接管',
    takeoverToast: '已接管工作台',
    refreshedToast: '已原地无感刷新',
    copiedToast: '已复制',
    incomplete: '回复未完成',
    copyAll: '复制全文',
    handoffTo: '交接给 ▾',
    switchLangLabel: '切换语言（简体中文 / English）',
    quotaLoading: '读取额度中…',
    quotaEmpty: '暂无实时额度',
    quotaTitle: '实时额度',
    errors: {
      unauthorized: '本地会话令牌已更新，正在重新连接…',
      not_found: '目标不存在或已被删除',
      forbidden_host: '拒绝非本机回环请求',
      payload_too_large: '请求体超过 1 MB 限制',
      revision_conflict: '工作台状态已更新，请重试',
      lease_held: '其他 Agent 正在操作工作台',
    },
  },
  'en': {
    newChat: 'New Chat',
    automations: 'Automations',
    plugins: 'Plugins',
    agents: 'Agents',
    pinned: 'Pinned',
    workspaces: 'Workspaces',
    filesTab: 'Files',
    gitTab: 'Git Diff',
    gitContext: 'Git Context',
    defaultModel: 'Default Model',
    followDefault: 'Follow Default',
    composerPlaceholder: 'Type a prompt, @Claude @DSH to collaborate in parallel, Enter to send',
    cmdPlaceholder: 'Search threads, workspaces, agents, or actions…',
    deleteProjectTitle: 'Remove Workspace',
    deleteThreadTitle: 'Delete Thread',
    deleteConfirmBtn: 'Delete',
    cancelBtn: 'Cancel',
    deletedToast: 'Deleted',
    takeoverBtn: 'Take Over',
    takeoverToast: 'Workbench taken over',
    refreshedToast: 'Refreshed in place',
    copiedToast: 'Copied',
    incomplete: 'Reply incomplete',
    copyAll: 'Copy',
    handoffTo: 'Handoff ▾',
    switchLangLabel: 'Switch Language (简体中文 / English)',
    quotaLoading: 'Loading quotas…',
    quotaEmpty: 'No live quotas',
    quotaTitle: 'Live Quotas',
    errors: {
      unauthorized: 'Session token refreshed, reconnecting…',
      not_found: 'Target not found or already deleted',
      forbidden_host: 'Forbidden non-loopback host',
      payload_too_large: 'Request body exceeds 1 MB limit',
      revision_conflict: 'Workspace state changed, please retry',
      lease_held: 'Another agent currently holds the workbench lease',
    },
  },
};

const TRASH_SVG = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6M14 11v6"/><path d="M9 6V4a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2"/></svg>';

let currentLang = localStorage.getItem('rita.lang') || 'zh-CN';
if (!I18N[currentLang]) currentLang = 'zh-CN';
const t = (key) => I18N[currentLang]?.[key] ?? I18N['zh-CN'][key] ?? key;

function localizeError(rawMsg) {
  const map = I18N[currentLang]?.errors || I18N['zh-CN'].errors;
  return map[rawMsg] || rawMsg;
}

function applyLanguageUI() {
  document.documentElement.lang = currentLang;
  const setNav = (id, text) => {
    const el = document.querySelector(`#${id} .nav-label`);
    if (el) el.textContent = text;
  };
  setNav('btn-new-chat', t('newChat'));
  setNav('btn-automations', t('automations'));
  setNav('btn-plugins', t('plugins'));
  const ci = $('composer-input');
  if (ci) ci.placeholder = t('composerPlaceholder');
  const cp = $('cmd-palette-input');
  if (cp) cp.placeholder = t('cmdPlaceholder');
  const gc = document.querySelector('#btn-toggle-diff-ctx span');
  if (gc) gc.textContent = t('gitContext');
  const tk = $('btn-takeover-lease');
  if (tk) tk.textContent = t('takeoverBtn');
  const cc = $('btn-confirm-cancel');
  if (cc) cc.textContent = t('cancelBtn');
  const cd = $('btn-confirm-delete');
  if (cd) cd.textContent = t('deleteConfirmBtn');
  document.querySelectorAll('.inspector-tab').forEach((b) => {
    if (b.dataset.tab === 'files') b.textContent = t('filesTab');
    if (b.dataset.tab === 'git') b.textContent = t('gitTab');
  });
}

async function refreshSessionToken() {
  try {
    const res = await fetch('/', { cache: 'no-store' });
    const html = await res.text();
    const m = html.match(/<meta\s+name="rita-token"\s+content="([^"]+)"/i);
    if (m && m[1]) {
      TOKEN = m[1];
      return true;
    }
  } catch { /* ignore */ }
  return false;
}

const state = {
  workspace: null,
  engines: [],
  apiBots: [],
  quotas: [],
  quotaIndex: 0,
  plugins: [],
  marketplace: [],
  audit: [],
  activeView: 'chat', // 'chat' | 'plugins' | 'automations'
  pluginsTab: 'installed', // 'installed' | 'market'
  activeThreadId: null,
  activeProjectId: null,
  activeEngineId: null,
  activeApiBotId: null,
  modelChoices: new Map(),
  get selectedModel() {
    return this.modelChoices.get(this.modelKey) || null;
  },
  set selectedModel(model) {
    if (model) this.modelChoices.set(this.modelKey, model);
    else this.modelChoices.delete(this.modelKey);
  },
  get modelKey() {
    return JSON.stringify([this.activeThreadId, this.activeApiBotId, this.activeApiBotId ? null : this.activeEngineId]);
  },
  includeGitContext: false,
  contextPolicy: 'on_demand', // 'on_demand' | 'off'
  activeSessionInfo: null,
  roomMembersByThread: {}, // threadId -> Set<engineId>
  messages: [],
  isStreaming: false,
  preparingChat: false,
  pinnedExpanded: true,
  expandedWorkspaces: new Set(),
  inspectorOpen: false,
  inspectorTab: 'files',
  currentFileSubpath: '',
  pendingDelete: null,
  uiScale: 1,
};

const $ = (id) => document.getElementById(id);

// ================= API Client =================
async function apiFetch(path, options = {}, _retried = false) {
  const headers = {
    'Authorization': `Bearer ${TOKEN}`,
    ...(options.headers || {}),
  };
  const reqOpts = { cache: 'no-store', ...options, headers };
  if (reqOpts.body && typeof reqOpts.body === 'object' && !(reqOpts.body instanceof FormData)) {
    headers['Content-Type'] = 'application/json';
    reqOpts.body = JSON.stringify(reqOpts.body);
  }
  const res = await fetch(path, reqOpts);
  // Auto-refresh ephemeral token once if server restarted while tab stayed open
  if (res.status === 401 && !_retried) {
    const ok = await refreshSessionToken();
    if (ok) return apiFetch(path, options, true);
  }
  const text = await res.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = { raw: text }; }
  if (!res.ok) {
    const rawMsg = data?.message || data?.error || `HTTP ${res.status}`;
    const err = new Error(localizeError(rawMsg));
    err.status = res.status;
    err.payload = data;
    throw err;
  }
  return data;
}

function showToast(message, isError = false) {
  const el = $('toast');
  el.textContent = message;
  el.classList.toggle('error', isError);
  el.classList.remove('hidden');
  clearTimeout(showToast._timer);
  showToast._timer = setTimeout(() => el.classList.add('hidden'), 2600);
}

// ================= Engine Model Metadata Helper =================
function parseEngineModels(engine) {
  if (!engine?.quota_metadata_json) return { defaultModel: null, models: [] };
  try {
    const meta = JSON.parse(engine.quota_metadata_json);
    return {
      defaultModel: meta.default_model || null,
      models: Array.isArray(meta.configured_models) ? meta.configured_models : [],
    };
  } catch {
    return { defaultModel: null, models: [] };
  }
}

function getActiveEngineModelInfo() {
  if (state.activeApiBotId) {
    const bot = state.apiBots.find((b) => b.id === state.activeApiBotId);
    const def = bot?.default_model || null;
    return { defaultModel: def, models: def ? [{ id: def }] : [] };
  }
  const eng = state.engines.find((e) => e.id === state.activeEngineId);
  if (eng?.id === 'dsh') return { defaultModel: null, models: [] };
  const info = parseEngineModels(eng);
  const participant = `engine:${state.activeEngineId}`;
  info.defaultModel = state.workspace?.project_models?.[`thread:${state.activeThreadId}::${participant}`] ||
    state.workspace?.project_models?.[`${state.activeProjectId}::${participant}`] || info.defaultModel;
  return info;
}

// ================= Bootstrap & Live SSE =================
async function loadAllData() {
  try {
    const [ws, engines, bots] = await Promise.all([
      apiFetch('/v1/state'),
      apiFetch('/v1/engines'),
      apiFetch('/v1/api-bots'),
    ]);
    state.workspace = ws;
    state.engines = engines || [];
    state.apiBots = bots || [];

    if (!state.activeProjectId && ws.projects?.length) {
      state.activeProjectId = ws.projects[0].id;
    }
    if (!state.activeThreadId && ws.threads?.length) {
      const pinned = ws.threads.find((t) => t.pinned);
      const first = pinned || ws.threads[0];
      selectThread(first);
    }

    if (!state.activeEngineId && state.engines.length) {
      const ready = state.engines.find((e) => e.status === 'ready');
      state.activeEngineId = (ready || state.engines[0]).id;
    }

    renderAll();
    if (state.activeThreadId) {
      await loadMessages(state.activeThreadId);
    }
    loadQuotas();
    loadPlugins();
  } catch (err) {
    showToast(`加载工作台失败：${err.message}`, true);
  }
}

async function loadQuotas() {
  try {
    state.quotas = (await apiFetch('/v1/quotas')) || [];
    renderQuotaPill();
  } catch {
    // Non-fatal
  }
}

async function loadPlugins() {
  try {
    const activeProj = state.workspace?.projects?.find((p) => p.id === state.activeProjectId);
    const qs = activeProj ? `?project_root=${encodeURIComponent(activeProj.root_path)}` : '';
    const data = await apiFetch(`/v1/plugins${qs}`);
    state.plugins = data?.plugins || [];
    state.marketplace = data?.marketplace || [];
    const enabledCount = state.plugins.filter((p) => p.enabled).length;
    $('plugin-count-badge').textContent = enabledCount > 0 ? String(enabledCount) : '';
    if (state.activeView === 'plugins') renderPluginsView();
  } catch {
    // Non-fatal
  }
}

async function loadAudit() {
  try {
    const [audit, inbox] = await Promise.all([
      apiFetch('/v1/state/audit?limit=30'),
      apiFetch('/v1/inbox').catch(() => []),
    ]);
    state.audit = audit || [];
    state.inbox = inbox || [];
    renderAuditView();
  } catch (err) {
    showToast(`加载审计记录失败：${err.message}`, true);
  }
}

let messageRequest = 0;
let liveChat = null;

function selectThread(thread) {
  state.activeThreadId = thread.id;
  state.activeProjectId = thread.project_id;
  state.activeApiBotId = thread.api_bot_id || null;
  if (thread.engine_id) state.activeEngineId = thread.engine_id;
  state.messages = liveChat?.threadId === thread.id ? liveChat.messages : [];
  $('composer-status').textContent = liveChat?.threadId === thread.id ? liveChat.status : '';
  $('btn-session-reset')?.classList.add('hidden');
  $('model-picker-popover')?.classList.add('hidden');
}

async function loadMessages(threadId) {
  if (threadId !== state.activeThreadId || liveChat?.threadId === threadId) return;
  const request = ++messageRequest;
  try {
    const messages = await apiFetch(`/v1/messages?thread_id=${encodeURIComponent(threadId)}`);
    if (request !== messageRequest || threadId !== state.activeThreadId) return;
    state.messages = messages || [];
    renderMessages();
    renderRoomParticipants();
    refreshSessionInfo();
  } catch (err) {
    if (request !== messageRequest || threadId !== state.activeThreadId) return;
    showToast(`读取消息失败：${err.message}`, true);
  }
}

async function refreshSessionInfo() {
  const selection = state.modelKey;
  const pill = $('btn-session-reset');
  const label = $('session-pill-label');
  if (!pill || !label) return;
  if (!state.activeThreadId || !state.activeEngineId || state.activeApiBotId) {
    pill.classList.add('hidden');
    return;
  }
  try {
    const key = `engine:${state.activeEngineId}`;
    const info = await apiFetch(`/v1/session-info?thread_id=${encodeURIComponent(state.activeThreadId)}&participant_key=${encodeURIComponent(key)}`);
    if (selection !== state.modelKey) return;
    if (info && info.epoch) {
      state.activeSessionInfo = info;
      label.textContent = `第 ${info.epoch} 段  ${info.turn_count || 0} 轮`;
      pill.classList.remove('hidden');
    } else {
      state.activeSessionInfo = null;
      pill.classList.add('hidden');
    }
  } catch {
    if (selection === state.modelKey) pill.classList.add('hidden');
  }
}

// Coalesce completion bursts, keeping one trailing refresh for events during a request.
let refreshPending = false;
let refreshing = false;
function applyWorkspace(ws) {
  if (ws.revision < state.workspace?.revision) return;
  state.workspace = ws;
  if (ws.projects && !ws.projects.some(p => p.id === state.activeProjectId)) {
    state.activeProjectId = ws.projects[0]?.id ?? null;
  }
  if (state.activeThreadId && ws.threads && !ws.threads.some(t => t.id === state.activeThreadId)) {
    state.activeThreadId = null;
    state.activeApiBotId = null;
    state.messages = [];
    state.olderCursor = null;
    state.loadingOlder = false;
  }
}
async function refreshAfterEvents() {
  refreshPending = true;
  if (refreshing) return;
  refreshing = true;
  try {
    while (refreshPending) {
      await new Promise(resolve => setTimeout(resolve, 100));
      refreshPending = false;
      const ws = await apiFetch('/v1/state');
      if (ws.revision < state.workspace?.revision) continue;
      if (!state.workspace || ws.revision !== state.workspace.revision) {
        applyWorkspace(ws);
        renderAll();
      }
      if (state.activeThreadId && !state.isStreaming) await loadMessages(state.activeThreadId);
    }
  } catch {
    // A subsequent event or reconnect will retry the snapshot.
  } finally {
    refreshing = false;
    if (refreshPending) refreshAfterEvents();
  }
}

function handleRuntimeFrame(frame) {
  const topic = /^event: (.+)$/m.exec(frame)?.[1];
  if (topic === 'state.updated' || topic === 'run.completed') {
    refreshAfterEvents();
  } else if (topic === 'quota.updated') {
    // /v1/quotas itself publishes this event. Never fetch again from its handler.
    const data = /^data: (.+)$/m.exec(frame)?.[1];
    if (!data) return;
    let update;
    try { update = JSON.parse(data)?.payload; } catch { return; }
    if (!update?.engine_id || !Number.isFinite(update.remaining_ratio)) return;
    let item = state.quotas.find(q => (q.engine_id ?? q.engineID) === update.engine_id);
    if (!item) {
      item = { engine_id: update.engine_id };
      state.quotas.push(item);
    }
    item.remainingRatio = item.remaining_ratio = update.remaining_ratio;
    item.isExhausted = item.is_exhausted = update.is_exhausted;
    renderQuotaPill();
  }
}

async function connectEventsSSE() {
  let delay = 1000;
  let reconnecting = false;
  while (true) {
    const started = Date.now();
    try {
      const res = await fetch('/v1/events?topics=state.updated,run.completed,quota.updated', {
        headers: { 'Authorization': `Bearer ${TOKEN}` },
      });
      if (!res.ok || !res.body) throw new Error('SSE failed');
      if (reconnecting) refreshAfterEvents();
      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      let buf = '';
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        const frames = buf.split('\n\n');
        buf = frames.pop() || '';
        for (const frame of frames) handleRuntimeFrame(frame);
      }
    } catch {
      // Treat clean EOF and transport failures alike.
    }
    reconnecting = true;
    if (Date.now() - started > 30000) delay = 1000;
    await new Promise(resolve => setTimeout(resolve, delay));
    delay = Math.min(delay * 2, 30000);
  }
}

// ================= State Mutations (Optimistic Lock + Undo + Confirmed Delete) =================
async function patchState(patchFields) {
  if (!state.workspace) return;
  const body = {
    schema_version: 1,
    base_revision: state.workspace.revision,
    ...patchFields,
  };
  try {
    await apiFetch('/v1/state/patch?actor=human', { method: 'POST', body });
    applyWorkspace(await apiFetch('/v1/state'));
    renderAll();
  } catch (err) {
    if (err.status === 409) {
      applyWorkspace(await apiFetch('/v1/state'));
      renderAll();
    }
    showToast(err.message, true);
  }
}

async function undoLastStateChange() {
  try {
    const res = await apiFetch('/v1/state/undo?actor=human', { method: 'POST' });
    applyWorkspace(await apiFetch('/v1/state'));
    renderAll();
    showToast(res.summary || '已撤回最近一次工作台变更');
  } catch (err) {
    showToast(err.message, true);
  }
}

function requestConfirmedDelete(kind, id, label) {
  state.pendingDelete = { kind, id, label };
  $('confirm-title').textContent = kind === 'project' ? '移除工作区' : '删除会话';
  $('confirm-desc').textContent = `确认删除「${label}」吗？此操作将同步清理关联记录。`;
  $('confirm-overlay').classList.remove('hidden');
}

async function executeConfirmedDelete() {
  if (!state.pendingDelete) return;
  const { kind, id } = state.pendingDelete;
  $('confirm-overlay').classList.add('hidden');
  state.pendingDelete = null;
  try {
    await apiFetch('/v1/state/delete', {
      method: 'POST',
      body: { kind, id, confirmed: true, actor: 'human' },
    });
    applyWorkspace(await apiFetch('/v1/state'));
    renderAll();
    showToast('已确认删除');
  } catch (err) {
    // Re-sync authoritative state even on 404 so stale rows disappear immediately
    try {
      applyWorkspace(await apiFetch('/v1/state'));
      renderAll();
    } catch { /* ignore */ }
    showToast(err.message, true);
  }
}

// ================= Renderers =================
function renderAll() {
  const ws = state.workspace;
  if (!ws) return;

  // Active Lease Banner (N3)
  const banner = $('lease-banner');
  if (ws.active_lease?.holder && ws.active_lease.holder !== 'human') {
    $('lease-banner-text').textContent = `${ws.active_lease.holder} 正在调整工作台`;
    banner.classList.remove('hidden');
  } else {
    banner.classList.add('hidden');
  }

  renderAgents();
  renderPinned();
  renderWorkspaces();
  renderToolbar();
  renderActiveAgentPill();
  renderMessages();
  if (state.activeView === 'plugins') renderPluginsView();
  if (state.activeView === 'automations') renderAuditView();
}

const ENGINE_ORDER = ['claude', 'antigravity', 'dsh', 'codex', 'workbuddy'];
const ENGINE_MONOGRAM = {
  claude: 'C',
  antigravity: 'A',
  dsh: 'D',
  codex: 'X',
  workbuddy: 'W',
};
const ENGINE_HANDLE = {
  claude: 'Claude',
  antigravity: 'Antigravity',
  dsh: 'DSH',
  codex: 'Codex',
  workbuddy: 'WorkBuddy',
};

function getRoomMembers(threadId) {
  if (!threadId) return [];
  const persisted = state.workspace?.thread_participants?.[threadId] || [];
  const set = new Set(persisted.filter((id) => ENGINE_ORDER.includes(id)));
  if (set.size) return Array.from(set);
  const thread = state.workspace?.threads?.find((t) => t.id === threadId);
  if (thread?.engine_id) set.add(thread.engine_id);
  for (const m of state.messages || []) {
    if (m.role === 'assistant' && m.author_id && ENGINE_ORDER.includes(m.author_id)) {
      set.add(m.author_id);
    }
  }
  if (set.size === 0 && state.activeEngineId) set.add(state.activeEngineId);
  return Array.from(set).sort((a, b) => ENGINE_ORDER.indexOf(a) - ENGINE_ORDER.indexOf(b));
}

async function persistRoomMembers(threadId, membersArray) {
  if (!threadId) return;
  const cleaned = Array.from(new Set(membersArray));
  await patchState({ thread_participants: { [threadId]: cleaned } });
}

function parseMentionedTargets(prompt) {
  const thread = state.workspace?.threads?.find((t) => t.id === state.activeThreadId);
  if (!thread || isDirectBotThread(thread)) return [];
  const members = getRoomMembers(state.activeThreadId);
  const ready = members.filter((id) => state.engines.some((e) => e.id === id && e.status === 'ready'));
  const all = /(?<![A-Za-z0-9_.+@-])(?:@所有人|@全体|@全部|@all\b)/i.test(prompt);
  const targets = new Set(all ? ready : []);
  if (!all) {
    const aliases = new Map([['deepseek', 'dsh'], ['deepseekharness', 'dsh'],
      ['gpt', 'codex'], ['chatgpt', 'codex'], ['claudecode', 'claude'], ['agy', 'antigravity']]);
    for (const match of prompt.matchAll(/(?<![\w.+@-])@([A-Za-z0-9_-]+)(?![\w.-])/g)) {
      const token = match[1].toLowerCase();
      const id = aliases.get(token) || token;
      if (!ENGINE_ORDER.includes(id)) continue;
      if (!state.engines.some(e => e.id === id && e.status === 'ready')) throw new Error('点名的成员未就绪');
      targets.add(id);
    }
  }
  if (!targets.size && (all || prompt.trimStart().startsWith('@'))) throw new Error('未找到在线的群成员');
  if (!targets.size && !state.activeApiBotId) {
    if (!ready.length) throw new Error('群内暂无在线成员');
    targets.add(ready[0]);
  }
  return Array.from(targets, (id) => ({
    engine_id: id, api_bot_id: null,
    model: state.modelChoices.get(JSON.stringify([state.activeThreadId, null, id])) || null,
  }));
}

function renderRoomParticipants() {
  const wrap = $('room-participants');
  const chips = $('room-member-chips');
  if (!wrap || !chips) return;
  if (state.activeView !== 'chat' || !state.activeThreadId) {
    wrap.classList.add('hidden');
    return;
  }
  wrap.classList.remove('hidden');
  chips.innerHTML = '';
  const members = getRoomMembers(state.activeThreadId);
  for (const id of members) {
    const eng = state.engines.find((e) => e.id === id);
    const label = ENGINE_HANDLE[id] || eng?.display_name || id;
    const chip = document.createElement('button');
    chip.className = 'room-member-chip';
    chip.type = 'button';
    chip.title = `点击在输入框点名 @${label}`;
    chip.innerHTML = `
      <span class="agent-badge ${escapeHtml(id)}" aria-hidden="true">${escapeHtml(ENGINE_MONOGRAM[id] || label.slice(0, 1))}</span>
      <span>${escapeHtml(label)}</span>
    `;
    chip.onclick = () => {
      const input = $('composer-input');
      const prefix = input.value && !input.value.endsWith(' ') ? ' ' : '';
      input.value += `${prefix}@${label} `;
      input.focus();
    };
    chips.appendChild(chip);
  }
}

function renderAgents() {
  const container = $('agents-list');
  container.innerHTML = '';
  const sortedEngines = [...state.engines].sort((a, b) => {
    const ia = ENGINE_ORDER.indexOf(a.id);
    const ib = ENGINE_ORDER.indexOf(b.id);
    return (ia === -1 ? 99 : ia) - (ib === -1 ? 99 : ib);
  });
  for (const eng of sortedEngines) {
    const isOnline = eng.status === 'ready';
    const btn = document.createElement('button');
    btn.className = 'agent-row'
      + (state.activeApiBotId === null && state.activeEngineId === eng.id ? ' active' : '')
      + (isOnline ? '' : ' offline');
    const dotClass = isOnline ? 'ok' : (eng.status === 'degraded' ? 'err' : '');
    const glyph = ENGINE_MONOGRAM[eng.id] || eng.display_name.slice(0, 1);
    btn.innerHTML = `
      <span class="status-dot ${dotClass}" aria-label="${isOnline ? '在线' : '离线'}"></span>
      <span class="agent-badge ${escapeHtml(eng.id)}" aria-hidden="true">${escapeHtml(glyph)}</span>
      <span class="row-title">${escapeHtml(eng.display_name)}</span>
    `;
    btn.onclick = () => {
      state.activeApiBotId = null;
      state.activeEngineId = eng.id;
      switchView('chat');
      renderAll();
    };
    container.appendChild(btn);
  }
  for (const bot of state.apiBots) {
    const btn = document.createElement('button');
    btn.className = 'agent-row' + (state.activeApiBotId === bot.id ? ' active' : '');
    btn.innerHTML = `
      <span class="status-dot ok" aria-label="在线"></span>
      <span class="agent-badge api" aria-hidden="true">${escapeHtml((bot.name || 'A').slice(0, 1).toUpperCase())}</span>
      <span class="row-title">${escapeHtml(bot.name)}</span>
    `;
    btn.onclick = () => {
      state.activeApiBotId = bot.id;
      switchView('chat');
      renderAll();
    };
    container.appendChild(btn);
  }
}

function renderPinned() {
  const pinnedThreads = (state.workspace?.threads || []).filter((t) => t.pinned);
  const section = $('pinned-section');
  if (pinnedThreads.length === 0) {
    section.classList.add('hidden');
    return;
  }
  section.classList.remove('hidden');
  $('pinned-count').textContent = String(pinnedThreads.length);
  const list = $('pinned-list');
  list.classList.toggle('hidden', !state.pinnedExpanded);
  list.innerHTML = '';
  for (const t of pinnedThreads) {
    list.appendChild(buildThreadRow(t));
  }
}

function isDirectBotThread(t) {
  if (t.direct || t.bot_id || t.worktree_path === '__direct_bot__') return true;
  if (state.workspace?.thread_participants?.[t.id]) return false;
  const engineNames = new Set(state.engines.map((e) => e.display_name));
  const botNames = new Set(state.apiBots.map((b) => b.name));
  return engineNames.has(t.title) || botNames.has(t.title);
}

function renderWorkspaces() {
  const container = $('workspaces-list');
  container.innerHTML = '';
  const projects = state.workspace?.projects || [];
  const collapsed = new Set(state.workspace?.collapsed_project_ids || []);
  const allThreads = (state.workspace?.threads || []).filter((t) => !isDirectBotThread(t));

  for (const proj of projects) {
    const group = document.createElement('div');
    group.className = 'workspace-group';
    const isCollapsed = collapsed.has(proj.id);
    const threads = allThreads.filter((t) => t.project_id === proj.id);

    const header = document.createElement('div');
    header.className = 'workspace-header';
    header.innerHTML = `
      <span class="section-chevron">${isCollapsed ? '▸' : '▾'}</span>
      <span class="row-title">${escapeHtml(proj.name)}</span>
      <span class="row-actions">
        <button class="icon-btn-24" data-act="new" title="在此工作区新建对话">+</button>
        <button class="icon-btn-24 icon-btn-danger" data-act="del" title="移除工作区" aria-label="移除工作区">${TRASH_SVG}</button>
      </span>
    `;
    header.onclick = (e) => {
      const act = e.target.closest('button')?.dataset?.act;
      if (act === 'new') {
        e.stopPropagation();
        createNewThread(proj.id);
        return;
      }
      if (act === 'del') {
        e.stopPropagation();
        requestConfirmedDelete('project', proj.id, proj.name);
        return;
      }
      const next = new Set(collapsed);
      if (isCollapsed) next.delete(proj.id); else next.add(proj.id);
      patchState({ collapsed_project_ids: Array.from(next) });
    };
    group.appendChild(header);

    if (!isCollapsed) {
      const list = document.createElement('div');
      list.className = 'workspace-threads';
      const showAll = state.expandedWorkspaces.has(proj.id);
      const visible = showAll ? threads : threads.slice(0, 5);
      for (const t of visible) {
        list.appendChild(buildThreadRow(t));
      }
      if (!showAll && threads.length > 5) {
        const more = document.createElement('button');
        more.className = 'expand-more-btn';
        more.textContent = `展开显示其余 ${threads.length - 5} 条`;
        more.onclick = () => {
          state.expandedWorkspaces.add(proj.id);
          renderWorkspaces();
        };
        list.appendChild(more);
      }
      group.appendChild(list);
    }
    container.appendChild(group);
  }
}

function buildThreadRow(t) {
  const row = document.createElement('div');
  row.className = 'thread-row' + (state.activeView === 'chat' && state.activeThreadId === t.id ? ' active' : '');
  row.innerHTML = `
    <span class="row-title">${escapeHtml(t.title || '未命名对话')}</span>
    <span class="row-actions">
      <button class="icon-btn-24" data-act="pin" title="${t.pinned ? '取消置顶' : '置顶'}">${t.pinned ? '★' : '☆'}</button>
      <button class="icon-btn-24 icon-btn-danger" data-act="del" title="删除会话" aria-label="删除会话">${TRASH_SVG}</button>
    </span>
  `;
  row.onclick = (e) => {
    const act = e.target.closest('button')?.dataset?.act;
    if (act === 'pin') {
      e.stopPropagation();
      patchState({ update_threads: [{ id: t.id, pinned: !t.pinned }] });
      return;
    }
    if (act === 'del') {
      e.stopPropagation();
      requestConfirmedDelete('thread', t.id, t.title || '未命名对话');
      return;
    }
    selectThread(t);
    switchView('chat');
    renderAll();
    loadMessages(t.id);
    if (state.inspectorOpen) refreshInspector();
  };
  return row;
}

function renderToolbar() {
  const titleEl = $('toolbar-title');
  const subEl = $('toolbar-subtitle');
  if (state.activeView === 'plugins') {
    titleEl.textContent = '插件与扩展槽';
    subEl.textContent = '';
    return;
  }
  if (state.activeView === 'automations') {
    titleEl.textContent = '自动化与状态审计';
    subEl.textContent = '';
    return;
  }
  const thread = state.workspace?.threads?.find((t) => t.id === state.activeThreadId);
  const project = state.workspace?.projects?.find((p) => p.id === (thread?.project_id || state.activeProjectId));
  titleEl.textContent = thread?.title || '新建对话';
  subEl.textContent = project ? project.name : '';
  renderRoomParticipants();
}

function renderActiveAgentPill() {
  // Update Liquid Glass Model Picker pill with real discovered default model
  const modelInfo = getActiveEngineModelInfo();
  $('model-anchor').classList.toggle('hidden', Boolean(state.activeApiBotId) || !modelInfo.models.length);
  const modelLabel = $('active-model-name');
  if (modelLabel) {
    modelLabel.textContent = state.selectedModel || modelInfo.defaultModel || t('defaultModel');
  }
}

function renderMessages() {
  const col = $('messages-column');
  col.innerHTML = '';

  if (!state.messages || state.messages.length === 0) {
    const eng = state.engines.find((e) => e.id === state.activeEngineId);
    col.innerHTML = `
      <div class="empty-stage">
        <img src="/brand/rita-icon.png" alt="Rita" class="empty-stage-icon">
        <h2>${escapeHtml(eng?.display_name || 'Rita')}</h2>
      </div>
    `;
    return;
  }

  for (const m of state.messages) {
    const row = document.createElement('div');
    row.className = `msg-row ${m.role === 'user' ? 'user' : 'assistant'}`;
    if (m.role === 'user') {
      row.innerHTML = `<div class="msg-bubble-user">${escapeHtml(m.content)}</div>`;
    } else {
      const authorId = m.author_id || state.activeEngineId || 'claude';
      const eng = state.engines.find((e) => e.id === authorId);
      const authorName = m.author_name || eng?.display_name || 'Agent';
      const glyph = ENGINE_MONOGRAM[authorId] || authorName.slice(0, 1).toUpperCase();
      row.innerHTML = `
        <div class="msg-author-header">
          <span class="agent-badge ${escapeHtml(ENGINE_MONOGRAM[authorId] ? authorId : 'api')}" aria-hidden="true">${escapeHtml(glyph)}</span>
          <span>${escapeHtml(authorName)}</span>
        </div>
        <div class="msg-assistant-body">${m.waiting ? '等待工作区空闲' : renderMarkdown(m.content || '')}</div>
        ${m.failed ? `<div class="msg-error">${t('incomplete')}</div>` : ''}
        <div class="msg-meta-bar${m.failed && !m.content ? ' hidden' : ''}">
          <div class="handoff-anchor${m.failed ? ' hidden' : ''}">
            <button class="code-copy-btn" data-handoff-btn="1">交接给 ▾</button>
            <div class="handoff-menu glass-surface hidden"></div>
          </div>
          <button class="code-copy-btn" data-copy-msg="1">复制全文</button>
        </div>
      `;
      row.querySelector('[data-copy-msg]')?.addEventListener('click', () => {
        navigator.clipboard.writeText(m.content || '');
        showToast('已复制');
      });
      const handoffBtn = row.querySelector('[data-handoff-btn]');
      const handoffMenu = row.querySelector('.handoff-menu');
      handoffBtn?.addEventListener('click', (e) => {
        e.stopPropagation();
        handoffMenu.innerHTML = '';
        const candidates = [...state.engines]
          .filter((c) => c.id !== authorId && c.status === 'ready')
          .sort((a, b) => ENGINE_ORDER.indexOf(a.id) - ENGINE_ORDER.indexOf(b.id));
        if (!candidates.length) {
          handoffMenu.innerHTML = '<div class="popover-option" style="opacity:0.6">暂无其他在线 Agent</div>';
        }
        for (const target of candidates) {
          const opt = document.createElement('button');
          opt.className = 'popover-option';
          const handle = ENGINE_HANDLE[target.id] || target.display_name;
          opt.innerHTML = `<span class="agent-badge ${escapeHtml(target.id)}">${escapeHtml(ENGINE_MONOGRAM[target.id] || 'A')}</span><span>交给 ${escapeHtml(handle)} 审阅/接续</span>`;
          opt.onclick = () => {
            handoffMenu.classList.add('hidden');
            triggerDiffHandoff(target.id, authorName);
          };
          handoffMenu.appendChild(opt);
        }
        handoffMenu.classList.toggle('hidden');
      });
    }
    col.appendChild(row);
  }

  const scroller = $('messages-scroll');
  scroller.scrollTop = scroller.scrollHeight;
}

async function triggerDiffHandoff(targetEngineId, fromAuthorName) {
  const handle = ENGINE_HANDLE[targetEngineId] || targetEngineId;
  if (state.activeThreadId) {
    const members = getRoomMembers(state.activeThreadId);
    if (!members.includes(targetEngineId)) {
      await persistRoomMembers(state.activeThreadId, [...members, targetEngineId]);
    }
  }
  const prompt = `@${handle} 请基于当前工作区最新的代码改动与上面 ${fromAuthorName} 的结论，直接审阅或接续推进（发现问题请直接指出关键文件与行号）。`;
  await sendChatMessage({ overridePrompt: prompt, forceGitContext: true });
}

// ================= Quota Carousel & Right-Side Hover Popover =================
function formatCountdown(seconds) {
  if (!seconds || seconds <= 0) return '';
  const days = Math.floor(seconds / 86400);
  const hours = Math.floor((seconds % 86400) / 3600);
  const mins = Math.floor((seconds % 3600) / 60);
  if (days > 0) return `${days} 天 ${hours} 小时后重置`;
  if (hours > 0) return `${hours} 小时 ${mins} 分钟后重置`;
  return `${Math.max(1, mins)} 分钟后重置`;
}

function renderQuotaPill() {
  const label = $('quota-pill-label');
  const val = $('quota-pill-value');
  const arc = $('quota-ring-arc');
  const body = $('quota-popover-body');

  if (!state.quotas.length) {
    label.textContent = '暂无实时额度';
    val.textContent = '';
    arc.style.strokeDashoffset = '47.12';
    body.innerHTML = '<div class="quota-item-sub">尚未检测到支持实时额度查询的本地 CLI</div>';
    return;
  }

  const engineDisplay = (id) => state.engines.find((e) => e.id === id)?.display_name || id || '额度';
  const readRatio = (q) => q.remainingRatio ?? q.remaining_ratio ?? 0;
  const readLabel = (q) => q.accountLabel || q.account_label || engineDisplay(q.engineID || q.engine_id);
  const readReset = (q) => q.formatted_reset_countdown || formatCountdown(q.resetAfterSeconds ?? q.reset_after_seconds);

  const current = state.quotas[state.quotaIndex % state.quotas.length];
  const pct = Math.max(0, Math.min(100, Math.round(readRatio(current) * 100)));
  label.textContent = readLabel(current);
  val.textContent = `${pct}%`;

  const circumference = 47.12;
  arc.style.strokeDashoffset = String(circumference * (1 - pct / 100));
  arc.classList.toggle('warn', pct <= 35 && pct > 12);
  arc.classList.toggle('err', pct <= 12);

  body.innerHTML = '';
  for (const q of state.quotas) {
    const qPct = Math.max(0, Math.min(100, Math.round(readRatio(q) * 100)));
    const cls = qPct <= 12 ? 'err' : (qPct <= 35 ? 'warn' : '');
    const resetText = readReset(q);
    const item = document.createElement('div');
    item.className = 'quota-item';
    item.innerHTML = `
      <div class="quota-item-top">
        <span class="quota-item-name">${escapeHtml(readLabel(q))}</span>
        <span class="quota-item-pct tabular">${qPct}%</span>
      </div>
      <div class="quota-bar-track"><div class="quota-bar-fill ${cls}" style="width:${qPct}%"></div></div>
      ${resetText ? `<div class="quota-item-sub tabular">${escapeHtml(resetText)}</div>` : ''}
    `;
    body.appendChild(item);
  }
}

setInterval(() => {
  if (state.quotas.length > 1) {
    state.quotaIndex = (state.quotaIndex + 1) % state.quotas.length;
    renderQuotaPill();
  }
}, 6000);

// ================= Plugins & Audit Views =================
function renderPluginsView() {
  const container = $('plugins-content');
  container.innerHTML = '';
  $('tab-plugins-installed').classList.toggle('active', state.pluginsTab === 'installed');
  $('tab-plugins-market').classList.toggle('active', state.pluginsTab === 'market');

  if (state.pluginsTab === 'installed') {
    if (!state.plugins.length) {
      container.innerHTML = '<div class="list-row-item"><div class="list-row-sub">暂未发现已安装的本地插件</div></div>';
      return;
    }
    for (const p of state.plugins) {
      const row = document.createElement('div');
      row.className = 'list-row-item';
      row.innerHTML = `
        <div class="list-row-main">
          <div class="list-row-title">
            <span>${escapeHtml(p.manifest.name)}</span>
            <span class="tag-chip tabular">v${escapeHtml(p.manifest.version)}</span>
          </div>
          <div class="list-row-sub">${escapeHtml(p.manifest.description || p.manifest.id)}</div>
        </div>
        <label class="switch">
          <input type="checkbox" ${p.enabled ? 'checked' : ''}>
          <span class="slider"></span>
        </label>
      `;
      row.querySelector('input').onchange = async (e) => {
        try {
          await apiFetch('/v1/plugins/toggle', {
            method: 'POST',
            body: { id: p.manifest.id, enabled: e.target.checked },
          });
          await loadPlugins();
          showToast(e.target.checked ? `已启用 ${p.manifest.name}` : `已停用 ${p.manifest.name}`);
        } catch (err) {
          e.target.checked = !e.target.checked;
          showToast(err.message, true);
        }
      };
      container.appendChild(row);
    }
  } else {
    for (const item of state.marketplace) {
      const row = document.createElement('div');
      row.className = 'list-row-item';
      row.innerHTML = `
        <div class="list-row-main">
          <div class="list-row-title">
            <span>${escapeHtml(item.name)}</span>
            <span class="tag-chip">${escapeHtml(item.category)}</span>
            <span class="tag-chip tabular">v${escapeHtml(item.version)}</span>
          </div>
          <div class="list-row-sub">${escapeHtml(item.summary)}</div>
        </div>
        <span class="tag-chip">${escapeHtml(item.author)}</span>
      `;
      container.appendChild(row);
    }
  }
}

function renderAuditView() {
  const container = $('audit-list');
  container.innerHTML = '';

  const pendingInbox = (state.inbox || []).filter((i) => i.status === 'pending');
  if (pendingInbox.length > 0) {
    for (const item of pendingInbox) {
      const row = document.createElement('div');
      row.className = 'list-row-item';
      row.innerHTML = `
        <div class="list-row-main">
          <div class="list-row-title">
            <span class="tag-chip">待确认</span>
            <span>${escapeHtml(item.title)}</span>
          </div>
          <div class="list-row-sub">${escapeHtml(item.question)}</div>
        </div>
        <button class="btn-secondary" type="button" data-resolve-id="${escapeHtml(item.id)}">已处理</button>
      `;
      row.querySelector('[data-resolve-id]')?.addEventListener('click', async () => {
        try {
          await apiFetch('/v1/inbox/resolve', {
            method: 'POST',
            body: { id: item.id, status: 'resolved', resolution: 'human_confirmed' },
          });
          await loadAudit();
          showToast('已标记处理');
        } catch (err) {
          showToast(err.message, true);
        }
      });
      container.appendChild(row);
    }
  }

  if (!state.audit.length && !pendingInbox.length) {
    container.innerHTML = '<div class="list-row-item"><div class="list-row-sub">暂无自动化与变更记录</div></div>';
    return;
  }
  for (const entry of state.audit) {
    const row = document.createElement('div');
    row.className = 'list-row-item';
    const fields = (entry.changed_fields || []).join('  ');
    row.innerHTML = `
      <div class="list-row-main">
        <div class="list-row-title">
          <span class="tabular">rev ${entry.revision}</span>
          <span>${escapeHtml(entry.summary || entry.action)}</span>
          <span class="tag-chip">${escapeHtml(entry.actor)}</span>
        </div>
        <div class="list-row-sub">${escapeHtml(fields || entry.action)}</div>
      </div>
      <span class="row-meta tabular">${escapeHtml(formatShortTime(entry.created_at))}</span>
    `;
    container.appendChild(row);
  }
}

// ================= Chat Streaming =================
async function createNewThread(projectId = state.activeProjectId) {
  let targetProjectId = projectId;
  if (!targetProjectId && state.workspace?.projects?.length) {
    targetProjectId = state.workspace.projects[0].id;
  }
  if (!targetProjectId) {
    $('project-overlay').classList.remove('hidden');
    return null;
  }
  const thread = await apiFetch('/v1/threads', {
    method: 'POST',
    body: {
      project_id: targetProjectId,
      title: '新对话',
      engine_id: state.activeApiBotId ? null : state.activeEngineId,
      api_bot_id: state.activeApiBotId,
    },
  });
  selectThread(thread);
  applyWorkspace(await apiFetch('/v1/state'));
  switchView('chat');
  renderAll();
  $('composer-input').focus();
  return thread;
}

async function sendChatMessage(opts = {}) {
  if (state.isStreaming || state.preparingChat) return;
  const input = $('composer-input');
  const prompt = (opts.overridePrompt ?? input.value).trim();
  if (!prompt) return;

  let threadId, targets;
  state.preparingChat = true;
  try {
    if (!state.activeThreadId) {
      const created = await createNewThread();
      if (!created) return;
    }

    threadId = state.activeThreadId;
    $('mention-popover')?.classList.add('hidden');

    const mentionedTargets = parseMentionedTargets(prompt);
    targets = mentionedTargets.length > 0
      ? mentionedTargets
      : [{
          engine_id: state.activeApiBotId ? null : state.activeEngineId,
          api_bot_id: state.activeApiBotId,
          model: state.selectedModel || null,
        }];

    // Register any newly mentioned agents into this room (persisted in SQLite WAL authoritative state)
    if (state.activeThreadId) {
      const currentMembers = getRoomMembers(state.activeThreadId);
      const nextMembers = new Set(currentMembers);
      for (const t of targets) {
        if (t.engine_id) nextMembers.add(t.engine_id);
      }
      if (nextMembers.size !== currentMembers.length) {
        await persistRoomMembers(state.activeThreadId, Array.from(nextMembers));
      }
    }
  } catch (err) {
    showToast(err.message, true);
    return;
  } finally {
    state.preparingChat = false;
  }

  if (state.activeThreadId !== threadId || state.isStreaming) return;
  if (!opts.overridePrompt && input.value.trim() === prompt) {
    input.value = '';
    input.style.height = 'auto';
  }
  ++messageRequest;
  liveChat = { threadId, messages: state.messages };
  state.isStreaming = true;
  $('btn-send').disabled = true;
  liveChat.status = targets.length > 1 ? `${targets.length} 位 Agent 并行协作中…` : '生成中…';
  $('composer-status').textContent = liveChat.status;

  state.messages.push({ id: `local-u-${Date.now()}`, role: 'user', content: prompt });
  const draftsByRunId = new Map();
  renderMessages();

  try {
    const res = await fetch('/v1/chat', {
      method: 'POST',
      headers: {
        'Authorization': `Bearer ${TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        request_id: globalThis.crypto?.randomUUID?.(),
        thread_id: threadId,
        prompt,
        targets,
        include_git_context: Boolean(opts.forceGitContext || state.includeGitContext || targets.length > 1),
        context_policy: state.contextPolicy,
      }),
    });
    if (!res.ok || !res.body) throw new Error(`HTTP ${res.status}`);

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buf = '';
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      const lines = buf.split('\n\n');
      buf = lines.pop() || '';
      for (const frame of lines) {
        const match = frame.match(/^data:\s*(.+)$/m);
        if (!match) continue;
        const evt = JSON.parse(match[1]);
        const key = evt.run_id || 'default';
        if (evt.type === 'agent_start') {
          const draft = {
            id: `local-a-${key}`,
            role: 'assistant',
            author_id: evt.target_id,
            author_name: evt.author_name,
            content: '',
          };
          draftsByRunId.set(key, draft);
          liveChat.messages.push(draft);
          if (threadId === state.activeThreadId) renderMessages();
        } else if (evt.type === 'workspace_wait') {
          const draft = draftsByRunId.get(key);
          if (draft) {
            draft.waiting = evt.waiting;
            if (threadId === state.activeThreadId) renderMessages();
          }
        } else if (evt.type === 'delta') {
          let draft = draftsByRunId.get(key);
          if (!draft) {
            draft = {
              id: `local-a-${key}`,
              role: 'assistant',
              author_id: evt.target_id || state.activeEngineId,
              author_name: evt.author_name || '',
              content: '',
            };
            draftsByRunId.set(key, draft);
            liveChat.messages.push(draft);
          }
          draft.content += evt.text;
          if (threadId === state.activeThreadId) renderMessages();
        } else if (evt.type === 'error') {
          let draft = draftsByRunId.get(key);
          if (draft) {
            draft.waiting = false;
            draft.failed = true;
            if (threadId === state.activeThreadId) renderMessages();
          }
          showToast(evt.message, true);
        }
      }
    }
  } catch (err) {
    showToast(`发送失败：${err.message}`, true);
  } finally {
    liveChat = null;
    state.isStreaming = false;
    $('btn-send').disabled = false;
    $('composer-status').textContent = '';
    if (threadId === state.activeThreadId) await loadMessages(threadId);
  }
}

// ================= Right-Side Inspector (Files & Git) =================
async function refreshInspector() {
  if (!state.activeProjectId) return;
  if (state.inspectorTab === 'files') {
    await loadFilesDir(state.currentFileSubpath);
  } else {
    await loadGitDiff();
  }
}

async function loadFilesDir(subpath = '') {
  if (!state.activeProjectId) return;
  state.currentFileSubpath = subpath;
  const crumb = $('files-breadcrumb');
  crumb.innerHTML = '';
  const rootBtn = document.createElement('button');
  rootBtn.className = 'crumb-btn';
  rootBtn.textContent = '根目录';
  rootBtn.onclick = () => loadFilesDir('');
  crumb.appendChild(rootBtn);

  if (subpath) {
    const parts = subpath.split('/').filter(Boolean);
    let acc = '';
    for (const part of parts) {
      acc = acc ? `${acc}/${part}` : part;
      const target = acc;
      const b = document.createElement('button');
      b.className = 'crumb-btn';
      b.textContent = part;
      b.onclick = () => loadFilesDir(target);
      crumb.appendChild(b);
    }
  }

  try {
    const entries = await apiFetch(`/v1/files?project_id=${encodeURIComponent(state.activeProjectId)}&subpath=${encodeURIComponent(subpath)}`);
    const tree = $('files-tree');
    tree.innerHTML = '';
    for (const entry of entries || []) {
      const btn = document.createElement('button');
      btn.className = 'file-row';
      btn.textContent = `${entry.isDirectory ? '📁' : '📄'} ${entry.name}`;
      btn.onclick = () => {
        if (entry.isDirectory) {
          loadFilesDir(entry.path);
        } else {
          loadFilePreview(entry.path);
        }
      };
      tree.appendChild(btn);
    }
  } catch (err) {
    showToast(`读取目录失败：${err.message}`, true);
  }
}

async function loadFilePreview(relPath) {
  try {
    const data = await apiFetch(`/v1/file?project_id=${encodeURIComponent(state.activeProjectId)}&path=${encodeURIComponent(relPath)}`);
    const pre = $('file-preview');
    pre.textContent = data.content || '';
    pre.classList.remove('hidden');
  } catch (err) {
    showToast(`读取文件失败：${err.message}`, true);
  }
}

async function loadGitDiff() {
  if (!state.activeProjectId) return;
  try {
    const data = await apiFetch(`/v1/git/diff?project_id=${encodeURIComponent(state.activeProjectId)}`);
    $('git-branch-label').textContent = data.branch || 'HEAD';
    $('git-status-box').textContent = (data.status || '').replace(/\s+$/, '') || '工作区干净，暂无未提交改动';
    $('git-diff-box').textContent = (data.diff || '').replace(/\s+$/, '') || '暂无文本 Diff';
  } catch (err) {
    showToast(`读取 Git 状态失败：${err.message}`, true);
  }
}

// ================= View Switching & Command Palette =================
function switchView(view) {
  state.activeView = view;
  $('view-chat').classList.toggle('hidden', view !== 'chat');
  $('view-plugins').classList.toggle('hidden', view !== 'plugins');
  $('view-automations').classList.toggle('hidden', view !== 'automations');
  $('btn-plugins').classList.toggle('active', view === 'plugins');
  $('btn-automations').classList.toggle('active', view === 'automations');
  renderToolbar();
  if (view === 'plugins') loadPlugins();
  if (view === 'automations') loadAudit();
}

const macKeys = /mac/i.test(navigator.userAgentData?.platform || navigator.platform);
function shortcut(key) {
  if (macKeys) return '⌘' + key;
  return (key === 'K' || key === 'N' ? 'Ctrl+Alt+' : 'Ctrl+') + key;
}

function openCmdPalette() {
  $('cmd-palette-overlay').classList.remove('hidden');
  const input = $('cmd-palette-input');
  input.value = '';
  renderCmdResults('');
  input.focus();
}

function renderCmdResults(query) {
  const q = query.trim().toLowerCase();
  const list = $('cmd-palette-results');
  list.innerHTML = '';
  const items = [
    { label: '新建对话', meta: shortcut('N'), action: () => createNewThread() },
    { label: '切换右侧检查器', meta: shortcut('.'), action: () => toggleInspector() },
    { label: '撤回最近一次工作台变更', meta: 'Undo', action: () => undoLastStateChange() },
    { label: t('switchLangLabel'), meta: currentLang, action: () => openLanguageModal() },
    { label: '打开插件市场', meta: '插件', action: () => { state.pluginsTab = 'market'; switchView('plugins'); } },
    ...(state.workspace?.threads || []).map((t) => ({
      label: t.title || '未命名对话',
      meta: '会话',
      action: () => {
        selectThread(t);
        switchView('chat');
        renderAll();
        loadMessages(t.id);
      },
    })),
  ].filter((i) => !q || i.label.toLowerCase().includes(q));

  for (const item of items.slice(0, 12)) {
    const btn = document.createElement('button');
    btn.className = 'cmd-item';
    btn.innerHTML = `<span>${escapeHtml(item.label)}</span><span class="row-meta">${escapeHtml(item.meta)}</span>`;
    btn.onclick = () => {
      $('cmd-palette-overlay').classList.add('hidden');
      item.action();
    };
    list.appendChild(btn);
  }
}

function toggleInspector(force) {
  state.inspectorOpen = typeof force === 'boolean' ? force : !state.inspectorOpen;
  $('inspector-drawer').classList.toggle('hidden', !state.inspectorOpen);
  $('btn-toggle-inspector').setAttribute('aria-pressed', String(state.inspectorOpen));
  if (state.inspectorOpen) refreshInspector();
}

function adjustZoom(delta) {
  state.uiScale = Math.max(0.85, Math.min(1.5, Math.round((state.uiScale + delta) * 100) / 100));
  document.documentElement.style.setProperty('--ui-scale', String(state.uiScale));
  showToast(`缩放 ${Math.round(state.uiScale * 100)}%`);
}

// ================= Minimal Safe Markdown Renderer =================
function escapeHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderMarkdown(md) {
  const parts = String(md).split(/(```[\s\S]*?```)/g);
  return parts.map((part) => {
    if (part.startsWith('```') && part.endsWith('```')) {
      const inner = part.slice(3, -3);
      const nl = inner.indexOf('\n');
      const lang = nl >= 0 ? inner.slice(0, nl).trim() : '';
      const code = nl >= 0 ? inner.slice(nl + 1) : inner;
      return `<div class="code-block"><div class="code-block-head"><span>${escapeHtml(lang || 'code')}</span><button class="code-copy-btn" onclick="navigator.clipboard.writeText(this.closest('.code-block').querySelector('code').textContent)">复制</button></div><pre><code>${escapeHtml(code)}</code></pre></div>`;
    }
    let html = escapeHtml(part);
    html = html.replace(/^### (.+)$/gm, '<h3>$1</h3>');
    html = html.replace(/^## (.+)$/gm, '<h2>$1</h2>');
    html = html.replace(/^# (.+)$/gm, '<h1>$1</h1>');
    html = html.replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>');
    html = html.replace(/`([^`]+)`/g, '<code>$1</code>');
    return html.split(/\n{2,}/).map((p) => p.startsWith('<h') ? p : `<p>${p.replace(/\n/g, '<br>')}</p>`).join('');
  }).join('');
}

function formatShortTime(iso) {
  if (!iso) return '';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return d.toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit' });
}

// ================= Event Wiring =================
function wireEvents() {
  $('btn-new-chat').onclick = () => createNewThread();
  $('btn-automations').onclick = () => switchView('automations');
  $('btn-plugins').onclick = () => switchView('plugins');
  $('tab-plugins-installed').onclick = () => { state.pluginsTab = 'installed'; renderPluginsView(); };
  $('tab-plugins-market').onclick = () => { state.pluginsTab = 'market'; renderPluginsView(); };
  $('btn-refresh-audit').onclick = () => loadAudit();

  $('btn-toggle-pinned').onclick = () => {
    state.pinnedExpanded = !state.pinnedExpanded;
    renderPinned();
  };

  $('btn-takeover-lease')?.addEventListener('click', async () => {
    try {
      await apiFetch('/v1/state/lease?holder=human', { method: 'DELETE' });
      applyWorkspace(await apiFetch('/v1/state'));
      renderAll();
      showToast('已接管工作台');
    } catch (err) {
      showToast(err.message, true);
    }
  });

  $('btn-undo-state').onclick = () => undoLastStateChange();
  $('btn-unlag-refresh').onclick = async () => {
    await loadAllData();
    showToast('已原地无感刷新');
  };
  $('btn-cmd-palette').onclick = () => openCmdPalette();
  $('btn-toggle-inspector').onclick = () => toggleInspector();
  $('btn-close-inspector').onclick = () => toggleInspector(false);

  document.querySelectorAll('.inspector-tab').forEach((btn) => {
    btn.onclick = () => {
      state.inspectorTab = btn.dataset.tab;
      document.querySelectorAll('.inspector-tab').forEach((b) => b.classList.toggle('active', b === btn));
      $('inspector-files-pane').classList.toggle('hidden', state.inspectorTab !== 'files');
      $('inspector-git-pane').classList.toggle('hidden', state.inspectorTab !== 'git');
      refreshInspector();
    };
  });
  $('btn-refresh-git').onclick = () => loadGitDiff();

  // Quota Pill Hover -> Right-side Breakdown Popover
  let quotaHideTimer = null;
  const openQuota = () => { clearTimeout(quotaHideTimer); $('quota-popover').classList.remove('hidden'); };
  const closeQuota = () => { quotaHideTimer = setTimeout(() => $('quota-popover').classList.add('hidden'), 180); };
  $('quota-pill').addEventListener('mouseenter', openQuota);
  $('quota-pill').addEventListener('mouseleave', closeQuota);
  $('quota-pill').addEventListener('click', () => $('quota-popover').classList.toggle('hidden'));
  $('quota-popover').addEventListener('mouseenter', openQuota);
  $('quota-popover').addEventListener('mouseleave', closeQuota);
  $('btn-refresh-quotas').onclick = () => loadQuotas();

  // Quick @Mention Trigger Button
  $('btn-insert-mention')?.addEventListener('click', (e) => {
    e.stopPropagation();
    const ta = $('composer-input');
    const prefix = ta.value && !ta.value.endsWith(' ') ? ' ' : '';
    ta.value += `${prefix}@`;
    ta.focus();
    ta.setSelectionRange(ta.value.length, ta.value.length);
    ta.dispatchEvent(new Event('input'));
  });

  // Model Picker Popover (Real Discovered Models)
  $('btn-pick-model')?.addEventListener('click', (e) => {
    e.stopPropagation();
    const pop = $('model-picker-popover');
    pop.innerHTML = '';
    const { defaultModel, models } = getActiveEngineModelInfo();

    const defOpt = document.createElement('button');
    defOpt.className = 'popover-option';
    defOpt.innerHTML = `<span style="flex:1">${escapeHtml(t('followDefault'))}</span><span class="row-meta tabular">${escapeHtml(defaultModel || '')}</span>`;
    defOpt.onclick = () => {
      state.selectedModel = null;
      pop.classList.add('hidden');
      renderActiveAgentPill();
    };
    pop.appendChild(defOpt);

    for (const m of models) {
      const opt = document.createElement('button');
      opt.className = 'popover-option';
      const title = m.name || m.id;
      const isSelected = state.selectedModel === m.id;
      opt.innerHTML = `<span style="flex:1">${escapeHtml(title)}</span><span class="row-meta">${isSelected ? '✓' : ''}</span>`;
      opt.onclick = () => {
        state.selectedModel = m.id;
        pop.classList.add('hidden');
        renderActiveAgentPill();
      };
      pop.appendChild(opt);
    }
    pop.classList.toggle('hidden');
  });

  // Invite / Toggle Room Agent Popover
  $('btn-invite-agent')?.addEventListener('click', (e) => {
    e.stopPropagation();
    const pop = $('invite-agent-popover');
    pop.innerHTML = '';
    if (!state.activeThreadId) return;
    const current = new Set(getRoomMembers(state.activeThreadId));
    const sorted = [...state.engines].sort((a, b) => ENGINE_ORDER.indexOf(a.id) - ENGINE_ORDER.indexOf(b.id));
    for (const eng of sorted) {
      const inRoom = current.has(eng.id);
      const opt = document.createElement('button');
      opt.className = 'popover-option';
      opt.innerHTML = `
        <span class="status-dot ${eng.status === 'ready' ? 'ok' : ''}"></span>
        <span class="agent-badge ${escapeHtml(eng.id)}">${escapeHtml(ENGINE_MONOGRAM[eng.id] || 'A')}</span>
        <span style="flex:1">${escapeHtml(eng.display_name)}</span>
        <span class="row-meta">${inRoom ? '✓' : '+'}</span>
      `;
      opt.onclick = async () => {
        const set = new Set(getRoomMembers(state.activeThreadId));
        if (inRoom && set.size > 1) set.delete(eng.id);
        else set.add(eng.id);
        pop.classList.add('hidden');
        await persistRoomMembers(state.activeThreadId, Array.from(set));
      };
      pop.appendChild(opt);
    }
    pop.classList.toggle('hidden');
  });

  // Toggle Git Ground-Truth Context Pill
  $('btn-toggle-diff-ctx')?.addEventListener('click', () => {
    state.includeGitContext = !state.includeGitContext;
    $('btn-toggle-diff-ctx').setAttribute('aria-pressed', String(state.includeGitContext));
    showToast(state.includeGitContext ? '发送时将附带工作区 Git 状态' : '已关闭附带 Git 状态');
  });

  // Toggle ContextPolicy (on_demand <-> off)
  $('btn-toggle-ctx-policy')?.addEventListener('click', () => {
    state.contextPolicy = state.contextPolicy === 'on_demand' ? 'off' : 'on_demand';
    const label = $('ctx-policy-label');
    if (label) label.textContent = state.contextPolicy === 'on_demand' ? '记忆 按需' : '记忆 关闭';
    $('btn-toggle-ctx-policy').setAttribute('aria-pressed', String(state.contextPolicy === 'off'));
  });

  // Manual Session Reset ("新上下文" -> retire(.manual))
  $('btn-session-reset')?.addEventListener('click', async () => {
    if (!state.activeThreadId || !state.activeEngineId) return;
    try {
      await apiFetch('/v1/session/reset', {
        method: 'POST',
        body: { thread_id: state.activeThreadId, participant_key: `engine:${state.activeEngineId}` },
      });
      await refreshSessionInfo();
      showToast('已开启新上下文');
    } catch (err) {
      showToast(err.message, true);
    }
  });

  document.addEventListener('click', () => {
    $('agent-picker-popover')?.classList.add('hidden');
    $('model-picker-popover')?.classList.add('hidden');
    $('invite-agent-popover')?.classList.add('hidden');
    $('mention-popover')?.classList.add('hidden');
    document.querySelectorAll('.handoff-menu').forEach((el) => el.classList.add('hidden'));
  });

  // Composer Send, Auto-Resize & @Mention Autocomplete
  const textarea = $('composer-input');
  const mentionPop = $('mention-popover');
  const updateMentionPopover = () => {
    const pos = textarea.selectionStart || 0;
    const before = textarea.value.slice(0, pos);
    const match = before.match(/(^|\s)@([A-Za-z0-9_-]*)$/);
    if (!match) {
      mentionPop.classList.add('hidden');
      return;
    }
    const query = match[2].toLowerCase();
    const candidates = [...state.engines]
      .sort((a, b) => ENGINE_ORDER.indexOf(a.id) - ENGINE_ORDER.indexOf(b.id))
      .filter((e) => {
        const handle = (ENGINE_HANDLE[e.id] || '').toLowerCase();
        return !query || handle.includes(query) || e.display_name.toLowerCase().includes(query);
      });
    if (!candidates.length) {
      mentionPop.classList.add('hidden');
      return;
    }
    mentionPop.innerHTML = '';
    for (const eng of candidates) {
      const handle = ENGINE_HANDLE[eng.id] || eng.display_name;
      const opt = document.createElement('button');
      opt.className = 'popover-option';
      opt.type = 'button';
      opt.innerHTML = `
        <span class="status-dot ${eng.status === 'ready' ? 'ok' : ''}"></span>
        <span class="agent-badge ${escapeHtml(eng.id)}">${escapeHtml(ENGINE_MONOGRAM[eng.id] || 'A')}</span>
        <span style="flex:1">@${escapeHtml(handle)}</span>
        <span class="row-meta">${escapeHtml(eng.display_name)}</span>
      `;
      opt.onclick = (e) => {
        e.stopPropagation();
        const start = pos - match[2].length - 1;
        const after = textarea.value.slice(pos);
        textarea.value = `${textarea.value.slice(0, start)}@${handle} ${after}`;
        const nextPos = start + handle.length + 2;
        textarea.setSelectionRange(nextPos, nextPos);
        mentionPop.classList.add('hidden');
        textarea.focus();
      };
      mentionPop.appendChild(opt);
    }
    mentionPop.classList.remove('hidden');
  };

  textarea.addEventListener('input', () => {
    textarea.style.height = 'auto';
    textarea.style.height = `${Math.min(180, textarea.scrollHeight)}px`;
    updateMentionPopover();
  });
  textarea.addEventListener('keydown', (e) => {
    if (!mentionPop.classList.contains('hidden') && (e.key === 'Tab' || e.key === 'Enter')) {
      const first = mentionPop.querySelector('.popover-option');
      if (first) {
        e.preventDefault();
        first.click();
        return;
      }
    }
    if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      sendChatMessage();
    }
  });
  $('btn-send').onclick = () => sendChatMessage();

  // Modals
  $('btn-confirm-cancel').onclick = () => $('confirm-overlay').classList.add('hidden');
  $('btn-confirm-delete').onclick = () => executeConfirmedDelete();
  $('btn-add-project').onclick = () => $('project-overlay').classList.remove('hidden');
  $('btn-project-cancel').onclick = () => $('project-overlay').classList.add('hidden');
  $('btn-project-save').onclick = async () => {
    const name = $('input-project-name').value.trim();
    const root_path = $('input-project-path').value.trim();
    if (!name || !root_path) return;
    try {
      await apiFetch('/v1/projects', { method: 'POST', body: { name, root_path } });
      $('project-overlay').classList.add('hidden');
      $('input-project-name').value = '';
      $('input-project-path').value = '';
      applyWorkspace(await apiFetch('/v1/state'));
      renderAll();
      showToast(`已添加工作区 ${name}`);
    } catch (err) {
      showToast(err.message, true);
    }
  };
  $('btn-add-bot').onclick = () => showToast('请在 macOS 桌面端或使用 rita secret bind 安全绑定 API 凭据');

  const navigation = $('btn-navigation');
  const sidebar = $('workspace-sidebar');
  function showNavigation(open) {
    navigation.setAttribute('aria-expanded', String(open));
    sidebar.classList.toggle('open', open);
  }
  navigation.onclick = () => showNavigation(!sidebar.classList.contains('open'));
  document.addEventListener('click', event => {
    if (!sidebar.classList.contains('open') || navigation.contains(event.target)) return;
    if (!sidebar.contains(event.target) || event.target.closest('.thread-row, #btn-new-chat, .agent-row')) showNavigation(false);
  }, true);
  window.matchMedia('(max-width: 760px)').addEventListener('change', () => showNavigation(false));
  // Browsers reserve Ctrl+N and Ctrl+K on Windows.
  document.querySelector('.nav-kbd').textContent = shortcut('N');
  for (const id of ['btn-unlag-refresh', 'btn-cmd-palette', 'btn-toggle-inspector']) {
    $(id).title = $(id).title.replace(/⌘(.)/, (_, key) => shortcut(key));
  }
  $('cmd-palette-overlay').onclick = (e) => {
    if (e.target === $('cmd-palette-overlay')) $('cmd-palette-overlay').classList.add('hidden');
  };
  $('cmd-palette-input').addEventListener('input', (e) => renderCmdResults(e.target.value));

  window.addEventListener('keydown', (e) => {
    if (e.isComposing || e.getModifierState('AltGraph')) return;
    const mod = e.metaKey || e.ctrlKey;
    if (e.altKey && (macKeys || !e.ctrlKey || !['n', 'k'].includes(e.key.toLowerCase()))) return;
    if (mod && e.key.toLowerCase() === 'k') { e.preventDefault(); openCmdPalette(); }
    else if (mod && e.key === '.') { e.preventDefault(); toggleInspector(); }
    else if (mod && e.key.toLowerCase() === 'n') { e.preventDefault(); createNewThread(); }
    else if (mod && e.key.toLowerCase() === 'r') { e.preventDefault(); loadAllData().then(() => showToast('已原地无感刷新')); }
    else if (mod && (e.key === '=' || e.key === '+')) { e.preventDefault(); adjustZoom(0.1); }
    else if (mod && e.key === '-') { e.preventDefault(); adjustZoom(-0.1); }
    else if (mod && e.key === '0') { e.preventDefault(); state.uiScale = 1; adjustZoom(0); }
    else if (e.key === 'Escape') {
      showNavigation(false);
      $('cmd-palette-overlay').classList.add('hidden');
      $('confirm-overlay').classList.add('hidden');
      $('project-overlay').classList.add('hidden');
    }
  });

  window.addEventListener('wheel', (e) => {
    if (e.ctrlKey) {
      e.preventDefault();
      adjustZoom(e.deltaY < 0 ? 0.05 : -0.05);
    }
  }, { passive: false });
}

function openLanguageModal() {
  let draftLang = currentLang;
  const syncBtns = () => {
    $('btn-lang-zh')?.classList.toggle('active', draftLang === 'zh-CN');
    $('btn-lang-en')?.classList.toggle('active', draftLang === 'en');
  };
  syncBtns();
  $('btn-lang-zh').onclick = () => { draftLang = 'zh-CN'; syncBtns(); };
  $('btn-lang-en').onclick = () => { draftLang = 'en'; syncBtns(); };
  $('btn-lang-confirm').onclick = () => {
    currentLang = draftLang;
    localStorage.setItem('rita.lang', currentLang);
    $('lang-overlay').classList.add('hidden');
    applyLanguageUI();
    renderAll();
  };
  $('lang-overlay').classList.remove('hidden');
}

wireEvents();
applyLanguageUI();
if (!localStorage.getItem('rita.lang')) {
  openLanguageModal();
}
loadAllData();
connectEventsSSE();
