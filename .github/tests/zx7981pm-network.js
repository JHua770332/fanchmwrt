// Exercise the shipped route reader, chart and interface mapping without a running router.
'use strict';
const assert = require('node:assert/strict');
const {execFileSync} = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const read = file => fs.readFileSync(file, 'utf8');
const root = 'feeds_patches/fanchmwrt/luci-app-fwx-';
const view = root + 'network/luasrc/view/fwx_network/';
const ubus = read('package/fcm/fwxd/src/fwx_ubus.c');
const part = (s, start, end) => {
  const a = s.indexOf(start), b = s.indexOf(end, a + 1);
  assert.ok(a >= 0 && b > a, start);
  return s.slice(a, b);
};
const fwx = read('package/fcm/fwx/src/fwx_client_identity.c');
const users = read('package/fcm/fwxd/src/fwx_user.c');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'zx-route-'));
try {
  const test = String.raw`#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <stdbool.h>
struct json_object { int unused; };
static int json_object_object_length(struct json_object *samples) { return 1; }
typedef struct {const char *brand, *oui_brand, *os, *model, *hostname, *mac; int is_wireless;} client_node_t;
static const char *brand, *os;
#define json_object_new_string(x) (x)
static void json_object_object_add(struct json_object *obj, const char *k, const char *value) {
    if (!strcmp(k, "os")) os=value;
    if (!strcmp(k, "brand")) brand=value;
}
${part(ubus,'static const char *apple_product(', 'void all_users_callback(')}
static void identity(const char *name, const char *model, const char *vendor, const char *reported,
                     const char *want, const char *logo) {
    client_node_t client = {"",vendor,reported,model,name,"00:11:22:33:44:55",1};
    os = brand = "";
    add_client_identity(NULL, &client);
    assert(!strcmp(os,want) && !strcmp(brand,logo));
}
${part(users,'static void cache_identity_field(', 'static void update_client_identity(')}
${part(fwx,'enum client_identity_pending {','static const struct client_brand_rule')}
${part(fwx,'static int client_identity_contains(', 'static int client_identity_match_host(')}
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
typedef struct { struct { const char *ua_pos; int ua_len, match; } http; } flow_info_t;
${part(fwx,'static const char *client_identity_match_os(', 'void client_identity_observe(')}
static const char *identify(const char *ua, int pending) {
    flow_info_t flow = {{ua, (int)strlen(ua), 1}};
    return client_identity_match_os(&flow, pending);
}
static int json_object_object_get(struct json_object *samples, const char *name) {
    (void)samples;
    return strcmp(name, "wwan0") != 0;
}
${part(ubus,'struct route_info {', 'void append_default_devices(')}
static void check(const char *lines, int v6, const char *want) {
    FILE *fp = tmpfile();
    assert(fp && fputs(lines, fp) >= 0);
    rewind(fp);
    char out[16];
    get_default_route_device(fp, v6, NULL, out, &route6);
    assert(route6.readable);
    assert(!strcmp(out, want));
}
int main(void) {
    check("wwan0 0 0 3 0 0 1 0\nusb0 0 0 3 0 0 12 0\neth1 0 0 3 0 0 60000 0\n",0,"usb0");
    check("wwan1 0 0 3 0 0 22 0\nrmnet_data0 0 0 1 0 0 10 0\n",0,"rmnet_data0");
    check("tun0 0 0 1 0 0 0 00000080\nlo 0 0 1 0 0 1 0\nusb3 0 0 201 0 0 0 0\n",0,"");
    check("00000000000000000000000000000000 00 0 00 0 000000ff 0 0 00000003 eth2\n"
          "00000000000000000000000000000000 00 0 00 0 00000100 0 0 00000003 wwan1\n",1,"eth2");
    check("00000000000000000000000000000000 00 0 00 0 ffffffff 0 0 00200200 lo\n",1,"");
    check("00000000000000000000000000000000 00 20010db8000000000000000000000000 38 fe800000000000000000000000000001 00000400 0 0 00000003 usb0\n",1,"usb0");
    assert(route6.source_bits == 56 && route6.metric == 1024);
    check("00000000000000000000000000000000 00 0 00 0 00000001 0 0 00000201 usb0\n",1,"");
    assert(!route6.source_bits && !route6.metric);
    char absent[16]="stale";
    get_default_route_device(NULL,1,NULL,absent,&route6);
    assert(!route6.readable && !*absent);
    identity("OwnerMac-Pro","","","windows","macos","Apple");
    identity("Work-MacBook-Air-2.local","","Apple","windows","macos","Apple");
    identity("desktop","Macmini9,1","","","macos","Apple");
    identity("iMac","","","macos","macos","Apple");
    identity("MAC-01","","","windows","windows","");
    identity("iPhone","","Apple","ios","ios","Apple");
    identity("iPad","","Apple","","ipados","Apple");
    identity("Office-iPad-Pro-2.local","","Apple","macos","ipados","Apple");
    identity("","iPad13,4","","windows","ipados","Apple");
    identity("","iPhone14,2","","windows","ios","Apple");
    identity("Home-iPhone-15-Pro","","","windows","ios","Apple");
    identity("","","Apple","windows","","Apple");
    identity("","","","windows","windows","");
    identity("iPhone","","Lenovo","windows","windows","Lenovo");
    client_node_t wifi = {"",NULL,"windows","","","02:11:22:33:44:55",1};
    os = brand = "";
    add_client_identity(NULL, &wifi);
    assert(!*os && !*brand);
    wifi.hostname = "DESKTOP-123";
    add_client_identity(NULL, &wifi);
    assert(!strcmp(os,"windows"));
    wifi.hostname = ""; wifi.is_wireless = 0; os = "";
    add_client_identity(NULL, &wifi);
    assert(!strcmp(os,"windows"));
    assert(!strcmp(identify("iPad CPU OS", IDENTITY_NEED_OS),"ipados"));
    assert(!strcmp(identify("iPhone OS", IDENTITY_CHECK_IOS),"ios"));
    assert(!strcmp(identify("iPad CPU OS", IDENTITY_CHECK_IOS),"ipados"));
    assert(!identify("Windows Phone like iPhone", IDENTITY_CHECK_IOS));
    assert(!identify("Android iPhone", IDENTITY_CHECK_IOS));
    assert(!identify("Macintosh", IDENTITY_CHECK_IOS));
    char value[32]="windows", android[]="android", apple[]=" ios ", win[]="windows";
    cache_identity_field(value,sizeof(value),android,true);
    assert(!strcmp(value,"windows"));
    cache_identity_field(value,sizeof(value),apple,true);
    cache_identity_field(value,sizeof(value),win,true);
    assert(!strcmp(value,"ios"));
    strcpy(value,"linux");
    cache_identity_field(value,sizeof(value),android,true);
    assert(!strcmp(value,"android"));
    identity("Work-Mac-Pro","","Lenovo","windows","windows","Lenovo");
    identity("MacBook-Pro","","","android","android","");
    identity("DESKTOP-123","","","windows","windows","");
    return 0;
}
`;
  execFileSync('cc', ['-Wall','-Werror','-std=c11','-x','c','-','-o',path.join(tmp,'test')],{input:test});
  execFileSync(path.join(tmp,'test'));
} finally {
  fs.rmSync(tmp,{recursive:true,force:true});
}

const dashboard = read(root + 'dashboard/luasrc/view/fwx_dashboard/dashboard.htm');
const chart = {TRAFFIC_SAMPLE_POINTS:60,currentInterface:'',up:[],down:[],
  calculateYAxisInterval:()=>1,updateTrafficTitle:s=>chart.title=s,
  updateWanRealtimeRate:(u,d)=>chart.rate=[u,d],lineWan:{setOption:o=>chart.series=o.series}};
vm.runInNewContext(part(dashboard,'function updateInterfaceTraffic(', 'function position_user_traffic_tooltip('),chart);
for (const name of ['wwan1','usb0','rmnet0','eth2']) {
  chart.updateInterfaceTraffic({interface:name,traffic:[{up:112,down:256}]});
  assert.equal(chart.title,name);
  assert.deepEqual(chart.rate,[112,256]);
  assert.equal(chart.series[0].data[59],112);
}
chart.updateInterfaceTraffic({interface:'',traffic:[]});
assert.deepEqual(chart.rate,[0,0]);
assert.match(chart.title,/等待/);
const fields = {};
const panel = {list:v=>v||[],by_id:id=>fields[id] ||= {}};
vm.runInNewContext(read(view+'uplink_status.htm'),panel);
panel.render_uplinks({default4:'wwan1',default6:'wwan1',monitor:'br-lan',list:[
  {name:'simv6',proto:'dhcpv6',state:'up',l3_device:'wwan1',cellular:true},
  {name:'sim',proto:'dhcp',state:'up',l3_device:'wwan1',cellular:true}]});
assert.equal(fields['out4-label'].textContent,'蜂窝 · sim');
assert.equal(fields['out6-label'].textContent,'蜂窝 · simv6');
assert.equal(fields.monitor.textContent,'br-lan');
for (const [cell, expected] of [
  [{pdp:'ip'}, /仅启用了 IPv4/], [{pdp:'ipv4v6'}, /已选双栈/],
  [{client:'a',state:'pending'}, /正在连接/], [{client:'a',state:'disabled'}, /未启用/],
  [{client:'a',default_route:false}, /已关闭默认路由/], [{}, /未检测到/]
]) {
  panel.render_uplinks({default4:'usb0',default6:'',cellular4:cell,list:[
    {name:'lan',state:'up',l3_device:'br-lan',ipv6:['fd00::1/64']},
    {name:'usb',state:'up',l3_device:'usb0',ipv6:['fe80::1/64']}]});
  assert.match(fields['out6-label'].textContent,expected);
  assert.notEqual(fields.out6.textContent,'usb0');
}
panel.render_uplinks({route6_readable:false});
assert.equal(fields.out6.textContent,'读取失败');
panel.render_uplinks({default6:'eth1',metric6:60000,source_bits6:56,cellular4:{pdp:'ip'}});
assert.equal(fields.out6.textContent,'eth1');
assert.match(fields['out6-label'].textContent,/源前缀 \/56.*60000/);
panel.uplink_error();
assert.equal(fields.out6.textContent,'—');
assert.equal(fields.monitor.textContent,'—');
panel.render_uplinks({default6:'',list:[{name:'wan6',state:'pending'}]});
assert.match(fields['out6-label'].textContent,/WAN6 正在连接/);
for (const page of ['work_mode','interfaces','ipv6']) {
  const script = part(read(view+page+'.htm'),'<script>', '</script>').slice(8)
    .replace(/<%\+fwx_network\/(\w+)%>/g, (_,name)=>name==='network_helpers'?'':read(view+name+'.htm'))
    .replace(/<%.*?%>/g,'');
  new vm.Script(script);
}
console.log('IPv4/IPv6 route selection, modem changes, dashboard and interface rendering OK');
