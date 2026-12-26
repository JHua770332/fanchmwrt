'use strict';
// Check the actual form handlers while status requests arrive out of order.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const view = fs.readFileSync('target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/fwx_fan/fan.htm','utf8');
const script = view.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace(/<%=url\("admin\/fwx_advance\/fan_(\w+)"\)%>/g,'$1')
  .replace(/<%=json\.stringify.*?%>/,'"csrf"');

async function test() {
  const element = () => ({dataset:{},style:{},setAttribute(k,v){this[k]=v;}});
  const nodes = {}, events = {}, waiting = [], timers = new Set();
  for (const [,id] of view.matchAll(/id="(fan-[a-z]+)"/g)) nodes[id] = element();
  const get = id => nodes['fan-'+id];
  const modes = Array.from(view.matchAll(/data-mode="(\w+)"/g), m=>({...element(),dataset:{mode:m[1]}}));
  const state = {temp:46000,enabled:1,fan:0,mode:'auto',on_temp:55000,off_temp:45000,interval:5,daemon_running:1};
  vm.runInNewContext(script, {
    AbortController, URLSearchParams,
    document:{getElementById:id=>nodes[id],querySelectorAll:()=>modes},
    window:{addEventListener(k,v){events[k]=v;}},
    setTimeout(fn,ms){ const t={fn,ms};timers.add(t);return t; },
    clearTimeout(t){timers.delete(t);},
    fetch:(url,opt)=>new Promise(resolve=>waiting.push({url,opt,resolve}))
  });
  const poll = () => {
    const ts = Array.from(timers).filter(t=>t.ms===3000);
    assert.equal(ts.length,1);
    ts[0].fn();
  };
  const respond = async (req, data, fail) => {
    req.resolve({ok:true,json:()=>fail?{code:1,message:'保存失败'}:{code:2000,data}});
    await new Promise(resolve=>setImmediate(resolve));
  };
  assert.ok(get('enabled').disabled);
  await respond(waiting.shift(),state);
  assert.ok(get('enabled').checked && !get('enabled').disabled);
  poll();
  get('enabled').checked=false;
  get('enabled').onchange();
  get('refresh').onclick();
  assert.equal(waiting.length,1);
  await respond(waiting.shift(),{...state,temp:67000,fan:1});
  assert.match(get('temp').textContent,/67.0/);
  assert.ok(!get('enabled').checked && modes[1].disabled && !get('save').disabled);
  get('undo').onclick();
  assert.ok(get('enabled').checked);
  get('off').value='';
  get('off').oninput();
  assert.ok(get('save').disabled);
  get('off').value='60';
  get('off').oninput();
  assert.match(get('summary').textContent,/至少/);
  get('on').value='68';
  get('on').oninput();
  get('interval').value='8';
  get('interval').oninput();
  modes[1].onclick();
  for (let i=0;i<3;i++) {
    poll();
    await respond(waiting.shift(),state);
    assert.equal(modes[1]['aria-pressed'],'true');
    assert.equal(get('on').value,'68');
    assert.equal(get('off').value,'60');
    assert.equal(get('interval').value,'8');
  }
  poll();
  const old=waiting.shift();
  get('save').onclick();
  get('save').onclick();
  assert.ok(old.opt.signal.aborted && get('enabled').disabled && get('save').disabled);
  assert.equal(waiting.length,1);
  const post=waiting.shift();
  assert.equal(post.url,'config');
  assert.equal(post.opt.method,'POST');
  assert.deepEqual(Object.fromEntries(post.opt.body),
    {enabled:'1',mode:'on',on_temp:'68',off_temp:'60',interval:'8',token:'csrf'});
  await respond(post,null,true);
  assert.equal(get('tip').dataset.tone,'error');
  poll();
  await respond(waiting.shift(),state);
  assert.equal(modes[1]['aria-pressed'],'true');
  assert.ok(!get('save').disabled);
  get('save').onclick();
  await respond(waiting.shift(),state);
  assert.match(get('tip').textContent,/不一致/);
  get('save').onclick();
  const saved={...state,mode:'on',fan:1,on_temp:68000,off_temp:60000,interval:8};
  await respond(waiting.shift(),saved);
  await respond(old,state);
  assert.equal(get('tip').dataset.tone,'ok');
  assert.equal(get('current').textContent,'常开');
  assert.ok(get('save').disabled && get('undo').disabled);
  get('default').onclick();
  assert.equal(get('on').value,'55');
  assert.equal(modes[0]['aria-pressed'],'true');
  events.pagehide();
  assert.equal(timers.size,0);
  events.pageshow();
  await respond(waiting.shift(),{...saved,temp:null,fan:null});
  assert.equal(get('state').textContent,'未知');
  assert.equal(get('temp').textContent,'--');
  assert.equal(get('on').value,'55');
  get('undo').onclick();
  assert.equal(get('on').value,'68');
  console.log('Fan switch, live readings, edits, save failures, stale responses and navigation OK');
}
test().catch(err => { console.error(err); process.exitCode=1; });

const dash = fs.readFileSync('feeds_patches/fanchmwrt/luci-app-fwx-dashboard/luasrc/view/fwx_dashboard/dashboard.htm','utf8');
const renderTip = dash.slice(dash.indexOf('function jhwrtTempTipHtml('),dash.indexOf('function renderJhwrtTemp('));
for (const [enabled,daemon,fan,expected] of [
  [1,1,1,/智能温控 · 已开启/], [0,1,0,/已暂停控制 · 已停止/], [1,0,-1,/服务未运行 · 输出未知/]
]) {
  const html = vm.runInNewContext(renderTip + '\njhwrtTempTipHtml({cpu:48,wifi:50,module:49})', {
    jhwrtTempAll:{fan:{mode:'auto',enabled,daemon,fan}}, _JttFanAuto:'智能温控',
    jhwrtTempBest:()=>({best:50}),jhwrtTempRow:()=>'',jhwrtEsc:String
  });
  assert.match(html,expected);
}
