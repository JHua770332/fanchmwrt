-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- ZX7981PM 双卡槽 / SIM 卡设置 / 模组 Web UI 控制 (蜂窝设置 -> 卡槽/UI, WEB界面)
--
-- 页面:
--   admin/modem/simslot   卡槽/UI   (模组信息 + 卡槽选择 + 自动切卡 + SIM 卡设置 + 日志)
--   admin/modem/webui     WEB界面   (模组总览、管理入口和原厂 Web)
-- 接口 (leaf, 不在菜单显示):
--   admin/modem/simslot_status  call  api_status   状态/配置/自动切卡/SIM设置 汇总 JSON
--   admin/modem/webui_status    call  api_webui    模组总览和网卡计数，仅展示标识尾号
--   admin/modem/webui_query     post  api_webquery  只读查询及收件箱
--   admin/modem/cell_status     call  api_cell     顶栏蜂窝信息 (运营商、卡槽和信号)
--   admin/modem/simslot_logs    call  api_logs     日志尾部
--   admin/modem/simslot_set     post  api_simset   切换卡槽 (POST + token, 由 post() 入口强制)
--   admin/modem/simslot_auto    post  api_autosave 保存自动切卡设置
--   admin/modem/simslot_cfg     post  api_cfgsave  保存当前卡槽的 SIM 卡设置 (漫游/n79/定时锁频)

module("luci.controller.zx7981pm_modem", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local fs   = require "nixio.fs"

local SIM_CFG = "zx7981pm_sim"
local SIM_SEC = "main"
local SIMSTAT = "/usr/bin/zx7981pm-simstat"
local SIMSWITCH = "/usr/bin/zx7981pm-simswitch"
local SIMCFG_BIN = "/usr/bin/zx7981pm-simcfg"
local AUTO_JSON = "/tmp/zx7981pm-simauto.json"
local CFG_JSON  = "/tmp/zx7981pm-simcfg.json"
local AUTO_LOG  = "/tmp/zx7981pm-simauto.log"
local CFG_LOG   = "/tmp/zx7981pm-simcfg.log"
local SWITCH_JSON = "/tmp/zx7981pm-simswitch.json"
local SIM_LOG   = "/tmp/zx7981pm-sim.log"

function index()
	entry({"admin", "modem", "simslot"}, template("zx7981pm_modem/simslot"), "卡槽/UI", 90).dependent = true
	entry({"admin", "modem", "webui"}, template("zx7981pm_modem/webui"), "WEB界面", 92).dependent = true
	entry({"admin", "modem", "webui_config"}, post("api_webconfig"), nil).leaf = true
	entry({"admin", "modem", "webui_query"}, post("api_webquery"), nil).leaf = true
	entry({"admin", "modem", "webui_status"}, call("api_webui"), nil).leaf = true
	entry({"admin", "modem", "simslot_status"}, call("api_status"), nil).leaf = true
	entry({"admin", "modem", "cell_status"}, call("api_cell"), nil).leaf = true
	entry({"admin", "modem", "simslot_logs"}, call("api_logs"), nil).leaf = true
	entry({"admin", "modem", "simslot_set"}, post("api_simset"), nil).leaf = true
	entry({"admin", "modem", "simslot_auto"}, post("api_autosave"), nil).leaf = true
	entry({"admin", "modem", "simslot_cfg"}, post("api_cfgsave"), nil).leaf = true
end

-- ---------------------------------------------------------------------------
local function reply(tbl)
	http.prepare_content("application/json")
	http.write(json.stringify(tbl))
end

local function reply_error(msg)
	reply({ ok = false, error = msg })
end

local function read_json_file(path)
	local raw = fs.readfile(path)
	if not raw or raw == "" then return nil end
	local obj = json.parse(raw)
	if type(obj) ~= "table" then return nil end
	return obj
end

local function read_tail(path, lines, maxbytes)
	if not fs.access(path) then return "" end
	local out = util.exec("tail -n " .. tostring(lines) .. " " .. path .. " 2>/dev/null") or ""
	if #out > (maxbytes or 8192) then
		out = out:sub(-(maxbytes or 8192))
	end
	return out
end

-- 确保 /etc/config/zx7981pm_sim 存在 (新版 uci 对不存在的配置文件 set 会失败)
local function ensure_config()
	local path = "/etc/config/" .. SIM_CFG
	if not fs.access(path) then
		fs.writefile(path, "config main 'main'\n\toption simsel '0'\n\toption simauto '0'\n\toption simauto_down '4'\n\toption simauto_s0 '1'\n\toption simauto_s1 '1'\n")
	end
	local uci = require("luci.model.uci").cursor()
	if not uci:get(SIM_CFG, SIM_SEC) then
		uci:set(SIM_CFG, SIM_SEC, "main")
	end
	return uci
end

local function norm_slot(v)
	if v == "1" or v == 1 then return "1" end
	return "0"
end

-- 模组信息: 从 QModem 配置 + lsusb 读取
local function read_modem_info()
	local uci = require("luci.model.uci").cursor()
	local info = {
		name = uci:get("qmodem", "@modem-device[0]", "name") or "",
		manufacturer = uci:get("qmodem", "@modem-device[0]", "manufacturer") or "",
		network = uci:get("qmodem", "@modem-device[0]", "network") or "",
		at_port = uci:get("qmodem", "@modem-device[0]", "at_port") or "",
		present = false,
		vidpid = "",
		usb = "",
	}
	local ls = util.exec("lsusb 2>/dev/null") or ""
	-- 已适配模组 VID: Quectel 2c7c / Fibocom 2cb7 / 联发科 0e8d (FM350)
	-- (ZX7981PM 适配: 原代码只匹配 2c7c, FM150-AE 2cb7 永远显示不在位)
	local line = ls:match("([^\r\n]*2c7c:[0-9a-fA-F]+[^\r\n]*)")
	if not line then
		line = ls:match("([^\r\n]*2cb7:[0-9a-fA-F]+[^\r\n]*)")
	end
	if not line then
		line = ls:match("([^\r\n]*0e8d:[0-9a-fA-F]+[^\r\n]*)")
	end
	if line then
		info.present = true
		local vid, pid = line:match("ID ([0-9a-fA-F]+:[0-9a-fA-F]+)")
		info.vidpid = vid or ""
		local desc = line:match("ID %S+%s+(.*)$")
		info.usb = (desc or ""):gsub("^%s+", ""):gsub("%s+$", "")
	end
	return info
end

-- 汇总配置项
local function read_cfg(uci)
	local cfg = { slots = {}, simcfg = {} }
	cfg.simsel = norm_slot(uci:get(SIM_CFG, SIM_SEC, "simsel"))
	cfg.simauto = uci:get(SIM_CFG, SIM_SEC, "simauto") or "0"
	cfg.simauto_down = tonumber(uci:get(SIM_CFG, SIM_SEC, "simauto_down") or "") or 4
	cfg.simauto_s0 = uci:get(SIM_CFG, SIM_SEC, "simauto_s0") or "1"
	cfg.simauto_s1 = uci:get(SIM_CFG, SIM_SEC, "simauto_s1") or "1"
	cfg.simauto_sig0 = uci:get(SIM_CFG, SIM_SEC, "simauto_sig0") or ""
	cfg.simauto_sig1 = uci:get(SIM_CFG, SIM_SEC, "simauto_sig1") or ""
	for _, n in ipairs({ "0", "1" }) do
		cfg.simcfg[n] = {
			roam = uci:get(SIM_CFG, SIM_SEC, "simcfg_roam_" .. n) or "",
			n79 = uci:get(SIM_CFG, SIM_SEC, "simcfg_n79_" .. n) or "",
			ft = uci:get(SIM_CFG, SIM_SEC, "simcfg_ft_" .. n) or "0",
			ftband = uci:get(SIM_CFG, SIM_SEC, "simcfg_ftband_" .. n) or "",
			ftstart = uci:get(SIM_CFG, SIM_SEC, "simcfg_ftstart_" .. n) or "07:00",
			ftend = uci:get(SIM_CFG, SIM_SEC, "simcfg_ftend_" .. n) or "23:30",
		}
	end
	return cfg
end

-- ---------------------------------------------------------------------------
-- 顶栏仅返回运营商、卡槽状态和无线参数, 不带 SIM/设备标识或配置, 不等待串口采集。
function api_cell()
	http.header("Cache-Control", "no-store")
	local out = util.exec(SIMSTAT .. " --cached 2>/dev/null") or ""
	local s = json.parse(out)
	if type(s) ~= "table" then return reply({ ok = false }) end
	if tonumber(s.busy) == 1 then return reply({ ok = false, state = "切换中" }) end
	if tonumber(s.busy) ~= 0 then return reply({ ok = false }) end

	local slot = ({ ["0"] = "卡槽 1", ["1"] = "卡槽 2" })[tostring(s.slotval)]
	local code = tonumber(s.code)
	if code ~= 12 and not (code == 104 and slot and tonumber(s.pin_code) == 12) then
		if code == 101 then return reply({ ok = false, state = "待核对" }) end
		if code == 102 then return reply({ ok = false, state = "重试中" }) end
		local states = { [0] = "无卡", [2] = "锁定", [3] = "锁定", [98] = "失效", [99] = "无卡", [100] = "异常", [103] = "读卡异常", [104] = "待验卡号" }
		return reply({ ok = false, slot = slot, state = states[code] })
	end
	reply({
		ok = true, rat = s.rat, band = s.band, bw = s.bw,
		operator = s.operator, slot = slot,
		rsrp = s.rsrp, rsrq = s.rsrq, sinr = s.sinr,
	})
end

local function switching()
	local pid = (fs.readfile("/tmp/zx7981pm-sim.pid") or ""):match("^(%d+)")
	return pid and fs.access("/proc/" .. pid)
end

-- 只认 QModem 当前配置拥有的接口，不能拿系统默认出口替代。
local function web_link(uci, id, iface)
	if uci:get("network", iface, "modem_config") ~= id then return end
	local ok, status = pcall(util.ubus, "network.interface." .. iface, "status", {})
	if ok and type(status) == "table" then return status end
end

local function web_counters(net, status)
	local dev = status.l3_device or status.device
	if type(dev) ~= "string" or #dev > 15 or not dev:match("^[%w_][%w_.%-]*$")
		or dev == "lo" or dev == "br-lan" then return end
	local base = "/sys/class/net/" .. dev .. "/"
	local index = tonumber(fs.readfile(base .. "ifindex") or "")
	if not index then return end
	net.device, net.uptime, net.index = dev, status.uptime, index
	net.rx = tonumber(fs.readfile(base .. "statistics/rx_bytes") or "")
	net.tx = tonumber(fs.readfile(base .. "statistics/tx_bytes") or "")
	net.time = tonumber((fs.readfile("/proc/uptime") or ""):match("^[%d.]+"))
end

local function web_network(uci, m)
	local net = {}
	local id = m[".name"]
	local name = m.alias and m.alias ~= "" and m.alias or id
	if not id or not name:match("^[%w_]+$") then return net end
	for _, iface in ipairs({name, name .. "v6"}) do
		local status = web_link(uci, id, iface)
		if status and status.up == false and net.up == nil then net.up = false end
		if status and status.up == true then
			if type(status.data) == "table" and type(status.data.dhcpserver) == "string" then
				local addr = status.data.dhcpserver
				net[addr:find(":") and "ipv6_server" or "ipv4_server"] = addr
			end
			net.up = true
			for _, family in ipairs({"ipv4", "ipv6"}) do
				for _, item in ipairs(status[family .. "-address"] or {}) do
					local ip = item.address
					if ip and not ip:lower():match("^fe[89ab]%x:") then
						if not net[family] then
							net[family] = ip
							net[family .. "_prefix"] = item.mask
							net[family .. "_iface"] = iface
						end
						break
					end
				end
			end
			for _, route in ipairs(status.route or {}) do
				local family = route.target == "0.0.0.0" and "ipv4" or route.target == "::" and "ipv6"
				if family and tonumber(route.mask) == 0 and route.nexthop and net[family .. "_iface"] == iface then
					net[family .. "_gateway"] = route.nexthop
				end
			end
			for _, ip in ipairs(status["dns-server"] or {}) do
				local key = (ip:find(":") and "ipv6" or "ipv4") .. "_dns"
				net[key] = net[key] or {}
				local unique = true
				for _, seen in ipairs(net[key]) do if seen == ip then unique = false end end
				if unique and #net[key] < 4 then net[key][#net[key]+1] = ip end
			end
			-- 双栈常共用一张网卡。只报告标明名称的这一张，避免重复计数。
			if not net.device then web_counters(net, status) end
		end
	end
	return net
end

-- The first modem is the one used by simstat and the serial lock. Bind writes to its identity.
local function web_modem(uci)
	local m
	uci:foreach("qmodem", "modem-device", function(item) m = item; return false end)
	if m and (m[".name"] or ""):match("^[%w_]+$") and (m.at_port or ""):match("^/dev/[%w_%.%-]+$")
		and m.state ~= "disabled" and fs.access(m.at_port) then return m end
end

local function web_runtime(m)
	local file = "/var/run/qmodem/" .. m[".name"] .. "_dir/pdp_status"
	local pid, requested, actual, reason = (fs.readfile(file) or ""):match("^(%d+) (%w+) (%w+) (%w+) ")
	local cmd = pid and fs.readfile("/proc/" .. pid .. "/cmdline")
	if cmd and cmd:find("/usr/share/qmodem/modem_dial.sh\0"..m[".name"].."\0dial\0",1,true) then
		return {requested=requested, actual=actual, reason=reason}
	end
end

local function dial_config(uci, m)
	local function sim(suffix)
		return {apn=m["apn"..suffix] or "", auth=m["auth"..suffix] or (suffix == "" and "none" or ""),
			username=m["username"..suffix] or "", has_password=(m["password"..suffix] or "") ~= ""}
	end
	-- Read once on demand. A missing or ambiguous slot must never select SIM1.
	local current = util.exec("/usr/bin/zx7981pm-webquery slot "..m.at_port.." 2>/dev/null") or ""
	local slot = not switching() and ({["0"]=1, ["1"]=2})[current:match("^([01])%s*$")] or nil
	return {global=uci:get("qmodem","main","enable_dial"), enabled=m.enable_dial or "0",
		pdp=m.pdp_type or "", cid=m.pdp_index or "", suggested=m.suggest_pdp_index,
		transport=m.data_interface, interface=m.alias and m.alias ~= "" and m.alias or m[".name"],
		sim1=sim(""), sim2=sim("2"), slot=slot, runtime=web_runtime(m), net=web_network(uci, m)}
end

local function contexts(raw)
	local list, state, usb = {}, {}
	for line in raw:gmatch("[^\r\n]+") do
		local cid, protocol, apn = line:match('^%+CGDCONT:%s*(%d+),%s*"([%w%-]+)",%s*"([^"]*)"')
		if cid and #list < 32 then list[#list+1] = {cid=cid, protocol=protocol, apn=apn} end
		local id, active = line:match("^%+CGACT:%s*(%d+),%s*([01])%s*$")
		if id then state[id] = active end
		local mode = line:match('^%+QCFG:%s*"usbnet",%s*(%d+)')
		if mode then usb = ({["1"]="ECM", ["2"]="MBIM", ["3"]="RNDIS", ["5"]="NCM"})[mode] end
	end
	for _, row in ipairs(list) do row.active = state[row.cid] end
	return {rows=list, usb=usb}
end

local function neighbors(raw)
	local rows = {}
	for line in raw:gmatch("[^\r\n]+") do
		local rat, freq, pci, a, b = line:match('^%+QENG:%s*"neighbourcell[^"]*",%s*"([%w%-]+)",%s*(%d+),%s*(%d+),%s*([%d%.%-]+),%s*([%d%.%-]+)')
		if rat and (rat == "LTE" or rat:match("^NR")) and #rows < 64 then
			local power, quality = tonumber(a), tonumber(b)
			-- Some firmware revisions report RSRQ before RSRP. Omit ambiguous readings.
			if power and quality and power > -40 and quality <= -40 then power, quality = quality, power end
			if not power or not quality or power < -160 or power > -40 or quality < -40 or quality > 20 then
				power, quality = nil, nil
			end
			rows[#rows+1] = {rat=rat, arfcn=freq, pci=pci, rsrp=power, rsrq=quality}
		end
	end
	return rows
end

local radio_keys = {mode_pref=true, lte_band="lte_band",nr5g_band="sa_band",nsa_nr5g_band="nsa_band"}
local function radio_options(m, raw)
	local result = {}
	for k, value in raw:gmatch("PREF ([%w_]+) ([A-Z0-9:]+)") do
		if radio_keys[k] then
			result[k] = {value=value, allowed=k ~= "mode_pref" and m[radio_keys[k]] or nil}
		end
	end
	return result
end

local function band_set(s)
	if not s or #s > 200 or not s:match("^%d[%d:]*$") or s:find("::") or s:match(":$") then return end
	local values, seen = {}, {}
	for v in s:gmatch("%d+") do
		if seen[v] or tonumber(v) < 1 or tonumber(v) > 299 or v:sub(1,1) == "0" then return end
		seen[v] = true
		values[#values+1] = v
	end
	table.sort(values)
	return table.concat(values, ":")
end

local function apply_cell(m)
	local key, value, old = http.formvalue("key"), http.formvalue("value") or "", http.formvalue("previous") or ""
	if (key ~= "lte" and key ~= "5g") or (old ~= "0" and not old:match("^1,%d+,%d+$")) or #old > 20 then
		return reply_error("请先读取锁定状态")
	end
	local freq, pci = value:match("^1,(%d+),(%d+)$")
	if value ~= "0" and (not freq or #freq > 7 or #pci > 4 or
		tonumber(freq) > (key == "lte" and 262143 or 3279165) or tonumber(pci) > (key == "lte" and 503 or 1007)) then
		return reply_error("请检查频点和 PCI 范围")
	end
	local raw = util.exec("/usr/bin/zx7981pm-webquery cell "..key.." "..value.." "..old.." "..m.at_port.." 2>/dev/null") or ""
	if switching() or raw:match("^CELL "..key.." ([%d,]+)%s*$") ~= value then
		return reply_error("未核实小区锁定状态，请重新读取后核对")
	end
	reply({ok=true,value=value})
end


local function apply_radio(m)
	local key, value, previous = http.formvalue("key"), http.formvalue("value"), http.formvalue("previous")
	if not radio_keys[key] or not previous or #previous > 256 or not previous:match("^[A-Z0-9:]+$") then
		return reply_error("请先读取当前网络设置")
	end
	if key == "mode_pref" then
		if not ({AUTO=true,LTE=true,NR5G=true,["LTE:NR5G"]=true})[value] then return reply_error("制式无效") end
	else
		if not band_set(value) then return reply_error("请至少选择一个有效频段") end
		local allowed = "/" .. (m[radio_keys[key]] or "") .. "/"
		for b in value:gmatch("%d+") do
			if not allowed:find("/"..b.."/",1,true) then return reply_error("超出模组支持的频段") end
		end
	end
	local raw = util.exec("/usr/bin/zx7981pm-webquery apply " .. key .. " " .. value .. " " .. previous .. " " .. m.at_port .. " 2>/dev/null") or ""
	if raw:match("^STALE") then return reply_error("模组设置已变化，请重新读取后再操作") end
	local after = radio_options(m, raw)[key]
	if switching() or not after or (after.value ~= value and
		(key == "mode_pref" or band_set(value) ~= band_set(after.value))) then
		return reply_error("未能验证模组设置，请刷新核对，勿连续提交")
	end
	reply({ok=true, value=after.value})
end

local function save_dial(uci, m)
	local get = http.formvalue
	local slot, enabled, pdp, cid = get("slot"), get("enabled"), get("pdp"), get("cid") or ""
	local apn, auth = get("apn") or "", get("auth")
	local user, pass = get("username") or "", get("password") or ""
	if (slot ~= "1" and slot ~= "2") or (enabled ~= "1" and enabled ~= "0") or
		not ({smart=true,ip=true,ipv6=true,ipv4v6=true})[pdp] then return reply_error("卡槽或拨号配置无效") end
	if cid ~= "" and (not cid:match("^[1-9]%d?$") or tonumber(cid)>20) then return reply_error("CID 需为 1 至 20 或留空") end
	if #apn > 100 or apn:find("[^%w_%.%-]") then return reply_error("APN 格式无效") end
	if not ({none=true,pap=true,chap=true,MsChapV2=true})[auth] and not (slot == "2" and auth == "") then
		return reply_error("鉴权方式无效")
	end
	for _, field in ipairs({user, pass}) do
		if #field > 64 or field:find("[^%w_%.@%+!#%%:%-]") then return reply_error("鉴权信息含不支持的字符或过长，请用高级设置") end
	end
	local suffix = slot == "2" and "2" or ""
	local values = {enable_dial=enabled,pdp_type=pdp,pdp_index=cid,
		["apn"..suffix]=apn,["auth"..suffix]=auth,["username"..suffix]=user}
	if pass ~= "" or get("clear") == "1" then values["password"..suffix]=pass end
	local changes = uci:changes("qmodem")
	if not changes or next(changes.qmodem or changes) then return reply_error("请先应用或撤销 QModem 待保存的更改") end
	local dirty = false
	for key, value in pairs(values) do
		if value ~= (m[key] or "") then
			local ok
			if value == "" then ok = uci:delete("qmodem",m[".name"],key)
			else ok = uci:set("qmodem",m[".name"],key,value) end
			if not ok then uci:revert("qmodem"); return reply_error("写入拨号参数失败") end
			dirty = true
		end
	end
	if dirty and (switching() or not uci:commit("qmodem")) then
		uci:revert("qmodem")
		return reply_error("配置未提交，请检查切卡状态并重新读取")
	end
	local fresh = web_modem(uci)
	if not fresh or fresh[".name"] ~= m[".name"] or fresh.at_port ~= m.at_port or fresh.name ~= m.name then return reply_error("模组已变化，请刷新") end
	for k,v in pairs(values) do
		if (fresh[k] or "") ~= v then return reply_error("保存后核对失败，请刷新") end
	end
	if enabled ~= (m.enable_dial or "0") then
		os.execute("/etc/init.d/qmodem_network reload >/dev/null 2>&1 &")
	end
	reply({ok=true, dial=dial_config(uci,fresh)})
end

function api_webconfig()
	http.header("Cache-Control","no-store")
	if switching() then return reply_error("切卡中，请稍后再试") end
	local uci = require("luci.model.uci").cursor()
	local m = web_modem(uci)
	if not m then return reply_error("未找到可用的模组和 AT 端口") end
	local action = http.formvalue("action")
	local id = table.concat({m[".name"],m.at_port,m.name or ""},"|")
	if action == "dial" then return reply({ok=true,id=id,model=m.name,dial=dial_config(uci,m)}) end
	if action ~= "radio" and http.formvalue("id") ~= id then return reply_error("模组已变化，请刷新") end
	if action == "contexts" or action == "neighbors" or action == "radio" then
		local raw = util.exec("/usr/bin/zx7981pm-webquery "..action.." 2>/dev/null") or ""
		if switching() or not raw:match("%S") then return reply_error("模组忙或不支持该查询，请稍后重试") end
		local result = {ok=true,id=id,model=m.name}
		if action == "contexts" then result.contexts = contexts(raw)
		elseif action == "neighbors" then result.rows = neighbors(raw)
		else
			result.radio, result.locks = radio_options(m,raw), {}
			for k,v in raw:gmatch("CELL (%w+) ([%d,]+)") do result.locks[k]=v end
		end
		return reply(result)
	end
	if http.formvalue("confirm") ~= "1" then return reply_error("请确认本次修改") end
	if action == "cell" then return apply_cell(m) end
	if action == "apply" then return apply_radio(m) end
	if action == "save" then return save_dial(uci,m) end
	if action == "redial" then
		local changes = uci:changes("qmodem")
		if not changes or next(changes.qmodem or changes) then return reply_error("请先处理 QModem 待保存的更改") end
		if m.enable_dial ~= "1" or uci:get("qmodem","main","enable_dial") ~= "1" then
			return reply_error("全局和当前模组均须开启自动拨号")
		end
		local cmd = "/etc/init.d/qmodem_network redial "..m[".name"].." >/dev/null 2>&1"
		if os.execute(cmd) ~= 0 then return reply_error("重拨请求失败，请查看拨号日志") end
		return reply({ok=true})
	end
	reply_error("未知操作")
end

local function mask_id(value)
	if type(value) == "string" and #value >= 14 and #value <= 22 and value:match("^%x+$") then
		return "•••• " .. value:sub(-4)
	end
end

-- Independent of SIM readiness, so firmware information is available even without a card.
local function web_profile(raw)
	local result, carriers = {}, {}
	for line in raw:gmatch("[^\r\n]+") do
		local fw = line:match("^FW ([%w%.%+_%-]+)$")
		if fw and #fw <= 80 and fw:find("%d") then result.firmware = fw end
		local clock = line:match('^%+CCLK:%s*"(%d%d/%d%d/%d%d,%d%d:%d%d:%d%d[+-]?%d*)"')
		if clock then result.clock = clock end
		local reg = line:match("^%+CEREG:%s*%d+,%s*(%d+)")
		local reg5 = line:match("^%+C5GREG:%s*%d+,%s*(%d+)")
		if reg then result.reg = tonumber(reg) end
		if reg5 then result.reg5 = tonumber(reg5) end
		if line:match("^%+QCAINFO:") or line:match("^%+GTCAINFO:") then
			local role, a, b = line:match(':%s*"?([PS]CC)%d*"?%s*,%s*(%d+)%s*,%s*(%d+)')
			if role and #carriers < 12 then
				local band = line:match('"([%w%-]+ BAND %d+)"')
				local freq = a
				if line:match("^%+GTCAINFO:") then
					-- GTCAINFO uses different positions for the PCC and SCC.
					local code = a
					freq = nil
					if role == "SCC" then
						code = b
						freq = line:match('SCC%d*"?%s*,%s*%d+,%s*%d+,%s*%d+,%s*(%d+)')
					end
					band = code:match("^50%d+$") and "n" .. code:sub(3) or nil
				end
				carriers[#carriers + 1] = {role = role, band = band, arfcn = freq}
			end
		end
	end
	if #carriers > 0 then result.carriers = carriers end
	return result
end

local queries = {profile=true, signal=true, version=true, sim=true, reg=true, reg5=true,
	operator=true, clock=true, qcell=true, gcell=true, qca=true, gca=true, storage=true, center=true, inbox=true}

function api_webquery()
	http.header("Cache-Control", "no-store")
	local name = http.formvalue("query")
	if not queries[name] then return reply_error("未知查询") end
	if switching() then return reply_error("切卡中，请稍后再试") end
	local suffix = name == "profile" and http.formvalue("nr") == "1" and " nr" or ""
	local raw = util.exec("/usr/bin/zx7981pm-webquery " .. name .. suffix .. " 2>/dev/null") or ""
	if switching() or not raw:match("%S") then return reply_error("模组忙或暂不支持此查询") end
	if name == "profile" then
		return reply({ok=true, profile=web_profile(raw)})
	elseif name == "inbox" then
		local sms = json.parse(raw)
		if type(sms) ~= "table" or type(sms.msg) ~= "table" then return reply_error("未能读取收件箱") end
		local rows = {}
		for _, v in ipairs(sms.msg) do
			if type(v) == "table" then
				rows[#rows+1] = {sender=v.sender, content=v.content, timestamp=v.timestamp,
					part=v.part, total=v.total, reference=v.reference}
			end
		end
		return reply({ok=true, messages=rows})
	end
	reply({ok=true, text=raw:sub(1, 8192)})
end

function api_webui()
	http.header("Cache-Control", "no-store")
	local uci = require("luci.model.uci").cursor()
	local m = web_modem(uci)
	if switching() then return reply({ok = true, state = "切卡中"}) end
	if not m then
		return reply({ok = true, modem_online = false, state = "未检测到模组 AT 端口"})
	end
	local result = {ok = true, model = m.name, port = m.at_port, pdp = m.pdp_type,
		manufacturer = m.manufacturer, dial = m.enable_dial,
		router_time = os.date("%Y-%m-%d %H:%M:%S")}
	local s = json.parse(util.exec(SIMSTAT .. " --cached 2>/dev/null") or "")
	local sample_age = type(s) == "table" and tonumber(s.ts) and (os.time() - tonumber(s.ts)) or nil
	if sample_age and sample_age >= 0 then
		-- A fresh timestamp alone only proves that simstat ran. Failed AT reads
		-- also update the cache, so require a recognized active-slot reply.
		local active_slot = ({["0"] = true, ["1"] = true})[tostring(s.slotval)]
		if tonumber(s.busy) == 0 then result.modem_online = sample_age <= 45 and active_slot == true end
		result.sample_age = sample_age
	end
	if type(s) ~= "table" or tonumber(s.busy) ~= 0 then
		result.state = type(s) == "table" and tonumber(s.busy) == 1 and "切卡中" or "等待读取模组"
		return reply(result)
	end
	local code = tonumber(s.code)
	local slot = ({["0"] = 1, ["1"] = 2})[tostring(s.slotval)]
	if not code or code == 101 or code == 102 or not slot then
		result.state = code == 101 and "卡槽待核对" or "正在确认卡槽"
		return reply(result)
	end
	result.slot = slot
	if code ~= 12 and not (code == 104 and tonumber(s.pin_code) == 12) then
		result.state = s.text or "SIM 未就绪"
		return reply(result)
	end
	result.state = code == 104 and "SIM 就绪，卡号待核验" or "SIM 正常"
	if code == 12 then
		result.device_hint, result.card_hint = mask_id(s.imei), mask_id(s.iccid)
	end
	result.apn = slot == 2 and m.apn2 and m.apn2 ~= "" and m.apn2 or m.apn
	result.runtime = web_runtime(m)
	result.sample = tonumber(s.ts)
	result.radio = {operator = s.operator, rat = s.rat, band = s.band, bw = s.bw,
		rsrp = s.rsrp, rsrq = s.rsrq, sinr = s.sinr, arfcn = s.arfcn, pci = s.pci,
		plmn = s.plmn, tac = s.tac, cellid = s.cellid, duplex = s.duplex,
		rssi = s.rssi, service = s.service, anchor = s.anchor, anchor_ids = s.anchor_ids}
	result.net = web_network(uci, m)
	if switching() then return reply({ok = true, state = "切卡中"}) end
	reply(result)
end

-- GET admin/modem/simslot_status
function api_status()
	http.header("Cache-Control", "no-store")
	local live = http.formvalue("live") == "1" and not switching()
	local out = util.exec(SIMSTAT .. (live and " --live" or " --cached") .. " 2>/dev/null") or ""
	local stat = nil
	if out:match("^%s*{") then
		stat = json.parse(out)
	end
	if type(stat) ~= "table" then
		if live then return reply_error("AT 端口忙，未获取新读数，请稍后再试") end
		stat = { busy = 0, code = "", text = "等待读取模组状态", slot = "", slotval = "" }
	end

	local task = read_json_file(SWITCH_JSON)
	local uci = require("luci.model.uci").cursor()
	local cfg = read_cfg(uci)
	local running = { checking = true, switching = true, connecting = true, restoring = true }
	if task and running[task.phase] and tonumber(stat.busy) ~= 1 then
		-- 进程异常退出后不能一直显示切换中。复查锁，避免采样时恰好启动任务。
		if switching() then
			stat = { busy = 1, code = "", text = "正在切换卡槽" }
		else
			task.phase, task.reason = "failed", "切换进程已中断，请检查卡槽和网络"
		end
	end

	-- simauto 开关未开时状态文件会被守护删掉, 这里显式给 enabled=0
	local auto_state = read_json_file(AUTO_JSON)
	if cfg.simauto ~= "1" then
		auto_state = nil
	end
	local cfg_state = read_json_file(CFG_JSON)

	local sys_year = tonumber((util.exec("date +%Y 2>/dev/null") or ""):match("%d%d%d%d")) or 0
	local upraw = fs.readfile("/proc/uptime") or ""
	local uptime = tonumber(upraw:match("^(%d+)")) or 0

	reply({
		ok = true,
		stat = stat,
		switch = task,
		cfg = cfg,
		auto = auto_state,
		simcfg = cfg_state,
		modem = read_modem_info(),
		sys = { year = sys_year, uptime = uptime },
	})
end

-- GET admin/modem/simslot_logs
function api_logs()
	reply({
		ok = true,
		auto = read_tail(AUTO_LOG, 30, 8192),
		simcfg = read_tail(CFG_LOG, 30, 8192),
		sim = read_tail(SIM_LOG, 30, 8192),
	})
end

-- POST admin/modem/simslot_set  slot=0|1
function api_simset()
	if switching() then return reply_error("切卡进行中，请稍后再试") end
	local slot = http.formvalue("slot")
	if slot ~= "0" and slot ~= "1" then
		reply_error("卡槽参数无效")
		return
	end

	local expected = http.formvalue("from")
	if expected ~= "0" and expected ~= "1" then
		return reply_error("请先通过 AT 查询当前卡槽")
	end
	if expected == slot then
		return reply_error("已经选择此卡槽，请刷新状态")
	end
	ensure_config()
	-- 配置由持锁脚本在验证后提交。响应仅表示任务已受理。
	local out = util.exec(SIMSWITCH .. " --start " .. slot .. " " .. expected .. " 2>/dev/null") or ""
	local id = out:match("^(%d+%-%d+)%s*$")
	if not id then return reply_error("已有切卡任务或启动失败，请刷新状态后重试") end
	reply({ ok = true, id = id, target = slot })
end

-- POST admin/modem/simslot_auto
function api_autosave()
	if switching() then return reply_error("切卡进行中，请稍后再试") end
	local simauto = http.formvalue("simauto")
	local down = tonumber(http.formvalue("simauto_down"))
	local s0 = http.formvalue("simauto_s0")
	local s1 = http.formvalue("simauto_s1")
	local sig0 = http.formvalue("simauto_sig0")
	local sig1 = http.formvalue("simauto_sig1")

	if simauto ~= "0" and simauto ~= "1" then
		reply_error("自动切卡开关参数无效")
		return
	end
	if not down or down ~= math.floor(down) or down < 2 or down > 20 then
		reply_error("掉线切卡周期必须在 2~20 之间")
		return
	end
	if simauto == "1" and s0 == "0" and s1 == "0" then
		return reply_error("请至少勾选一个参与自动切换的卡槽")
	end
	if (s0 ~= "0" and s0 ~= "1") or (s1 ~= "0" and s1 ~= "1") then
		reply_error("参与切卡的卡槽参数无效")
		return
	end
	local function check_sig(v, label)
		if v == nil then v = "" end
		if v == "" then return "" end
		local n = tonumber(v)
		if not n or n ~= math.floor(n) or n < -140 or n > -40 then
			reply_error(label .. " 信号阈值必须是 -140 ~ -40 的整数, 留空表示不启用")
			return nil
		end
		return tostring(n)
	end
	sig0 = check_sig(sig0, "卡槽1")
	if sig0 == nil then return end
	sig1 = check_sig(sig1, "卡槽2")
	if sig1 == nil then return end

	local uci = ensure_config()
	uci:set(SIM_CFG, SIM_SEC, "simauto", simauto)
	uci:set(SIM_CFG, SIM_SEC, "simauto_down", tostring(down))
	uci:set(SIM_CFG, SIM_SEC, "simauto_s0", s0)
	uci:set(SIM_CFG, SIM_SEC, "simauto_s1", s1)
	uci:set(SIM_CFG, SIM_SEC, "simauto_sig0", sig0)
	uci:set(SIM_CFG, SIM_SEC, "simauto_sig1", sig1)
	local ok, err = uci:commit(SIM_CFG)
	if ok == false then
		reply_error("保存配置失败: " .. tostring(err or ""))
		return
	end
	-- 守护进程每周期自己读 uci, 只需确保在跑
	os.execute("/etc/init.d/zx7981pm-simauto reload >/dev/null 2>&1 &")
	reply({ ok = true })
end

-- 规范化频段输入: "41, 78;n79" -> "41 78 79" (去重, 1~299)
local function norm_bands(str)
	local seen, out = {}, {}
	for b in tostring(str or ""):gsub("[nN,;:]+", " "):gmatch("%d+") do
		local v = tonumber(b)
		if v and v >= 1 and v <= 299 and not seen[v] then
			seen[v] = true
			out[#out + 1] = tostring(v)
		end
	end
	return table.concat(out, " ")
end

local function valid_hm(v)
	if type(v) ~= "string" then return false end
	local h, m = v:match("^(%d%d?):(%d%d)$")
	if not h or not m then return false end
	h, m = tonumber(h), tonumber(m)
	return h ~= nil and h >= 0 and h <= 23 and m >= 0 and m <= 59
end

-- POST admin/modem/simslot_cfg  slot, roam, n79, ft, ftband, ftstart, ftend
function api_cfgsave()
	if switching() then return reply_error("切卡进行中，请稍后再试") end
	local slot = http.formvalue("slot")
	if slot ~= "0" and slot ~= "1" then
		reply_error("卡槽参数无效")
		return
	end
	local roam = http.formvalue("roam") or ""
	local n79 = http.formvalue("n79") or ""
	local ft = http.formvalue("ft") or "0"
	local ftband = http.formvalue("ftband") or ""
	local ftstart = http.formvalue("ftstart") or "07:00"
	local ftend = http.formvalue("ftend") or "23:30"

	if roam ~= "" and roam ~= "0" and roam ~= "1" then
		reply_error("漫游参数无效")
		return
	end
	if n79 ~= "" and n79 ~= "0" and n79 ~= "1" then
		reply_error("n79 参数无效")
		return
	end
	if ft ~= "0" and ft ~= "1" then
		reply_error("定时锁频开关参数无效")
		return
	end
	ftband = norm_bands(ftband)
	if ft == "1" then
		if ftband == "" then
			reply_error("开启定时锁频时必须填写合法 NR 频段 (1~299, 如 41 78)")
			return
		end
		if not valid_hm(ftstart) then ftstart = "07:00" end
		if not valid_hm(ftend) then ftend = "23:30" end
	else
		if not valid_hm(ftstart) then ftstart = "07:00" end
		if not valid_hm(ftend) then ftend = "23:30" end
	end

	local uci = ensure_config()
	uci:set(SIM_CFG, SIM_SEC, "simcfg_roam_" .. slot, roam)
	uci:set(SIM_CFG, SIM_SEC, "simcfg_n79_" .. slot, n79)
	uci:set(SIM_CFG, SIM_SEC, "simcfg_ft_" .. slot, ft)
	uci:set(SIM_CFG, SIM_SEC, "simcfg_ftband_" .. slot, ftband)
	uci:set(SIM_CFG, SIM_SEC, "simcfg_ftstart_" .. slot, ftstart)
	uci:set(SIM_CFG, SIM_SEC, "simcfg_ftend_" .. slot, ftend)
	local ok, err = uci:commit(SIM_CFG)
	if ok == false then
		reply_error("保存配置失败: " .. tostring(err or ""))
		return
	end
	-- 立即下发一次 (脚本自持锁, 后台运行)
	os.execute(SIMCFG_BIN .. " apply >/dev/null 2>&1 &")
	reply({ ok = true })
end
