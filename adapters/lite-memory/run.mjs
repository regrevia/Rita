import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { createHash } from 'node:crypto';

const request = JSON.parse(fs.readFileSync(0, 'utf8'));
async function run() {
  const {project, thread, root, action, scope, title, text} = request.params;
  if (request.method !== 'memory/room' || !project || !thread || !path.isAbsolute(root)) throw Error();
  const source = fs.readFileSync(new URL('./source.txt', import.meta.url), 'utf8').trim();
  if (!path.isAbsolute(source)) throw Error();
  const db = await import(pathToFileURL(path.join(source, 'store.js')));
  const key = 'rita-' + createHash('sha256').update(JSON.stringify([project, thread])).digest('hex');
  const room = {key, dir:path.join(db.memoryRoot(), key), cwd:'', confirmed:true, rootSource:'rita'};
  const layers = {};
  if (request.params.local === true) Object.assign(layers, {room, project:db.scopeOf(root)});
  if (request.params.shared === true) layers.global = db.globalScope();
  const enabled = layer => {
    const status = db.controlStatus(layer);
    return status.enabled && status.mode !== 'off' && (action !== 'context' || status.mode !== 'tool_only');
  };
  if (db.detectSecret(text) || db.detectSecret(title)) return null;
  if (action === 'context') {
    const view = await import(pathToFileURL(path.join(source, 'view.js')));
    const cards = [];
    const explicit = /记忆|回忆|memory/i.test(text);
    for (const [scope, layer] of Object.entries(layers)) {
      if (!enabled(layer)) continue;
      const entries = db.loadIndex(layer, {readOnly:true}).entries.filter(e => !db.isExperimentalRecord(e) && !e.learning && e.kind !== 'credential_hint');
      const matches = view.recallRank(entries, text, {limit:1, context:{projectRoot:root}});
      for (const {record} of matches) cards.push({scope,title:record.title,summary:explicit && record.body && Buffer.byteLength(record.body) <= 3600 && !db.detectSecret(record.body) ? record.body : record.summary});
    }
    let result = '';
    for (const card of cards.slice(0,3)) {
      const line = JSON.stringify([card.scope, card.title, card.summary]) + '\n';
      if (!db.detectSecret(line) && Buffer.byteLength(result + line) <= (explicit ? 12288 : 1200)) result += line;
    }
    return result;
  }
  if (!Object.hasOwn(layers, scope) || !title.trim()) return null;
  const layer = layers[scope];
  if (action === 'save' && enabled(layer) && text.trim()) {
    const saved = db.upsert(layer, {title, summary:text, body:text, origin:'user_explicit'});
    return Boolean(saved.record && !saved.needsResolution);
  }
  if (action === 'archive') {
    const entry = db.loadIndex(layer).entries.find(e => e.title === title);
    return !!entry && db.forget(layer, entry.id, {mode:'archive', layers:[layer]}).mode === 'archive';
  }
  return null;
}
const result = await run().catch(() => null);
console.log(JSON.stringify({jsonrpc:'2.0', id:request.id, result}));
