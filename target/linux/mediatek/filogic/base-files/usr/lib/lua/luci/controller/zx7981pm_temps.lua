-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- ZX7981PM 温度汇总接口 (供仪表盘温度卡使用, 口径参考 Mwrt-c2000max 的 fancontrol devpop_temps)
--
--   admin/dashboard_api/temp_all   GET
--   返回:
--     {
--       ok = true, ts = <缓存时间>, now = <当前时间>,
--       cpu = <CPU 温度, 读不到 -1>,
--       module = <5G 模组温度 (AT+QTEMP 缓存), 读不到 -1>,
--       zones = [ { name = "CPU", temp = 45 }, ... ],        -- /sys/class/thermal/thermal_zone*
--       wifi  = [ { band = "2.4G", temp = 43 }, ... ],        -- /sys/class/ieee80211/phy*/temperature
--       fan   = { enabled = 1, mode = "auto", fan = 0, daemon = 1, on_temp = 65, off_temp = 50 }
--     }
--   读不到的字段: 数值 -1, 数组省略, fan 省略。
--
-- 数据来源:
--   1. /sys/class/thermal/thermal_zone*/temp + type   (纯 sysfs, 无 fork)
--   2. /sys/class/ieee80211/phy*/temperature          (mt76 提供时直接读; 另试 hwmon/temp1_input)
--      频段映射: 按 uci wireless 的 ifname -> wifi-device.band, 再按 netdev 名前缀兜底
--   3. /tmp/zx7981pm-modtemp.cache                    (/usr/bin/zx7981pm-modtemp 维护, 含 AT+QTEMP 模组温度)
--      缓存过期时后台异步刷新 (不阻塞页面 3 秒轮询, 也不抢占 AT 口)
--   4. /usr/sbin/zx7981pm-fanctl status               (风扇状态, 结果缓存 6 秒)

module("luci.controller.zx7981pm_temps", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local fs   = require "nixio.fs"

local BIN      = "/usr/bin/zx7981pm-modtemp"
local CACHE    = "/tmp/zx7981pm-modtemp.cache"
local FANCACHE = "/tmp/zx7981pm-temp-fan.cache"
local TTL      = 12
local FANTTL   = 6

function index()
	entry({"admin", "dashboard_api", "temp_all"}, call("api_temp_all"), nil).leaf = true
end

local function num(v)
	local n = tonumber(v)
	if not n or n <= 0 or n > 150 then return -1 end
	return math.floor(n + 0.5)
end

local function read_modcache()
	local raw = fs.readfile(CACHE) or ""
	local ts, cpu, wifi, mod = raw:match("^(%d+)|(%-?%d+)|(%-?%d+)|(%-?%d+)")
	if not ts then return nil end
	return {
		ts = tonumber(ts) or 0,
		cpu = num(cpu),
		wifi = num(wifi),
		module = num(mod),
	}
end

local function refresh_async()
	-- 可执行位丢失时 (base-files 权限问题) 退回用 sh 解释执行, 保证模组温度能刷新
	if fs.access(BIN, "x") then
		os.execute(BIN .. " --refresh >/dev/null 2>&1 &")
	elseif fs.access(BIN, "r") then
		os.execute("sh " .. BIN .. " --refresh >/dev/null 2>&1 &")
	end
end

---------------------------------------------------------------------------
-- thermal zones (与参考 fancontrol.lua devpop_temps 同口径)
---------------------------------------------------------------------------
local function read_zones()
	local zones, cpu = {}, -1
	for p in (fs.glob("/sys/class/thermal/thermal_zone*") or function() end) do
		local raw = tonumber((fs.readfile(p .. "/temp") or ""):match("%-?%d+"))
		if raw then
			local t = raw > 1000 and math.floor(raw / 1000 + 0.5) or raw
			if t > 0 and t <= 150 then
				local ty = (fs.readfile(p .. "/type") or ""):gsub("%s+$", "")
				local low = ty:lower()
				local name = (ty == "" or low:match("cpu") or low:match("soc")) and "CPU" or ty
				zones[#zones + 1] = { name = name, temp = t }
				if cpu < 0 and name == "CPU" then cpu = t end
			end
		end
	end
	if cpu < 0 and #zones > 0 then cpu = zones[1].temp end
	return zones, cpu
end

---------------------------------------------------------------------------
-- WiFi 频段温度
---------------------------------------------------------------------------
local function netdev_band(name)
	if not name then return nil end
	if name:match("^rai%d+$") then return "5G" end
	if name:match("^ra%d+$") then return "2.4G" end
	if name:match("^rax%d+$") then return "6G" end
	return nil
end

local function uci_ifname_band()
	local map = {}
	local ok, uci = pcall(require, "luci.model.uci")
	if not ok or not uci then return map end
	local c = uci.cursor()
	if not c then return map end
	local radio = {}
	c:foreach("wireless", "wifi-device", function(s)
		local b = (s.band or ""):lower()
		local bz = (b == "2g" or b == "11g" or b == "11b") and "2.4G"
			or (b == "5g" or b == "11a") and "5G"
			or (b == "6g") and "6G"
			or nil
		if bz and s[".name"] then radio[s[".name"]] = bz end
	end)
	c:foreach("wireless", "wifi-iface", function(s)
		local bz = radio[s.device or ""]
		if bz and s.ifname and s.ifname ~= "" then map[s.ifname] = bz end
	end)
	return map
end

local function read_temp_file(path)
	local raw = tonumber((fs.readfile(path) or ""):match("%-?%d+"))
	if not raw then return nil end
	local t = raw > 1000 and math.floor(raw / 1000 + 0.5) or raw
	if t > 0 and t <= 150 then return t end
	return nil
end

-- mt7915/mt76 温度: 新内核 (6.12) hwmon 直接挂在 phy 下 (phyN/hwmonX/temp1_input),
-- 老内核为 phyN/temperature; 都没有时扫描 /sys/class/hwmon 按 name 匹配无线芯片
-- 注意: nixio.fs.glob 只在每级目录都带通配符时可靠, 固定目录下的通配符不生效,
--       所以用 phy*/hwmon*/temp1_input 全局匹配后再从路径里取 phy 名
local function phy_hwmon_temps()
	local map = {}
	for h in (fs.glob("/sys/class/ieee80211/phy*/hwmon*/temp1_input") or function() end) do
		local phy = h:match("/(phy%d+)/hwmon%d+/temp1_input$")
		local t = read_temp_file(h)
		if phy and t and not map[phy] then map[phy] = t end
	end
	for h in (fs.glob("/sys/class/ieee80211/phy*/device/hwmon/hwmon*/temp1_input") or function() end) do
		local phy = h:match("/(phy%d+)/")
		local t = read_temp_file(h)
		if phy and t and not map[phy] then map[phy] = t end
	end
	return map
end

local function phy_temp(p, hwmap)
	local v = num((fs.readfile(p .. "/temperature") or ""):match("%-?%d+"))
	if v > 0 then return v end
	local phy = p:match("(phy%d+)$")
	if phy and hwmap and hwmap[phy] then return hwmap[phy] end
	return nil
end

local function hwmon_wifi_temp()
	local best
	for h in (fs.glob("/sys/class/hwmon/hwmon*/name") or function() end) do
		local name = (fs.readfile(h) or ""):lower()
		if name:match("mt7915") or name:match("mt76") or name:match("wifi") or name:match("wlan") then
			local t = read_temp_file((h:gsub("/name$", "/temp1_input")))
			if t and (not best or t > best) then best = t end
		end
	end
	return best
end

-- 由 iw phy <phy> info 的首个频率推断频段 (uci 没写 ifname / 无 netdev 时的可靠兜底)
local function iw_phy_band(phy)
	if not phy or not fs.access("/usr/sbin/iw", "x") then return nil end
	local out = util.exec("/usr/sbin/iw phy " .. phy .. " info 2>/dev/null") or ""
	local f = out:match("%*%s*(%d+)%.?%d*%s*MHz")
	local freq = tonumber(f)
	if not freq then return nil end
	if freq < 3000 then return "2.4G" end
	if freq < 5925 then return "5G" end
	return "6G"
end

local function read_wifi(modcache)
	local wifi, seen = {}, {}
	local bands = uci_ifname_band()
	local hwmap = phy_hwmon_temps()
	for p in (fs.glob("/sys/class/ieee80211/phy*") or function() end) do
		local t = phy_temp(p, hwmap)
		if t then
			local phy = p:match("(phy%d+)$")
			local band = nil
			for npath in (fs.glob(p .. "/device/net/*") or function() end) do
				local n = npath:match("([^/]+)$")
				if n then
					band = bands[n] or netdev_band(n)
					if band then break end
				end
			end
			band = band or iw_phy_band(phy)
			band = band or "WiFi"
			if not seen[band] then
				seen[band] = true
				wifi[#wifi + 1] = { band = band, temp = t }
			end
		end
	end
	-- phy 目录没读出时, 兜底扫 /sys/class/hwmon 里的 mt7915/mt76
	if #wifi == 0 then
		local ht = hwmon_wifi_temp()
		if ht then wifi[1] = { band = "WiFi", temp = ht } end
	end
	-- sysfs 读不到时退回 modtemp 缓存值 (整机一个温度)
	if #wifi == 0 and modcache and modcache.wifi > 0 then
		wifi[1] = { band = "WiFi", temp = modcache.wifi }
	end
	-- 固定按 2.4G / 5G / 6G / WiFi 顺序
	local order = { ["2.4G"] = 1, ["5G"] = 2, ["6G"] = 3, ["WiFi"] = 4 }
	table.sort(wifi, function(a, b) return (order[a.band] or 9) < (order[b.band] or 9) end)
	return wifi
end

---------------------------------------------------------------------------
-- 风扇状态 (zx7981pm-fanctl status, 缓存 6 秒)
---------------------------------------------------------------------------
local function read_fan()
	local now = os.time()
	local raw = fs.readfile(FANCACHE) or ""
	local ts, body = raw:match("^(%d+)\n(.*)$")
	if ts and body and body ~= "" and now - tonumber(ts) <= FANTTL then
		local ok, d = pcall(json.parse, body)
		if ok and type(d) == "table" then return d end
	end
	if not fs.access("/usr/sbin/zx7981pm-fanctl", "x") then return nil end
	local out = util.exec("/usr/sbin/zx7981pm-fanctl status 2>/dev/null") or ""
	out = out:gsub("%s+$", "")
	if out == "" then return nil end
	local ok, d = pcall(json.parse, out)
	if not (ok and type(d) == "table") then return nil end
	if fs.writefile then
		pcall(fs.writefile, FANCACHE, tostring(now) .. "\n" .. out)
	else
		local f = io.open(FANCACHE, "w")
		if f then f:write(tostring(now) .. "\n" .. out); f:close() end
	end
	return d
end

local function fan_out(d)
	if type(d) ~= "table" then return nil end
	local function i(v) local n = tonumber(v) or 0; return n ~= 0 and 1 or 0 end
	return {
		enabled  = i(d.enabled),
		mode     = tostring(d.mode or ""),
		fan      = d.fan == nil and -1 or i(d.fan),
		daemon   = i(d.daemon_running),
		on_temp  = tonumber(d.on_temp) or -1,
		off_temp = tonumber(d.off_temp) or -1,
	}
end

function api_temp_all()
	local c = read_modcache()
	local now = os.time()
	local stale = (not c) or (now - (c.ts or 0) > TTL)
	if stale then
		refresh_async()
	end

	local zones, zcpu = read_zones()
	local wifi = read_wifi(c)
	local cpu = zcpu
	if cpu < 0 and c and c.cpu > 0 then cpu = c.cpu end

	local resp = {
		ok     = true,
		ts     = c and c.ts or 0,
		now    = now,
		cpu    = cpu,
		module = (c and c.module > 0) and c.module or -1,
		fan    = fan_out(read_fan()),
	}
	if #zones > 0 then resp.zones = zones end
	if #wifi > 0 then resp.wifi = wifi end

	http.prepare_content("application/json")
	http.header("Cache-Control", "no-store")
	http.write(json.stringify(resp))
end
