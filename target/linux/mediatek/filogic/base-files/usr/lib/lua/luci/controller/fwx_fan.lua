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
	http.header("Cache-Control", "no-store")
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
	if not on_temp or not off_temp or on_temp % 1 ~= 0 or off_temp % 1 ~= 0 then
		reply_error("温度阈值无效")
		return
	end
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
	if not interval or interval % 1 ~= 0 then
		reply_error("采样间隔无效")
		return
	end
	if interval < 2 or interval > 300 then
		reply_error("采样间隔必须在 2~300 秒之间")
		return
	end

	local fs = require "nixio.fs"
	local path = "/etc/config/" .. CONFIG
	if not fs.access(path) and not fs.writefile(path, "config fan 'main'\n") then
		return reply_error("无法创建温控配置")
	end
	local uci = require("luci.model.uci").cursor()
	local pending = uci:changes(CONFIG)
	if type(pending) ~= "table" then return reply_error("无法检查待应用的温控设置") end
	for _, edits in pairs(pending) do
		if type(edits) ~= "table" or next(edits) then
			return reply_error("还有未应用的温控设置，请先保存或撤销")
		end
	end
	local values = {
		enabled = enabled, mode = mode, interval = tostring(interval),
		on_temp = tostring(on_temp * 1000), off_temp = tostring(off_temp * 1000)
	}
	if not uci:get(CONFIG, SECTION) and not uci:set(CONFIG, SECTION, "fan") then
		return reply_error("创建温控配置失败")
	end
	if not uci:tset(CONFIG, SECTION, values) or not uci:commit(CONFIG) then
		uci:revert(CONFIG)
		return reply_error("保存配置失败，请检查存储空间和权限")
	end

	-- 让守护进程采用新的采样周期，立即应用，并核对实际读回的配置和输出。
	local restarted = sys.call("/etc/init.d/zx7981pm-fan restart >/dev/null 2>&1") == 0
	local applied = sys.call(FANCTL .. " apply >/dev/null 2>&1") == 0
	fs.unlink("/tmp/zx7981pm-temp-fan.cache")
	if not restarted then return reply_error("配置已保存，但温控服务重启失败") end
	if not applied then return reply_error("配置已保存，但风扇控制失败，请检查 GPIO") end
	local data = read_status()
	if enabled == "1" and data and data.daemon_running ~= 1 then
		-- procd 重启后可能尚未写入 PID。
		for i = 1, 5 do
			require("nixio").nanosleep(0, 200000000)
			data = read_status()
			if data and data.daemon_running == 1 then break end
		end
	end
	if not data then return reply_error("配置已保存，但读取风扇状态失败") end
	for key, value in pairs(values) do
		if tostring(data[key]) ~= value then
			return reply_error("实际温控设置与提交内容不一致，请刷新状态后重试")
		end
	end
	if enabled == "1" then
		if data.daemon_running ~= 1 then return reply_error("配置已保存，但温控服务未运行") end
		if (data.fan ~= 0 and data.fan ~= 1) or data.state_fan ~= data.fan
			or (mode == "on" and data.fan ~= 1)
			or (mode == "off" and data.fan ~= 0) or data.state_reason == "gpio_error" then
			return reply_error("配置已保存，但未能确认风扇输出，请检查 GPIO")
		end
	end
	reply({ code = 2000, data = data })
end
