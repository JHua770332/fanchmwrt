module("luci.controller.fwx_dashboard_setting", package.seeall)

local util = require("luci.util")

function index()
    entry({"admin", "fwx_advance", "dashboard_setting"}, template("fwx_dashboard_setting/setting"), _("Dashboard Setting"), 60).dependent = true
    entry({"admin", "fwx", "get_device_list"}, call("api_get_device_list"), nil).leaf = true
    entry({"admin", "fwx", "get_dashboard_param"}, call("api_get_dashboard_param"), nil).leaf = true
    entry({"admin", "fwx", "set_dashboard_param"}, post("api_set_dashboard_param"), nil).leaf = true
end

local function ubus_call(api, payload)
    payload = payload or {}
    payload.api = api
    return util.ubus("fwx", "common", payload) or { code = 1 }
end

function api_get_device_list()
    local json = require "luci.jsonc"
    local http = require "luci.http"
    local resp = ubus_call("get_device_list", { data = {} })
    http.prepare_content("application/json")
    http.write(json.stringify(resp))
end

function api_get_dashboard_param()
    local json = require "luci.jsonc"
    local http = require "luci.http"
    local resp = ubus_call("get_dashboard_param", { data = {} })
    http.prepare_content("application/json")
    http.write(json.stringify(resp))
end

function api_set_dashboard_param()
    local json = require "luci.jsonc"
    local http = require "luci.http"
    local monitor_device = http.formvalue("monitor_device") or ""
    local body = {
        monitor_device = monitor_device
    }
    local resp = ubus_call("set_dashboard_param", { data = body })
    http.prepare_content("application/json")
    http.write(json.stringify(resp))
end
