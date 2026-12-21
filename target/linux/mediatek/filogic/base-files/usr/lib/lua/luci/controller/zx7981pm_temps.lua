-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- ZX7981PM 温度汇总接口 (供仪表盘温度卡使用)
--
--   admin/dashboard_api/temp_all   GET  返回 { ok, ts, cpu, wifi, module }
--     cpu    CPU 温度 (℃, 读不到 -1)
--     wifi   WiFi 温度 (℃, 读不到 -1)
--     module 5G 模组温度 (℃, AT+QTEMP 缓存, 读不到 -1)
--
-- 数据来自 /usr/bin/zx7981pm-modtemp 的缓存 /tmp/zx7981pm-modtemp.cache,
-- 缓存过期时后台异步刷新 (不阻塞页面 3 秒轮询, 也不抢占 AT 口)。

module("luci.controller.zx7981pm_temps", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local fs   = require "nixio.fs"

local BIN   = "/usr/bin/zx7981pm-modtemp"
local CACHE = "/tmp/zx7981pm-modtemp.cache"
local TTL   = 12

function index()
	entry({"admin", "dashboard_api", "temp_all"}, call("api_temp_all"), nil).leaf = true
end

local function num(v)
	local n = tonumber(v)
	if not n or n <= 0 or n > 150 then return -1 end
	return math.floor(n + 0.5)
end

local function read_cache()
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
	if fs.access(BIN, "x") then
		os.execute(BIN .. " --refresh >/dev/null 2>&1 &")
	end
end

function api_temp_all()
	local c = read_cache()
	local now = os.time()
	local stale = (not c) or (now - (c.ts or 0) > TTL)
	if stale then
		refresh_async()
	end

	local resp = {
		ok = true,
		ts = c and c.ts or 0,
		cpu = c and c.cpu or -1,
		wifi = c and c.wifi or -1,
		module = c and c.module or -1,
	}

	-- 首次访问还没有缓存时, 直接快速读一下 CPU (纯 sysfs, 0 阻塞), 让页面别空着
	if resp.cpu < 0 then
		local t = (util.exec("for t in /sys/class/thermal/thermal_zone*/temp; do cat $t 2>/dev/null; echo; done 2>/dev/null") or "")
		for v in t:gmatch("%-?%d+") do
			local n = tonumber(v) or 0
			if n > 1000 then n = math.floor(n / 1000) end
			if n >= 20 and n <= 120 then resp.cpu = n; break end
		end
	end

	http.prepare_content("application/json")
	http.header("Cache-Control", "no-store")
	http.write(json.stringify(resp))
end
