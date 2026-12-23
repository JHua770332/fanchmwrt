'use strict';
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const page = fs.readFileSync('target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/view/fwx_service/service.htm', 'utf8');
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace(/<%=url\("([^"]+)"\)%>/g, '/cgi-bin/luci/$1');
const el = {};
const document = { getElementById(id) { return el[id] ||= { addEventListener(_, fn) { this.click = fn; } }; } };
const menu = (title, type = 'view', acl) => ({
  title, action: { type }, satisfied: true, depends: acl ? { acl: [acl] } : {}
});
const services = menu('Services', 'firstchild');
services.children = {
  passwall2: { ...menu('PassWall 2', 'alias', 'luci-app-passwall2'), order: 0 },
  ddns: menu('Dynamic DNS'),
  upnp: menu('UPnP IGD & PCP', 'view', 'luci-app-upnp'),
  hidden: { ...menu('Hidden'), satisfied: false },
  internal: menu(null, 'call'),
  empty: menu('Empty', 'firstchild'),
  custom: { ...menu('Custom', 'firstchild'), children: { settings: menu('Settings') } }
};
const tree = { children: { admin: { children: { services } } } };
let installed = true;
class XMLHttpRequest {
  open(method, url) { this.url = url.split('?')[0]; }
  send() {
    this.status = 200;
    if (this.url === '/cgi-bin/luci/admin/menu') this.response = tree;
    if (this.url === '/cgi-bin/luci/admin/fwx_services/list') this.response = {
      ok: installed, plugins: ['passwall2', 'ddns', 'hidden'].map(name =>
        ({ pkg: 'luci-app-' + name, name, version: '1.2', desc: '<unsafe>' }))
    };
    this.onloadend();
  }
}
vm.runInNewContext(script, { document, XMLHttpRequest, window: {} });
setImmediate(async () => {
  const html = () => el['svc-list'].innerHTML;
  for (const id of ['passwall2', 'ddns', 'upnp', 'custom'])
    assert.equal(html().split('href="/cgi-bin/luci/admin/services/' + id + '"').length, 2, id);
  assert.doesNotMatch(html(), /services\/(hidden|internal|empty)|<unsafe>/);
  assert.match(html(), /&lt;unsafe&gt;/);
  services.children.passwall2.title = null;
  await el['svc-refresh'].click();
  assert.doesNotMatch(html(), /services\/passwall2/);
  installed = false;
  await el['svc-refresh'].click();
  assert.match(html(), /services\/ddns/);
  assert.match(el['svc-msg'].textContent, /安装清单读取失败/);
  console.log('Service card links and refresh OK');
});
