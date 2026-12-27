module("luci.controller.fwx_traffic_stat", package.seeall)

function index()
    entry({"admin", "fwx_monitor"}, firstchild(), _("System Monitor"), 12).dependent = true
    entry({"admin", "fwx_monitor", "traffic_stat"}, template("fwx_traffic_stat/traffic_stat"), _("Traffic Statistics"), 53).dependent = true
    entry({"admin", "traffic_stat_api", "get_today_traffic"}, call("get_today_traffic")).leaf = true
    entry({"admin", "traffic_stat_api", "get_history_traffic"}, call("get_history_traffic")).leaf = true
    entry({"admin", "traffic_stat_api", "get_devices"}, call("get_devices")).leaf = true
    entry({"admin", "traffic_stat_api", "get_device_history"}, call("get_device_history")).leaf = true
end

local function fail(status, reason)
    luci.http.status(status, reason)
    luci.http.prepare_content("application/json")
    luci.http.write_json({ error = reason })
end

local function query(api, data)
    local ok, reply = pcall(require("luci.util").ubus, "fwx", "common", { api = api, data = data })
    if not ok or type(reply) ~= "table" or reply.code ~= 2000 or type(reply.data) ~= "table" then
        return fail(503, "Traffic statistics unavailable")
    end
    if api == "get_user_daily_summary" and type(reply.data.list) == "table" then
        for i, row in ipairs(reply.data.list) do
            reply.data.list[i] = {
                date = row.date, available = row.available,
                up_bytes = row.up_bytes, down_bytes = row.down_bytes
            }
        end
    end
    reply.data.router_time = os.date("%Y-%m-%d %H:%M:%S")
    luci.http.prepare_content("application/json")
    luci.http.write_json(reply.data)
end

function get_today_traffic()
    local date = luci.http.formvalue("date")
    local data = {}
    if date then
        local stamp = tonumber(date)
        if not stamp or stamp < 1 or stamp > os.time() or stamp ~= math.floor(stamp)
            or os.date("%H:%M:%S", stamp) ~= "00:00:00" then
            return fail(400, "Invalid date")
        end
        data.date = stamp
    end
    query("get_global_traffic_stats", data)
end

function get_history_traffic()
    local days = tonumber(luci.http.formvalue("days")) or 30
    query("get_history_traffic_stats", { days = math.max(1, math.min(365, math.floor(days))) })
end

function get_devices()
    query("get_daily_top_users", { limit = 128 })
end

function get_device_history()
    local mac = luci.http.formvalue("mac")
    if not mac or not mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
        return fail(400, "Invalid MAC")
    end
    query("get_user_daily_summary", { mac = mac, days = 30 })
end
