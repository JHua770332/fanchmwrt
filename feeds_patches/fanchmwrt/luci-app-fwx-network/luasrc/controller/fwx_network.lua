module("luci.controller.fwx_network", package.seeall)

local util = require("luci.util")

function index()
    entry({"admin", "fwx_network"}, firstchild(), _("Network Setting"), 29).dependent = true

    entry({"admin", "fwx_network", "work_mode"}, template("fwx_network/work_mode"), _("Work Mode"), 10).dependent = true
    entry({"admin", "fwx_network", "interfaces"}, template("fwx_network/interfaces"), _("Interface Management"), 20).dependent = true
    entry({"admin", "fwx_network", "devices"}, template("fwx_network/devices"), _("Device Management"), 30).dependent = true
    entry({"admin", "fwx_network", "dhcp"}, template("fwx_network/dhcp"), _("DHCP server"), 35).dependent = true
    entry({"admin", "fwx_network", "ipv6"}, template("fwx_network/ipv6"), _("IPv6 settings"), 36).dependent = true

    entry({"admin", "fwx_network", "probe_cellular"}, post("probe_cellular"), nil).leaf = true
    entry({"admin", "fwx_network", "get_ipv6_config"}, call("get_ipv6_config"), nil).leaf = true
    entry({"admin", "fwx_network", "set_ipv6_config"}, post("set_ipv6_config"), nil).leaf = true

    entry({"admin", "fwx_network", "get_dhcp_config"}, call("get_dhcp_config"), nil).leaf = true
    entry({"admin", "fwx_network", "set_dhcp_service"}, post("set_dhcp_service"), nil).leaf = true
    entry({"admin", "fwx_network", "set_dhcp_host"}, post("set_dhcp_host"), nil).leaf = true
    entry({"admin", "fwx_network", "get_dhcp_leases"}, call("get_dhcp_leases"), nil).leaf = true

    entry({"admin", "fwx_network", "get_network_device_list"}, call("get_network_device_list"), nil).leaf = true
    entry({"admin", "fwx_network", "get_network_device_info"}, call("get_network_device_info"), nil).leaf = true
    entry({"admin", "fwx_network", "add_network_device"}, post("add_network_device"), nil).leaf = true
    entry({"admin", "fwx_network", "mod_network_device"}, post("mod_network_device"), nil).leaf = true
    entry({"admin", "fwx_network", "del_network_device"}, post("del_network_device"), nil).leaf = true

    entry({"admin", "fwx_network", "get_interface_list"}, call("get_interface_list"), nil).leaf = true
    entry({"admin", "fwx_network", "get_interface_info"}, call("get_interface_info"), nil).leaf = true
    entry({"admin", "fwx_network", "get_interface_status"}, call("get_interface_status"), nil).leaf = true
    entry({"admin", "fwx_network", "add_interface"}, post("add_interface"), nil).leaf = true
    entry({"admin", "fwx_network", "mod_interface"}, post("mod_interface"), nil).leaf = true
    entry({"admin", "fwx_network", "del_interface"}, post("del_interface"), nil).leaf = true

    entry({"admin", "fwx_network", "get_work_mode"}, call("api_get_work_mode"), nil).leaf = true
    entry({"admin", "fwx_network", "set_work_mode"}, post("api_set_work_mode"), nil).leaf = true
end

local function ubus_call(api, payload)
    payload = payload or {}
    payload.api = api
    return util.ubus("fwx", "common", payload) or { code = 1 }
end

-- One entry per modem, including a pending dial without a default route.
-- Keep credentials, SIM identifiers and command lines out of the response.
local function modem_profiles()
    local uci = require("luci.model.uci").cursor()
    local fs = require "nixio.fs"
    local profiles = {}
    uci:foreach("qmodem", "modem-device", function(s)
        local id = s[".name"]
        local name = s.alias and s.alias ~= "" and s.alias or id
        if not id:match("^[%w_]+$") or not name:match("^[%w_]+$") then return end
        local row = {id=id, name=name, model=s.name, pdp=s.pdp_type}
        local raw = fs.readfile("/var/run/qmodem/" .. id .. "_dir/pdp_status") or ""
        local pid, requested, effective, reason = raw:match("^(%d+) (%w+) (%w+) (%w+) %d+\n?$")
        if pid then
            local cmd = fs.readfile("/proc/" .. pid .. "/cmdline") or ""
            if cmd:find("/usr/share/qmodem/modem_dial.sh\0" .. id .. "\0dial\0", 1, true) then
                row.running, row.effective, row.reason, row.session = requested, effective, reason, pid
            end
        end
        for _, iface in ipairs({name, name .. "v6"}) do
            if uci:get("network", iface, "modem_config") == id then
                local status = util.ubus("network.interface." .. iface, "status", {}) or {}
                local device = status.l3_device or status.device or uci:get("network", iface, "device")
                if type(device) == "string" and #device <= 15 and device:match("^[%w_][%w_.%-]*$")
                    and device ~= "lo" and device ~= "br-lan" then
                    row.device = device
                    break
                end
            end
        end
        profiles[#profiles+1] = row
    end)
    return profiles
end

local function modem_by_id(id)
    for _, row in ipairs(modem_profiles()) do
        if row.id == id then return row end
    end
end

function probe_cellular()
    local http = require "luci.http"
    local json = require "luci.jsonc"
    local ip = require "luci.ip"
    http.prepare_content("application/json")
    http.header("Cache-Control", "no-store")
    local ok, input = pcall(json.parse, http.formvalue("data") or "")
    local row = ok and type(input) == "table" and modem_by_id(input.id)
    if not row or not row.device then
        return http.write_json({code=4000, message="no_modem_device"})
    end
    local output = util.exec("/usr/bin/zx7981pm-pdp-probe " .. util.shellquote(row.device))
    local parsed, data = pcall(json.parse, output or "")
    if not parsed or type(data) ~= "table" or not data.v4 or not data.v6 then
        return http.write_json({code=4000, message="probe_failed"})
    end
    local latest = modem_by_id(row.id)
    if not latest or latest.device ~= row.device or latest.session ~= row.session or latest.reason ~= row.reason then
        return http.write_json({code=4000, message="probe_changed"})
    end
    for _, family in ipairs({"v4","v6"}) do
        local result = data[family]
        local parse = family == "v4" and ip.IPv4 or ip.IPv6
        if not result.public or result.public == "" or not parse(result.public) then
            result.public = ""
            if result.state == "https" then result.state = "unconfirmed" end
        end
    end
    data.device, data.session = row.device, row.session
    http.write_json({code=2000, data=data})
end

local function interface_rpc(api)
    local http = require "luci.http"
    local json = require "luci.jsonc"
    local input = http.formvalue("data") or "{}"
    http.prepare_content("application/json")
    http.header("Cache-Control", "no-store")
    local parsed, body = pcall(json.parse, #input <= 65536 and input or "")
    if not parsed or type(body) ~= "table" then
        http.write_json({code = 4000, message = "bad_request"})
        return
    end
    if api == "set_work_mode" then
        if (body.work_mode ~= 0 and body.work_mode ~= 1) or type(body.cpe) ~= "boolean" then
            http.write_json({code = 4000, message = "bad_request"})
            return
        end
        body = { work_mode = body.work_mode, cpe = body.cpe }
    end
    local ok, reply = pcall(ubus_call, api, {data = body})
    if ok and type(reply.data) == "table" and (api == "get_ipv6_config" or api == "get_interface_status") then
        local cell = reply.data.cellular4
        if api == "get_ipv6_config" or (cell and cell.pdp == "smart") then
            local loaded, profiles = pcall(modem_profiles)
            if loaded then
                if api == "get_ipv6_config" then reply.data.modems = profiles end
                for _, row in ipairs(profiles) do
                    if cell and cell.name == row.name and row.running == cell.pdp then
                        cell.reason, cell.effective = row.reason, row.effective
                    end
                end
            end
        end
    end
    http.write_json(ok and reply or {code = 4000, message = "load_failed"})
end

function get_ipv6_config() interface_rpc("get_ipv6_config") end
function set_ipv6_config() interface_rpc("set_ipv6_config") end

function get_dhcp_config() interface_rpc("get_dhcp_config") end
function set_dhcp_service() interface_rpc("set_dhcp_service") end
function set_dhcp_host() interface_rpc("set_dhcp_host") end
function get_dhcp_leases() interface_rpc("get_dhcp_leases") end

function get_interface_list() interface_rpc("get_interface_list") end
function get_interface_info() interface_rpc("get_interface_info") end
function get_interface_status() interface_rpc("get_interface_status") end
function add_interface() interface_rpc("add_interface") end
function mod_interface() interface_rpc("mod_interface") end
function del_interface() interface_rpc("del_interface") end

function get_network_device_list() interface_rpc("get_network_device_list") end
function get_network_device_info() interface_rpc("get_network_device_info") end
function add_network_device() interface_rpc("add_network_device") end
function mod_network_device() interface_rpc("mod_network_device") end
function del_network_device() interface_rpc("del_network_device") end

function api_get_work_mode() interface_rpc("get_work_mode") end
function api_set_work_mode() interface_rpc("set_work_mode") end
