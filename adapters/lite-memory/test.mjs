import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';

const home = fs.mkdtempSync(path.join(os.tmpdir(), 'rita-memory-'));
try {
  fs.copyFileSync(new URL('./run.mjs', import.meta.url), path.join(home,'run.mjs'));
  fs.writeFileSync(path.join(home,'source.txt'), path.resolve(process.argv[2]));
  const rpc = (action, extra = {}) => {
    const params = {action, root:home, project:'p', thread:'a', scope:'room', local:true,
                    title:'测试规范', text:'测试规范使用小写', ...extra};
    const input = JSON.stringify({id:1,method:'memory/room',params});
    return JSON.parse(execFileSync(process.execPath,['run.mjs'], {
      input,cwd:home,env:{HOME:home, DSH_HOME:home}
    })).result;
  };
  assert.equal(rpc('save'),true);
  assert.match(rpc('context'),/使用小写/);
  assert.equal(rpc('context',{thread:'b'}),'');
  assert.equal(rpc('context',{local:false}),'');
  assert.equal(rpc('archive'),true);
  assert.equal(rpc('context'),'');
  assert.equal(rpc('save',{scope:'project'}),true);
  assert.match(rpc('context',{thread:'b'}),/project/);
  assert.equal(rpc('save',{scope:'global'}),null);
  assert.equal(rpc('save',{shared:true,scope:'global'}),true);
  assert.match(rpc('context',{shared:true,local:false}),/global/);
  assert.doesNotMatch(rpc('context'),/global/);
} finally {
  fs.rmSync(home,{recursive:true,force:true});
}
