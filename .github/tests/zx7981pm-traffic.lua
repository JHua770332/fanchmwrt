local form, result, status, request, reply = {}, nil, nil, nil, {code = 2000, data = {}}
luci = { http = {
    formvalue = function(k) return form[k] end,
    write_json = function(r) result = r end,
    status = function(s) status = s end,
    prepare_content = function(v) assert(v == "application/json") end
}}
package.loaded["luci.util"] = {ubus = function(service, method, r)
    assert(service == "fwx" and method == "common")
    request = r
    if reply == "offline" then error("offline") end
    return reply
end}
dofile("feeds_patches/fanchmwrt/luci-app-fwx-traffic-stat/luasrc/controller/fwx_traffic_stat.lua")
local api = luci.controller.fwx_traffic_stat
api.get_today_traffic()
assert(request.api == "get_global_traffic_stats" and not request.data.date and result.router_time)
local yesterday = os.date("*t")
yesterday.day, yesterday.hour, yesterday.min, yesterday.sec, yesterday.isdst = yesterday.day - 1, 0, 0, 0, nil
form.date = tostring(os.time(yesterday))
api.get_today_traffic()
assert(request.data.date == tonumber(form.date) and not status)
for _, v in ipairs({"bad", "-1", "0", "0.5", tostring(os.time() + 86400)}) do
    form.date, request, status = v, nil, nil
    api.get_today_traffic()
    assert(status == 400 and not request)
end
form, status = {days = "1000"}, nil
api.get_history_traffic()
assert(request.data.days == 365)
form.days = "31"
api.get_history_traffic()
assert(request.data.days == 31)
api.get_devices()
assert(request.api == "get_daily_top_users" and request.data.limit == 128)
request, form.mac = nil, "../bad"
api.get_device_history()
assert(status == 400 and not request)
status, form.mac = nil, "02:00:00:00:aB:01"
reply.data.list = {{date = "2026-12-01", available = true, down_bytes = 8589934592, top_apps = {}}, {available = false}}
api.get_device_history()
assert(request.api == "get_user_daily_summary" and request.data.days == 30 and request.data.mac == form.mac)
assert(result.list[1].down_bytes == 8589934592 and not result.list[1].top_apps and result.list[2].available == false)
for _, failure in ipairs({{code=4000}, "offline", false}) do
    status, reply = nil, failure
    api.get_devices()
    assert(status == 503 and result.error)
end
print("Traffic routes, input validation, summary fields and backend failures OK")
