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
