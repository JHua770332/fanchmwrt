-- Run from the repository root with Lua 5.1.
local files, response = {}, nil
local function noop() end
package.loaded["luci.http"] = { header = noop, prepare_content = noop, write = function(t) response = t end }
package.loaded["luci.jsonc"] = { stringify = function(t) return t end }
package.loaded["nixio.fs"] = { readfile = function(path, limit)
	if files[path] then return files[path]:sub(1, limit) end
end }
io.open = function(path)
	if not files[path] then return nil end
	return { lines = function() return (files[path] .. "\n"):gmatch("([^\n]*)\n") end, close = noop }
end

dofile("target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/controller/fwx_service.lua")
local list = luci.controller.fwx_service.api_plugin_list
local db = "/lib/apk/db/installed"
files[db] = [[C:Q1abc
P:luci-app-passwall2
V:26.12.1-r1
T:LuCI support for PassWall 2
F:usr/lib/lua
R:test.lua

P:luci-app-fwx-dashboard

P:luci-app-package-manager

P:luci-app-qmodem-sms

P:busybox

P:luci-app-upnp
V:2.0]]
list()
assert(response.ok and response.installed == 5 and response.total == 2)
local byid = {}
for _, p in ipairs(response.plugins) do byid[p.name] = p end
assert(byid.passwall2.version == "26.12.1-r1" and byid.passwall2.desc == "LuCI support for PassWall 2")
assert(byid.upnp.version == "2.0")
files[db] = nil
files["/usr/lib/opkg/status"] = "Package: luci-app-test\nStatus: install ok installed\n\nPackage: luci-app-old\nStatus: deinstall ok config-files"
files["/usr/lib/lua/luci/controller/test.lua"] = "if fs.access('/etc/config/Outofnetwork') then"
list()
assert(response.total == 1 and response.plugins[1].locked == 1)
files["/etc/config/Outofnetwork"] = "ok\n"
list()
assert(not response.plugins[1].locked)
files = {}
list()
assert(not response.ok)
print("Service package inventory OK")
