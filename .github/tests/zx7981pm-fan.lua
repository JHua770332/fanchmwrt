local form, output, error_at, staged, status, commands, polls, reverted = {}, nil, nil, nil, nil, {}, 0, false
local cursor = {}
function cursor:get() return "fan" end
function cursor:changes() return error_at == "pending" and {{ "set", "main" }} or {} end
function cursor:tset(config,section,values)
	assert(config == "zx7981pm_fan" and section == "main")
	staged = values
	return error_at ~= "write"
end
function cursor:commit()
	if error_at == "commit" then return false end
	status = {daemon_running=1,fan=staged.mode=="on" and 1 or 0}
	status.state_fan = status.fan
	for k,v in pairs(staged) do status[k] = tonumber(v) or v end
	staged = nil
	return true
end
function cursor:revert() staged=nil; reverted=true end
package.loaded["nixio"] = { nanosleep=function() end }
package.loaded["nixio.fs"] = {
	access=function() return error_at~="create" end,
	writefile=function() return false end,
	unlink=function(p) assert(p=="/tmp/zx7981pm-temp-fan.cache") end
}
package.loaded["luci.http"] = {
	header=function(k,v) assert(k=="Cache-Control" and v=="no-store") end,
	prepare_content=function(v) assert(v=="application/json") end,
	formvalue=function(k) return form[k] end, write=function(v) output=v end
}
package.loaded["luci.sys"] = { call=function(cmd)
	table.insert(commands,cmd)
	if error_at and cmd:find(error_at,1,true) then return 1 end
	return 0
end }
package.loaded["luci.util"] = { exec=function(cmd)
	assert(cmd=="/usr/sbin/zx7981pm-fanctl status 2>/dev/null")
	polls=polls+1
	if error_at=="read" then return "" end
	if error_at=="mismatch" then status.interval=10 end
	if error_at=="gpio" then status.fan=0 end
	if error_at=="changed" then status.state_fan=1-status.fan end
	if error_at=="missing" then status.fan=nil end
	if error_at=="dead" or error_at=="late" then
		status.daemon_running=error_at=="late" and polls>1 and 1 or 0
	end
	return status
end }
package.loaded["luci.model.uci"] = { cursor=function() return cursor end }
package.loaded["luci.jsonc"] = { parse=function(v) return v end, stringify=function(v) return v end }
local routes={}
function entry(path,action)
	local item={action=action}
	routes[table.concat(path,"/")]=item
	return item
end
function post(name) return "POST "..name end
function call(name) return name end
function template(name) return name end
dofile("target/linux/mediatek/filogic/base-files/usr/lib/lua/luci/controller/fwx_fan.lua")
local ctl = luci.controller.fwx_fan
ctl.index()
assert(routes["admin/fwx_advance/fan_config"].action=="POST api_set_config")
local function save(fault, changes, success)
	output,error_at,commands,polls,reverted=nil,fault,{},0,false
	form={enabled="1",mode="on",on_temp="56",off_temp="42",interval="4"}
	for k,v in pairs(changes or {}) do form[k]=v end
	ctl.api_set_config()
	assert(output and output.code==(success and 2000 or 1),fault or output.message)
	assert(not staged)
	if success then
		assert(output.data.on_temp==56000 and output.data.off_temp==42000)
		assert(#commands==2 and commands[1]:find(" restart ") and commands[2]:find(" apply "))
	end
end
for _,bad in ipairs({{enabled="2"},{mode="none"},{on_temp="42"},{off_temp="56"},{off_temp=""},
	{on_temp="20.5"},{off_temp="-1"},{interval="1"},{interval="301"},{interval="5.5"}}) do
	save(nil,bad,false)
	assert(#commands==0)
end
for _,fault in ipairs({"pending","create","write","commit","restart","apply","read","mismatch","dead","gpio","changed","missing"}) do
	save(fault,nil,false)
	assert(reverted==(fault=="write" or fault=="commit"))
end
save("late",nil,true)
assert(polls==2)
save(nil,{mode="auto"},true)
save(nil,{mode="off"},true)
save(nil,{enabled="0"},true)
ctl.api_get_status()
assert(output.data.enabled==0)
print("Fan POST, config checks, service restart, output verification and delayed startup OK")
