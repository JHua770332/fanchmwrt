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
cache.code, cache.pin_code, cache.iccid = "104", "12", ""
check(cache, fields)
cache.pin_code = "102"
check(cache, { ok = false, slot = "卡槽 1", state = "待验卡号" })
print("Cell status route, SIM readiness and response fields OK")

check({ busy = 0, code = "101", slotval = "1" }, { ok = false, state = "待核对" })
check({ busy = 0, code = "102", slotval = "0" }, { ok = false, state = "重试中" })

-- A POST only starts a worker. It must never update the saved slot itself.
local form, task, pid, running, started, startResult = {}, nil, nil, false, 0, "123-45\n"
local fs = package.loaded["nixio.fs"]
fs.access = function(path)
	return path == "/etc/config/zx7981pm_sim" or (path == "/proc/45" and running)
end
fs.readfile = function(path)
	if path == "/tmp/zx7981pm-simswitch.json" then return task end
	if path == "/tmp/zx7981pm-sim.pid" then return pid end
end
package.loaded["luci.model.uci"] = {
	cursor = function()
		return { get = function(_, section, _, key)
			if section == "zx7981pm_sim" and not key then return "main" end
			if key == "simsel" then return "0" end
		end }
	end,
}
package.loaded["luci.http"].formvalue = function(k) return form[k] end
package.loaded["luci.jsonc"].parse = function(raw)
	if raw == "{}" then return status end
	return raw
end
package.loaded["luci.util"].exec = function(cmd)
	if cmd == "/usr/bin/zx7981pm-simstat --live 2>/dev/null" then return status and "{}" or "null" end
	if cmd == "/usr/bin/zx7981pm-simswitch --start 1 0 2>/dev/null" or
	   cmd == "/usr/bin/zx7981pm-simswitch --start 0 1 2>/dev/null" then
		started = started + 1
		return startResult
	end
	if cmd == "/usr/bin/zx7981pm-simstat --cached 2>/dev/null" then return "{}" end
	assert(cmd == "lsusb 2>/dev/null" or cmd == "date +%Y 2>/dev/null", cmd)
	return ""
end
for _, invalid in ipairs({{slot = "2"}, {slot = "0"}, {slot = "1", from = "1"}}) do
	form = invalid
	modem.api_simset()
	assert(not response.ok and started == 0)
end
form = {slot = "1", from = "0"}
modem.api_simset()
assert(response.ok and response.id == "123-45" and response.target == "1" and started == 1)
startResult = ""
modem.api_simset()
assert(not response.ok and started == 2)
status = {busy = 0}
task, pid, running = {id = "123-45", phase = "connecting", target = "1"}, "45\n", true
modem.api_simset()
assert(not response.ok and started == 2)
modem.api_status()
assert(response.modem.network == "", "missing interface must not default to usb0")
assert(response.stat.busy == 1 and response.switch.phase == "connecting" and response.cfg.simsel == "0")
running = false
modem.api_status()
assert(response.switch.phase == "failed" and response.switch.reason:find("中断"))
task = nil
form = {live = "1"}
status = {busy = 0, slotval = "1", pin_code = "12", qslot = "1"}
modem.api_status()
assert(response.stat.slotval == "1" and response.stat.pin_code == "12" and response.cfg.simsel == "0")
status = nil
modem.api_status()
assert(not response.ok and response.error:find("AT"))
form, startResult = {slot = "0", from = "1"}, "124-46"
modem.api_simset()
assert(response.ok and started == 3, "AT slot must take precedence over stale UCI")
form = {simauto = "1", simauto_down = "4", simauto_s0 = "0", simauto_s1 = "0"}
modem.api_autosave()
assert(not response.ok and response.error:find("至少"))
print("SIM switch receipt, stale requests, interrupted workers and conflicting settings OK")

dofile(".github/tests/zx7981pm-theme.lua")
dofile(".github/tests/zx7981pm-fan.lua")
dofile(".github/tests/zx7981pm-network.lua")
