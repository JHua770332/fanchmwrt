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
function post(name) return name end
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

-- WEB overview: use the modem-owned link even if another WAN is up.
do
	local route = routes["admin/modem/webui_status"]
	assert(route.action == "api_webui" and route.leaf and not route.title)
	local uci = package.loaded["luci.model.uci"]
	local util = package.loaded["luci.util"]
	local oldCursor, oldAccess, oldRead, oldBus = uci.cursor, fs.access, fs.readfile, util.ubus
	local m = {[".name"]="1_1", alias="cell", at_port="/dev/ttyUSB2", name="rm500u-cn", pdp_type="smart", password="private"}
	local owners = {cell="1_1", cellv6="1_1"}
	uci.cursor = function()
		return {
			foreach = function(_, config, kind, cb)
				assert(config == "qmodem" and kind == "modem-device")
				assert(cb(m) == false)
			end,
			get = function(_, config, iface, key)
				assert(config == "network" and key == "modem_config")
				return owners[iface]
			end
		}
	end
	local present, busy, ipv4 = true, false, true
	fs.access = function(path) return (present and path == m.at_port) or (busy and path == "/proc/45") end
	fs.readfile = function(path)
		if path == "/tmp/zx7981pm-sim.pid" and busy then return "45" end
		if path == "/proc/uptime" then return "123.42 99.0" end
		return ({["/sys/class/net/wwan1/ifindex"]="7", ["/sys/class/net/wwan1/statistics/rx_bytes"]="0",
			["/sys/class/net/wwan1/statistics/tx_bytes"]="1234"})[path]
	end
	util.ubus = function(obj, method)
		assert(method == "status")
		local iface = obj:match("^network%.interface%.(.+)$")
		assert(owners[iface] == m[".name"])
		if iface == "cellv6" then
			return {up=true, device="wwan1", ["ipv6-address"]={{address="fe80::1"},{address="2001:db8::1"}}}
		end
		return {up=ipv4, l3_device="wwan1", ["ipv4-address"]={{address="10.1.2.3", mask=24}},
				["dns-server"]={"10.1.2.1"}, route={{target="0.0.0.0", mask=0, nexthop="10.1.2.1"}}}
	end
	local function read()
		cache_control = nil
		modem.api_webui()
		assert(cache_control == "no-store" and response.ok)
		assert(not response.imei and not response.password and not response.stat)
		if response.radio then
			assert(not response.radio.imsi and not response.radio.iccid and not response.radio.imei)
		end
		return response
	end
	status = {busy=0,code="12",slotval="1",ts=os.time(),operator="46001",pci=0,sinr="0",imei="private",imsi="private",iccid="private"}
	status.imei, status.iccid = "000000000001234", "0000000000000000C234"
	local result = read()
	assert(result.modem_online == true and result.sample_age == 0)
	assert(result.device_hint == "•••• 1234" and result.card_hint == "•••• C234")
	assert(result.net.ipv4_gateway == "10.1.2.1" and result.net.ipv4_dns[1] == "10.1.2.1")
	assert(result.net.ipv4_prefix == 24 and result.net.ipv4_iface == "cell")
	assert(result.slot == 2 and result.radio.pci == 0 and result.radio.sinr == "0")
	assert(result.net.device == "wwan1" and result.net.time == 123.42 and result.net.index == 7)
	assert(result.net.rx == 0 and result.net.tx == 1234 and result.net.ipv4 and result.net.ipv6 == "2001:db8::1")
	ipv4 = false
	assert(read().net.up and not response.net.ipv4 and response.net.ipv6)
	owners.cellv6 = "another_modem"
	assert(read().net.up == false and not response.net.device)
	owners.cell = nil
	assert(read().net.up == nil)
	status.code, status.pin_code = "104", "12"
	assert(read().radio and response.state:find("待核验") and not response.card_hint)
	status.code, status.slotval = "102", ""
	assert(read().modem_online == false and response.state == "正在确认卡槽")
	status.slotval = "1"
	assert(read().modem_online == true and response.state:find("正在确认卡槽"))
	status.code, status.ts = "12", os.time() - 46
	assert(read().modem_online == false and response.sample_age == 46)
	status.ts = os.time()
	for _, code in ipairs({"0","101","102","103"}) do
		status.code = code
		assert(not read().radio and not response.net)
		if code == "101" or code == "102" then assert(not response.slot) end
	end
	status.code, busy = "12", true
	assert(read().state == "切卡中" and not response.slot and not response.net)
	present, busy = false, false
	assert(not read().radio and not response.slot)
	present, status = true, nil
	assert(not read().radio and not response.net)
	uci.cursor, fs.access, fs.readfile, util.ubus = oldCursor, oldAccess, oldRead, oldBus
	print("Cellular WEB overview, SIM privacy, IPv6-only link and modem counter isolation OK")
end

-- WEB commands are fixed queries. Profile responses never expose the raw transcript.
do
	local route = routes["admin/modem/webui_query"]
	assert(route and route.leaf and route.action == "api_webquery" and not route.title)
	local util, json = package.loaded["luci.util"], package.loaded["luci.jsonc"]
	local oldExec, oldParse = util.exec, json.parse
	local transcript, count = "", 0
	util.exec = function(cmd)
		assert(cmd == "/usr/bin/zx7981pm-webquery profile nr 2>/dev/null" or
		       cmd == "/usr/bin/zx7981pm-webquery inbox 2>/dev/null" or
		       cmd == "/usr/bin/zx7981pm-webquery signal 2>/dev/null", cmd)
		count = count + 1
		return transcript
	end
	form = {query = "other"}
	modem.api_webquery()
	assert(not response.ok and count == 0)
	form = {query = "profile", nr = "1"}
	transcript = [[FW RM500UCNAAR01A01
+CCLK: "26/12/27,13:14:15+32"
+CEREG: 2,5,"00FF"
+C5GREG: 2,1
+QCAINFO: "PCC",636666,12,"NR5G BAND 78",1,10
+QCAINFO: "SCC",502000,12,"NR5G BAND 41",1,11
private]]
	modem.api_webquery()
	local p = response.profile
	assert(response.ok and not response.text and p.firmware == 'RM500UCNAAR01A01')
	assert(p.clock == "26/12/27,13:14:15+32" and p.reg == 5 and p.reg5 == 1)
	assert(#p.carriers == 2 and p.carriers[1].arfcn == "636666" and p.carriers[2].band == "NR5G BAND 41")
	transcript = [[+GTCAINFO: "PCC",5078,123,500,500
+GTCAINFO: "SCC",1,5041,19,504990,400]]
	modem.api_webquery()
	p = response.profile
	assert(p.carriers[1].band == "n78" and not p.carriers[1].arfcn and p.carriers[2].arfcn == "504990")
	transcript = ""
	modem.api_webquery()
	assert(not response.ok)
	form = {query = "inbox"}
	transcript = "messages"
	json.parse = function() return {msg={{sender="10010",timestamp=12,content="测试",index=123,extra="private"}}} end
	modem.api_webquery()
	assert(response.ok and #response.messages == 1 and response.messages[1].content == "测试")
	assert(not response.messages[1].index and not response.messages[1].extra and not response.text)
	form = {query = "signal"}
	transcript = "+CSQ: 16,99"
	modem.api_webquery()
	assert(response.ok and response.text == transcript and cache_control == "no-store")
	util.exec, json.parse = oldExec, oldParse
	print("Cellular WEB query selection, LTE/NR registration, CA and inbox fields OK")
end

-- Native network and dial forms must use the same modem, slot and PDP as the dialer.
do
	local uci,util=package.loaded["luci.model.uci"],package.loaded["luci.util"]
	local oldCursor,oldExec,oldAccess,oldRead=uci.cursor,util.exec,fs.access,fs.readfile
	local m={[".name"]="cell",name="rm500u-cn",at_port="/dev/ttyUSB2",enable_dial="1",
		apn="cmnet",apn2="3gnet",password2="private",pdp_type="smart",sa_band="41/78/79"}
	local changes, commits, sends, raw = {},0,0,""
	local config = {
		foreach=function(_,_,_,cb) local copy={}; for k,v in pairs(m) do copy[k]=v end; cb(copy) end,
		get=function(_,name) if name=="qmodem" then return "1" end end,
		changes=function() return changes end,
		set=function(_,name,id,k,v) assert(name=="qmodem" and id=="cell"); m[k]=v; return true end,
		delete=function(_,_,_,k) m[k]=nil; return true end,
		commit=function() commits=commits+1; return true end
	}
	uci.cursor=function() return config end
	local slotReply, switching="1\n",false
	fs.access=function(path) return path==m.at_port or (switching and path=="/proc/45") end
	fs.readfile=function(path)
		if switching and path=="/tmp/zx7981pm-sim.pid" then return "45" end
		if path=="/var/run/qmodem/cell_dir/pdp_status" then return "42 smart ip fallback 100\n" end
		if path=="/proc/42/cmdline" then return "/usr/share/qmodem/modem_dial.sh\0cell\0dial\0" end
	end
	status={slotval="1",code=12,busy=0}
	util.exec=function(cmd)
		if cmd:find("simstat",1,true) then return "{}" end
		if cmd=="/usr/bin/zx7981pm-webquery slot /dev/ttyUSB2 2>/dev/null" then return slotReply end
		assert(cmd:find("^/usr/bin/zx7981pm%-webquery "))
		sends=sends+1
		return raw
	end
	assert(routes["admin/modem/webui_config"].action=="api_webconfig")
	modem.api_webui()
	assert(response.apn=="3gnet" and response.runtime.reason=="fallback")
	m.apn2=nil
	modem.api_webui()
	assert(response.apn=="cmnet")
	local function send(args)
		form=args
		modem.api_webconfig()
		assert(cache_control=="no-store")
		return response.ok
	end
	assert(send({action="dial"}))
	local id=response.id
	assert(response.dial.slot==2 and response.dial.sim2.has_password and not response.dial.sim2.password)
	slotReply=""
	assert(send({action="dial"}) and response.dial.slot==nil)
	slotReply="0\n"
	assert(send({action="dial"}) and response.dial.slot==1)
	slotReply, switching="1\n", true
	assert(not send({action="dial"}))
	switching=false
	local data={action="save",id=id,slot="2",apn="3gnet",enabled="1",auth="none",pdp="smart",cid="1"}
	assert(not send(data))
	data.confirm="1"
	changes={qmodem={{"set"}}}
	assert(not send(data) and commits==0)
	changes={}
	data.cid="21"
	assert(not send(data))
	data.cid="1"
	assert(send(data) and commits==1 and m.apn=="cmnet" and m.apn2=="3gnet" and m.password2=="private")
	data.clear="1"
	assert(send(data) and not m.password2 and not response.dial.sim2.has_password)
	raw=[[+CGDCONT: 1,"IPV4V6","3gnet","0.0.0.0",0,0
+CGDCONT: 2,"IP","ims"
+CGACT: 1,1
+QCFG: "usbnet",1]]
	assert(send({action="contexts",id=id}) and response.contexts.usb=="ECM")
	assert(response.contexts.rows[1].active=="1" and not response.contexts.rows[2].active)
	raw=[[+QENG: "neighbourcell intra","LTE",1650,0,-10,-80,12
+QENG: "neighbourcell","NR5G",633984,1,-90,-12]]
	assert(send({action="neighbors",id=id}) and #response.rows==2)
	assert(response.rows[1].rsrp==-80 and response.rows[2].rsrq==-12)
	raw="PREF mode_pref AUTO\nPREF nr5g_band 41:78\nCELL 5g 0\n"
	assert(send({action="radio"}) and response.radio.nr5g_band.allowed=="41/78/79" and response.locks["5g"]=="0")
	local n=sends
	local r={action="apply",id="other",key="nr5g_band",previous="41:78",value="78",confirm="1"}
	assert(not send(r))
	r.id=id; r.value="77"
	assert(not send(r) and sends==n)
	r.value="78"
	assert(not send(r) and sends==n+1)
	raw="PREF nr5g_band 78\n"
	assert(send(r) and response.value=="78")
	r.action="cell"; r.key="5g"; r.previous="0"; r.value="1,633984,1008"
	assert(not send(r))
	r.value="1,633984,0"; raw="CELL 5g 1,633984,0\n"
	assert(send(r) and response.value==r.value)
	uci.cursor,util.exec,fs.access,fs.readfile=oldCursor,oldExec,oldAccess,oldRead
	print("Network preferences, cell lock, dual-SIM dial save, PDP and readback checks OK")
end


dofile(".github/tests/zx7981pm-theme.lua")
dofile(".github/tests/zx7981pm-fan.lua")
dofile(".github/tests/zx7981pm-network.lua")
