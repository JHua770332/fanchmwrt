'use strict';
// Exercise the real page script, including POST/GET ordering and double clicks.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const view = fs.readFileSync('target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/zx7981pm_modem/simslot.htm', 'utf8');
const script = view.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace(/<%=url\("admin\/modem\/simslot_(\w+)"\)%>/g, '$1')
  .replace(/<%=json\.stringify.*?%>/, '"token"');

function setup() {
  let timer, confirm;
  const dialogs = [], elements = new Map(), pending = [];
  function $(key) {
    if (key && key.events) return key;
    if (!elements.has(key)) elements.set(key, {
      events: {}, classes: {}, props: {}, attrs: {id: String(key).slice(1)},
      on(name, ...args) { this.events[name] = args.pop(); return this; },
      attr(name, v) { if (v == null) return this.attrs[name]; this.attrs[name] = v; return this; },
      prop(name, v) { if (v == null) return this.props[name]; this.props[name] = v; return this; },
      val(v) { if (v == null) return this.value; this.value = v; return this; },
      text(v) { this.label = v; return this; },
      toggleClass(name, on) { this.classes[name] = on; return this; },
      filter() { return this; }, toggle() { return this; }, each() { return this; },
      removeClass(names) { for (const n of names.split(' ')) this.classes[n] = false; return this; },
      addClass(name) { this.classes[name] = true; return this; }, append() { return this; }
    });
    return elements.get(key);
  }
  $.ajax = options => {
    const xhr = {
      ...options, done(f) { this.ok = f; return this; }, fail(f) { this.err = f; return this; },
      always(f) { this.end = f; return this; }, abort() { this.aborted = true; this.err(this, 'abort'); this.end(); },
      reply(data) { this.ok(data); if (this.end) this.end(); }
    };
    if (options.url !== 'logs') pending.push(xhr);
    return xhr;
  };
  vm.runInNewContext(script, {
    $, window: {}, clearTimeout() { timer = null; }, setTimeout(f) { timer = f; return 1; },
    showCommonModal(text, ms, type) { dialogs.push({text, type}); },
    showConfirmModal(text, callback) { confirm = callback; }
  });
  return { $, dialogs, pending, timer: () => timer(), confirm: () => confirm() };
}

function run(phase, saved, expected, id = '123-45', target = '1') {
  const { $, dialogs, pending, timer, confirm } = setup();
  const status = (busy, simsel, stage, code = '12') => ({
    ok: true, stat: { busy, code, slotval: simsel, run: 1, iccid: 'mock-' + simsel }, cfg: { simsel },
    switch: stage && { id, target, from: '0', phase: stage, reason: '未检测到 SIM 卡' }
  });
  pending.shift().reply(status(0, '0'));
  timer();
  const old = pending.shift();
  $('.slot-card').events.click.call($('#slot-card-1'));
  const save = $('#slot-save');
  assert.equal(save.props.disabled, false);
  save.events.click();
  confirm();
  confirm();
  assert(old.aborted && save.props.disabled);
  assert.equal(pending.length, 1);
  const post = pending.shift();
  assert.equal(post.url, 'set');
  assert.equal(post.data.from, '0');
  assert.equal(post.data.slot, '1');
  post.reply({ok: true, id: '123-45', target: '1'});
  assert.equal(dialogs.length, 0);
  assert.equal($('#sim-slot').label, '切换中');
  assert.equal($('#sim-run').classes['sim-ok'], false);
  timer();
  pending.shift().reply({ok: false});
  timer();
  pending.shift().reply(status(1, '0', 'connecting'));
  assert.match($('#slot-tip').label, /正在重拨/);
  assert(save.props.disabled && $('#slot-card-0').props.disabled && $('#cfg-save').props.disabled);
  assert.equal(dialogs.length, 0);
  assert.equal($('#sim-slot').label, '切换中');
  assert.equal($('#sim-run').classes['sim-ok'], false);
  timer();
  if (phase === 'done' && id === '123-45' && target === '1') {
    pending.shift().reply(status(0, saved, phase, ''));
    assert.equal(dialogs.length, 0);
    assert.equal($('#slot-result').classes.verified, false);
    timer();
  }
  pending.shift().reply(status(0, saved, phase));
  assert.equal(dialogs.length, 1);
  assert.match(dialogs[0].text, expected);
  const verified = phase === 'done' && id === '123-45' && target === '1' && saved === '1';
  assert.equal(dialogs[0].type, verified ? 'success' : 'error');
  assert.equal($('#slot-result').classes.verified, verified);
  assert.equal($('#slot-card-0').props.disabled, false);
  timer();
  pending.shift().reply(status(0, saved, phase, '101'));
  assert.equal($('#sim-slot').label, '待核对');
  assert.equal($('#slot-card-' + saved).classes.active, false);
  assert.equal($('#slot-result').classes.verified, false);
  assert.equal(dialogs.length, 1);
}
run('done', '1', /联网检测通过/);
run('offline', '1', /已保留新卡/);
run('restored', '0', /已恢复卡槽 1/);
run('restored_offline', '0', /仍未检测到网络/);
run('failed', '0', /未检测到 SIM 卡/);
run('done', '1', /无法确认/, 'outdated');
run('done', '0', /无法确认/);
run('done', '0', /无法确认/, '123-45', '0');
run(null, '1', /无法确认/);
function overview() {
  const { $, pending, timer } = setup();
  const sample = {ok: true, cfg: {simsel: '0', simauto: '0', simcfg: {'0': {ftband: '41'}}},
    stat: {busy: 0, slotval: '0', code: '12', run: 1, operator: '46001', rat: 'NR5G-SA', band: 78, bw: 100,
      rsrp: -87, rsrq: '-9.5', sinr: '0', pci: 0, arfcn: 634100, pin_code: '12', qslot: '0',
      imei: 'test-imei-0712', iccid: 'test-card-7310', imsi: 'test-user-5261'},
    modem: {name: 'FM150-AE', network: 'wwan1'}};
  const poll = (stat = {}, cfg = {}) => {
    timer();
    pending.shift().reply({...sample, stat: {...sample.stat, ...stat}, cfg: {...sample.cfg, ...cfg}});
  };
  pending.shift().reply(sample);
  assert.equal($('#sim-op').label, '中国联通');
  assert.equal($('#sim-run').label, '接口已连接');
  assert.equal($('#sim-rat').label, '5G SA');
  assert.equal($('#sim-band').label, 'n78 / 100 MHz');
  assert.equal($('#sim-cell').label, 'ARFCN 634100 / PCI 0');
  assert.match($('#mod-port').label, /^wwan1 /);
  assert.match($('#sim-route').label, /GTDUALSIM=0/);
  assert.equal($('#sim-pin').label, 'READY');
  assert.equal($('#meter-rsrp').attrs['data-level'], '2');
  assert.equal($('#grade-rsrq').label, '优秀');
  assert.equal($('#sim-sinr').label, '0 dB');
  assert.equal($('#grade-sinr').label, '一般');
  assert.doesNotMatch($('#slot-sub-1').label, /联通|无卡|正常/);
  for (const key of ['imei', 'iccid', 'imsi']) {
    const masked = $('#sim-' + key).label;
    assert(masked.endsWith(sample.stat[key].slice(-4)));
    assert(!masked.includes('test'));
  }
  $('#id-toggle').events.click();
  assert.equal($('#sim-iccid').label, sample.stat.iccid);
  $('#device-panel').events.toggle.call({open: false});
  assert(!$('#sim-iccid').label.includes('test'));
  $('#id-toggle').events.click();
  poll({run: 0, rsrq: 'NaN', rsrp: '', sinr: -1, rat: 'LTE', band: 3, bw: '1.4'});
  assert.equal($('#sim-run').label, '接口未连接');
  assert.equal($('#sim-band').label, 'B3 / 1.4 MHz');
  assert.equal($('#meter-rsrp').attrs['data-level'], '-1');
  assert.equal($('#grade-rsrq').label, '');
  assert.equal($('#grade-sinr').label, '较差');
  poll({slotval: '1'}, {simsel: '1'});
  assert(!$('#sim-iccid').label.includes('test'));
  poll({slotval: '1', qslot: '1'});
  assert.equal($('#sim-slot').label, '卡槽 2');
  assert.equal($('#cfg-save').props.disabled, false);
  assert.equal($('#slot-card-1').classes.active, true);
  poll({slotval: '1', code: '104', text: 'SIM 就绪，卡号待核验', iccid: '', run: 1});
  assert.equal($('#sim-slot').label, '卡槽 2');
  assert.equal($('#sim-op').label, '中国联通');
  assert.equal($('#sim-run').label, '接口已连接');
  assert.equal($('#sim-rsrp').label, '-87 dBm');
  assert.equal($('#slot-card-1').classes.fault, false);
  assert.equal($('#slot-card-0').props.disabled, true);
  assert.equal($('#slot-save').props.disabled, true);
  assert.match($('#slot-tip').label, /暂停切卡/);
  assert.equal($('#sim-iccid').label, '--');
  poll({slotval: '', code: '102'});
  assert.equal($('#slot-card-0').props.disabled, true);
  assert.equal($('#cfg-save').props.disabled, true);
  for (const state of [{busy: 1}, {code: '101'}, {code: '102'}, {code: '103'}, {code: '0'}]) {
    poll(state);
    assert.equal($('#sim-rsrp').label, '--');
    assert.equal($('#sim-run').label, '接口待确认');
    assert.equal($('#sim-band').label, '--');
  }
  poll();
  $('.slot-card').events.click.call($('#slot-card-1'));
  $('#auto-en').prop('checked', true);
  $('#auto-en, #auto-down, #auto-s0, #auto-s1, #auto-sig0, #auto-sig1').events.change();
  $('#cfg-ftband').val('78').events.input();
  poll();
  assert.equal($('#slot-card-1').attrs['aria-pressed'], 'true');
  assert.equal($('#auto-en').prop('checked'), true);
  assert.equal($('#cfg-ftband').val(), '78');
  assert.match($('#cfg-summary').label, /未保存/);
  $('#sim-refresh').events.click();
  $('#sim-refresh').events.click();
  assert.equal(pending.length, 1);
  assert.equal(pending[0].data.live, '1');
  assert.equal($('#sim-refresh').props.disabled, true);
  pending.shift().reply({ok: false});
  assert.equal($('#sim-run').label, '状态已过期');
  $('#slot-save').events.click();
  assert.equal(pending.length, 0);
  poll();
  assert.equal($('#slot-save').props.disabled, false);
  timer();
  const old = pending.shift();
  $('#auto-save').events.click();
  assert(old.aborted);
  const save = pending.shift();
  assert.equal(save.url, 'auto');
  assert.equal(save.data.simauto, '1');
  save.reply({ok: true});
  poll({}, {simauto: '1'});
  assert.equal($('#auto-summary').label, '已开启');
  assert.equal($('#cfg-ftband').val(), '78');
}
overview();
{
  const { $, pending, confirm } = setup();
  pending.shift().reply({ok: true, cfg: {simsel: '0'}, stat: {busy: 0, slotval: '1', code: '12', iccid: 'mock'}});
  $('.slot-card').events.click.call($('#slot-card-0'));
  $('#slot-save').events.click();
  confirm();
  const post = pending.shift();
  assert.equal(post.data.from, '1');
  assert.equal(post.data.slot, '0');
}
console.log('SIM slot page, confirmation, polling, rollback, signal grades, privacy and edits OK');
