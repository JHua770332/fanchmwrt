-- Exercise the LuCI route and field filtering with a simulated SIM cache.
local status, response, content_type, cache_control
package.loaded["nixio.fs"] = {}
package.loaded["luci.http"] = {
	header = function(k, v) if k == "Cache-Control" then cache_control = v end end,
	prepare_content = function(v) content_type = v end,
	write = function(t) response = t end,
}
package.loaded["luci.util"] = {
	exec = function(cmd)
		assert(cmd == "/usr/bin/zx7981pm-simstat --cached 2>/dev/null")
		return status and "cached" or "null"
	end,
}
package.loaded["luci.jsonc"] = {
	parse = function(raw) if raw == "cached" then return status end end,
	stringify = function(t) return t end,
}

local routes = {}
function entry(path, action, title)
	local route = { action = action, title = title }
	routes[table.concat(path, "/")] = route
	return route
end
function call(name) return name end
function post() end
function template() end
dofile("target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/controller/zx7981pm_modem.lua")
local modem = luci.controller.zx7981pm_modem
modem.index()
local endpoint = routes["admin/modem/cell_status"]
assert(endpoint.leaf and not endpoint.title and endpoint.action == "api_cell")

local function check(input, expected)
	status, response, content_type, cache_control = input, nil, nil, nil
	modem[endpoint.action]()
	assert(content_type == "application/json" and cache_control == "no-store")
	for k, v in pairs(expected) do assert(response[k] == v, k) end
	for k in pairs(response) do assert(expected[k] ~= nil, "Unexpected field " .. k) end
end
check(nil, { ok = false })
check({}, { ok = false })
check({ busy = 1, code = "12", rat = "LTE" }, { ok = false, state = "切换中" })
check({ busy = 0, code = "0", slotval = "1", rsrp = "-99" }, { ok = false, state = "无卡", slot = "卡槽 2" })
check({ busy = 0, code = 2, slotval = "0" }, { ok = false, state = "锁定", slot = "卡槽 1" })
check({ busy = 0, code = "" }, { ok = false })
check({ busy = 0, code = 12, rat = "LTE" }, { ok = true, rat = "LTE" })

local fields = { rat = "NR5G-SA", band = "78", bw = "100", operator = "46001",
	rsrp = "-89", rsrq = "-10.5", sinr = "0" }
local cache = { busy = 0, code = "12", imei = "private", iccid = "private",
	imsi = "private", slotval = "0", slot = "private", arfcn = "633984", pci = 0, config = {} }
for k, v in pairs(fields) do cache[k] = v end
fields.ok, fields.slot = true, "卡槽 1"
check(cache, fields)
print("Cell status route, SIM readiness and response fields OK")
