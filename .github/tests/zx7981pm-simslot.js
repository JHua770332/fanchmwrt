'use strict';
// Exercise the real page script, including POST/GET ordering and double clicks.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const view = fs.readFileSync('target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/zx7981pm_modem/simslot.htm', 'utf8');
const script = view.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace(/<%=url\("admin\/modem\/simslot_(\w+)"\)%>/g, '$1')
  .replace(/<%=json\.stringify.*?%>/, '"token"');

function run(phase, saved, expected, id = '123-45', target = '1') {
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
      removeClass() { return this; }, addClass() { return this; }, append() { return this; }
    });
    return elements.get(key);
  }
  $.ajax = options => {
    const xhr = {
      ...options, done(f) { this.ok = f; return this; }, fail(f) { this.err = f; return this; },
      always(f) { this.end = f; return this; }, abort() { this.aborted = true; this.err(this, 'abort'); this.end(); },
      reply(data) { this.ok(data); this.end(); }
    };
    if (options.url !== 'logs') pending.push(xhr);
    return xhr;
  };
  vm.runInNewContext(script, {
    $, window: {}, clearTimeout() { timer = null; }, setTimeout(f) { timer = f; return 1; },
    showCommonModal(text, ms, type) { dialogs.push({text, type}); },
    showConfirmModal(text, callback) { confirm = callback; }
  });
  const status = (busy, simsel, stage, code = '12') => ({
    ok: true, stat: { busy, code, slotval: simsel, run: 1 }, cfg: { simsel },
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
  timer();
  pending.shift().reply({ok: false});
  timer();
  pending.shift().reply(status(1, '0', 'connecting'));
  assert.match($('#slot-tip').label, /正在重拨/);
  assert(save.props.disabled && $('#slot-card-0').props.disabled && $('#cfg-save').props.disabled);
  assert.equal(dialogs.length, 0);
  timer();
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
console.log('SIM slot page, confirmation, polling, rollback and stale results OK');
