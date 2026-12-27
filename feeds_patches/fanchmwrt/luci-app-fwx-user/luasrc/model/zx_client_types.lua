-- Display overrides only. Never change a client's lease, nickname or policy.
local M = {}
local config = "zx_client_types"
local types = {
	iphone = { "Apple", "ios", "iPhone" },
	ipad = { "Apple", "ipados", "iPad" },
	mac = { "Apple", "macos", "Mac" },
	android = { "", "android" },
	windows = { "", "windows" },
	linux = { "", "linux" }
}

local function key(mac)
	if type(mac) == "string" and mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
		return "dev_" .. mac:lower():gsub(":", "")
	end
end

local function apply(user, choice)
	local profile = types[choice]
	if profile then
		user.device_type = choice
		user.brand, user.os, user.model = profile[1], profile[2], profile[3]
	end
end

function M.annotate(users)
	if type(users) ~= "table" or not users[1] then return end
	local settings = require("luci.model.uci").cursor():get_all(config, "main") or {}
	for _, user in ipairs(users) do
		apply(user, settings[key(user.mac)])
	end
end

function M.save(mac, choice)
	local option = key(mac)
	if not option or (choice ~= "auto" and not types[choice]) then return end
	local resp = require("luci.util").ubus("fwx", "common",
		{ api = "get_user_basic_info", data = { mac = mac } })
	if not resp or resp.code ~= 2000 or not resp.data or key(resp.data.mac) ~= option then return end

	local cursor = require("luci.model.uci").cursor()
	local settings = cursor:get_all(config, "main")
	if not settings then return end
	local value = types[choice] and choice or nil
	if settings[option] ~= value then
		local ok
		if value then
			ok = cursor:set(config, "main", option, value)
		else
			ok = cursor:delete(config, "main", option)
		end
		if not ok or not cursor:commit(config) then
			cursor:revert(config)
			return
		end
		settings = cursor:get_all(config, "main")
		if not settings or settings[option] ~= value then return end
	end
	apply(resp.data, value)
	return resp.data
end

return M
