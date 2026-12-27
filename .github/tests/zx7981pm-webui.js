// Exercise the actual LuCI page without contacting a modem or a public endpoint.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const page = fs.readFileSync(process.argv[2] || 'target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/zx7981pm_modem/webui.htm', 'utf8');
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1];
const elements = {}, events = {}, requests = [];
function element() {
  const children = {};
  return { children:[], value:'', click() {this.onclick();}, focus(){}, scrollIntoView(){},
    appendChild(child){this.children.push(child);}, classList:{toggle(){}},
    set textContent(v){this.children=[];this.text=v;}, get textContent(){return this.text ?? '';},
    style:{setProperty(){}}, setAttribute(key, val) {this[key] = val;},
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
const tabs = Array.from(page.match(/<nav id="cw-tabs"[\s\S]*?<\/nav>/)[0].matchAll(/href="(#[^"]+)">([^<]+)</g),
  ([,hash,label])=>Object.assign(element(),{hash,textContent:label}));
assert.equal(tabs.length,9);
elements.tabs.querySelectorAll = ()=>tabs;
const document = { hidden:false, location:{hash:''},createElement:element,createTextNode:s=>({textContent:s}),
  getElementById(id) {return id === 'cell-web' ? {getAttribute:()=> 'test-token',getBoundingClientRect:()=>({top:0})} : elements[id.slice(3)];},
  addEventListener(name, cb) {events[name] = cb;} };
const $ = { ajax(options) {
  if (options.url.includes('webui_query')) {
    assert.equal(options.type,'POST');
    assert.equal(options.data.token,'test-token');
  } else assert(options.url.includes('webui_status') || options.url.includes('temp_all'));
  const req = { options, done(fn) {this.ok=fn; return this;}, fail(fn) {this.err=fn; return this;},
    always(fn) {this.end=fn; return this;}, abort() {requests.splice(requests.indexOf(this),1); this.err(null,'abort'); this.end();} };
  requests.push(req);
  return req;
}};
vm.runInNewContext(script, {document, window:document, $, navigator:{clipboard:{writeText(s){copied=s;return Promise.resolve();}}},
  setTimeout(fn){timer=fn;return 1;}, clearTimeout(){timer=null;} });
function reply(data) {
  const req = requests.shift();
  if (data) req.ok(data); else req.err(null, 'timeout');
  req.end(data, data ? 'success' : 'error');
}
const radio = {operator:'46001', rat:'NR5G-SA', band:78, bw:100, pci:0, rsrp:'-84', rsrq:'-10', sinr:0};
const net = {device:'usb0', up:true, time:100, rx:0, tx:0, index:1};
const state = {ok:true, slot:2, port:'/dev/ttyUSB2', model:'rm500u-cn', state:'SIM 正常', radio, net};
const text = id => elements[id].textContent;
elements.refresh.onclick();
assert.equal(requests.length, 1);
reply(state);
reply({ok:true, now:410, ts:409, module:45});
assert.equal(requests[0].options.data.query,'profile');
assert.equal(requests[0].options.data.nr,'1');
reply({ok:true,profile:{firmware:'TEST-123',clock:'26/12/27,12:01:02+32',reg5:1,carriers:[{role:'PCC',arfcn:655000},{role:'SCC',arfcn:640000}]}});
assert.equal(text('ca'),'2 个载波');
assert.equal(text('reg'),'本地已注册');
assert.equal(text('fw'),'TEST-123');
assert.equal(text('clock'),'2026-12-27 12:01:02 UTC+8');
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
assert.equal(text('peakrx'),'1.00 KiB/s');
assert.equal(text('sessionrx'),'3.00 KiB');
sample({device:'wwan1', rx:4000});
assert.equal(text('down'),'--');
assert.equal(text('sessionrx'),'0 B');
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
assert.equal(text('fw'),'--');
reply({ok:true,profile:{reg5:3}});
assert.equal(text('reg'),'注册被拒绝');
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
function navigate(path) {
  document.location.hash='#/'+path;
  events.hashchange();
  assert.equal(tabs.find(t=>t['aria-current']==='page').hash,document.location.hash);
}
navigate('network/info');
assert(!elements.controls.hidden && !elements.network.hidden);
elements.interval.value='0';
elements.interval.onchange();
assert.equal(timer,null);
elements.reset.onclick();
reply(state);
reply({ok:true,now:300,ts:300,module:38});
reply({ok:true,profile:{}});
assert.equal(timer,null);
navigate('network/setting');
assert.equal(timer,null);
assert(elements.frame.children[0].src.includes('qmodem/modem_debug'));
navigate('network/dial');
assert(elements.frame.children[0].src.includes('qmodem/dial_overview'));
navigate('sms/center');
assert(!elements.inbox.hidden && !elements.frame.children.length);
assert.equal(requests[0].options.data.query,'inbox');
reply({ok:true,messages:[
  {sender:'10010',timestamp:41,reference:1,part:2,total:2,content:'测试'},
  {sender:'10010',timestamp:40,reference:1,part:1,total:2,content:'分段'},
  {sender:'10086',timestamp:39,content:'套餐'}]});
assert.equal(elements.messages.children.length,2);
assert.equal(elements.messages.children[0].children[2].textContent,'分段测试');
elements.search.value='套餐';
elements.search.oninput();
assert.equal(elements.messages.children.length,1);
elements.compose.click();
assert(elements.frame.children[0].src.includes('modem_sms'));
navigate('sms/settings');
assert.equal(elements.messages.children.length,0);
elements.storage.click();
reply({ok:true,text:'+CPMS: "ME",1,100,"SM",2,80,"SM",2,80'});
assert.match(text('smsinfo'),/读取 ME · 1 \/ 100/);
elements.forward.click();
assert(elements.frame.children[0].src.includes('sms_forward'));
navigate('system/info');
assert(elements.frame.children[0].src.includes('simslot'));
navigate('system/upgrade');
assert.equal(requests.length,1);
reply(state);
assert.equal(requests[0].options.data.query,'version');
reply({ok:true,text:'TEST-01'});
assert.equal(text('upfw'),'TEST-01');
navigate('at');
elements.command.value='AT+CSQ';
elements.favorite.click();
assert.equal(elements.favorites.children.length,1);
elements.send.click();
assert.equal(requests[0].options.data.query,'signal');
reply({ok:true,text:'+CSQ: 10,99'});
assert.match(text('log'),/CSQ: 10/);
elements.command.value='AT+UNKNOWN';
elements.send.click();
assert.equal(requests.length,0);
elements.clear.click();
assert.equal(text('log'),'');
elements.advanced.click();
assert(elements.frame.children[0].src.includes('modem_debug'));
navigate('overview');
assert.equal(elements.frame.children.length,0);
assert.equal(requests.length,1);
events.pagehide();
elements.copy.onclick();
assert.equal(copied,addr);
console.log('Cellular WEB controls, traffic sampling, device changes, stale data and polling OK');
