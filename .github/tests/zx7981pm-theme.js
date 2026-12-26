'use strict';
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const view = fs.readFileSync('target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/fwx_theme/theme.htm', 'utf8');
const script = view.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace(/<%=url\("([^"]+)"\)%>/g, '/$1')
  .replace('<%=json.stringify(luci.dispatcher.context.authtoken or "")%>', '"csrf"');
function element() {
  return {
    dataset:{}, children:[], attributes:{},
    setAttribute(k,v) { this.attributes[k] = String(v); },
    get options() { return this.children; },
    set textContent(t) { this.children = []; this.text = t; },
    get textContent() { return this.text; },
    appendChild(el) { this.children.push(el); },
    style: { setProperty(k,v) { this[k] = v; }, removeProperty(k) { delete this[k]; } }
  };
}
async function test() {
  const el = {};
  for (const [,id] of view.matchAll(/id="(ft-[a-z]+|fwx-theme)"/g)) el[id] = element();
  const get = id => el['ft-' + id];
  const root = element(), styles = [], modes = [];
  for (const [,kind,id,text] of view.matchAll(/data-(mode|style)-id="(\w+)">([^<]+)/g)) {
    const button = element();
    button.dataset[kind+'Id'] = id;
    button.textContent = text;
    (kind === 'mode' ? modes : styles).push(button);
  }
  el['fwx-theme'].querySelectorAll = sel => sel.includes('mode-id') ? modes :
    sel.includes('style-id') ? styles : Object.values(el).concat(modes, styles, get('colors').children);
  const document = {
    getElementById: id => el[id], createElement:element, documentElement:root,
    body:{classList:{contains:() => true}}
  };
  let current = 'fanchmwrt', error = true, posts = [], navigation = [];
  const location = {reload() { navigation.push('reload'); }, replace(path) { navigation.push(path); }};
  const fetch = async (url,opt) => {
    if (opt.method === 'POST') {
      assert.equal(url, '/admin/system/theme_apply');
      posts.push(Object.fromEntries(opt.body));
      return {ok:true, json:() => ({ok:!error, theme:opt.body.get('theme'), error:'保存失败'})};
    }
    assert.equal(url, '/admin/system/theme_list');
    return {ok:!error, json:() => ({ok:true, current, themes:{material:'Material', fanchmwrt:'FanchmWrt', custom:'<name>'},
      style:'classic', mode:'1', hue:'default'})};
  };
  async function visit() {
    get('colors').textContent = '';
    vm.runInNewContext(script, {document, location, URLSearchParams, fetch});
    await new Promise(resolve => setImmediate(resolve));
  }
  await visit();
  assert.match(get('status').textContent, /读取失败/);
  assert.ok(get('save').disabled && !get('reload').disabled);
  error = false;
  await get('reload').onclick();
  assert.equal(get('theme').options.length,3);
  assert.equal(get('colors').children.length,21);
  assert.equal(get('theme').options.find(o=>o.value==='custom').textContent,'<name>');
  assert.ok(get('save').disabled);
  const style = id => styles.find(el=>el.dataset.styleId===id).onclick();
  style('glass');
  modes[0].onclick();
  get('colors').children[1].onclick();
  assert.equal(root.style['--fwx-hue'],'0');
  assert.equal(root.dataset.fwxStyle,'glass');
  assert.equal(root.dataset.darkmode,'false');
  get('cancel').onclick();
  assert.deepEqual(root.dataset,{darkmode:'true'});
  assert.equal(root.style['--fwx-hue'],undefined);
  style('frost');
  get('hue').value='359';
  get('hue').oninput();
  assert.equal(root.style['--fwx-hue'],'359');
  get('theme').value='material';
  get('theme').onchange();
  assert.ok(get('custom').hidden && !get('external').hidden);
  assert.deepEqual(root.dataset,{darkmode:'true'});
  get('theme').value='fanchmwrt';
  get('theme').onchange();
  error = true;
  await Promise.all([get('save').onclick(),get('save').onclick()]);
  assert.deepEqual(posts,[{theme:'fanchmwrt',mode:'1',style:'frost',hue:'359',token:'csrf'}]);
  assert.ok(!navigation.length && !get('save').disabled);
  assert.equal(get('status').textContent,'保存失败');
  error = false;
  await get('save').onclick();
  assert.deepEqual(navigation,['reload']);
  await visit();
  get('theme').value='material';
  get('theme').onchange();
  await get('save').onclick();
  assert.deepEqual(navigation,['reload','/admin/system/themes']);
  current = 'material';
  await visit();
  get('reset').onclick();
  assert.equal(get('theme').value,'fanchmwrt');
  assert.ok(!get('custom').hidden && !get('save').disabled);
  await get('save').onclick();
  assert.deepEqual(posts.at(-1),{theme:'fanchmwrt',mode:'1',style:'classic',hue:'default',token:'csrf'});
  console.log('Theme previews, swatches, reset, retry, submit lock and navigation OK');
}
test().catch(err => { console.error(err); process.exitCode = 1; });
