-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- ZX7981PM 网络拓扑 (网络设置 -> 网络拓扑)
--
-- 页面:
--   admin/fwx_network/topo     网络拓扑 (拓扑图 + 实时刷新)
-- 接口 (leaf, 不在菜单显示):
--   admin/fwx_network/topo_data  call  api_topo_data   拓扑数据 JSON
--
-- 数据来源: /proc/net/route, ubus network.interface dump, ubus iwinfo,
--           /tmp/dhcp.leases, ubus luci-rpc getHostHints, /tmp/zx7981pm-simstat.cache,
--           以及 /sys/class/net/* 统计。全部只读, 不碰串口 / AT。

module("luci.controller.fwx_topo", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local fs   = require "nixio.fs"

local SIMSTAT_CACHE = "/tmp/zx7981pm-simstat.cache"
local CELLINFO = "/tmp/zx7981pm_cellinfo.json"

function index()
	entry({"admin", "fwx_network", "topo"}, template("fwx_topo/topo"), "网络拓扑", 15).dependent = true
	entry({"admin", "fwx_network", "topo_data"}, call("api_topo_data"), nil).leaf = true
end

-- ---------------------------------------------------------------------------
local function rd(path)
	return fs.readfile(path) or ""
end

local function num(s)
	if s == nil then return nil end
	return tonumber(tostring(s):match("^%s*(-?%d+%.?%d*)"))
end

local function split(s, sep)
	local out = {}
	if not s then return out end
	for part in tostring(s):gmatch("[^" .. sep .. "]+") do
		out[#out + 1] = part
	end
	return out
end

-- /proc/net/route 默认路由 (metric 最小)
local function default_route()
	local best, dev, gw = nil, "", ""
	for line in rd("/proc/net/route"):gmatch("[^\r\n]+") do
		local ifn, dst, g, _, _, _, metric, mask = line:match("^(%S+)%s+(%x+)%s+(%x+)%s+(%x+)%s+(%S+)%s+(%S+)%s+(%d+)%s+(%x+)")
		if ifn and dst == "00000000" and mask == "00000000" then
			local m = tonumber(metric) or 0
			if not best or m < best then
				best = m
				dev = ifn
				if g and #g == 8 then
					gw = string.format("%d.%d.%d.%d", tonumber(g:sub(7, 8), 16), tonumber(g:sub(5, 6), 16), tonumber(g:sub(3, 4), 16), tonumber(g:sub(1, 2), 16))
				end
			end
		end
	end
	return dev, gw
end

local function ifaces()
	local ok, ubus = pcall(require, "ubus")
	if not ok then return {} end
	local c = ubus.connect()
	if not c then return {} end
	local okd, d = pcall(c.call, c, "network.interface", "dump", {})
	pcall(c.close, c)
	if not okd or type(d) ~= "table" then return {} end
	return d.interface or {}
end

local function find_iface(list, dev, name)
	for _, i in ipairs(list) do
		if i.up and ((name and i.interface == name) or (dev and (i.l3_device == dev or i.device == dev))) then
			return i
		end
	end
end

local function iface_ip(i)
	if not i then return "" end
	local a = i["ipv4-address"]
	if type(a) == "table" and a[1] then return tostring(a[1].address or "") end
	return ""
end

-- 端口速率: 两次采样之间的字节差, 状态落 /tmp
local function net_rate(dev)
	if not dev or dev == "" then return 0, 0 end
	local base = "/sys/class/net/" .. dev .. "/statistics/"
	local rx, tx = num(rd(base .. "rx_bytes")), num(rd(base .. "tx_bytes"))
	if not rx or not tx then return 0, 0 end
	local up = num((rd("/proc/uptime") or ""):match("^([%d%.]+)")) or 0
	local path = "/tmp/.zx7981pm-topo-rate"
	local pd, pu, prx, ptx, prb, ptb = (rd(path) or ""):match("^(%S+) ([%d%.]+) (%d+) (%d+) (%d+) (%d+)")
	local rb, tb = 0, 0
	if pd == dev then
		local dt = up - (tonumber(pu) or 0)
		if dt >= 0.5 and dt <= 60 then
			rb = math.max(0, math.floor((rx - (tonumber(prx) or rx)) / dt))
			tb = math.max(0, math.floor((tx - (tonumber(ptx) or tx)) / dt))
		else
			rb, tb = tonumber(prb) or 0, tonumber(ptb) or 0
			if dt < 0 or dt > 60 then rb, tb = 0, 0 end
		end
		if dt < 0.5 then return rb, tb end
	end
	local f = io.open(path, "w")
	if f then
		f:write(string.format("%s %.2f %.0f %.0f %.0f %.0f\n", dev, up, rx, tx, rb, tb))
		f:close()
	end
	return rb, tb
end

-- 端口: ZX7981PM 为 MT7531 DSA, 端口名 lan2/lan3/wan (02_network: lan2 lan3 + wan)
local function read_ports(uci, iface_list)
	local out = {}
	local seen = {}
	local function stat(n)
		local base = "/sys/class/net/" .. n
		local car = (rd(base .. "/carrier") or ""):match("1") ~= nil
		local spd = num(rd(base .. "/speed")) or 0
		return car, spd
	end
	local function add(name, role)
		if seen[name] then return end
		seen[name] = true
		local up, spd = stat(name)
		out[#out + 1] = { name = name, role = role, up = up, speed = spd }
	end
	-- 收集 lan/wan 接口成员名 (DSA 端口 / bridge 成员)
	local function each_port(v, role)
		if type(v) == "table" then
			for _, n in ipairs(v) do if type(n) == "string" then add(n, role) end end
		elseif type(v) == "string" then
			for n in v:gmatch("%S+") do add(n, role) end
		end
	end
	local lanif = uci:get("network", "lan", "ifname")
	if lanif then
		each_port(lanif, "LAN")
	else
		-- DSA 默认: 从 /sys/class/net 找 lan* (按数字排序)
		local lan = {}
		for n in (fs.dir("/sys/class/net") or function() end) do
			if n:match("^lan%d+$") then lan[#lan + 1] = n end
		end
		table.sort(lan, function(a, b)
			return tonumber(a:match("%d+")) < tonumber(b:match("%d+"))
		end)
		for _, n in ipairs(lan) do add(n, "LAN") end
	end
	local wanif = uci:get("network", "wan", "ifname")
	if wanif then each_port(wanif, "WAN")
	elseif fs.access("/sys/class/net/wan") then add("wan", "WAN") end
	return out
end

-- 无线接口清单: 优先 ubus iwinfo devices, 没有则从 uci wireless 的 wifi-iface 取 ifname
local function wl_ifnames(uci, c)
	local names = {}
	if c then
		local ok1, devs = pcall(c.call, c, "iwinfo", "devices", {})
		if ok1 and type(devs) == "table" and type(devs.devices) == "table" and #devs.devices > 0 then
			return devs.devices
		end
	end
	if uci then
		uci:foreach("wireless", "wifi-iface", function(s)
			if s.mode == "ap" and s.ifname and s.ifname ~= "" then
				names[#names + 1] = s.ifname
			end
		end)
	end
	if #names == 0 then
		names = { "phy0-ap0", "phy1-ap0" }
	end
	return names
end

-- 无线: ubus iwinfo 列出 phy 设备
local function read_wireless(uci)
	local out = { bands = {}, sta = 0 }
	local ok, ubus = pcall(require, "ubus")
	local c = ok and ubus.connect() or nil
	if not c then return out end
	local names = wl_ifnames(uci, c)
	if #names == 0 then
		pcall(c.close, c)
		return out
	end
	for _, n in ipairs(names) do
		local okinfo, info = pcall(c.call, c, "iwinfo", "info", { device = n })
		if okinfo and type(info) == "table" then
			local freq = tonumber(info.frequency) or 0
			local g = freq / 1000
			local band
			if g >= 2 and g < 3 then band = "2.4G"
			elseif g >= 5 and g < 6 then band = "5G"
			elseif g >= 6 then band = "6G"
			else band = tostring(n) end
			local ssid = info.ssid
			if type(ssid) ~= "string" or ssid == "" or ssid == "unknown" then ssid = "" end
			-- 对应 uci wifi-iface 的 ssid (运行时 info 读不到时兜底)
			if ssid == "" then
				uci:foreach("wireless", "wifi-iface", function(s)
					if s.mode == "ap" and (s.device == n or s.ifname == n) and s.ssid and s.ssid ~= "" then
						ssid = s.ssid
						return false
					end
				end)
			end
			local entry = {
				device = n,
				band = band,
				ssid = ssid,
				channel = tonumber(info.channel) or 0,
				htmode = tostring(info.htmode or ""),
				encryption = tostring(info.encryption or ""),
				clients = 0,
			}
			local okas, al = pcall(c.call, c, "iwinfo", "assoclist", { device = n })
			if okas and type(al) == "table" and type(al.results) == "table" then
				entry.clients = #al.results
				out.sta = out.sta + #al.results
			end
			out.bands[#out.bands + 1] = entry
		end
	end
	pcall(c.close, c)
	table.sort(out.bands, function(a, b)
		local rank = { ["2.4G"] = 1, ["5G"] = 2, ["6G"] = 3 }
		return (rank[a.band] or 9) < (rank[b.band] or 9)
	end)
	return out
end

-- 终端列表: /tmp/dhcp.leases + 主机名 hints + 无线关联
local function read_clients()
	local out = {}
	local bymac = {}
	local function add(mac, ip, name, conn)
		mac = tostring(mac or ""):lower()
		if mac == "" or bymac[mac] then return end
		local e = { mac = mac, ip = ip or "", name = name or "", conn = conn or "wired" }
		bymac[mac] = e
		out[#out + 1] = e
	end
	-- dhcp 租约
	for line in rd("/tmp/dhcp.leases"):gmatch("[^\r\n]+") do
		local ts, mac, ip, name = line:match("^(%d+)%s+(%S+)%s+(%S+)%s+(%S+)")
		if mac then
			add(mac, ip, (name ~= "*" and name or ""), "wired")
		end
	end
	-- 无线关联 (iwinfo assoclist): 覆盖 conn=wifi, 并补充租约里没有的
	local ok, ubus = pcall(require, "ubus")
	local c = ok and ubus.connect() or nil
	if c then
		local uci = require("luci.model.uci").cursor()
		local names = wl_ifnames(uci, c)
		for _, n in ipairs(names) do
			local ok2, al = pcall(c.call, c, "iwinfo", "assoclist", { device = n })
			if ok2 and type(al) == "table" and type(al.results) == "table" then
				for _, st in ipairs(al.results) do
					local mac = tostring(st.mac or ""):lower()
					if mac ~= "" and bymac[mac] then
						bymac[mac].conn = "wifi"
						bymac[mac].signal = tonumber(st.signal) or nil
					elseif mac ~= "" then
						add(mac, "", "", "wifi")
						bymac[mac].signal = tonumber(st.signal) or nil
					end
				end
			end
		end
		pcall(c.close, c)
	end
	-- 主机名 hints
	local hh = util.ubus("luci-rpc", "getHostHints", {}) or {}
	for mac, h in pairs(hh) do
		local e = bymac[tostring(mac):lower()]
		if e then
			if (e.name or "") == "" and type(h.name) == "string" then e.name = h.name end
			if (e.ip or "") == "" and type(h.ipaddrs) == "table" and h.ipaddrs[1] then
				e.ip = tostring(h.ipaddrs[1])
			end
		end
	end
	table.sort(out, function(a, b)
		if a.conn ~= b.conn then return a.conn == "wifi" end
		return tostring(a.ip) < tostring(b.ip)
	end)
	return out
end

-- 5G 模组/蜂窝信息: 只读缓存
local function read_cell()
	local r = { present = false }
	-- 模组配置
	local uci = require("luci.model.uci").cursor()
	local name = uci:get("qmodem", "@modem-device[0]", "name") or ""
	local net = uci:get("qmodem", "@modem-device[0]", "network") or ""
	local atport = uci:get("qmodem", "@modem-device[0]", "at_port") or ""
	if name == "" then
		-- 检查 AT 口是否存在
		if not fs.access(atport ~= "" and atport or "/dev/ttyUSB3") then
			return r
		end
	end
	r.present = true
	r.model = name
	r.network = net
	r.at_port = atport
	-- simstat 缓存: ts|sel|json
	local raw = rd(SIMSTAT_CACHE)
	if raw ~= "" then
		local ts, sel, j = raw:match("^(%d+)|([^|]*)|(.+)$")
		local st = j and json.parse(j) or nil
		if type(st) == "table" then
			r.operator = st.operator or ""
			r.rat = st.rat or ""
			r.band = st.band or ""
			r.rsrp = tonumber(st.rsrp) or nil
			r.rsrq = tonumber(st.rsrq) or nil
			r.sinr = tonumber(st.sinr) or nil
			r.imei = st.imei or ""
			r.iccid = st.iccid or ""
			r.sim = st.text or ""
			r.run = tonumber(st.run) or 0
			r.ts = tonumber(ts) or 0
			r.slot = st.slot or ""
		end
	end
	-- 小区信息
	local ci = json.parse(rd(CELLINFO) or "")
	if type(ci) == "table" then
		local sv = type(ci.serving) == "table" and ci.serving or {}
		if not r.rsrp then r.rsrp = tonumber(sv.rsrp) or nil end
		if not r.rsrq then r.rsrq = tonumber(sv.rsrq) or nil end
		if not r.sinr then r.sinr = tonumber(sv.sinr) or nil end
		if (not r.rat or r.rat == "") and sv.rat then r.rat = tostring(sv.rat) end
		if (not r.band or r.band == "") and sv.band then r.band = tostring(sv.band) end
		if not r.arfcn then r.arfcn = tonumber(sv.arfcn) or nil end
	end
	return r
end

-- 上游出口类型
local function egress_info(uci, iface_list)
	local dev, gw = default_route()
	local e = { dev = dev or "", gw = gw or "", iface = "", ip = "", proto = "", kind = "none", rx_bps = 0, tx_bps = 0 }
	if e.dev == "" then return e end
	local ifc = find_iface(iface_list, e.dev, nil)
	if ifc then
		e.iface = ifc.interface or ""
		e.ip = iface_ip(ifc)
		e.proto = ifc.proto or ""
	end
	if e.dev:match("^wwan") or e.dev:match("^wwan%d") or e.dev:match("^usb") or (e.proto == "qmi" or e.proto == "dhcp" or e.proto == "wwan") and (e.iface:match("wwan") or e.iface:match("^2_")) then
		e.kind = "cell"
	elseif e.dev:match("^wlan") or e.dev:match("^phy") then
		e.kind = "wifi"
	else
		e.kind = "wired"
	end
	-- 5G 模组 qmi 接口名: 若 iface 是 qmodem 生成的 (如 2_1) 也当 cell
	if e.kind ~= "cell" then
		local proto = uci:get("network", e.iface, "proto") or ""
		if proto == "qmi" or proto == "wwan" then e.kind = "cell" end
	end
	e.rx_bps, e.tx_bps = net_rate(e.dev)
	return e
end

function api_topo_data()
	local uci = require("luci.model.uci").cursor()
	local iface_list = ifaces()
	local eg = egress_info(uci, iface_list)

	local lan_ip = uci:get("network", "lan", "ipaddr") or ""
	if type(lan_ip) == "table" then lan_ip = lan_ip[1] end
	local lan_mask = uci:get("network", "lan", "netmask") or "255.255.255.0"
	if lan_ip == "" then
		local li = find_iface(iface_list, nil, "lan")
		lan_ip = iface_ip(li)
	end

	local wl = read_wireless(uci)
	local clients = read_clients()

	local resp = {
		ok = true,
		ts = os.time(),
		model = "ZX7981PM",
		hostname = (rd("/proc/sys/kernel/hostname") or ""):gsub("%s+$", ""),
		lan = {
			ip = lan_ip,
			mask = lan_mask,
			ssid24 = "",
			ssid5 = "",
			ch24 = 0,
			ch5 = 0,
			clients_wifi = wl.sta,
		},
		wireless = wl.bands,
		ports = read_ports(uci, iface_list),
		egress = eg,
		cell = read_cell(),
		clients = clients,
		counts = {
			wired = 0,
			wifi = 0,
			total = #clients,
		},
	}
	for _, cl in ipairs(clients) do
		if cl.conn == "wifi" then resp.counts.wifi = resp.counts.wifi + 1
		else resp.counts.wired = resp.counts.wired + 1 end
	end
	for _, b in ipairs(wl.bands) do
		if b.band == "2.4G" and resp.lan.ssid24 == "" then
			resp.lan.ssid24 = b.ssid
			resp.lan.ch24 = b.channel
		elseif b.band == "5G" and resp.lan.ssid5 == "" then
			resp.lan.ssid5 = b.ssid
			resp.lan.ch5 = b.channel
		end
	end

	http.prepare_content("application/json")
	http.header("Cache-Control", "no-store")
	http.write(json.stringify(resp))
end
