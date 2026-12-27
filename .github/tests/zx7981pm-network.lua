-- Check that the LuCI wrappers keep writes behind post() and only pass valid mode choices.
local input, output, req, parsed
local routes = {}
_G.entry = function(path, fn) routes[path[#path]] = fn; return {} end
_G.post = function(name) return "post:" .. name end
_G.call = function(name) return "call:" .. name end
_G.firstchild = function() return {} end
_G.template = function(s) return s end
_G._ = _G.template
package.loaded["luci.util"] = {ubus=function(object,method,data)
    assert(object == "fwx" and method == "common")
    req = data
    return {code=2000, data={}}
end}
package.loaded["luci.http"] = {
    formvalue=function(k) return input[k] end,
    header=function(k,v) assert(k == "Cache-Control" and v == "no-store") end,
    prepare_content=function(t) assert(t == "application/json") end,
    write_json=function(r) output=r end, write=function(r) output=r end
}
package.loaded["luci.jsonc"] = {
    parse=function(s) if s=="json" then return parsed end end,
    stringify=function(r) return r end
}
local root = "feeds_patches/fanchmwrt/luci-app-fwx-"
dofile(root .. "network/luasrc/controller/fwx_network.lua")
dofile(root .. "dashboard-setting/luasrc/controller/fwx_dashboard_setting.lua")
local net = package.loaded["luci.controller.fwx_network"]
local dash = package.loaded["luci.controller.fwx_dashboard_setting"]
net.index()
dash.index()
assert(routes.set_work_mode=="post:api_set_work_mode")
assert(routes.set_dashboard_param=="post:api_set_dashboard_param")
assert(routes.set_ipv6_config=="post:set_ipv6_config")
input = {data="json"}
for _,body in ipairs({{}, {work_mode="0",cpe=true}, {work_mode=2,cpe=false}, {work_mode=0,cpe="1"}}) do
    parsed = body
    net.api_set_work_mode()
    assert(output.code == 4000 and not req)
end
parsed = {work_mode=0,cpe=true,other="x"}
net.api_set_work_mode()
assert(req.api=="set_work_mode" and req.data.cpe and not req.data.other and req.data.work_mode==0)
parsed = {mode=1,upstream="simv6"}
net.set_ipv6_config()
assert(req.api=="set_ipv6_config" and req.data.upstream=="simv6")
input = {monitor_device="auto"}
dash.api_set_dashboard_param()
assert(req.api=="set_dashboard_param" and req.data.monitor_device=="auto")
print("Network profile, IPv6 upstream and dashboard POST handlers OK")

assert(routes.probe_cellular == "post:probe_cellular")
local uci, fs, util = {}, {}, package.loaded["luci.util"]
package.loaded["luci.model.uci"] = {cursor=function() return uci end}
package.loaded["nixio.fs"] = fs
package.loaded["luci.ip"] = {IPv4=function(s) return s=="203.0.113.1" end, IPv6=function() return nil end}
local owner, device, session, count = "1_1", "usb0", "42", 0
function uci:foreach(pkg, kind, emit)
    assert(pkg=="qmodem" and kind=="modem-device")
    emit({[".name"]="1_1", alias="cell", name="RM500U-CN", pdp_type="smart",password="private"})
end
function uci:get(pkg, name, opt)
    assert(pkg=="network")
    if opt=="modem_config" then return owner end
    return device
end
function fs.readfile(path)
    if path=="/var/run/qmodem/1_1_dir/pdp_status" then return session.." smart ip fallback 99\n" end
    if path=="/proc/"..session.."/cmdline" then return "/bin/sh\0/usr/share/qmodem/modem_dial.sh\0".."1_1\0dial\0" end
end
function util.ubus(name)
    if name=="fwx" then return {code=2000,data={cellular4={name="cell",pdp="smart"}}} end
    return {l3_device=device}
end
function util.shellquote(s) return "'"..s.."'" end
function util.exec(cmd)
    assert(cmd=="/usr/bin/zx7981pm-pdp-probe 'usb0'")
    count=count+1
    if count==2 then session="44" end
    return "result"
end
package.loaded["luci.jsonc"].parse=function(s)
    if s=="result" then return {v4={public="203.0.113.1",state="ping"},v6={public="bad",state="https"}} end
    return parsed
end
input={data="json"}
parsed={id="1_1"}
net.get_ipv6_config()
assert(output.data.cellular4.reason=="fallback" and not output.data.modems[1].password and count==0)
net.probe_cellular()
assert(output.data.v4.public=="203.0.113.1" and output.data.v6.public=="" and output.data.v6.state=="unconfirmed")
net.probe_cellular()
assert(output.message=="probe_changed")
device="bad name"
net.probe_cellular()
assert(output.message=="no_modem_device")
device="usb0"
owner="other"
net.probe_cellular()
assert(output.message=="no_modem_device")
owner="1_1"
parsed={id="unknown",device="usb0"}
net.probe_cellular()
assert(output.message=="no_modem_device" and count==2)
print("Smart profile, authenticated diagnostic entry point, changed sessions and device selection OK")
