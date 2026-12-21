-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- ZX7981PM 网络拓扑 (网络设置 -> 网络拓扑)
--
-- 页面:
--   admin/fwx_network/topo      网络拓扑 (参考 MWRT 全屏拓扑覆盖层)
-- 接口 (leaf, 不在菜单显示):
--   admin/fwx_network/topo_data call  api_topo_data   拓扑数据 JSON (v1 契约)
--
-- 输出契约与参考固件一致 (字段缺失用 null 占位, 自带序列化 TOPO.enc),
-- 数据源全部只读 /proc /sys /tmp 缓存 + ubus + uci, 绝不碰串口 / AT。
-- 在线设备口径: /tmp/dhcp.leases + ubus iwinfo assoclist + ubus luci-rpc getHostHints。

module("luci.controller.fwx_topo", package.seeall)

local http = require "luci.http"

local SIMSTAT_CACHE = "/tmp/zx7981pm-simstat.cache"
local CELLINFO = "/tmp/zx7981pm_cellinfo.json"
local RATE_FILE = "/tmp/.zx7981pm-topo-rate"

function index()
	entry({"admin", "fwx_network", "topo"}, template("fwx_topo/topo"), "网络拓扑", 15).dependent = true
	entry({"admin", "fwx_network", "topo_data"}, call("api_topo_data"), nil).leaf = true
end

-- ============================================================================
-- 序列化与类型工具 (与参考固件 TOPO 表同口径: nil/T_NULL -> null, T_ARR -> [])
-- ============================================================================
local TOPO = {}
local T_NULL = setmetatable({}, { __tostring = function() return "null" end })
local T_ARR = setmetatable({}, { __mode = "k" })

function TOPO.arr(t) T_ARR[t] = true; return t end

function TOPO.rd(p)
	local f = io.open(p, "r")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

function TOPO.num(s)
	if s == nil then return nil end
	return tonumber(tostring(s):match("^%s*(-?%d+%.?%d*)"))
end

-- 校验 UTF-8: 非法字节换成 U+FFFD; maxb 非空时按字节截断且不切断字符
function TOPO.u8(s, maxb)
	s = tostring(s)
	if not s:find("[\128-\255]") then
		if maxb and #s > maxb then return s:sub(1, maxb) end
		return s
	end
	local out, i, n, nb = {}, 1, #s, 0
	while i <= n do
		local c = s:byte(i)
		local len = nil
		if c < 0x80 then len = 1
		elseif c >= 0xC2 and c <= 0xDF then len = 2
		elseif c >= 0xE0 and c <= 0xEF then len = 3
		elseif c >= 0xF0 and c <= 0xF4 then len = 4 end
		local ok = len ~= nil
		if ok and len > 1 then
			if i + len - 1 > n then
				ok = false
			else
				for k = 1, len - 1 do
					local d = s:byte(i + k)
					if d < 0x80 or d > 0xBF then ok = false; break end
				end
				if ok then
					local c2 = s:byte(i + 1)
					if (c == 0xE0 and c2 < 0xA0) or (c == 0xED and c2 > 0x9F)
					   or (c == 0xF0 and c2 < 0x90) or (c == 0xF4 and c2 > 0x8F) then ok = false end
				end
			end
		end
		local piece
		if ok then piece = s:sub(i, i + len - 1); i = i + len
		else piece = "\239\191\189"; i = i + 1 end
		if maxb and nb + #piece > maxb then break end
		out[#out + 1] = piece
		nb = nb + #piece
	end
	return table.concat(out)
end

-- 自带序列化: luci.jsonc 会把 nil 字段丢掉、把空对象写成 [], 不符合契约
function TOPO.enc(v)
	if v == nil or v == T_NULL then return "null" end
	local t = type(v)
	if t == "boolean" then return v and "true" or "false" end
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		if v == math.floor(v) and math.abs(v) < 2 ^ 53 then return string.format("%.0f", v) end
		return string.format("%.1f", v)
	end
	if t == "string" then
		return '"' .. TOPO.u8(v):gsub('[%c"\\]', function(c)
			if c == '"' then return '\\"' elseif c == "\\" then return "\\\\"
			elseif c == "\n" then return "\\n" elseif c == "\r" then return "\\r" elseif c == "\t" then return "\\t" end
			return string.format("\\u%04x", c:byte())
		end) .. '"'
	end
	if t == "table" then
		if v.__raw then return v.__raw end
		local out = {}
		if T_ARR[v] then
			for i = 1, #v do out[#out + 1] = TOPO.enc(v[i]) end
			return "[" .. table.concat(out, ",") .. "]"
		end
		local keys = {}
		for k in pairs(v) do keys[#keys + 1] = k end
		table.sort(keys)
		for _, k in ipairs(keys) do out[#out + 1] = TOPO.enc(tostring(k)) .. ":" .. TOPO.enc(v[k]) end
		return "{" .. table.concat(out, ",") .. "}"
	end
	return "null"
end

function TOPO.nz(v)
	if v == nil then return T_NULL end
	return v
end

-- 机型: 前端 router3d 图用 "max" (ZX7981PM 使用 max.png 机型图, 标签由前端映射为 ZX7981PM)
function TOPO.model()
	return "max"
end

function TOPO.hex_ip(h)
	if not h or #h ~= 8 then return "" end
	return string.format("%d.%d.%d.%d", tonumber(h:sub(7, 8), 16), tonumber(h:sub(5, 6), 16), tonumber(h:sub(3, 4), 16), tonumber(h:sub(1, 2), 16))
end

-- 默认路由(metric 最小): 出口口 + 网关
function TOPO.default_route()
	local best, dev, gw = nil, "", ""
	for line in (TOPO.rd("/proc/net/route") or ""):gmatch("[^\r\n]+") do
		local ifn, dst, g, _, _, _, metric, mask = line:match("^(%S+)%s+(%x+)%s+(%x+)%s+(%x+)%s+(%S+)%s+(%S+)%s+(%d+)%s+(%x+)")
		if ifn and dst == "00000000" and mask == "00000000" then
			local m = tonumber(metric) or 0
			if not best or m < best then best, dev, gw = m, ifn, TOPO.hex_ip(g) end
		end
	end
	return dev, gw
end

-- ============================================================================
-- 无线 / 在线设备
-- ============================================================================
local function fq_band(freq)
	local g = (tonumber(freq) or 0) / 1000
	if g >= 2 and g < 3 then return "2.4G" end
	if g >= 5 and g < 6 then return "5G" end
	if g >= 6 then return "6G" end
	return nil
end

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
	if #names == 0 then names = { "phy0-ap0", "phy1-ap0" } end
	return names
end

local function wl_guest(uci, dev)
	local g = false
	if uci then
		uci:foreach("wireless", "wifi-iface", function(s)
			if s.mode == "ap" and (s.ifname == dev or s.device == dev) then
				if s.isolate == "1" or s.network == "guest" or s.ssid == "guest" then g = true end
			end
		end)
	end
	return g
end

-- 无线 AP 列表 + 关联终端 (ubus iwinfo)
local function read_wireless(uci)
	local out = { aps = {}, sta = {} }
	local ok, ubus = pcall(require, "ubus")
	local c = ok and ubus.connect() or nil
	if not c then return out end
	local names = wl_ifnames(uci, c)
	for _, n in ipairs(names) do
		local okinfo, info = pcall(c.call, c, "iwinfo", "info", { device = n })
		if okinfo and type(info) == "table" then
			local band = fq_band(info.frequency) or (n:match("phy0") and "2.4G" or "5G")
			local ssid = info.ssid
			if type(ssid) ~= "string" or ssid == "" or ssid == "unknown" then ssid = "" end
			if ssid == "" and uci then
				uci:foreach("wireless", "wifi-iface", function(s)
					if s.mode == "ap" and (s.device == n or s.ifname == n) and s.ssid and s.ssid ~= "" then
						ssid = s.ssid
						return false
					end
				end)
			end
			local ap = {
				ifname = n, band = band, ssid = ssid,
				bssid = type(info.bssid) == "string" and info.bssid:lower() or T_NULL,
				channel = tonumber(info.channel) or T_NULL,
				htmode = type(info.htmode) == "string" and info.htmode or T_NULL,
				guest = wl_guest(uci, n), sta = {},
			}
			local okas, al = pcall(c.call, c, "iwinfo", "assoclist", { device = n })
			if okas and type(al) == "table" and type(al.results) == "table" then
				for _, st in ipairs(al.results) do
					if type(st) == "table" and type(st.mac) == "string" then
						local rx = type(st.rx) == "table" and tonumber(st.rx.rate) or nil
						local tx = type(st.tx) == "table" and tonumber(st.tx.rate) or nil
						local srec = {
							mac = st.mac:lower(),
							rssi = tonumber(st.signal) or T_NULL,
							band = band, port = n,
							guest = ap.guest,
							tx_rate = tx and math.floor(tx / 1000 + 0.5) or T_NULL,
							rx_rate = rx and math.floor(rx / 1000 + 0.5) or T_NULL,
						}
						ap.sta[#ap.sta + 1] = srec
						out.sta[#out.sta + 1] = srec
					end
				end
			end
			if ssid ~= "" or #ap.sta > 0 then
				out.aps[#out.aps + 1] = ap
			end
		end
	end
	pcall(c.close, c)
	return out
end

-- 在线设备清单 (契约字段: mac/ip/name/type/port/band/rssi/tx_rate/rx_rate/online_s/vendor/guest)
function TOPO.clients(uci)
	local wl = read_wireless(uci)
	local now = os.time()
	local bymac, list = {}, {}
	local function add(mac, ip, name, ctype)
		mac = tostring(mac or ""):lower()
		if mac == "" or bymac[mac] then return bymac[mac] end
		local e = { mac = mac, ip = ip or "", name = name or "", type = ctype or "wired", port = T_NULL,
			band = ctype == "wifi" and "2.4G" or "wired", rssi = T_NULL, tx_rate = T_NULL, rx_rate = T_NULL,
			online_s = T_NULL, vendor = T_NULL, guest = false }
		bymac[mac] = e
		list[#list + 1] = e
		return e
	end
	-- dhcp 租约
	for line in (TOPO.rd("/tmp/dhcp.leases") or ""):gmatch("[^\r\n]+") do
		local ts, mac, ip, name = line:match("^(%d+)%s+(%S+)%s+(%S+)%s+(%S+)")
		if mac then
			local e = add(mac, ip, (name ~= "*" and name or ""), "wired")
			if e then
				local t = tonumber(ts)
				if t and t > 0 and now >= t then e.online_s = now - t end
			end
		end
	end
	-- 无线关联覆盖
	for _, st in ipairs(wl.sta) do
		local e = bymac[st.mac] or add(st.mac, "", "", "wifi")
		if e then
			e.type = "wifi"
			e.band = st.band
			e.port = st.port
			e.guest = st.guest
			if st.rssi ~= T_NULL then e.rssi = st.rssi end
			if st.tx_rate ~= T_NULL then e.tx_rate = st.tx_rate end
			if st.rx_rate ~= T_NULL then e.rx_rate = st.rx_rate end
		end
	end
	-- 主机名 / IP / 厂商 补全
	local hh = require("luci.util").ubus("luci-rpc", "getHostHints", {}) or {}
	for mac, h in pairs(hh) do
		local e = bymac[tostring(mac):lower()]
		if e and type(h) == "table" then
			if e.name == "" and type(h.name) == "string" then e.name = h.name end
			if e.ip == "" and type(h.ipaddrs) == "table" and h.ipaddrs[1] then e.ip = tostring(h.ipaddrs[1]) end
			if e.vendor == T_NULL and type(h.vendor) == "string" and h.vendor ~= "" then e.vendor = h.vendor end
		end
	end
	-- 排序: 无线在前, 按 IP 数值再 MAC
	local function ipkey(ip)
		local a, b, c, d = tostring(ip or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
		if not a then return 1e12 end
		return tonumber(a) * 16777216 + tonumber(b) * 65536 + tonumber(c) * 256 + tonumber(d)
	end
	table.sort(list, function(x, y)
		if x.type ~= y.type then return x.type == "wifi" end
		local kx, ky = ipkey(x.ip), ipkey(y.ip)
		if kx ~= ky then return kx < ky end
		return x.mac < y.mac
	end)
	local nw, nf = 0, 0
	for _, e in ipairs(list) do if e.type == "wired" then nw = nw + 1 else nf = nf + 1 end end
	return {
		list = TOPO.arr(list),
		counts = { wired = nw, wifi = nf, total = nw + nf },
		aps = wl.aps,
	}
end

local function prefix_bits(mask)
	local bits = 0
	for o in tostring(mask or ""):gmatch("%d+") do
		local n = tonumber(o) or 0
		while n > 0 do bits = bits + (n % 2); n = math.floor(n / 2) end
	end
	return bits
end

-- LAN 基础信息 (ip/mask/2.4G·5G ssid/channel/width)
function TOPO.lan(uci, aps)
	local ip = uci:get("network", "lan", "ipaddr")
	if type(ip) == "table" then ip = ip[1] end
	ip = tostring(ip or "")
	local mask = uci:get("network", "lan", "netmask")
	local bits = 24
	local ip_only, cidr = ip:match("^([%d%.]+)/(%d+)$")
	if ip_only then ip = ip_only; bits = tonumber(cidr) or 24
	elseif mask and mask ~= "" then bits = prefix_bits(mask)
	else bits = 24 end
	local r = { ip = ip, mask = bits, ssid24 = T_NULL, ssid5 = T_NULL, ch24 = T_NULL, ch5 = T_NULL, w24 = T_NULL, w5 = T_NULL }
	local seen = {}
	for _, ap in ipairs(aps or {}) do
		local key = (ap.band == "2.4G" and "24") or (ap.band == "5G" and "5") or nil
		if key and not ap.guest and not seen[key] then
			seen[key] = true
			if ap.ssid and ap.ssid ~= "" then r["ssid" .. key] = ap.ssid end
			if ap.channel ~= nil and ap.channel ~= T_NULL then r["ch" .. key] = ap.channel end
			if ap.htmode ~= nil and ap.htmode ~= T_NULL then r["w" .. key] = ap.htmode end
		end
	end
	-- AP 没起来时退回 uci wireless
	local dev_band, dev_cfg = {}, {}
	uci:foreach("wireless", "wifi-device", function(s)
		local b = tostring(s.band or s.hwmode or ""):lower()
		dev_band[s[".name"]] = (b:match("^2") and "24") or (b:match("^5") and "5") or (b:match("^6") and nil) or nil
		dev_cfg[s[".name"]] = s
	end)
	uci:foreach("wireless", "wifi-iface", function(s)
		local key = dev_band[s.device or ""]
		if key and s.mode == "ap" and s.disabled ~= "1" and not seen["u" .. key] then
			seen["u" .. key] = true
			if r["ssid" .. key] == T_NULL and s.ssid then r["ssid" .. key] = s.ssid end
			local dc = dev_cfg[s.device]
			if r["w" .. key] == T_NULL and dc and dc.htmode then r["w" .. key] = dc.htmode end
			if r["ch" .. key] == T_NULL and dc and tonumber(dc.channel) then r["ch" .. key] = tonumber(dc.channel) end
		end
	end)
	return r
end

-- ubus network.interface dump
function TOPO.ifaces()
	local ok, ubus = pcall(require, "ubus")
	if not ok then return {} end
	local c = ubus.connect()
	if not c then return {} end
	local okd, d = pcall(c.call, c, "network.interface", "dump", {})
	pcall(c.close, c)
	if not okd or type(d) ~= "table" then return {} end
	return d.interface or {}
end

function TOPO.find_iface(list, dev, name)
	for _, i in ipairs(list) do
		if i.up and ((name and i.interface == name) or (dev and (i.l3_device == dev or i.device == dev))) then return i end
	end
end

-- 出口速率: 两次调用之间的字节差 / 时间差
function TOPO.rate(dev)
	local base = "/sys/class/net/" .. dev .. "/statistics/"
	local rx, tx = TOPO.num(TOPO.rd(base .. "rx_bytes")), TOPO.num(TOPO.rd(base .. "tx_bytes"))
	if not rx or not tx then return 0, 0 end
	local up = TOPO.num((TOPO.rd("/proc/uptime") or ""):match("^([%d%.]+)")) or 0
	local path = RATE_FILE
	local pd, pu, prx, ptx, prb, ptb = (TOPO.rd(path) or ""):match("^(%S+) ([%d%.]+) (%d+) (%d+) (%d+) (%d+)")
	local rb, tb = 0, 0
	if pd == dev then
		local dt = up - (tonumber(pu) or 0)
		if dt >= 1 and dt <= 60 then
			rb = math.max(0, math.floor((rx - (tonumber(prx) or rx)) / dt))
			tb = math.max(0, math.floor((tx - (tonumber(ptx) or tx)) / dt))
		else
			rb, tb = tonumber(prb) or 0, tonumber(ptb) or 0
			if dt < 0 or dt > 60 then rb, tb = 0, 0 end
		end
		if dt < 1 and dt >= 0 then return rb, tb end
	end
	local f = io.open(path, "w")
	if f then f:write(string.format("%s %.2f %.0f %.0f %.0f %.0f\n", dev, up, rx, tx, rb, tb)); f:close() end
	return rb, tb
end

-- 现在配成有线 WAN 的物理口 (wan / wan2 / wan3 ...)
function TOPO.wandevs(uci)
	local set = {}
	local defs = { "wan", "wan2", "wan3", "wan4" }
	for _, s in ipairs(defs) do
		if uci:get("network", s) and uci:get("network", s, "disabled") ~= "1" then
			local d = uci:get("network", s, "device") or uci:get("network", s, "ifname") or (s == "wan" and "wan" or nil)
			if d then
				for dn in tostring(d):gmatch("%S+") do set[dn] = true end
			end
		end
	end
	return set
end

-- 出口: kind = cell / wifi / wired / usbnic / tether / none
function TOPO.egress(uci, ifaces)
	local dev, gw = TOPO.default_route()
	local e = { kind = "none", dev = "", gw = "", ip = "", proto = "", rx_bps = 0, tx_bps = 0, rtt_ms = T_NULL }
	if dev == "" then return e, nil end
	local wandev = uci:get("network", "wan", "device") or uci:get("network", "wan", "ifname") or "wan"
	local wset = TOPO.wandevs(uci)
	local rec = TOPO.rd("/tmp/mwrt-usbnic.d/" .. dev:gsub("[^%w%._%-]", "_")) or ""
	local ukind = rec:match("kind=(%a+)")
	local kind
	if ukind == "tether" then kind = "tether"
	elseif ukind == "nic" then kind = "usbnic"
	elseif dev:match("^apcli") or dev:match("^wlan") then kind = "wifi"
	elseif dev:match("^pppoe%-") or dev == wandev or wset[dev] then kind = "wired"
	else
		local i0 = TOPO.find_iface(ifaces, dev, nil)
		local proto0 = i0 and i0.proto or ""
		if dev:match("^wwan") or dev:match("^usb") or proto0 == "qmi" or proto0 == "wwan" then
			kind = "cell"
		else
			local ue = TOPO.rd("/sys/class/net/" .. dev .. "/uevent") or ""
			kind = ue:find("OF_NAME=mac", 1, true) and "wired" or "cell"
		end
	end
	local i = TOPO.find_iface(ifaces, dev, nil)
	e.kind, e.dev, e.gw = kind, dev, gw
	if i then
		local a = i["ipv4-address"]
		e.ip = (a and a[1] and a[1].address) or ""
		e.proto = i.proto or ""
		if e.proto == "dhcp" and dev:match("^pppoe") then e.proto = "pppoe" end
	end
	if e.kind == "cell" then
		-- qmi 口 (wwan0) 自身无 ipv4, 用接口记录补齐
		local ci2 = TOPO.find_iface(ifaces, nil, "wwan")
		if e.ip == "" and ci2 then
			local a2 = ci2["ipv4-address"]
			e.ip = (a2 and a2[1] and a2[1].address) or ""
			if e.proto == "" then e.proto = ci2.proto or "" end
		end
	end
	e.rx_bps, e.tx_bps = TOPO.rate(dev)
	return e, i
end

local T_ENC2SEC = {
	none = "开放", psk2 = "WPA2-PSK", ["psk2+ccmp"] = "WPA2-PSK", psk = "WPA-PSK", ["psk-mixed"] = "WPA/WPA2-PSK",
	["psk-mixed+ccmp"] = "WPA/WPA2-PSK", sae = "WPA3-SAE", ["sae-mixed"] = "WPA2/WPA3-PSK", owe = "增强开放(OWE)",
	wep = "WEP", wpa2 = "WPA2-Enterprise", wpa3 = "WPA3-Enterprise",
}

-- 上联 WiFi (无线网桥 sta)。没配 sta 返回 nil。
function TOPO.uplink_wifi(uci, ifaces, egress)
	local sid
	uci:foreach("wireless", "wifi-iface", function(s)
		if s.mode == "sta" and s.disabled ~= "1" then sid = s[".name"]; return false end
	end)
	if not sid then return nil end
	local dev = uci:get("wireless", sid, "device") or ""
	local band_cfg = (uci:get("wireless", dev, "band") or ""):lower()
	local phy = uci:get("wireless", dev, "phy") or ""
	local netdev = uci:get("wireless", sid, "ifname") or ""
	if netdev == "" then
		if phy == "ra0" then netdev = "apcli0"
		elseif phy == "rai0" then netdev = "apclii0"
		else
			local base, idx = phy:match("^(ra[ix]?)(%d+)$")
			if base then netdev = base .. "cli" .. idx
			elseif dev:match("^radio%d+$") then netdev = "phy" .. dev:match("^radio(%d+)$") .. "-sta0"
			else netdev = "apcli0" end
		end
	end
	local r = { state = "down", ssid = uci:get("wireless", sid, "ssid") or "", bssid = T_NULL,
		band = (band_cfg:match("^2") and "2.4G") or (band_cfg:match("^5") and "5G") or (band_cfg:match("^6") and "6G") or T_NULL,
		channel = T_NULL, width = T_NULL, rssi = T_NULL, noise = T_NULL, snr = T_NULL, tx_rate = T_NULL, rx_rate = T_NULL,
		security = T_ENC2SEC[uci:get("wireless", sid, "encryption") or ""] or (uci:get("wireless", sid, "encryption") or T_NULL),
		iface = netdev, last_seen_s = T_NULL }
	local flags = TOPO.rd("/sys/class/net/" .. netdev .. "/flags")
	local up = flags and ((tonumber(flags:match("0x(%x+)") or "0", 16) or 0) % 2 == 1)
	if not up then return r end
	local info, al = {}, nil
	local okb, ubus = pcall(require, "ubus")
	local conn = okb and ubus.connect() or nil
	if conn then
		local ok1, v1 = pcall(conn.call, conn, "iwinfo", "info", { device = netdev })
		local ok2, v2 = pcall(conn.call, conn, "iwinfo", "assoclist", { device = netdev })
		if ok1 and type(v1) == "table" then info = v1 end
		if ok2 and type(v2) == "table" and type(v2.results) == "table" then al = v2.results[1] end
		pcall(conn.close, conn)
	end
	local ap = type(info.bssid) == "string" and info.bssid:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") or nil
	local essid = info.ssid
	if type(essid) == "string" and essid ~= "" and essid ~= "unknown" then r.ssid = TOPO.u8(essid, 32) end
	local assoc = ap and ap:upper() ~= "00:00:00:00:00:00"
	local i = TOPO.find_iface(ifaces, netdev, nil)
	local has_ip = i and i["ipv4-address"] and i["ipv4-address"][1] ~= nil
	if assoc then
		r.bssid = ap:upper()
		r.state = has_ip and "up" or "connecting"
		r.last_seen_s = 0
		local ch = tonumber(info.channel)
		if ch then r.channel = ch end
		local g = tonumber(info.frequency)
		if g then
			g = g / 1000
			r.band = (g < 3 and "2.4G") or (g < 5.9 and "5G") or "6G"
		end
		local ht = type(info.htmode) == "string" and info.htmode or nil
		if ht then
			local w = ht:match("(%d+)$")
			r.width = w and (w .. "MHz") or "20MHz"
		end
		local sig = tonumber(info.signal) or (al and tonumber(al.signal)) or nil
		local noi = tonumber(info.noise) or (al and tonumber(al.noise)) or nil
		if sig then r.rssi = sig end
		if noi then r.noise = noi end
		if sig and noi then r.snr = sig - noi end
		local rxr = al and type(al.rx) == "table" and tonumber(al.rx.rate) or nil
		local txr = al and type(al.tx) == "table" and tonumber(al.tx.rate) or nil
		local br = tonumber(info.bitrate)
		if br and br > 0 then rxr = rxr or br; txr = txr or br end
		if txr then r.tx_rate = math.floor(txr / 1000 + 0.5) end
		if rxr then r.rx_rate = math.floor(rxr / 1000 + 0.5) end
	else
		r.state = "connecting"
	end
	return r
end

-- ============================================================================
-- 蜂窝 (只读落盘缓存: simstat / cellinfo, 不碰 AT)
-- ============================================================================
local T_PLMN = {
	["46000"] = "中国移动", ["46002"] = "中国移动", ["46004"] = "中国移动", ["46007"] = "中国移动", ["46008"] = "中国移动",
	["46001"] = "中国联通", ["46006"] = "中国联通", ["46009"] = "中国联通",
	["46003"] = "中国电信", ["46005"] = "中国电信", ["46011"] = "中国电信",
	["46015"] = "中国广电",
}
local T_OPN = {
	["China Mobile"] = "中国移动", ["China Unicom"] = "中国联通", ["China Telecom"] = "中国电信",
	["China Broadnet"] = "中国广电", ["CMCC"] = "中国移动", ["UNICOM"] = "中国联通", ["TELECOM"] = "中国电信",
}

local function op_zh(v)
	if type(v) ~= "string" or v == "" then return nil end
	if T_OPN[v] then return T_OPN[v] end
	if T_PLMN[v] then return T_PLMN[v] end
	if v:match("^%d+$") then return T_PLMN[v:sub(1, 5)] end
	return v
end

function TOPO.rat_of(mode, cat)
	mode = tostring(mode or "")
	if mode:find("NR5G%-SA") then return "5G SA" end
	if mode:find("NR5G%-NSA") or mode:find("EN%-DC") then return "5G NSA" end
	if mode:find("NR5G") then return "5G" end
	if mode:find("LTE") then return "LTE" end
	if mode:find("WCDMA") or mode:find("UMTS") then return "3G" end
	if mode:find("GSM") or mode:find("EDGE") then return "2G" end
	if cat == "NR" then return "5G" elseif cat == "LTE" then return "LTE" end
	return T_NULL
end

local function read_simstat()
	local raw = TOPO.rd(SIMSTAT_CACHE) or ""
	if raw == "" then return nil end
	local ts, sel, j = raw:match("^(%d+)|([^|]*)|(.+)$")
	if not j then return nil end
	local okj, st = pcall(require("luci.jsonc").parse, j)
	if not okj or type(st) ~= "table" then return nil end
	st.__ts = tonumber(ts) or 0
	st.__sel = sel or ""
	return st
end

-- 蜂窝: 没有模组/无缓存返回 nil
function TOPO.cell(uci, model, ifaces, egress, ei)
	local model_dev = uci:get("qmodem", "@modem-device[0]", "name") or ""
	local netif = uci:get("qmodem", "@modem-device[0]", "network") or ""
	local mpath = uci:get("qmodem", "@modem-device[0]", "path") or ""
	local atport = uci:get("qmodem", "@modem-device[0]", "at_port") or ""
	local st = read_simstat()
	local atok = atport ~= "" and TOPO.rd("/sys/class/tty/" .. atport:gsub("^/dev/", "") .. "/dev") ~= nil
	if model_dev == "" and not st and not atok then return nil end
	if st and st.busy == 1 then
		-- 正在切卡: 缓存是占位数据, 按无蜂窝数据处理 (仍保留模组存在性)
	end
	-- 小区信息 (simstat 已含大部分, cellinfo 兜底)
	local ci = {}
	do
		local okc, v = pcall(require("luci.jsonc").parse, TOPO.rd(CELLINFO) or "")
		if okc and type(v) == "table" then ci = v end
	end
	local sv = type(ci.serving) == "table" and ci.serving or {}
	local s = (st and st.busy ~= 1) and st or {}
	local now = os.time()
	local ts = tonumber(s.__ts or (st and st.ts) or ci.ts) or 0
	local age_s = ts > 0 and math.max(0, now - ts) or T_NULL

	local function tonum(v)
		if v == nil or v == "" then return nil end
		local n = tonumber(v)
		if n == nil then n = tonumber(tostring(v):match("^%s*(-?%d+%.?%d*)")) end
		return n
	end
	local function ni(v) local n = tonumber(v); if n == nil then return T_NULL end return n end

	local imsi = s.imsi or ""
	local plmn = (type(imsi) == "string" and #imsi >= 5) and imsi:sub(1, 5) or nil
	local operator = op_zh(s.operator) or (plmn and T_PLMN[plmn]) or T_NULL

	local rat = TOPO.rat_of(s.rat, s.rat)
	if rat == T_NULL and sv.rat then rat = TOPO.rat_of(sv.rat, sv.rat) end
	local ratstr = (rat ~= T_NULL) and rat or ""
	local is_nr = ratstr:find("5G", 1, true) ~= nil

	local bandnum = tonumber(s.band) or tonumber(sv.band) or nil
	local ca = TOPO.arr({})
	if bandnum then ca[#ca + 1] = (is_nr and "n" or "B") .. tostring(math.floor(bandnum)) end
	local band = ca[1] or T_NULL

	local rsrp = tonum(s.rsrp); if rsrp == nil then rsrp = tonum(sv.rsrp) end
	local rsrq = tonum(s.rsrq); if rsrq == nil then rsrq = tonum(sv.rsrq) end
	local sinr = tonum(s.sinr); if sinr == nil then sinr = tonum(sv.sinr) end
	local arfcn = tonum(s.arfcn); if arfcn == nil then arfcn = tonum(sv.arfcn) end
	local pci = tonum(s.pci)

	-- 拨号: 优先 qmodem 对应 netifd 接口, 其次 wwan, 再其次出口口
	local iface = netif ~= "" and TOPO.find_iface(ifaces, nil, netif) or nil
	if not iface then iface = TOPO.find_iface(ifaces, nil, "wwan") end
	if not iface and egress.kind == "cell" then iface = ei end
	local dial = { state = "disconnected", ip = "", dns = "", apn = T_NULL, uptime_s = T_NULL, mtu = T_NULL, rx_bytes = T_NULL, tx_bytes = T_NULL }
	if iface then
		local a = iface["ipv4-address"]
		dial.ip = (a and a[1] and a[1].address) or ""
		local dns = iface["dns-server"]
		dial.dns = (dns and dns[1]) or ""
		dial.uptime_s = iface.uptime or T_NULL
		local dev = iface.l3_device or iface.device
		if dev then
			dial.mtu = ni(TOPO.num(TOPO.rd("/sys/class/net/" .. dev .. "/mtu")))
			dial.rx_bytes = ni(TOPO.num(TOPO.rd("/sys/class/net/" .. dev .. "/statistics/rx_bytes")))
			dial.tx_bytes = ni(TOPO.num(TOPO.rd("/sys/class/net/" .. dev .. "/statistics/tx_bytes")))
		end
		if dial.ip ~= "" then dial.state = "connected" end
	end
	if dial.state ~= "connected" then
		if type(age_s) == "number" and age_s <= 60 and (s.code == "12" or s.code == "11" or s.code == "1") then
			dial.state = "dialing"
		else
			dial.state = "disconnected"
		end
	end
	do
		local apn = uci:get("network", "wwan", "apn")
		if apn and apn ~= "" then dial.apn = apn end
	end

	-- 模组 USB 位置/速率
	local usb_dev, usb_speed = T_NULL, T_NULL
	if mpath and mpath ~= "" then
		local mp = mpath:gsub("/+$", "")
		local spd = TOPO.num(TOPO.rd(mp .. "/speed"))
		usb_dev = mp:match("([^/]+)$") or T_NULL
		if spd and spd > 0 then usb_speed = tostring(math.floor(spd)) end
	end

	-- SIM 状态归一: ready / absent / pin / puk / error
	local sim_state = T_NULL
	local code = tostring(s.code or "")
	if code == "12" or code == "11" or code == "1" then sim_state = "ready"
	elseif code == "0" or code == "99" then sim_state = "absent"
	elseif code == "2" then sim_state = "pin"
	elseif code == "3" then sim_state = "puk"
	elseif code == "98" or code == "100" then sim_state = "error"
	end

	local imei = s.imei or ""
	local iccid = s.iccid or ""
	local slot = s.slot
	if not slot or slot == "" then
		local q = s.qslot
		if q == "0" then slot = "卡槽1" elseif q == "1" then slot = "卡槽2" elseif q and q ~= "" then slot = "卡槽" .. q else slot = T_NULL end
	end

	return {
		present = true,
		operator = operator,
		plmn = plmn or T_NULL,
		rat = rat,
		band = band,
		arfcn = arfcn and math.floor(arfcn) or T_NULL,
		pci = pci and math.floor(pci) or T_NULL,
		cell_id = sv.cid or T_NULL,
		tac = sv.tac or T_NULL,
		rsrp = rsrp or T_NULL,
		rsrq = rsrq or T_NULL,
		sinr = sinr or T_NULL,
		ca = ca,
		dial = dial,
		module = {
			model = model_dev ~= "" and model_dev or T_NULL,
			vendor = uci:get("qmodem", "@modem-device[0]", "manufacturer") or T_NULL,
			fw = uci:get("qmodem", "@modem-device[0]", "revision") or T_NULL,
			usb_speed = usb_speed,
			usb_dev = usb_dev,
			imei_tail = (#imei >= 4) and imei:sub(-4) or T_NULL,
		},
		sim = {
			slot = slot,
			state = sim_state,
			iccid_tail = (#iccid >= 4) and iccid:sub(-4) or T_NULL,
		},
		age_s = age_s,
	}
end

-- USB 外设 (本机无 /tmp/mwrt-usbnic.d, 保留契约字段)
function TOPO.usb(ifaces)
	return { nic = T_NULL, tether = T_NULL }
end

-- 物理网口: ZX7981PM 为 MT7531 DSA, 端口 lan2/lan3/wan (02_network: lan2 lan3 + wan)
function TOPO.ports(uci)
	local wset = TOPO.wandevs(uci)
	local names = {}
	local fs = require "nixio.fs"
	for n in (fs.dir("/sys/class/net") or function() end) do
		if n:match("^lan%d+$") or n:match("^wan%d*$") then names[#names + 1] = n end
	end
	table.sort(names, function(a, b)
		local ra = a:match("^wan") and 1 or 0
		local rb = b:match("^wan") and 1 or 0
		if ra ~= rb then return ra < rb end
		local na, nb = tonumber(a:match("%d+") or 0), tonumber(b:match("%d+") or 0)
		if na ~= nb then return na < nb end
		return a < b
	end)
	local out = TOPO.arr({})
	for _, n in ipairs(names) do
		local base = "/sys/class/net/" .. n
		local car = (TOPO.rd(base .. "/carrier") or ""):match("1") ~= nil
		local spd = car and TOPO.num(TOPO.rd(base .. "/speed")) or nil
		local role = (n:match("^wan") or wset[n]) and "WAN" or "LAN"
		out[#out + 1] = { name = n, role = role, up = car, speed = (spd and spd > 0) and math.floor(spd) or T_NULL }
	end
	return out
end

function api_topo_data()
	local uci = require("luci.model.uci").cursor()
	local cl = TOPO.clients(uci)
	local ifaces = TOPO.ifaces()
	local model = TOPO.model()
	local eg, ei = TOPO.egress(uci, ifaces)
	local rv = {
		ok = true, v = 1, now = os.time(), model = model,
		lan = TOPO.lan(uci, cl.aps),
		egress = eg,
		uplink_wifi = TOPO.nz(TOPO.uplink_wifi(uci, ifaces, eg)),
		cell = TOPO.nz(TOPO.cell(uci, model, ifaces, eg, ei)),
		usb = TOPO.usb(ifaces),
		ports = TOPO.ports(uci),
		clients = cl.list,
		counts = cl.counts,
	}
	if eg.kind == "tether" and type(rv.usb.tether) == "table" and rv.usb.tether.dev == eg.dev then rv.usb.tether.ip = eg.ip end
	http.header("Cache-Control", "no-store")
	http.prepare_content("application/json")
	http.write(TOPO.enc(rv))
end
