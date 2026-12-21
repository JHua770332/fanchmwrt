-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- 服务项管理 (高级设置 -> 服务项)
--
-- 页面:
--   admin/fwx_advance/service       服务项 (列表 + 运行状态 + 开机自启 + 启动/停止/重启)
-- 接口 (leaf, 不在菜单显示):
--   admin/fwx_advance/service_list  call  api_service_list  读取白名单服务状态 JSON
--   admin/fwx_advance/service_ctl   post  api_service_ctl   启停/自启控制 (POST + token, 由 post() 入口强制)

module("luci.controller.fwx_service", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local sys  = require "luci.sys"
local fs   = require "nixio.fs"

local INIT_DIR = "/etc/init.d"
local STATE_CACHE = "/tmp/.fwx_service_state"
local STATE_TTL = 3

-- 服务白名单: name 必须与 /etc/init.d/<name> 一致
-- group: modem/network/system ; critical: 仅允许重启, 禁止停止 (避免断网/失联)
local SERVICES = {
	{ name = "zx7981pm-fan",     group = "system",  desc = "CPU 智能温控风扇守护" },
	{ name = "zx7981pm-modem",   group = "modem",   desc = "5G 模组管理守护" },
	{ name = "zx7981pm-simauto", group = "modem",   desc = "SIM 卡自动切换守护" },
	{ name = "qmodem_init",      group = "modem",   desc = "QModem 模组初始化" },
	{ name = "qmodem_network",   group = "modem",   desc = "QModem 拨号与网络守护" },
	{ name = "qmodem_ttl",       group = "modem",   desc = "QModem TTL 修改" },
	{ name = "qmodem_reboot",    group = "modem",   desc = "QModem 定时重启" },
	{ name = "ubus-at-daemon",   group = "modem",   desc = "AT 命令服务守护" },
	{ name = "sms_forwarder",    group = "modem",   desc = "短信转发服务" },
	{ name = "fastnat",          group = "network", desc = "软件快速转发 (NAT 加速)" },
	{ name = "packet_steering",  group = "network", desc = "网络数据包转向优化" },
	{ name = "miniupnpd",        group = "network", desc = "UPnP 端口映射服务" },
	{ name = "ddns",             group = "network", desc = "动态域名 (DDNS) 服务" },
	{ name = "dnsmasq",          group = "network", desc = "DNS / DHCP 服务" },
	{ name = "odhcpd",           group = "network", desc = "IPv6 / DHCPv6 服务" },
	{ name = "wpad",             group = "network", desc = "WiFi 无线接入服务" },
	{ name = "firewall",         group = "network", desc = "防火墙服务", critical = true },
	{ name = "network",          group = "network", desc = "网络接口服务", critical = true },
	{ name = "fwx",              group = "system",  desc = "FanchmWrt 核心服务", critical = true },
	{ name = "uhttpd",           group = "system",  desc = "Web 管理界面 (HTTP)", critical = true },
	{ name = "rpcd",             group = "system",  desc = "RPC 接口守护进程", critical = true },
	{ name = "dropbear",         group = "system",  desc = "SSH 远程登录服务" },
	{ name = "cron",             group = "system",  desc = "定时任务服务" },
	{ name = "sysntpd",          group = "system",  desc = "NTP 时间同步服务" },
	{ name = "gpio_switch",      group = "system",  desc = "GPIO 按键 / 指示灯控制" },
	{ name = "log",              group = "system",  desc = "系统日志服务" },
	{ name = "ucitrack",         group = "system",  desc = "配置变更追踪服务" },
}

local GROUP_ORDER = { modem = 1, network = 2, system = 3 }

function index()
	entry({"admin", "fwx_advance", "service"}, template("fwx_service/service"), "服务项", 80).dependent = true
	entry({"admin", "fwx_advance", "service_list"}, call("api_service_list"), nil).leaf = true
	entry({"admin", "fwx_advance", "service_ctl"}, post("api_service_ctl"), nil).leaf = true
end

local function reply(tbl)
	http.header("Cache-Control", "no-store")
	http.prepare_content("application/json")
	http.write(json.stringify(tbl))
end

local function reply_ok(data)
	reply({ code = 2000, data = data })
end

local function reply_error(msg)
	reply({ code = 1, message = msg })
end

local function find_service(name)
	if type(name) ~= "string" or name == "" or name:find("[^%w_%-]") then
		return nil
	end
	for _, s in ipairs(SERVICES) do
		if s.name == name then
			return s
		end
	end
	return nil
end

local function init_path(name)
	return INIT_DIR .. "/" .. name
end

-- 与 /etc/rc.common enabled() 语义一致: /etc/rc.d/S<START>name 链接存在即为开机自启
local function is_enabled(name)
	local S = "/etc/rc.d/S" .. name
	if fs.access(S) then
		return true
	end
	-- START 带序号前缀 (S95ddns), 按后缀匹配兜底
	local found = false
	local dir = fs.dir("/etc/rc.d")
	if not dir then return false end
	local ok, err = pcall(function()
		for f in dir do
			if f:sub(1, 1) == "S" and f:sub(-#name) == name then
				found = true
				break
			end
		end
	end)
	if not ok then return false end
	return found
end

local function read_state_cache()
	local raw = fs.readfile(STATE_CACHE)
	if not raw then return {} end
	local tbl = json.parse(raw)
	if type(tbl) ~= "table" then return {} end
	local now = os.time()
	for k, v in pairs(tbl) do
		if type(v) ~= "table" or type(v.ts) ~= "number" or (now - v.ts) > STATE_TTL then
			tbl[k] = nil
		end
	end
	return tbl
end

local function write_state_cache(tbl)
	fs.writefile(STATE_CACHE, json.stringify(tbl))
end

-- 通过 /etc/init.d/<name> running 检测运行状态 (procd 服务有效)
local function probe_running(name, use_cache)
	local cache = use_cache and read_state_cache() or {}
	if use_cache and cache[name] then
		return cache[name].running == 1
	end
	local ok = sys.call(init_path(name) .. " running >/dev/null 2>&1")
	local running = (ok == 0)
	if use_cache then
		cache[name] = { ts = os.time(), running = running and 1 or 0 }
		write_state_cache(cache)
	end
	return running
end

local function service_item(s, use_cache)
	local present = fs.access(init_path(s.name)) and true or false
	local enabled = present and is_enabled(s.name) or false
	local running = false
	if present then
		running = probe_running(s.name, use_cache)
	end
	return {
		name    = s.name,
		desc    = s.desc,
		group   = s.group,
		critical = s.critical and true or false,
		present = present and 1 or 0,
		enabled = enabled and 1 or 0,
		running = running and 1 or 0,
	}
end

function api_service_list()
	local out = {}
	for _, s in ipairs(SERVICES) do
		out[#out + 1] = service_item(s, true)
	end
	table.sort(out, function(a, b)
		local ga, gb = GROUP_ORDER[a.group] or 9, GROUP_ORDER[b.group] or 9
		if ga ~= gb then return ga < gb end
		return a.name < b.name
	end)
	reply_ok({ services = out, ts = os.time() })
end

local VALID_ACTIONS = {
	start   = true,
	stop    = true,
	restart = true,
	reload  = true,
	enable  = true,
	disable = true,
}

function api_service_ctl()
	local name = http.formvalue("name") or ""
	local action = http.formvalue("action") or ""
	local svc = find_service(name)
	if not svc then
		reply_error("服务不存在或不允许操作")
		return
	end
	if not VALID_ACTIONS[action] then
		reply_error("不支持的操作")
		return
	end
	local path = init_path(name)
	if not fs.access(path) then
		reply_error("服务脚本不存在: " .. name)
		return
	end
	if svc.critical and action == "stop" then
		reply_error("该服务为关键服务，不允许停止，请使用重启")
		return
	end
	if action == "reload" then
		local body = fs.readfile(path) or ""
		if not body:find("reload") then
			reply_error("该服务不支持重载，请使用重启")
			return
		end
	end

	local code = sys.call(string.format("%s %s >/dev/null 2>&1", path, action))
	if code ~= 0 then
		reply_error(string.format("执行 %s 失败 (exit %s)", action, tostring(code)))
		return
	end

	-- 清理该服务运行状态缓存, 立即重新探测
	local cache = read_state_cache()
	cache[name] = nil
	write_state_cache(cache)

	local item = service_item(svc, false)
	reply_ok({ service = item, action = action })
end
