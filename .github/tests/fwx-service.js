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
    assert.equal(html().split('href="/cgi-bin/luci/admin/services/' + id + '#fwx-service"').length, 2, id);
  assert.doesNotMatch(html(), /services\/(hidden|internal|empty)|<unsafe>/);
  assert.match(html(), /&lt;unsafe&gt;/);
  testTheme(html().match(/href="([^"]+\/passwall2[^"]*)"/)[1]);
  services.children.passwall2.title = null;
  await el['svc-refresh'].click();
  assert.doesNotMatch(html(), /services\/passwall2/);
  installed = false;
  await el['svc-refresh'].click();
  assert.match(html(), /services\/ddns/);
  assert.match(el['svc-msg'].textContent, /安装清单读取失败/);
  console.log('Service card links and refresh OK');
});

// Exercise the real theme menu with separate request/dispatch paths for LuCI aliases.
function testTheme(card) {
  const source = fs.readFileSync('package/fcm/luci-theme-fanchmwrt/htdocs/luci-static/resources/menu-fanchmwrt.js', 'utf8');
  const admin = tree.children.admin;
  Object.assign(admin, menu('Admin'));
  admin.children.fwx_services = menu('服务选项');
  admin.children.network = { ...menu('Network'), children: { example: menu('Example') } };
  services.children.passwall2.children = { settings: menu('Settings'), node_list: menu('Nodes') };
  const storage = () => {
    const map = new Map();
    return { getItem: k => map.get(k), setItem: (k, v) => map.set(k, v), removeItem: k => map.delete(k) };
  };
  const sessionStorage = storage(), localStorage = storage();
  const E = (tag, attrs = {}, children = []) => ({
    tag, attrs, children, style: {},
    get firstElementChild() { return children[0]; },
    get lastElementChild() { return children.at(-1); },
    classList: { contains: c => (attrs.class || '').split(' ').includes(c) },
    appendChild(child) { children.push(child); },
    replaceChildren(...items) { children.splice(0, children.length, ...items); },
    setAttribute(k, v) { attrs[k] = v; },
    cloneNode() { return E(tag, attrs, children.slice()); },
    addEventListener() {}
  });
  const ui = { menu: {
    flushCache() {},
    load: () => ({ then: f => f(tree) }),
    getChildren: node => Object.entries(node.children || {}).filter(([, n]) => n.satisfied && n.title)
      .map(([name, n]) => ({ ...n, name }))
  } };
  function open(href, tabStorage = sessionStorage) {
    const url = new URL(href, 'http://router');
    const requestpath = url.pathname.split('/').slice(3);
    const dispatchpath = requestpath.at(-1) === 'passwall2' ? [...requestpath, 'settings'] : requestpath;
    const L = { env: { requestpath, dispatchpath }, bind: (fn, ctx) => fn.bind(ctx),
      url: (...parts) => '/cgi-bin/luci/' + parts.join('/') };
    const nav = E('ul'), tabs = E('div'), crumbs = E('div'), label = E('span');
    const elements = { '#modemenu': E('ul'), '#topmenu': nav, '#tabmenu': tabs,
      '.mode_button_label': label, '.top_navbar_context': crumbs };
    const document = { querySelector: sel => elements[sel],
      querySelectorAll: sel => sel === '#topmenu > li' ? nav.children : [] };
    const window = { location: url, addEventListener(type, fn) { this[type] = fn; } };
    const theme = vm.runInNewContext(`
      String.prototype.format = function(...args) { return this.replace(/%s/g, () => args.shift()); };
      (function() { ${source} })()`, {
      L, ui, E, document, window, sessionStorage: tabStorage, localStorage, _: x => x, baseclass: { extend: x => x }
    });
    theme.renderCategoryNav = theme.setup_mobile_menu = theme.setup_content_scrollbar = () => {};
    theme.__init__();
    return { mode: label.textContent, visible: nav.children.filter(n => !n.hidden),
      tabs: tabs.children[0]?.children, crumbs: crumbs.children[0].children, window };
  }
  const root = '/cgi-bin/luci/admin/';
  const plugin = root + 'services/passwall2';
  const page = open(card);
  assert.equal(page.mode, 'Normal Mode');
  assert.equal(page.visible.length, 1);
  assert.equal(page.visible[0].firstElementChild.attrs['aria-current'], 'page');
  assert.equal(page.visible[0].firstElementChild.attrs.href, root + 'fwx_services');
  assert.equal(page.crumbs[1].firstElementChild.attrs.href, root + 'fwx_services');
  assert.equal(page.crumbs[2].firstElementChild.children[0], 'PassWall 2');
  assert.equal(page.tabs.length, 2);
  assert.ok(page.tabs[0].classList.contains('active'));
  const nodes = page.tabs[1].firstElementChild.attrs.href;
  assert.equal(nodes, plugin + '/node_list#fwx-service');
  assert.ok(open(nodes).tabs[1].classList.contains('active'));
  assert.equal(open(nodes, storage()).mode, 'Normal Mode');
  assert.equal(open(plugin, storage()).mode, 'Advanced Mode');
  for (const path of ['/node_config/id123', '/node_config/id123', '/node_list?edit=1'])
    assert.equal(open(plugin + path).mode, 'Normal Mode');
  assert.equal(open(plugin + 'extra').mode, 'Advanced Mode');
  page.window.pageshow({ persisted: true });
  assert.equal(open(plugin + '/settings').mode, 'Normal Mode');
  assert.equal(open(root + 'status/overview').mode, 'Advanced Mode');
  const advanced = open(plugin);
  assert.equal(advanced.mode, 'Advanced Mode');
  assert.equal(advanced.tabs[1].firstElementChild.attrs.href, plugin + '/node_list');
  assert.equal(open(root + 'network/example#fwx-service').mode, 'Normal Mode');
  assert.equal(open(root + 'system/package-manager').mode, 'Advanced Mode');
  console.log('Service navigation, alias, tabs, refresh and advanced mode OK');
}
