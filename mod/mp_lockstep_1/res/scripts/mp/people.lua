-- people.lua -- STATELESS PEOPLE CHECK (diagnostic: reads only, changes nothing).
--
-- Players' saves crash with SimEntityUpdateHelper.cpp:297 when the game next
-- updates a building whose resident has NO state component (none of
-- SIM_ENTITY_AT_BUILDING / _MOVING / _IDLE / _AT_TERMINAL / _AT_VEHICLE). Such a
-- save crashes in vanilla too, at a fixed game time, and the logs of the session
-- that crashed say nothing about when the people lost their state (2026-11-28: two
-- people of 5576). Every person always has exactly one of the five (measured on a
-- 27,090-person save: 0 without, 0 with two).
--
-- The engine strips a building change's people of their state and puts it back
-- when the change is done -- unless an exception unwinds through it, which skips
-- the put-back (native: slice/people_trace.inl logs that moment with a stack).
-- This check finds the result: every PASS_EVERY ticks it walks every person, a
-- SLICE per tick (the whole walk took 103 ms on that 27,090-person save, so it is
-- spread out), and logs
--   * once per load, what the save came with ("!! STATELESS PEOPLE: this save
--     already has ..."), so a broken save is recognised before it is shared;
--   * every person who lost their state since the last pass, with the game-time
--     window it happened in, the person's home and destinations, so the session's
--     log around that window names the command that did it.
return function(CM, K, log)

local PASS_EVERY = 1500   -- ticks between the starts of two passes
local SLICE = 2000        -- people checked per tick

local pass = nil          -- { ids = {...}, pos = n, bad = {...} }
local nextPass = 0
local known = nil         -- id -> true: stateless at the end of the last pass (nil before the first)
local lastEnd = nil       -- game time the last pass finished: a person it saw with a state lost it after
CM.statelessCount = nil

local function stateTypes()
	local ct = api.type.ComponentType
	return { ct.SIM_ENTITY_AT_BUILDING, ct.SIM_ENTITY_MOVING, ct.SIM_ENTITY_AT_VEHICLE,
	         ct.SIM_ENTITY_AT_TERMINAL, ct.SIM_ENTITY_IDLE }
end

local function describe(id)
	local parts = {}
	pcall(function()
		local sp = api.engine.getComponent(id, api.type.ComponentType.SIM_PERSON)
		if not sp then return end
		local home = nil
		pcall(function()
			local d = {}
			for i = 1, #sp.destinations do d[#d + 1] = tostring(sp.destinations[i]) end
			home = tonumber(sp.destinations[1])
			parts[#parts + 1] = "destinations=" .. table.concat(d, ",")
		end)
		pcall(function() parts[#parts + 1] = "at=" .. tostring(sp.targetOrAtEntity) end)
		if home then
			pcall(function()
				local co = api.engine.getComponent(home, api.type.ComponentType.CONSTRUCTION)
				if co then
					parts[#parts + 1] = string.format("home=%s at %.0f,%.0f", tostring(co.fileName), co.transf[13], co.transf[14])
				else
					local okE, e = pcall(game.interface.getEntity, home)
					if okE and e then
						parts[#parts + 1] = string.format("home=%s %s", tostring(e.type), tostring(e.fileName or e.name or ""))
					end
				end
			end)
		end
	end)
	return tostring(id) .. " (" .. table.concat(parts, " ") .. ")"
end

local function finish(now)
	local bad = pass.bad
	table.sort(bad)
	local fresh = {}
	for _, id in ipairs(bad) do
		if not known or not known[id] then fresh[#fresh + 1] = id end
	end
	if not known then
		if #bad > 0 then
			local list = {}
			for i = 1, math.min(#bad, 10) do list[#list + 1] = describe(bad[i]) end
			log(string.format("!! STATELESS PEOPLE: this save already has %d of %d people with NO state -- the game "
				.. "crashes (SimEntityUpdateHelper.cpp:297) when it next updates their buildings; the save was damaged "
				.. "before this load. %s%s", #bad, #pass.ids, table.concat(list, "; "), #bad > 10 and "; ..." or ""))
		else
			log(string.format("people check: all %d people have a state", #pass.ids))
		end
	elseif #fresh > 0 then
		local list = {}
		for i = 1, math.min(#fresh, 10) do list[#list + 1] = describe(fresh[i]) end
		log(string.format("!! STATELESS PEOPLE: %d more people lost their state between game time %.1f and %.1f "
			.. "(%d now) -- the game will crash (SimEntityUpdateHelper.cpp:297) when it next updates their buildings. "
			.. "The command that did it ran in that window (see [people] in tpf2_slice.log). %s%s",
			#fresh, lastEnd or -1, now or -1, #bad, table.concat(list, "; "), #fresh > 10 and "; ..." or ""))
	end
	known = {}
	for _, id in ipairs(bad) do known[id] = true end
	CM.statelessCount = #bad
	lastEnd = now
	pass = nil
end

function CM.peopleTick()
	if not pass then
		if (CM.ticks or 0) < nextPass then return end
		nextPass = (CM.ticks or 0) + PASS_EVERY
		local ids = {}
		api.engine.forEachEntityWithComponent(function(id) ids[#ids + 1] = id end, api.type.ComponentType.SIM_PERSON)
		pass = { ids = ids, pos = 1, bad = {} }
	end
	local types = stateTypes()
	local ids, stop = pass.ids, math.min(#pass.ids, pass.pos + SLICE - 1)
	for i = pass.pos, stop do
		local id = ids[i]
		if api.engine.entityExists(id) then
			local has = false
			for k = 1, #types do
				if api.engine.getComponent(id, types[k]) ~= nil then has = true; break end
			end
			if not has then pass.bad[#pass.bad + 1] = id end
		end
	end
	pass.pos = stop + 1
	if pass.pos > #ids then finish(CM.gameTime and CM.gameTime() or nil) end
end

end
