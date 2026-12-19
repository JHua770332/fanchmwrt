module("luci.controller.fwx_fan", package.seeall)

local http = require "luci.http"
local json = require "luci.jsonc"
local util = require "luci.util"
local sys  = require "luci.sys"

local FANCTL = "/usr/sbin/zx7981pm-fanctl"
local CONFIG = "zx7981pm_fan"
local SECTION = "main"

function index()
	entry({"admin", "fwx_advance", "fan"}, template("fwx_fan/fan"), "风扇温控", 75).dependent = true
	entry({"admin", "fwx_advance", "fan_status"}, call("api_get_status"), nil).leaf = true
	entry({"admin", "fwx_advance", "fan_config"}, post("api_set_config"), nil).leaf = true
end

local function reply(tbl)
	http.prepare_content("application/json")
	http.write(json.stringify(tbl))
end

local function reply_error(msg)
	reply({ code = 1, message = msg })
end

local function read_status()
	local out = util.exec(FANCTL .. " status 2>/dev/null")
	if not out or out == "" then
		return nil
	end
	local data = json.parse(out)
	if type(data) ~= "table" then
		return nil
	end
	return data
end

function api_get_status()
	local data = read_status()
	if not data then
		reply_error("无法读取风扇状态")
		return
	end
	reply({ code = 2000, data = data })
end

function api_set_config()
	local enabled = http.formvalue("enabled")
	local mode = http.formvalue("mode")
	local on_temp = tonumber(http.formvalue("on_temp"))
	local off_temp = tonumber(http.formvalue("off_temp"))
	local interval = tonumber(http.formvalue("interval"))

	if enabled ~= "0" and enabled ~= "1" then
		reply_error("开关参数无效")
		return
	end
	if mode ~= "auto" and mode ~= "on" and mode ~= "off" then
		reply_error("运行模式无效")
		return
	end
	if not on_temp or not off_temp then
		reply_error("温度阈值无效")
		return
	end
	on_temp = math.floor(on_temp + 0.5)
	off_temp = math.floor(off_temp + 0.5)
	if on_temp < 20 or on_temp > 110 then
		reply_error("开启阈值必须在 20~110℃ 之间")
		return
	end
	if off_temp < 0 or off_temp > 109 then
		reply_error("关闭阈值必须在 0~109℃ 之间")
		return
	end
	if on_temp < off_temp + 1 then
		reply_error("开启阈值必须至少比关闭阈值高 1℃")
		return
	end
	if not interval then
		reply_error("采样间隔无效")
		return
	end
	interval = math.floor(interval + 0.5)
	if interval < 2 or interval > 300 then
		reply_error("采样间隔必须在 2~300 秒之间")
		return
	end

	-- 配置文件不存在时先创建 (新版 uci 对不存在的配置文件直接 set 会失败)
	local fs = require("nixio.fs")
	if not fs.access("/etc/config/" .. CONFIG) then
		fs.writefile("/etc/config/" .. CONFIG, "config fan 'main'\n")
	end

	local uci = require("luci.model.uci").cursor()
	if not uci:get(CONFIG, SECTION) then
		uci:set(CONFIG, SECTION, "fan")
	end
	uci:set(CONFIG, SECTION, "enabled", enabled)
	uci:set(CONFIG, SECTION, "mode", mode)
	uci:set(CONFIG, SECTION, "on_temp", tostring(on_temp * 1000))
	uci:set(CONFIG, SECTION, "off_temp", tostring(off_temp * 1000))
	uci:set(CONFIG, SECTION, "interval", tostring(interval))
	local ok, err = uci:commit(CONFIG)
	if ok == false then
		reply_error("保存配置失败: " .. tostring(err or ""))
		return
	end

	-- 重启温控守护进程使新配置生效, 并立即同步应用一次
	sys.call("/etc/init.d/zx7981pm-fan restart >/dev/null 2>&1")
	util.exec(FANCTL .. " apply 2>/dev/null")

	local data = read_status()
	if not data then
		reply_error("配置已保存, 但读取风扇状态失败")
		return
	end
	reply({ code = 2000, data = data })
end
