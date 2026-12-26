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
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'zx-route-'));
try {
  const test = String.raw`#include <assert.h>
#include <stdio.h>
#include <string.h>
struct json_object { int unused; };
static int json_object_object_get(struct json_object *samples, const char *name) {
    (void)samples;
    return strcmp(name, "wwan0") != 0;
}
${part(ubus,'static void get_default_route_device(', 'void append_default_devices(')}
static void check(const char *lines, int v6, const char *want) {
    FILE *fp = tmpfile();
    assert(fp && fputs(lines, fp) >= 0);
    rewind(fp);
    char out[16];
    get_default_route_device(fp, v6, NULL, out);
    assert(!strcmp(out, want));
}
int main(void) {
    check("wwan0 0 0 3 0 0 1 0\nusb0 0 0 3 0 0 12 0\neth1 0 0 3 0 0 60000 0\n",0,"usb0");
    check("wwan1 0 0 3 0 0 22 0\nrmnet_data0 0 0 1 0 0 10 0\n",0,"rmnet_data0");
    check("tun0 0 0 1 0 0 0 00000080\nlo 0 0 1 0 0 1 0\nusb3 0 0 201 0 0 0 0\n",0,"");
    check("00000000000000000000000000000000 00 0 00 0 000000ff 0 0 00000003 eth2\n"
          "00000000000000000000000000000000 00 0 00 0 00000100 0 0 00000003 wwan1\n",1,"eth2");
    check("00000000000000000000000000000000 00 0 00 0 ffffffff 0 0 00200200 lo\n",1,"");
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
for (const page of ['work_mode','interfaces','ipv6']) {
  const script = part(read(view+page+'.htm'),'<script>', '</script>').slice(8)
    .replace(/<%\+fwx_network\/(\w+)%>/g, (_,name)=>name==='network_helpers'?'':read(view+name+'.htm'))
    .replace(/<%.*?%>/g,'');
  new vm.Script(script);
}
console.log('IPv4/IPv6 route selection, modem changes, dashboard and interface rendering OK');
