-- Run the patched LuCI endpoints with an in-memory UCI cursor and synthetic clients.
local dir = assert(arg[1])
local first, other = "02:00:00:00:ab:cd", "02:00:00:00:00:02"
local values, committed, form, result = {}, {}, {}
local fail, mismatch, writes = false, false, 0
local function copy(t)
	local out = {}
	for k, v in pairs(t) do out[k] = v end
	return out
end
local cursor = {}
function cursor:get_all(config, section)
	assert(config == "zx_client_types" and section == "main")
	return copy(values)
end
function cursor:set(config, section, option, value)
	values[option] = value
	return true
end
cursor.delete = cursor.set
function cursor:commit()
	writes = writes + 1
	if fail then return false end
	if mismatch then values = copy(committed) end
	committed = copy(values)
	return true
end
function cursor:revert() values = copy(committed) end
local function user(mac)
	return { mac = mac, os = "windows", nickname = "test", model = "old" }
end
package.loaded["luci.model.uci"] = { cursor = function() return cursor end }
package.loaded["luci.jsonc"] = {}
package.loaded["luci.util"] = { ubus = function(_, _, req)
	if req.api == "get_all_users" then
		return {code = 2000, data = {list = {user(first:upper()), user(other)}}}
	end
	assert(req.api == "get_user_basic_info")
	return {code = 2000, data = req.data.mac == first and user(first) or {}}
end }
luci = {http = {
	formvalue = function(k) return form[k] end,
	prepare_content = function() end,
	write_json = function(t) result = t end
}}
package.loaded["luci.http"] = luci.http
package.loaded["luci.model.zx_client_types"] = dofile(dir .. "/model/zx_client_types.lua")
dofile(dir .. "/controller/user.lua")
local api = luci.controller.user
local function save(mac, choice)
	form = {mac = mac, device_type = choice}
	api.set_device_type()
	return result.ok
end
assert(not save("invalid", "ipad") and not save(other, "iphone"))
assert(not save(first, "bogus") and not save(first, nil) and writes == 0)
for choice, os in pairs({iphone="ios", ipad="ipados", mac="macos", windows="windows", android="android", linux="linux"}) do
	assert(save(first, choice))
	assert(result.user.device_type == choice and result.user.os == os)
	api.get_all_users()
	local a, b = unpack(result.data.list)
	api.get_user_basic_info(first)
	assert(a.os == os and a.os == result.os and a.brand == result.brand and a.model == result.model)
	assert(a.device_type == choice and result.nickname == "test" and a.model ~= "old")
	assert(not b.device_type and b.os == "windows")
end
assert(save(first, "ipad"))
local count = writes
assert(save(first, "ipad") and writes == count)
fail = true
assert(not save(first, "iphone"))
fail, mismatch = false, true
assert(not save(first, "auto"))
mismatch = false
api.get_user_basic_info(first)
assert(result.os == "ipados" and result.brand == "Apple" and result.model == "iPad")
assert(save(first, "auto") and not next(committed))
api.get_user_basic_info(first)
assert(not result.device_type and result.os == "windows" and result.model == "old")
print("Client type persistence, isolation, validation, rollback and automatic mode OK")
