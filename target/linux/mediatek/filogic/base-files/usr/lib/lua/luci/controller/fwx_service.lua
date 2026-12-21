-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- 服务选项 (一级菜单 admin/fwx_services，位于「高级设置」之上)
--
-- 语义 (对齐 Mwrt-c2000max 的“服务选项 = 已安装插件的服务页集合”):
--   本页不管理内置守护进程的启停，而是列出设备上已安装的 LuCI 插件包 (luci-app-*) 以及
--   这些插件在 LuCI 里注册的菜单入口，例如:
--     passwall  -> 服务选项 -> Pass Wall
--     upnp      -> 服务选项 -> UPnP IGD & PCP
--     ddns      -> 服务选项 -> Dynamic DNS
--   点击卡片即可进入该插件自己的 LuCI 页面；安装/卸载插件后刷新本页即可看到变化。
--
-- 页面   admin/fwx_services        本页 (模板 fwx_service/service.htm)
-- 接口   admin/fwx_services/list   GET 列出已安装插件 (标题/包名/版本/描述/入口/是否可用)
--
-- 数据来源:
--   1) 已安装包清单: apk (/usr/lib/apk/db/installed) 或 opkg (/usr/lib/opkg/info/*.control)
--   2) LuCI 菜单树: luci.dispatcher.menu_json() —— ucode dispatcher 已解析 menu.d JSON 与
--      Lua 控制器 entry() 注册的菜单，并带 depends.acl (luci-app-* 包名) 归属信息；
--      失败时回退到直接解析 /usr/share/luci/menu.d/*.json。
--   3) 老式代理插件 (passwall/openclash 等) 的 index() 会检查 /etc/config/Outofnetwork 是否以
--      “ok” 开头才注册菜单 (与参考固件一致)，未解锁时本页把它列出来并标记“未解锁”。

module("luci.controller.fwx_service", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local fs   = require "nixio.fs"
local i18n = require "luci.i18n"

-- 已有独立菜单的自家插件 / 纯资源包: 不在“服务选项”里重复列出
local HIDE_PKG = {
	["luci-app-fwx-appfilter"] = true,
	["luci-app-fwx-dashboard"] = true,
	["luci-app-fwx-dashboard-setting"] = true,
	["luci-app-fwx-fastnat"] = true,
	["luci-app-fwx-feature"] = true,
	["luci-app-fwx-firewall"] = true,
	["luci-app-fwx-mac-blacklist"] = true,
	["luci-app-fwx-macfilter"] = true,
	["luci-app-fwx-network"] = true,
	["luci-app-fwx-record"] = true,
	["luci-app-fwx-record-whitelist"] = true,
	["luci-app-fwx-resources"] = true,
	["luci-app-fwx-session-stat"] = true,
	["luci-app-fwx-system"] = true,
	["luci-app-fwx-traffic-stat"] = true,
	["luci-app-fwx-user"] = true,
	["luci-app-fwx-user-record"] = true,
	["luci-app-fwx-wireless"] = true,
	["luci-app-qmodem"] = true,
	["luci-app-qmodem-sms"] = true,
	["luci-app-qmodem-ttl"] = true,
}

local HIDE_NAME = {
	["package-manager"] = true,
}

function index()
	entry({"admin", "fwx_services"}, template("fwx_service/service"), "服务选项", 88).dependent = true
	entry({"admin", "fwx_services", "list"}, call("api_plugin_list"), nil).leaf = true
end

local function reply(tbl)
	http.header("Cache-Control", "no-store")
	http.prepare_content("application/json")
	http.write(json.stringify(tbl))
end

local function trim(s)
	if type(s) ~= "string" then return "" end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ---------------------------------------------------------------------------
-- 已安装的 luci-app-* 包: { pkg = { name, version, desc } }
-- ---------------------------------------------------------------------------
local function read_pkg_db()
	local pkgs = {}
	-- apk: /usr/lib/apk/db/installed (空行分隔的 P:/V:/T:/D:/o: 记录)
	local raw = fs.readfile("/usr/lib/apk/db/installed")
	if raw then
		for block in raw:gmatch("[^\n]+(\n[^\n]+)*") do
			local p, v, t, d, o = nil, "", "", "", ""
			for line in block:gmatch("[^\n]+") do
				local k, val = line:sub(1, 1), line:sub(3)
				if k == "P" then p = val
				elseif k == "V" then v = val
				elseif k == "T" then t = val
				elseif k == "D" then d = val
				elseif k == "o" then o = val
				end
			end
			if p and p:match("^luci%-app%-") then
				pkgs[p] = { name = p, version = v, desc = t, depends = d, origin = o }
			end
		end
	end
	-- opkg: /usr/lib/opkg/info/*.control
	if not next(pkgs) then
		local dir = "/usr/lib/opkg/info"
		local ok, list = pcall(function() return fs.dir(dir) end)
		if ok and list then
			for fname in list do
				if fname:match("^luci%-app%-.-%.control$") then
					local body = fs.read(dir .. "/" .. fname) or ""
					local p, v, t, d, o = nil, "", "", "", ""
					for line in body:gmatch("[^\n]+") do
						if line:match("^Package:") then p = trim(line:sub(9))
						elseif line:match("^Version:") then v = trim(line:sub(9))
						elseif line:match("^Description:") then t = trim(line:sub(13))
						elseif line:match("^Depends:") then d = trim(line:sub(9))
						elseif line:match("^Source:") then o = trim(line:sub(8))
						end
					end
					if p and p:match("^luci%-app%-") then
						pkgs[p] = { name = p, version = v, desc = t, depends = d, origin = o }
					end
				end
			end
		end
	end
	return pkgs
end

-- ---------------------------------------------------------------------------
-- LuCI 菜单树里的插件入口
-- 返回 { [pkg] = { title, url, order } }, 以及 (解锁判断用) 是否发现 Outofnetwork 机制
-- ---------------------------------------------------------------------------
local function acl_owner(node)
	if type(node) ~= "table" then return nil end
	local d = node.depends
	if type(d) == "table" and type(d.acl) == "table" then
		for _, a in ipairs(d.acl) do
			if type(a) == "string" and a:match("^luci%-app%-") then
				return a
			end
		end
	end
	return nil
end

local function collect_from_tree(acc)
	local ok, disp = pcall(require, "luci.dispatcher")
	if not ok or type(disp) ~= "table" or type(disp.menu_json) ~= "function" then
		return false
	end
	local ok2, tree = pcall(disp.menu_json)
	if not ok2 or type(tree) ~= "table" or type(tree.children) ~= "table" then
		return false
	end
	local admin = tree.children.admin
	if type(admin) ~= "table" or type(admin.children) ~= "table" then
		return false
	end
	for name, node in pairs(admin.children) do
		if type(node) == "table" then
			local title = type(node.title) == "string" and node.title or nil
			local owner = acl_owner(node)
			if owner and title then
				local order = tonumber(node.order) or 9999
				local cur = acc[owner]
				if not cur or order < cur.order then
					acc[owner] = { title = title, url = "admin/" .. name, order = order }
				end
			end
			-- 分组节点 (如 admin/services) 的直属子项
			if type(node.children) == "table" then
				for cname, cnode in pairs(node.children) do
					if type(cnode) == "table" then
						local ctitle = type(cnode.title) == "string" and cnode.title or nil
						local cowner = acl_owner(cnode)
						if cowner and ctitle then
							local order = tonumber(cnode.order) or 9999
							local cur = acc[cowner]
							if not cur or order < cur.order then
								acc[cowner] = { title = ctitle, url = "admin/" .. name .. "/" .. cname, order = order }
							end
						end
					end
				end
			end
		end
	end
	return true
end

-- 回退 2: 解析 Lua 控制器源码 (passwall / openclash / mwpw 这类老式插件不走 menu.d)
-- 只认带标题的菜单 entry: entry({... "admin" ... "services" ...}, target, _("Title"), order)
local function collect_from_lua_controllers(acc, pkgs)
	local dir = "/usr/lib/lua/luci/controller"
	local ok, list = pcall(function() return fs.dir(dir) end)
	if not ok or not list then return end

	for fname in list do
		if fname:match("%.lua$") then
			local fbase = fname:gsub("%.lua$", "")
			local body = fs.read(dir .. "/" .. fname) or ""
			local cand = "luci-app-" .. fbase
			local pkg = pkgs[cand] and cand or nil

			-- 文件里声明了 ACL = "luci-app-xxx" / acl_depends = { "luci-app-xxx" } 时以它为准
			local acl = body:match('ACL%s*=%s*"(luci%-app%-[%w_%-]+)"')
				or body:match('acl_depends%s*=%s*{%s*"(luci%-app%-[%w_%-]+)"')
			if acl and pkgs[acl] then pkg = acl end
			if not pkg then
				-- 模板目录名匹配: template("foo/bar") -> luci-app-foo
				local tdir = body:match('template%s*%(%s*"([%w_%-]+)/')
				if tdir and pkgs["luci-app-" .. tdir] then pkg = "luci-app-" .. tdir end
			end

			if pkg then
				local found = nil
				for line in body:gmatch("[^\n]+") do
					if line:find('admin', 1, true) and line:find('entry', 1, true) then
						-- 只取带标题的 entry (标题为 nil 的是接口 leaf, 不进菜单)
						local title = line:match('_%s*%(%s*"([^"]+)"%s*%)')
							or line:match('translate%s*%(%s*"([^"]+)"%s*%)')
						if title and title ~= "" then
							-- 解析 entry({...}) 路径:String 字面量段; 含变量的段 (如 appname) 直接跳过
							local pathpart = line:match('entry%s*%(%s*{([^}]*)}')
							if pathpart then
								local segs = {}
								local has_var = false
								for q in pathpart:gmatch('"([^"]+)"') do segs[#segs + 1] = q end
								-- 若括号内出现非引号变量 (如 appname), 路径不可静态解析: 跳过
								local stripped = pathpart:gsub('"[^"]*"', ''):gsub("[%s,{}]", '')
								if stripped ~= "" then has_var = true end
								if not has_var and #segs >= 3 and segs[1] == "admin" then
									local svc = segs[3]
									local parent = segs[2]
									if svc and not svc:match("_api$") then
										local order = tonumber(line:match(",%s*(%-?%d+)%s*%)")) or 9999
										local url = "admin/" .. parent .. "/" .. svc
										if not found or order < found.order then
											found = { title = title, url = url, order = order }
										end
									end
								elseif not has_var and #segs == 2 and segs[1] == "admin" then
									local order = tonumber(line:match(",%s*(%-?%d+)%s*%)")) or 9999
									local url = "admin/" .. segs[2]
									if not found or order < found.order then
										found = { title = title, url = url, order = order }
									end
								end
							end
						end
					end
				end
				if found then
					local cur = acc[pkg]
					if not cur or found.order < cur.order then
						acc[pkg] = found
					end
				end
			end
		end
	end
end

-- 回退: 直接解析 /usr/share/luci/menu.d/*.json
local function collect_from_menu_d(acc, pkgs)
	local dir = "/usr/share/luci/menu.d"
	local ok, list = pcall(function() return fs.dir(dir) end)
	if not ok or not list then return end
	for fname in list do
		if fname:match("%.json$") then
			local raw = fs.read(dir .. "/" .. fname)
			local parsed = false
			local data = nil
			if raw then
				parsed, data = pcall(json.parse, raw)
			end
			if parsed and type(data) == "table" then
				for mpath, node in pairs(data) do
					if type(node) == "table" and type(node.title) == "string" then
						local segs = {}
						for seg in mpath:gmatch("[^/]+") do segs[#segs + 1] = seg end
						if #segs >= 2 and segs[1] == "admin" and not segs[2]:match("_api$") then
							local owner = nil
							if type(node.depends) == "table" and type(node.depends.acl) == "table" then
								for _, a in ipairs(node.depends.acl) do
									if type(a) == "string" and a:match("^luci%-app%-") then owner = a; break end
								end
							end
							if not owner then
								local fpk = fname:match("^(luci%-app%-[%w%-]+)%.json$")
								if fpk then owner = fpk end
							end
							if owner and pkgs[owner] then
								local url = "admin/" .. segs[2]
								if #segs >= 3 and not (type(node.action) == "table" and node.action.type == "alias") then
									-- 分组下的直属页面 (如 admin/services/upnp) 取到第 3 段
									if not (type(node.action) == "table" and node.action.type == "firstchild") then
										url = "admin/" .. segs[2] .. "/" .. segs[3]
									end
								end
								if #segs == 2 then url = "admin/" .. segs[2] end
								local order = tonumber(node.order) or 9999
								local cur = acc[owner]
								if not cur or order < cur.order then
									acc[owner] = { title = node.title, url = url, order = order }
								end
							end
						end
					end
				end
			end
		end
	end
end

-- ---------------------------------------------------------------------------
-- 老式代理插件 (passwall / openclash / ssr-plus ...) 的菜单解锁判据
-- 与参考固件一致: /etc/config/Outofnetwork 以 "ok" 开头才注册菜单
-- ---------------------------------------------------------------------------
local function out_of_network_unlocked()
	local raw = fs.readfile("/etc/config/Outofnetwork") or ""
	return raw:match("^ok") ~= nil
end

local function controller_uses_outofnetwork(pkg)
	local base = pkg:gsub("^luci%-app%-", "")
	local fpath = "/usr/lib/lua/luci/controller/" .. base .. ".lua"
	local body = fs.read(fpath)
	if not body then return false end
	return body:find("/etc/config/Outofnetwork", 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- 汇总
-- ---------------------------------------------------------------------------
local function build_plugins()
	local pkgs = read_pkg_db()
	local acc = {}
	local from_tree = false
	local tok, terr = pcall(function()
		from_tree = collect_from_tree(acc)
	end)
	if not tok or not from_tree then
		collect_from_menu_d(acc, pkgs)
	end
	-- 两种来源都补上 Lua 控制器解析 (menu.d 不含 passwall/mwpw 这类老式插件)
	pcall(function() collect_from_lua_controllers(acc, pkgs) end)

	local unlocked = out_of_network_unlocked()
	local out = {}
	for pkg, p in pairs(pkgs) do
		local name = pkg:sub(10)  -- strip "luci-app-"
		if not HIDE_PKG[pkg] and not HIDE_NAME[name] then
			local info = acc[pkg]
			local locked = false
			if not info and controller_uses_outofnetwork(pkg) and not unlocked then
				locked = true
			end
			local title = info and info.title or name
			-- 有翻译就翻一下 (菜单树里给的是原文, 前端 _() 也能翻, 这里先翻便于接口直读)
			if title and title ~= "" then
				pcall(function() title = i18n.translate(title) end)
			end
			if info or locked or p.desc ~= "" then
				out[#out + 1] = {
					pkg     = pkg,
					name    = name,
					title   = title,
					version = p.version or "",
					desc    = p.desc or "",
					url     = info and info.url or nil,
					order   = info and info.order or 9999,
					locked  = locked and 1 or 0,
					hasurl  = info and 1 or 0,
				}
			end
		end
	end

	table.sort(out, function(a, b)
		if a.order ~= b.order then return a.order < b.order end
		return a.pkg < b.pkg
	end)
	return out, pkgs
end

function api_plugin_list()
	local out, pkgs = build_plugins()
	local installed = 0
	for _ in pairs(pkgs) do installed = installed + 1 end
	reply({ code = 2000, ok = true, plugins = out, total = #out, installed = installed, ts = os.time() })
end
