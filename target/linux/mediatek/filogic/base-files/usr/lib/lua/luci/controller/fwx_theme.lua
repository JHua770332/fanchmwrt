-- SPDX-License-Identifier: GPL-2.0-or-later
module("luci.controller.fwx_theme", package.seeall)

local fs = require "nixio.fs"
local http = require "luci.http"
local json = require "luci.jsonc"
local uci = require "luci.model.uci"

function index()
	for _, parent in ipairs({ "fwx_advance", "system" }) do
		entry({"admin", parent, "themes"}, template("fwx_theme/theme"), "主题设置", 72).dependent = true
	end
	entry({"admin", "system", "theme_list"}, call("theme_list"), nil).leaf = true
	entry({"admin", "system", "theme_apply"}, post("theme_apply"), nil).leaf = true
end

local function reply(data)
	http.header("Cache-Control", "no-store")
	http.prepare_content("application/json")
	http.write(json.stringify(data))
end

local function fail(reason)
	return reply({ok = false, error = reason})
end

local function installed(id)
	if not fs.access("/www/luci-static/" .. id) then return false end
	for _, part in ipairs({ "header", "footer" }) do
		if not fs.access("/usr/share/ucode/luci/template/themes/" .. id .. "/" .. part .. ".ut")
			and not fs.access("/usr/lib/lua/luci/view/themes/" .. id .. "/" .. part .. ".htm") then
			return false
		end
	end
	return true
end

-- LuCI 使用 mediaurlbase 的末段查找模板。包卸载后可能还留有旧的 themes 注册项。
local function inventory(cursor)
	local labels = {}
	for key, path in pairs(cursor:get_all("luci", "themes") or {}) do
		local id = type(path) == "string" and path:match("^/luci%-static/([%w_][%w_.%-]*)$")
		if id and key:sub(1, 1) ~= "." and not labels[id] and installed(id) then
			labels[id] = key
		end
	end
	if installed("fanchmwrt") then labels.fanchmwrt = "FanchmWrt" end
	return labels
end

local function hue(value)
	if value == "default" then return value end
	if type(value) == "string" and value:match("^%d%d?%d?$") and tonumber(value) < 360 then
		return tostring(tonumber(value))
	end
end

local styles = {classic = true, frost = true, glass = true}

local function appearance(c)
	local values = c:get_all("fwx", "global") or {}
	return {
		theme_mode = values.theme_mode == "1" and "1" or "0",
		theme_hue = hue(values.theme_hue) or "default",
		theme_style = styles[values.theme_style] and values.theme_style or "classic"
	}
end

function theme_list()
	local c = uci.cursor()
	local prefs = appearance(c)
	reply({
		ok = true, themes = inventory(c),
		current = (c:get("luci", "main", "mediaurlbase") or ""):match("^/luci%-static/(.+)$") or "",
		mode = prefs.theme_mode, hue = prefs.theme_hue, style = prefs.theme_style
	})
end

-- 不将同一会话中尚未应用的其他设置一并提交。
local function pending(c, config)
	local changes = c:changes(config)
	if type(changes) ~= "table" then return true end
	for _, change in pairs(changes) do
		if type(change) ~= "table" or next(change) then return true end
	end
	return false
end

local function write_colors(c, prefs)
	if c:tset("fwx", "global", prefs) and c:commit("fwx") then return true end
	c:revert("fwx")
	return false
end

function theme_apply()
	local c = uci.cursor()
	local id = http.formvalue("theme")
	if not inventory(c)[id] then return fail("该主题未安装或缺少模板，请刷新列表") end
	local path = "/luci-static/" .. id
	local change_theme = c:get("luci", "main", "mediaurlbase") ~= path
	local old = appearance(c)
	local prefs = {
		theme_mode = http.formvalue("mode"), theme_hue = hue(http.formvalue("hue")),
		theme_style = http.formvalue("style")
	}
	if id == "fanchmwrt" and (not prefs.theme_hue
		or (prefs.theme_mode ~= "1" and prefs.theme_mode ~= "0")
		or not styles[prefs.theme_style]) then
		return fail("请选择有效的显示模式、主题色和界面风格")
	end
	local change_colors = id == "fanchmwrt" and (prefs.theme_mode ~= old.theme_mode
		or prefs.theme_hue ~= old.theme_hue or prefs.theme_style ~= old.theme_style)
	if (change_theme and pending(c, "luci")) or (change_colors and pending(c, "fwx")) then
		return fail("有尚未应用的设置，请先保存或撤销后再更换主题")
	end
	if change_colors and not write_colors(c, prefs) then return fail("保存配色失败") end
	if change_theme and not (c:set("luci", "main", "mediaurlbase", path) and c:commit("luci")) then
		c:revert("luci")
		if change_colors and not write_colors(c, old) then
			return fail("主题未切换，配色恢复失败，请刷新后检查")
		end
		return fail("保存主题失败，仍使用原主题")
	end
	reply({ok = true, theme = id})
end
