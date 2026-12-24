'use strict';
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const source = fs.readFileSync('package/fcm/luci-theme-fanchmwrt/htdocs/luci-static/resources/menu-fanchmwrt.js', 'utf8');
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
    addEventListener() {}, remove() {}, querySelector() { return this; }, querySelectorAll() { return []; }
  };
}
const document = {
  body: { dataset: {}, insertBefore(el) { this.nav = el.children[0].children; } },
  addEventListener() {}, querySelector() { return E('a'); }
};
const theme = vm.runInNewContext('(function() {' + source + '})()', {
  L: { env: { hostname: 'FanchmWrt' }, url: (...path) => '/cgi-bin/luci/' + path.join('/') },
  E, poll, request, document, localStorage: { getItem() {} }, _: v => v, baseclass: { extend: v => v }
});

async function test() {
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
  assert.deepEqual(cells.map(el => el.children[0].textContent),
    ['网络制式', '频段 / 带宽', '小区 (ARFCN / PCI)', '信号 RSRP', 'RSRQ', 'SINR']);
  const readings = () => cells.map(el => el.children[1].textContent);
  const blank = Array(6).fill('--');
  assert.deepEqual(readings(), blank);
  const sample = { ok: true, rat: 'NR5G-SA', band: '78', bw: '100', arfcn: 633984, pci: 0,
    rsrp: '-89', rsrq: '-10.5', sinr: 0 };
  response = sample;
  document.hidden = true;
  await refresh();
  assert.equal(calls, 0);
  document.hidden = false;
  for (const failed of [null, { ok: false, rat: 'LTE' }, new Error('timeout')]) {
    response = sample;
    await refresh();
    assert.deepEqual(readings(), ['5G SA', 'n78 / 100 MHz', '633984 / 0', '-89 dBm', '-10.5 dB', '0 dB']);
    response = failed;
    await refresh();
    assert.deepEqual(readings(), blank);
  }
  response = { ok: true, rat: 'LTE', band: '3', bw: '1.4', arfcn: '0', rsrp: '-', rsrq: null, sinr: '0' };
  await refresh();
  assert.deepEqual(readings(), ['LTE', 'B3 / 1.4 MHz', '0 / --', '--', '--', '0 dB']);
  response = { ok: true, rat: 'NR5G-NSA', band: '41', bw: '', pci: '10' };
  await refresh();
  assert.deepEqual(readings(), ['5G NSA', 'n41 / --', '-- / 10', '--', '--', '--']);
  console.log('Cellular navbar, polling, missing and zero readings OK');
}
test().catch(err => { console.error(err); process.exitCode = 1; });
