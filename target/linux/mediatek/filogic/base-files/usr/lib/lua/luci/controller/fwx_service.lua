-- SPDX-License-Identifier: GPL-2.0-or-later
-- 卡片的入口由页面从当前会话的 admin/menu 获取。这里只读取本机安装信息。
module("luci.controller.fwx_service", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local fs = require "nixio.fs"

function index()
	entry({"admin", "fwx_services"}, template("fwx_service/service"), "服务选项", 88).dependent = true
	entry({"admin", "fwx_services", "list"}, call("api_plugin_list"), nil).leaf = true
end

-- APK 的每条记录还包含文件清单。逐行读，避免在路由器上复制整个数据库。
local function read_packages()
	local db = io.open("/lib/apk/db/installed") or io.open("/usr/lib/apk/db/installed")
	local apk = db ~= nil
	db = db or io.open("/usr/lib/opkg/status")
	if not db then return nil end

	local pkgs, pkg = {}, {}
	local function finish()
		if pkg.pkg and pkg.pkg:match("^luci%-app%-[%w_+%.%-]+$") and
		   (apk or (pkg.status or ""):match("%sinstalled$")) then
			pkg.name = pkg.pkg:sub(10)
			pkgs[pkg.pkg] = pkg
		end
		pkg = {}
	end

	local fields = apk and { P = "pkg", V = "version", T = "desc" }
		or { Package = "pkg", Version = "version", Description = "desc", Status = "status" }
	for line in db:lines() do
		if line == "" then
			finish()
		else
			local key, value = line:match("^(%a+):%s*(.*)$")
			if fields[key] then pkg[fields[key]] = value end
		end
	end
	finish()
	db:close()
	return pkgs
end

function api_plugin_list()
	local pkgs = read_packages()
	local unlocked = (fs.readfile("/etc/config/Outofnetwork", 2) == "ok")
	local out, installed = {}, 0
	for id, pkg in pairs(pkgs or {}) do
		installed = installed + 1
		if not id:match("^luci%-app%-fwx%-") and not id:match("^luci%-app%-qmodem")
		   and id ~= "luci-app-package-manager" then
			-- 兼容旧插件的解锁提示，不从控制器源码猜测链接。
			if not unlocked then
				local path = "/usr/lib/lua/luci/controller/" .. pkg.name .. ".lua"
				local body = fs.readfile(path)
				if body and body:find("/etc/config/Outofnetwork", 1, true) then
					pkg.locked = 1
				end
			end
			pkg.status = nil
			out[#out + 1] = pkg
		end
	end
	http.header("Cache-Control", "no-store")
	http.prepare_content("application/json")
	http.write(json.stringify({ code = pkgs and 2000 or 5000, ok = pkgs ~= nil,
		plugins = out, total = #out, installed = installed, ts = os.time() }))
end
