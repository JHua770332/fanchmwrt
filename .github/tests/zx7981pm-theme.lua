-- Simulated LuCI configuration and independently staged UCI packages.
local form, result, routes, staged, pending, broken, writes = {}, nil, {}, {}, {}, nil, 0
local media = "/luci-static/"
local names = { Material = media.."material", Dark = media.."bootstrap-dark",
	ThirdParty = media.."custom-1.0", Broken = media.."missing", Invalid = media.."../etc" }
local data = { luci = { mediaurlbase = media.."fanchmwrt", lang = "auto" },
	fwx = { theme_mode = "1", lan_ifname = "br-lan" } }
local c = {}
function c:get(config, section, opt) return data[config][opt] end
function c:get_all(config, section)
	if section == "themes" then return names end
	assert(config == "fwx" and section == "global")
	return data.fwx
end
function c:changes(config)
	if broken == "changes" then return nil end
	return pending[config] or { [config] = {} }
end
function c:tset(config, section, prefs)
	assert(config == "fwx" and section == "global")
	if broken == "write" then return false end
	staged.fwx = prefs
	return true
end
function c:set(config, section, opt, val)
	assert(config == "luci" and section == "main" and opt == "mediaurlbase")
	staged.luci = { [opt] = val }
	return true
end
function c:revert(config)
	assert(not pending[config])
	staged[config] = nil
end
function c:commit(config)
	assert(not pending[config])
	writes = writes + 1
	if broken == config then return false end
	for k,v in pairs(staged[config]) do data[config][k] = v end
	staged[config] = nil
	return true
end
package.loaded["nixio.fs"] = { access = function(path)
	assert(not path:find("..", 1, true))
	if path:match("^/www/luci%-static/") then return true end
	local id,part = path:match("/themes/([^/]+)/(%w+)%.")
	if id == "missing" and part == "footer" then return false end
	return (id == "custom-1.0") == (path:sub(-4) == ".htm")
end }
package.loaded["luci.http"] = {
	header = function(k,v) assert(k == "Cache-Control" and v == "no-store") end,
	prepare_content = function(t) assert(t == "application/json") end,
	formvalue = function(k) return form[k] end,
	write = function(t) result = t end
}
package.loaded["luci.jsonc"] = { stringify = function(t) return t end }
package.loaded["luci.model.uci"] = { cursor = function() return c end }
function entry(path, action)
	local item = { action = action }
	routes[table.concat(path, "/")] = item
	return item
end
function template(name) return name end
function call(name) return name end
function post(name) return "POST " .. name end
dofile("target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/controller/fwx_theme.lua")
local ctl = luci.controller.fwx_theme
ctl.index()
assert(routes["admin/fwx_advance/themes"].action == "fwx_theme/theme")
assert(routes["admin/system/themes"].action == "fwx_theme/theme")
assert(routes["admin/system/theme_apply"].action == "POST theme_apply")
assert(routes["admin/system/theme_list"].action == "theme_list")
ctl.theme_list()
assert(result.ok and result.current == "fanchmwrt" and result.style == "classic" and result.hue == "default")
assert(result.themes.fanchmwrt and result.themes["custom-1.0"] and result.themes["bootstrap-dark"])
assert(not result.themes.missing and not result.themes["../etc"])
local function apply(ok,theme,mode,hue,style)
	result, form = nil, {theme=theme,mode=mode,hue=hue,style=style}
	ctl.theme_apply()
	assert(result.ok == ok and (ok and result.theme == theme or not ok and result.error))
	assert(not next(staged) and data.luci.lang == "auto" and data.fwx.lan_ifname == "br-lan")
end
local f = "fanchmwrt"
apply(false, "missing")
apply(false, "../etc")
apply(false, "unregistered")
apply(false, f, "2", "201", "classic")
apply(false, f, "1", "201", "invalid")
for _,hue in ipairs({"360","-1","2.5","0px","blue","1;",""}) do apply(false,f,"1",hue,"glass") end
apply(true,f,"1","default","classic")
assert(writes == 0)
apply(true,f,"0","000","glass")
ctl.theme_list()
assert(result.hue == "0" and result.mode == "0" and result.style == "glass" and writes == 1)
pending.fwx = { fwx = { {"set","global","other","1"} } }
apply(false,f,"1","359","frost")
apply(true,"custom-1.0")
assert(data.luci.mediaurlbase == media.."custom-1.0" and data.fwx.theme_style == "glass")
pending.fwx, pending.luci = nil, {{"set","main","lang","de"}}
apply(false,f,"1","359","frost")
pending.luci = nil
assert(writes == 2)
for _,fault in ipairs({"changes","write","fwx","luci"}) do
	broken = fault
	apply(false,f,"1","359","frost")
	assert(data.luci.mediaurlbase == media.."custom-1.0" and data.fwx.theme_style == "glass")
	assert(data.fwx.theme_mode == "0" and data.fwx.theme_hue == "0")
end
broken = nil
apply(true,f,"1","359","frost")
assert(data.fwx.theme_hue == "359" and data.fwx.theme_style == "frost")
apply(true,f,"1","default","classic")
assert(data.fwx.theme_style == "classic" and data.fwx.theme_hue == "default")
print("Theme inventory, POST, validation, pending changes and rollback OK")
