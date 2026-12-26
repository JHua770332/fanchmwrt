'use strict';
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const themeDir = 'package/fcm/luci-theme-fanchmwrt';
const source = fs.readFileSync(themeDir + '/htdocs/luci-static/resources/menu-fanchmwrt.js', 'utf8');
const footer = fs.readFileSync(themeDir + '/ucode/template/themes/fanchmwrt/footer.ut', 'utf8');

async function testMenuCache() {
  const script = footer.match(/<script>([\s\S]*?)<\/script>/)[1];
  for (const version of ['26.360.01234~abcdef0', '26.360.01235~abcdef1']) {
    for (const fail of [false, true]) {
      const env = { resource_version: 'luci-base' };
      const requests = [];
      const L = { env, async require(name) {
        requests.push([name, env.resource_version]);
        if (fail) throw new Error('offline');
      } };
      vm.runInNewContext(script.replace('{# PKG_VERSION #}', version), { L });
      assert.deepEqual(requests, [['menu-fanchmwrt', 'luci-base-fanchmwrt-' + version]]);
      assert.equal(env.resource_version, 'luci-base');
      // A completed menu request must not overwrite a subsequent module's version.
      env.resource_version = 'other';
      await Promise.resolve();
      assert.equal(env.resource_version, 'other');
    }
  }
}
const jobs = new Set();
const poll = {
  add(fn, period) { assert.equal(period, 5); jobs.add(fn); },
  remove(fn) { assert.ok(jobs.delete(fn)); }
};
let response, calls = 0;
const request = {
  async get(url, options) {
    assert.equal(url, '/cgi-bin/luci/admin/modem/cell_status');
    assert.ok(options.timeout > 0 && options.timeout < 5000);
    calls++;
    if (response instanceof Error) throw response;
    return { ok: response !== null, json: () => response };
  }
};
function E(tag, attrs = {}, children = []) {
  return {
    tag, attrs, children: Array.from(children), textContent: typeof children[0] === 'string' ? children[0] : '',
    setAttribute(k, v) { this.attrs[k] = String(v); },
    style: { setProperty(k, v) { this[k] = v; } },
    addEventListener() {}, remove() {}, querySelector() { return this; }, querySelectorAll() { return []; }
  };
}
const document = {
  body: { dataset: {}, insertBefore(el) { this.nav = el.children[0].children; } },
  addEventListener() {}, querySelector() { return E('a'); }
};
const env = { hostname: 'FanchmWrt' };
const theme = vm.runInNewContext('(function() {' + source + '})()', {
  L: { env, url: (...path) => '/cgi-bin/luci/' + path.join('/') },
  E, poll, request, document, localStorage: { getItem() {} }, _: v => v, baseclass: { extend: v => v }
});

async function test() {
  await testMenuCache();
  for (const [section, parent] of [['modem','fwx_advance'], ['system','system']]) {
    env.dispatchpath = ['admin', section];
    theme.renderCategoryNav();
    const link = JSON.stringify(document.body.nav.at(-1));
    assert.ok(link.includes('/cgi-bin/luci/admin/' + parent + '/themes'));
  }
  theme.renderCategoryNav();
  assert.equal(jobs.size, 0);
  assert.ok(!document.body.nav.some(n => n.attrs?.class === 'top-cellular'));
  document.body.dataset.board = 'zhixin,zx7981pm';
  theme.renderCategoryNav();
  theme.renderCategoryNav();
  assert.equal(jobs.size, 1);
  const [refresh] = jobs;
  const nav = document.body.nav;
  const cells = nav.find(n => n.attrs?.class === 'top-cellular').children;
  assert.equal(nav.at(-1).attrs.class, 'top-navbar-right');
  const text = el => el.children.some(n => n.tag) ? el.children.map(text).join('') : el.textContent;
  const readings = () => cells.map(text);
  const ring = cells.at(-1).children[0];
  const blank = ['----', 'RSRQ--', 'SINR--', '频段 / 带宽--', 'SIM--', '--RSRP dBm'];
  assert.deepEqual(readings(), blank);
  const sample = { ok: true, rat: 'NR5G-SA', band: '78', bw: '100', arfcn: 633984, pci: 0,
    operator: '46001', slot: '卡槽 1', rsrp: '-82', rsrq: '-10', sinr: 16 };
  response = sample;
  document.hidden = true;
  await refresh();
  assert.equal(calls, 0);
  document.hidden = false;
  for (const failed of [null, { ok: false, rat: 'LTE' }, new Error('timeout')]) {
    response = sample;
    await refresh();
    assert.deepEqual(readings(), ['中国联通5G SA', 'RSRQ优秀-10 dB', 'SINR良好16 dB',
      '频段 / 带宽n78 100 MHz', 'SIM正常卡槽 1', '-82良好RSRP dBm']);
    assert.equal(ring.style['--signal'], '80%');
    assert.equal(cells[0].attrs['data-unicom'], 'true');
    response = failed;
    await refresh();
    assert.deepEqual(readings(), blank);
    assert.equal(ring.style['--signal'], '0%');
    assert.equal(cells[0].attrs['data-unicom'], 'false');
  }
  response = { ok: true, rat: 'LTE', operator: '46000', band: '3', bw: '1.4',
    slot: '卡槽 2', rsrp: '-', rsrq: null, sinr: '0' };
  await refresh();
  assert.deepEqual(readings(), ['中国移动LTE', 'RSRQ--', 'SINR一般0 dB', '频段 / 带宽B3 1.4 MHz',
    'SIM正常卡槽 2', '--RSRP dBm']);
  response = { ok: true, rat: 'NR5G-NSA', operator: 'China Telecom', band: '41', bw: '',
    pci: '10', rsrp: -115, rsrq: '-14.5', sinr: -3 };
  await refresh();
  assert.deepEqual(readings(), ['中国电信5G NSA', 'RSRQ一般-14.5 dB', 'SINR较差-3 dB',
    '频段 / 带宽n41 / --', 'SIM正常--', '-115较差RSRP dBm']);
  assert.equal(ring.style['--signal'], '25%');
  for (const state of ['切换中', '无卡', '锁定']) {
    response = { ...sample, ok: false, state, slot: undefined };
    await refresh();
    assert.deepEqual(readings(), blank.map((value, i) => i === 4 ? 'SIM' + state + '--' : value));
    assert.equal(ring.style['--signal'], '0%');
  }
  console.log('Cellular navbar, carrier, grades, slot state and polling OK');
}
test().catch(err => { console.error(err); process.exitCode = 1; });

require('./zx7981pm-simslot.js');
require('./zx7981pm-theme.js');
require('./zx7981pm-fan.js');
require('./zx7981pm-network.js');
