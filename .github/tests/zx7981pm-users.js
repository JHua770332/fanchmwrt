'use strict';
const vm = require('node:vm');
const fs = require('node:fs');
const assert = require('node:assert/strict');
const read = file => fs.readFileSync(file, 'utf8');
const dir = process.argv[2];
const view = name => read(dir + '/view/user/' + name + '.htm');
const page = view('user_detail');
const list = view('user_status');
assert.match(read(dir + '/controller/user.lua'), /post\("set_device_type"\)/);
assert.match(page, /token: '<%=dsp.context.authtoken/);
assert.match(list, /var list_display_name = client_identity.deviceName\(user_list\[i\]\)/);
assert.match(list, /name: list_display_name, identity: identity/);
for (const html of [page, list]) {
  for (const [, js] of html.replace(/<%.*?%>/g, '').matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)) {
    new vm.Script(js);
  }
}
function node() {
  return {dataset:{},classList:{toggle(){}},children:[],
    append(item){this.children.push(item)},insertCell(){const cell=node();this.append(cell);return cell}};
}
let row, notice, post, stale;
const elements = {};
const element = key => elements[key] ||= node();
element('basic_info_ip').closest = () => ({parentNode:{querySelectorAll:()=>[]},before:r=>row=r});
const doc = {currentScript:{src:'https://router.invalid/resources/fwx-client-identity.js'},
  createElement:node,createTextNode:t=>t,getElementById:element};
const mac = '02:00:00:00:ab:cd';
const ctx = {URL,document:doc,mac,pageTitle:'详情',current_nickname:'',renderNicknameView(){},
  get_display_time(){},formatTraffic(){},formatWirelessBand(){},formatWirelessRate(){},
  show_detail_toast(msg,err){notice=err},
  XHR:function(){this.get=(_,__,fn)=>{stale=fn}},
  $:{ajax(options) {
    post = {options,done(fn){this.success=fn;return this},fail(fn){this.error=fn;return this},
      always(fn){this.finish=fn;return this}};
    return post;
  }}};
ctx.window=ctx;
vm.runInNewContext(read(process.argv[3]),ctx);
vm.runInNewContext(view('identity').match(/<script>([\s\S]*?)<\/script>/)[1],ctx);
vm.runInNewContext(page.match(/let identityUser[^;]*;/)[0] +
  page.slice(page.indexOf('function updateDeviceTitle('),page.indexOf('function validateNickname(')),ctx);
const id = ctx.client_identity;
const base = {mac,hostname:'*',is_wireless:1};
for (const [brand,os,name,system,icon] of [
  ['Apple','windows','Apple 设备','Apple 设备 · 系统待确认','apple'],
  ['Apple','','Apple 设备','Apple 设备 · 系统待确认','apple'],
  ['Apple','macos','Mac','macOS','apple'], ['Apple','ios','iOS 设备','iOS','apple'],
  ['Apple','ipados','iPad','iPadOS','apple'], ['Lenovo','windows','Lenovo 设备','Windows','windows'],
  ['Samsung','android','Samsung 设备','Android','android'], ['','','无线设备','待确认','']
]) {
  const user={...base,brand,os};
  ctx.render_user_basic_info(user);
  assert.equal(element('basic_info_hostname').textContent,'未上报');
  assert.equal(element('device-title-mac').textContent, id.deviceName(user));
  assert.equal(id.deviceName(user),name+' · ABCD');
  assert.equal(id.read(user).icon,brand.toLowerCase());
  const fields=row.children[1].children;
  assert.equal(fields.at(-1),system);
  if(icon) assert.equal(fields[0].dataset.brand,icon);
  else assert.equal(fields.length,1);
}
assert.equal(id.deviceName({...base,nickname:'客厅',hostname:'host'}),'客厅');
assert.equal(id.deviceName({...base,nickname:'--',hostname:'host'}),'host');
assert.equal(id.deviceName({...base,hostname:mac,nickname:'192.0.2.1',model:'iPhone'}),'iPhone · ABCD');
const select=element('device-type');
ctx.loadUserBasicInfo();
select.value='iphone';
ctx.saveDeviceType();
assert.equal(post.options.type,'POST');
assert.equal(post.options.data.device_type,'iphone');
assert.ok(select.disabled);
post.success({ok:true,user:{...base,device_type:'iphone',model:'iPhone',os:'ios',brand:'Apple'}});
post.finish();
stale(null,base);
assert.equal(notice,false);
assert.equal(element('device-title-mac').textContent,'iPhone · ABCD');
assert.equal(row.children[1].children.at(-1),'iOS');
select.value='ipad';
ctx.saveDeviceType();
post.success({ok:false});
post.finish();
assert.ok(notice && !select.disabled && select.value==='iphone');
select.value='auto';
ctx.saveDeviceType();
post.success({ok:true,user:base});
post.finish();
assert.equal(select.value,'auto');
assert.equal(element('device-title-mac').textContent,'无线设备 · ABCD');
console.log('Device names, card & detail icons, stale responses, failure and restore OK');
