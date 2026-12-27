// Exercise the actual LuCI page without contacting a modem or a public endpoint.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const page = fs.readFileSync(process.argv[2] || 'target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/zx7981pm_modem/webui.htm', 'utf8');
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1];
const elements = {}, events = {}, requests = [];
function element() {
  const children = {};
  return { style:{setProperty(){}}, setAttribute(key, val) {this[key] = val;},
    querySelector(key) {return children[key] ||= {};} };
}
for (const [, id] of page.matchAll(/id="cw-([^"]+)"/g)) {
  assert(!elements[id]);
  elements[id] = element();
}
const addr = 'http://192.168.101.1/index.html';
assert(page.includes('href="' + addr + '" target="_blank" rel="noopener noreferrer"'));
assert(!/simslot_status|<iframe|innerHTML|localStorage|sessionStorage/.test(page));
elements.open.href = addr;
let copied, timer;
const document = { hidden:false, getElementById(id) {return elements[id.slice(3)];},
  addEventListener(name, cb) {events[name] = cb;} };
const $ = { ajax(options) {
  assert(options.url.includes('webui_status') || options.url.includes('temp_all'));
  const req = { done(fn) {this.ok=fn; return this;}, fail(fn) {this.err=fn; return this;},
    always(fn) {this.end=fn; return this;}, abort() {this.err(null,'abort'); this.end();} };
  requests.push(req);
  return req;
}};
vm.runInNewContext(script, {document, window:document, $, navigator:{clipboard:{writeText(s){copied=s;return Promise.resolve();}}},
  setTimeout(fn){timer=fn;return 1;}, clearTimeout(){timer=null;} });
function reply(data) {
  const req = requests.shift();
  if (data) req.ok(data); else req.err(null, 'timeout');
  req.end();
}
const radio = {operator:'46001', rat:'NR5G-SA', band:78, bw:100, pci:0, rsrp:'-84', rsrq:'-10', sinr:0};
const net = {device:'usb0', up:true, time:100, rx:0, tx:0, index:1};
const state = {ok:true, slot:2, model:'rm500u-cn', state:'SIM 正常', radio, net};
const text = id => elements[id].textContent;
elements.refresh.onclick();
assert.equal(requests.length, 1);
reply(state);
reply({ok:true, now:410, ts:409, module:45});
assert.equal(text('temp'),'45 °C');
assert.equal(text('model'),'RM500U-CN');
assert.equal(text('operator'),'中国联通');
assert.equal(text('slot'),'卡槽 2');
assert.equal(text('band'),'n78');
assert.equal(String(text('pci')),'0');
assert.equal(String(elements.sinr.querySelector('b').textContent),'0');
assert.equal(text('down'),'--');
function sample(delta) {
  timer();
  Object.assign(net, {time:net.time+3}, delta);
  reply(state);
}
sample({rx:3072});
assert.equal(text('down'),'1.00 KiB/s');
assert.equal(text('up'),'0 B/s');
sample({device:'wwan1', rx:4000});
assert.equal(text('down'),'--');
sample({rx:5000});
assert(elements.rx.points);
sample({rx:1});
assert.equal(elements.rx.points,'');
sample({rx:100, index:4});
assert.equal(text('down'),'--');
sample({rx:400});
state.slot=1;
sample({rx:600});
reply({ok:true, now:410, ts:209, module:65});
assert.equal(text('temp'),'--');
assert.equal(text('down'),'--');
timer();
reply({ok:true,state:'切卡中'});
assert.equal(text('state'),'切卡中');
for (const id of ['band','operator','slot','device','down','totalrx']) assert.equal(text(id),'--');
timer();
reply(null);
assert.match(text('state'),/读取失败/);
document.hidden=true;
events.visibilitychange();
assert.equal(timer,null);
document.hidden=false;
events.visibilitychange();
assert.equal(requests.length,1);
events.pagehide();
assert.equal(timer,null);
elements.copy.onclick();
assert.equal(copied,addr);
console.log('Cellular WEB controls, traffic sampling, device changes, stale data and polling OK');
