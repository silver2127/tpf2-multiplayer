-- mp/vehicles.lua -- vehicles: cross-peer identity, names/colours, vehicle commands, buy, replace
--
-- Split out of lockstep.lua on 2026-09-08. Loaded from the game script as
--     require("mp.vehicles")(CM, K, log)
-- A FACTORY so each load of the game script gets fresh file-scope state.
-- Symbols shared between modules live in CM (CM.<name>); K is the constants
-- table, log the instance-tagged logger. Body kept at column 0 on purpose:
-- tools/luacheck.py's use-before-define checks look at column-0 declarations.
return function(CM, K, log)
-- ---------- vehicles: cross-peer identity ----------
--
-- Entity ids differ between instances, so nothing on the wire names a vehicle
-- by id. A replicated purchase gets a shared KEY, origin:seq; each peer records
-- which LOCAL vehicle that purchase produced -- the vehicle in the target depot
-- that was not known before -- and later commands ship keys. A vehicle that was
-- in the save carries the same id on both peers (same file) and is keyed s:<id>.
local vehIdOf
CM.vehKeyOf, vehIdOf = {}, {}       -- localId -> key, key -> localId
local knownVeh = {}                    -- every vehicle id seen in a depot so far
CM.primedVeh = {}                   -- vehicles that existed at load: same ids on both peers
local pendingVehKeys = {}              -- { key=, depot=<child>, since= }
local vehPrimed = false

-- Vehicles parked in a construction's depot. NOT game.interface.getDepotVehicles:
-- that call errors for the construction AND for the VEHICLE_DEPOT child
-- (measured, probe P10), which is why every purchase key timed out. A parked
-- vehicle's getEntity().depot is the CONSTRUCTION id (mp_bridge depotPosOf),
-- so enumerate vehicles and filter.
-- A depot-parked vehicle is NOT a world entity: getEntities(type="VEHICLE")
-- never lists it (measured: 79 before and after a purchase) and
-- game.interface.getDepotVehicles errors for construction and child alike.
-- transportVehicleSystem.getVehiclesWithState(IN_DEPOT) does list them; the
-- vehicle's TRANSPORT_VEHICLE.depot names its depot -- accept the construction
-- id or any of its VEHICLE_DEPOT children, whichever the engine stores.
local function depotVehicles(constructionId)
	local ids = {}
	pcall(function()
		local accept = { [constructionId] = true }
		local co = api.engine.getComponent(constructionId, api.type.ComponentType.CONSTRUCTION)
		if co and co.depots then
			for i = 1, #co.depots do accept[co.depots[i]] = true end
		end
		local tvs = api.engine.system.transportVehicleSystem
		local parked = tvs.getVehiclesWithState(api.type.enum.TransportVehicleState.IN_DEPOT)
		for i = 1, #parked do
			local v = parked[i]
			local ok, tv = pcall(function() return api.engine.getComponent(v, api.type.ComponentType.TRANSPORT_VEHICLE) end)
			if ok and tv and accept[tv.depot] then ids[#ids + 1] = v end
		end
	end)
	-- NOT sorted by id. Entity ids come from each instance's own free list, so
	-- id order is not creation order and differs per instance (measured
	-- 2026-09-01: a batch of 8 trucks bound key a:5 to entity 42827 on A and
	-- key a:4 to 42827 on the peer). The engine's enumeration order is kept.
	return ids
end

local function vehPurchaseTime(vid)
	local pt = nil
	pcall(function()
		local tv = api.engine.getComponent(vid, api.type.ComponentType.TRANSPORT_VEHICLE)
		local v0 = tv and tv.transportVehicleConfig and tv.transportVehicleConfig.vehicles and tv.transportVehicleConfig.vehicles[1]
		if v0 then pt = tonumber(v0.purchaseTime) end
	end)
	return pt
end

-- origin -> the highest key seq this registry has seen under that letter (the
-- save carries it; see CM.vehKeysSaveState). Never lowered: a sold vehicle's
-- key is gone from vehKeyOf but its number stays used.
CM.vehKeyNext = {}
local vehKeysGen = 0     -- bumped on every registry change; the save state is rebuilt only then
local function noteVehKeySeq(key)
	local o, s = tostring(key):match("^(.+):(%d+)$")
	s = tonumber(s)
	if o and s and s > (CM.vehKeyNext[o] or 0) then CM.vehKeyNext[o] = s end
end

local function registerVehKey(key, vid)
	CM.vehKeyOf[vid] = key
	vehIdOf[key] = vid
	knownVeh[vid] = true
	noteVehKeySeq(key)
	vehKeysGen = vehKeysGen + 1
	log(string.format("veh: %s <-> local vehicle %d purchaseTime=%s", key, vid, tostring(vehPurchaseTime(vid))))
end

-- s:<id> is only valid for a vehicle both peers loaded from the save. A new
-- vehicle whose purchase key never registered must NOT fall back to its id:
-- the same number on the peer is a different vehicle (or none -- measured:
-- the peer's sellVehicle threw on a stale id).
function CM.vehKeyFor(vid)
	if CM.vehKeyOf[vid] then return CM.vehKeyOf[vid] end
	if CM.primedVeh[vid] then return "s:" .. tostring(vid) end
	log(string.format("veh: local vehicle %s has no cross-peer key -- not shipped", tostring(vid)))
	return nil
end

local function vehIdFor(key)
	if vehIdOf[key] then return vehIdOf[key] end
	local s = tostring(key):match("^s:(%-?%d+)$")
	local id = s and tonumber(s) or nil
	if id and CM.primedVeh[id] then return id end
	return nil
end
function CM.vehIdForKey(key) return vehIdFor(key) end   -- the drift check names the vehicle that drifts

-- ---------- vehicle keys in the save ----------
--
-- A bound key used to live only in the memory of the instance that bound it.
-- A joiner that loaded the host's save primed every vehicle in it as s:<id>,
-- so the host's a:8 was s:189156 on the joiner (measured 2026-09-16, hot join
-- from the host's 954.6 save: both VPOS logs paired that vehicle '(nearest)',
-- and every later host command naming a:8 -- VLINE, VSELL, VREPL, VNAME,
-- VCOLOR, VDEPOT, VREV, VSTOP -- would have been "unknown vehicle key" there). The
-- registry rides in the save: a save-loaded entity has the same id on every
-- instance that loads the file (measured repeatedly), so entityId -> key is
-- valid wherever the file loads. The highest seq minted per origin rides along
-- so an instance that takes a letter the save already used never mints a key
-- the save holds (CM.seqNo is K.INSTANCE's mint counter).
--
-- The save hook runs every frame in the GUI state (engine -> GUI sync): the
-- keys table is rebuilt only when the registry changed. The load hook runs
-- every frame there too: the first state is stashed, the first tick adopts it
-- (before priming, so priming only hands s:<id> to what the save carried no
-- key for), and every later echo is ignored. Ids are string keys, as
-- companies.lua stores its pids: the save serializer keeps sparse tables that way.
local vehKeysSaved = nil
local vehKeysAdopted = false
local vehKeysCache, vehKeysCacheGen = nil, -1
function CM.vehKeysSaveState()
	if not vehKeysCache or vehKeysCacheGen ~= vehKeysGen then
		vehKeysCache = {}
		for vid, key in pairs(CM.vehKeyOf) do vehKeysCache[tostring(vid)] = key end
		vehKeysCacheGen = vehKeysGen
	end
	local nxt = {}
	for o, s in pairs(CM.vehKeyNext) do nxt[o] = s end
	if (CM.seqNo or 0) > (nxt[K.INSTANCE] or 0) then nxt[K.INSTANCE] = CM.seqNo end
	return { v = 1, keys = vehKeysCache, next = nxt }
end
function CM.vehKeysLoadState(st)
	if type(st) ~= "table" or vehKeysSaved or vehKeysAdopted then return end
	vehKeysSaved = st
end
local function adoptSavedVehKeys()
	local st = vehKeysSaved
	vehKeysSaved = nil
	vehKeysAdopted = true
	local n, gone, held = 0, 0, 0
	for sid, key in pairs(type(st.keys) == "table" and st.keys or {}) do
		local vid = tonumber(sid)
		if vid and type(key) == "string" then
			local alive = false
			pcall(function() alive = api.engine.entityExists(vid) end)
			if not alive then gone = gone + 1
			elseif CM.vehKeyOf[vid] or vehIdOf[key] then held = held + 1   -- bound here already; a fresh load never is
			else
				CM.vehKeyOf[vid] = key
				vehIdOf[key] = vid
				knownVeh[vid] = true
				noteVehKeySeq(key)
				n = n + 1
			end
		end
	end
	if n > 0 then vehKeysGen = vehKeysGen + 1 end
	for o, s in pairs(type(st.next) == "table" and st.next or {}) do
		s = tonumber(s)
		if type(o) == "string" and s and s > (CM.vehKeyNext[o] or 0) then CM.vehKeyNext[o] = s end
	end
	local mine = CM.vehKeyNext[K.INSTANCE]
	if mine and mine > (CM.seqNo or 0) then
		log(string.format("veh: seq %d -> %d, past every %s: key the save holds", CM.seqNo or 0, mine, K.INSTANCE))
		CM.seqNo = mine
	end
	log(string.format("veh: adopted %d key(s) from the save, %d for vehicles no longer there, %d already bound here", n, gone, held))
end

-- Prime knownVeh from every player depot once constructions are primed.
function CM.primeVehKeys()
	-- DEPOT-PARKED SAVE VEHICLES (2026-09-10). A vehicle parked in a depot is
	-- not a world entity, so the getEntities pass below never listed it and it
	-- had no s:<id> key. Every command on it stayed on the instance that issued
	-- it: a strict line assignment was cancelled natively and then had nothing
	-- to ship, so a parked train could not be put on a line at all (live,
	-- vehicle 228769, twice), and a purchase into its depot could bind to it as
	-- the "new" vehicle. transportVehicleSystem lists parked vehicles. The list
	-- is taken on the FIRST call, before anything can be bought: a vehicle
	-- bought in the seconds before priming binds to its purchase key instead.
	--
	-- The save's keys come first: a vehicle the save keyed keeps that key on
	-- every instance; the passes below only hand s:<id> to the rest.
	if vehKeysSaved then adoptSavedVehKeys() end
	if not CM.vehParkedAtLoad then
		CM.vehParkedAtLoad = {}
		pcall(function()
			local st = api.type.enum.TransportVehicleState.IN_DEPOT
			if st == nil then return end
			local parked = api.engine.system.transportVehicleSystem.getVehiclesWithState(st)
			for i = 1, #parked do CM.vehParkedAtLoad[#CM.vehParkedAtLoad + 1] = parked[i] end
		end)
	end
	-- consByKey fills at K.PRIME_PER_TICK per tick after consPrimed; priming the
	-- depot lists before that drained saw an empty table ('primed 0'), and a
	-- purchase would then have resolved to an OLD parked vehicle. Wait for the
	-- queue, and treat every save vehicle as known regardless.
	if vehPrimed or not CM.consPrimed or #CM.primeQueue > 0 then return end
	vehPrimed = true
	pcall(function()
		local all = game.interface.getEntities({ radius = 999999 },
			{ type = "VEHICLE", includeData = false }) or {}
		for _, v in pairs(all) do CM.primedVeh[v] = true; knownVeh[v] = true end
	end)
	local nParked = 0
	for _, v in ipairs(CM.vehParkedAtLoad) do
		-- still there, and not bound to a purchase key in the meantime
		if not CM.primedVeh[v] and not CM.vehKeyOf[v] then
			local alive = false
			pcall(function() alive = api.engine.entityExists(v) end)
			if alive then CM.primedVeh[v] = true; knownVeh[v] = true; nParked = nParked + 1 end
		end
	end
	local np = 0
	for _ in pairs(CM.primedVeh) do np = np + 1 end
	log(string.format("veh: primed %d save vehicle(s) as known / s:<id>, %d of them parked in depots", np, nParked))
end

-- forward: CM.shipVehCap/drainVehCap (below) sell through forgetVehicle, which
-- is defined further down; without this the name resolves to a nil global and
-- a mass sell crashed the originator (2026-09-02, drainVehCap:forgetVehicle nil).
local forgetVehicle
-- (forward declaration of lineKeyFor moved into CM)
-- Vehicle-key-dependent captures (VLINE, VSELL) whose keys were not bound at
-- capture time. A batch buy binds keys asynchronously, so an assign or sell
-- issued in the same breath must WAIT for the binding rather than drop the
-- vehicle. Retried every tick until every id resolves or the window closes.
CM.pendVehCap = {}
K.VEHCAP_WAIT = 8.0        -- game units to keep retrying before giving up
function CM.deferVehCap(entry)
	-- try once now; only queue if something is unresolved
	if CM.shipVehCap(entry) then return end
	CM.pendVehCap[#CM.pendVehCap + 1] = entry
end

-- Returns true when the entry is fully shipped (or definitively empty), false
-- if it still has unresolved ids and should be retried.
function CM.shipVehCap(entry)
	if entry.kind == "VLINE" then
		local k = entry.id and CM.vehKeyFor(entry.id)
		local lk = entry.line and CM.lineKeyFor(entry.line)
		if k and lk then
			log(string.format("VLINE: %s -> line %s stop %d", k, lk, entry.stop))
			CM.scheduleLocal("VLINE", { key = k, line = lk, stop = entry.stop, armed = entry.armed or 0 })
			return true
		end
		return false
	elseif entry.kind == "VSELL" then
		local keys, unresolved = {}, false
		for _, id in ipairs(entry.ids) do
			local k = CM.vehKeyFor(id)
			if k then keys[#keys + 1] = k else unresolved = true end
		end
		-- ship only when EVERY id is resolved, so the batch stays one atomic
		-- sale on all peers; a partial ship would split the money differently
		if unresolved then return false end
		if #keys > 0 then
			local armed = tonumber(entry.armed or 0)
			log(string.format("VSELL: %s%s", table.concat(keys, ","), armed == 1 and " (strict)" or ""))
			CM.scheduleLocal("VSELL", { keys = table.concat(keys, ","), armed = armed })
			-- Forget the ids only if the sale already ran natively here. Under
			-- strict the vehicles still exist; the replay's own callback forgets
			-- them on success (execVehCmd), and forgetting now would make our
			-- own replay fail to resolve the keys it is about to sell.
			if armed ~= 1 then for _, id in ipairs(entry.ids) do forgetVehicle(id) end end
		end
		return true
	end
	return true
end

function CM.drainVehCap()
	if #CM.pendVehCap == 0 then return end
	local now = CM.gameTime() or 0
	local i = 1
	while i <= #CM.pendVehCap do
		local e = CM.pendVehCap[i]
		if CM.shipVehCap(e) then
			table.remove(CM.pendVehCap, i)
		elseif now - (e.since or now) > K.VEHCAP_WAIT then
			if e.kind == "VLINE" then
				log(string.format("VLINE: vehicle %s never keyed within %.0fs -- assignment DROPPED (DIVERGENCE)", tostring(e.id), K.VEHCAP_WAIT))
			else
				local miss = {}
				for _, id in ipairs(e.ids or {}) do if not CM.vehKeyFor(id) then miss[#miss + 1] = tostring(id) end end
				-- ship whatever DID resolve at the deadline rather than lose the whole sale
				local keys = {}
				for _, id in ipairs(e.ids or {}) do local k = CM.vehKeyFor(id); if k then keys[#keys + 1] = k end end
				local armed = tonumber(e.armed or 0)
				if #keys > 0 then
					-- Strict: the unkeyed ones were cancelled here too, so they are
					-- LOST everywhere (the player re-sells them) -- a lost action,
					-- not a divergence. Native: they were sold here only.
					log(string.format("VSELL: shipping %d of %d at the deadline; unkeyed [%s] %s", #keys, #e.ids, table.concat(miss, ","),
						armed == 1 and "LOST on every instance (re-sell them)" or "stay LOCAL (DIVERGENCE)"))
					CM.scheduleLocal("VSELL", { keys = table.concat(keys, ","), armed = armed })
					if armed ~= 1 then for _, id in ipairs(e.ids) do if CM.vehKeyFor(id) then forgetVehicle(id) end end end
				else
					log(string.format("VSELL: %d id(s), none keyed within %.0fs -- %s", #e.ids, K.VEHCAP_WAIT,
						armed == 1 and "sale LOST on every instance (re-sell them)" or "sale stays LOCAL (DIVERGENCE)"))
				end
			end
			table.remove(CM.pendVehCap, i)
		else
			i = i + 1
		end
	end
end

-- DIAGNOSTICS, OFF BY DEFAULT (2026-09-23). watchDepartures and watchTrains
-- below only LOG: nothing they read feeds a command, the queue, the hash or a
-- key. They ran on every update anyway -- a depot query, a MOVE_PATH read per
-- train, and every 300 ticks a read of EVERY vehicle on the map -- which is
-- where a big map's steady update cost and its once-a-window hitch sat.
-- `watch_trains=1` in tpf2_slice.cfg turns both on again (within ~5 s) for
-- the next desync hunt; switching off drops their state, so switching on
-- again starts clean instead of logging stale departures.
function CM.vehWatchOn()
	local on = CM.cfgFlag("watch_trains", false)
	if not on and CM.vehWatchWasOn then
		CM.depotSince = nil
		CM.trainWatch = { list = {}, last = {}, at = -1e9, off = false }
	end
	CM.vehWatchWasOn = on
	return on
end

-- Resolve pending purchase keys: the depot's vehicle that is not yet known.
-- Which STEP each keyed vehicle leaves its depot on, logged on every instance:
-- two clones bought 0.8 s apart onto one line left the same depot in opposite
-- order on the two games (a:58/a:59, 2026-09-16) with every command of ours on
-- the same step on both, so the order was decided inside the engine. This
-- names the step so the next pair says whether the departures themselves
-- differ. One transportVehicleSystem query per tick.
function CM.watchDepartures()
	local parked = {}
	local ok = pcall(function()
		local st = api.type.enum.TransportVehicleState.IN_DEPOT
		if st == nil then return end
		local list = api.engine.system.transportVehicleSystem.getVehiclesWithState(st)
		for i = 1, #list do parked[list[i]] = true end
	end)
	if not ok then return end
	local step = CM.stepOf(CM.gameTime() or 0)
	CM.depotSince = CM.depotSince or {}
	for vid, since in pairs(CM.depotSince) do
		if not parked[vid] then
			local key = CM.vehKeyOf[vid] or (CM.primedVeh[vid] and ("s:" .. tostring(vid))) or ("id " .. tostring(vid))
			log(string.format("veh: %s left its depot at step %d (parked since step %d)", key, step, since))
			CM.depotSince[vid] = nil
		end
	end
	for vid in pairs(parked) do
		if not CM.depotSince[vid] then CM.depotSince[vid] = step end
	end
end

-- TRAIN PATHS AND HALTS, STEP-STAMPED (2026-09-16). A desync at t=19008 had no
-- command in 1,450 game units, identical positions 288 units earlier, identical
-- edge/node ids at the junction, and the world hash still equal -- yet on one
-- game two trains queued on one track while the other track's train went
-- through, and on the other game the opposite. That is something the engine
-- decides on its own: which train gets a junction, when a path result lands.
-- Every train's path signature (edge count, first and last edge) and its
-- stop/go transitions are logged with the SIM STEP, so two games' logs can be
-- diffed to the step: a path that changes on step N here and N+2 there is the
-- finding. Rail only, refreshed every 300 ticks, one MOVE_PATH read per train
-- per update; off past 200 trains.
CM.trainWatch = { list = {}, last = {}, at = -1e9, off = false }
function CM.watchTrains()
	local W = CM.trainWatch
	if W.off then return end
	local step = CM.stepOf(CM.gameTime() or 0)
	if CM.ticks - W.at >= 300 then
		W.at = CM.ticks
		local list, ok = {}, pcall(function()
			local rail = api.type.enum.Carrier.RAIL
			local t = game.interface.getEntities({ radius = 999999 }, { type = "VEHICLE" }) or {}
			for _, vid in pairs(t) do
				local tv = api.engine.getComponent(vid, api.type.ComponentType.TRANSPORT_VEHICLE)
				if tv and tv.carrier == rail then list[#list + 1] = vid end
			end
		end)
		if not ok then W.off = true; log("TRAIN watch: cannot list rail vehicles -- off"); return end
		if #list > 200 then W.off = true; log(string.format("TRAIN watch: %d trains -- off", #list)); return end
		table.sort(list)
		W.list = list
		local keep = {}
		for _, vid in ipairs(list) do keep[vid] = W.last[vid] end
		W.last = keep
	end
	for _, vid in ipairs(W.list) do
		local okR, err = pcall(function()
			local mp = api.engine.getComponent(vid, api.type.ComponentType.MOVE_PATH)
			if not mp then return end
			local edges = mp.path.edges
			local n = #edges
			local sig = n .. ":" .. (n > 0 and tostring(edges[1].edgeId.entity) or "-") .. ":" .. (n > 0 and tostring(edges[n].edgeId.entity) or "-")
			local speed = mp.dyn.speed or 0
			local idx = mp.dyn.pathPos and mp.dyn.pathPos.edgeIndex or -1
			local key = CM.vehKeyOf[vid] or (CM.primedVeh[vid] and ("s:" .. tostring(vid))) or ("id " .. tostring(vid))
			local L = W.last[vid]
			if not L then W.last[vid] = { sig = sig, speed = speed, since = step }; return end
			if sig ~= L.sig then
				log(string.format("TRAIN %s path -> %s at step %d (was %s; idx %d)", key, sig, step, L.sig, idx))
				L.sig = sig
			end
			local wasMoving, moving = (L.speed or 0) > 0.01, speed > 0.01
			if wasMoving ~= moving then
				local state = "?"
				pcall(function() state = tostring(api.engine.getComponent(vid, api.type.ComponentType.TRANSPORT_VEHICLE).state) end)
				local edge = (idx >= 0 and idx < n) and tostring(edges[idx + 1].edgeId.entity) or "?"
				if moving then
					log(string.format("TRAIN %s moving at step %d after %d steps halted (edge %s idx %d/%d state %s)", key, step, step - (L.since or step), edge, idx, n, state))
				else
					log(string.format("TRAIN %s halted at step %d (edge %s idx %d/%d state %s)", key, step, edge, idx, n, state))
				end
				L.since = step
			end
			L.speed = speed
		end)
		if not okR then
			W.off = true
			log("TRAIN watch: MOVE_PATH unreadable (" .. tostring(err) .. ") -- off")
			return
		end
	end
end

-- THE NAME A BUY GETS IS LOCAL (2026-09-19). No instance names a bought vehicle:
-- the engine does, from ITS OWN language file and ITS OWN per-type counter
-- ("Train 7" on an English game, "Zug 7" on a German one; a different number
-- when a buy failed on one side). Under strict replay every instance creates
-- the vehicle itself, so nothing on the wire ever carried a name, and the
-- native reservation-order patch (slice_hook.cpp, "TRAIN RESERVATION ORDER")
-- ranks trains BY NAME: two peers whose copies of one train are named
-- differently send it through a junction in a different order. The r lane of
-- the world hash saw exactly that after every train purchase between an
-- English and a German game (logs of 2026-09-18: "DESYNC (train names)" a
-- stamp after each new train left its depot, geometry equal throughout).
--
-- So the ORIGINATOR's copy is the name. Once its key binds here, the name the
-- engine gave it travels as a VNAME with the buy's key -- the same command a
-- player's rename already uses -- and every peer renames its copy. A peer whose
-- key is not bound yet retries on the step grid (CM.execSetName). The
-- originator itself skips the apply: it already holds that name, and a
-- make.setName is never echoed by the slice. Clones and company buys take the
-- same path, as they bind through the same poll.
local function shipVehicleName(key, vid)
	local o = tostring(key):match("^(%a+):")
	if o ~= K.INSTANCE then return end
	local nm = nil
	pcall(function()
		local nc = api.engine.getComponent(vid, api.type.ComponentType.NAME)
		if nc and nc.name ~= nil then nm = tostring(nc.name) end
	end)
	if not nm or nm == "" then
		log(string.format("VNAME: vehicle %s (%d) has no name to share -- the peers keep their own", key, vid))
		return
	end
	local esc = CM.escName and CM.escName(nm)
		or (nm:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
	CM.scheduleLocal("VNAME", { kind = "veh", key = key, name = esc, skipOrigin = 1 })
	log(string.format("VNAME: vehicle %s = %s (the engine's name here, shipped so every peer's copy is named the same)", key, esc))
end
CM.shipVehicleName = shipVehicleName

function CM.pollVehKeys()
	if #pendingVehKeys == 0 then return end
	local now = CM.gameTime()
	if not now then return end
	-- Oldest pending key first, each taking the smallest unknown id: two
	-- purchases landing in one tick keep their identities in order.
	local resolved = {}
	for i = 1, #pendingVehKeys do
		local p = pendingVehKeys[i]
		local fresh, total = {}, 0
		local ents = {}
		for idx, v in ipairs(depotVehicles(p.depot)) do
			total = total + 1
			if not knownVeh[v] then
				local pt = nil
				pcall(function()
					local tv = api.engine.getComponent(v, api.type.ComponentType.TRANSPORT_VEHICLE)
					local v0 = tv and tv.transportVehicleConfig and tv.transportVehicleConfig.vehicles and tv.transportVehicleConfig.vehicles[1]
					if v0 then pt = tonumber(v0.purchaseTime) end
				end)
				ents[#ents + 1] = { id = v, idx = idx, pt = pt or 0 }
			end
		end
		-- WHICH new vehicle is this key? The key names the N-th purchase, so it
		-- must bind to the N-th CREATED vehicle on every instance -- the same
		-- physical truck in the same depot slot. Ascending entity id was wrong
		-- (ids are recycled differently per instance). Order of preference:
		--   1. the entity the buy command itself returned (peer replay; exact),
		--   2. purchase time, then the engine's enumeration order (originator's
		--      native buys; creation order as far as the API shows it).
		if p.hint and not knownVeh[p.hint] then
			local hinted = nil
			for _, e in ipairs(ents) do if e.id == p.hint then hinted = e end end
			if hinted then ents = { hinted } end
		end
		table.sort(ents, function(a, b)
			if a.pt ~= b.pt then return a.pt < b.pt end
			return a.idx < b.idx
		end)
		for _, e in ipairs(ents) do fresh[#fresh + 1] = e.id end
		if #ents > 1 then
			local parts = {}
			for _, e in ipairs(ents) do parts[#parts + 1] = string.format("%d@%s#%d", e.id, tostring(e.pt), e.idx) end
			log(string.format("VEHORDER %s: %d candidates [id@purchaseTime#enum] %s -> %d%s", p.key, #ents,
				table.concat(parts, " "), fresh[1], p.hint and (" (hint " .. tostring(p.hint) .. ")") or ""))
		end
		if #fresh >= 1 then
			registerVehKey(p.key, fresh[1])
			shipVehicleName(p.key, fresh[1])
			-- companies mode: a remote company's purchase landed on our player;
			-- hand the vehicle over and move the cost (balance delta since apply).
			if p.company and CM.cmMode == "companies" then
				-- A vehicle ON A LINE inherits its line's owner; setPlayer on it
				-- trips a FATAL engine assert (interface.cpp:2340, seen live). The
				-- Companies mod's rule (v10 followsLine): reassign the LINE, skip the
				-- vehicle. Only a depot/unassigned vehicle needs its own setPlayer.
				local onALine = false
				pcall(function()
					local tv = api.engine.getComponent(fresh[1], api.type.ComponentType.TRANSPORT_VEHICLE)
					onALine = (tv ~= nil and tv.line ~= nil and tv.line ~= -1 and tv.line ~= 0)
				end)
				if onALine then CM.cmLog(string.format("CM: vehicle %d is on a line -> follows its line, setPlayer skipped", fresh[1]))
				else CM.cmReassignEntity(fresh[1], p.company, "vehicle") end
				local nowBal = CM.cmBalance(CM.cmCompanyPid[CM.cmMyCompany])
				if p.bal0 and nowBal then CM.cmTransferCost(p.company, p.bal0 - nowBal, "VBUY " .. p.key) end
			end
			resolved[#resolved + 1] = i
		elseif now - p.since > 6 then
			log(string.format("veh: key %s never produced a vehicle in depot %s (%d listed) -- dropped",
				p.key, tostring(p.depot), total))
			resolved[#resolved + 1] = i
		end
	end
	for k = #resolved, 1, -1 do table.remove(pendingVehKeys, resolved[k]) end
end

-- A sold vehicle's key must not outlive it: entity ids get reused.
function forgetVehicle(vid)
	local key = CM.vehKeyOf[vid]
	if key then vehIdOf[key] = nil; vehKeysGen = vehKeysGen + 1 end
	CM.vehKeyOf[vid] = nil
	-- ...and neither must "known": the next vehicle to reuse the id was skipped by
	-- pollVehKeys and the bind hint, so its buy was dropped and it never got a key
	-- (CM.forgetLine does the same for lines). primedVeh too, or a save vehicle's
	-- "s:<id>" went on resolving to whatever now has that id.
	knownVeh[vid] = nil
	CM.primedVeh[vid] = nil
end

local function expectVehicle(key, depotChild, company, hint, bal0)
	-- companies mode: remember the origin company and our balance BEFORE the
	-- purchase lands, so the bind step can hand the vehicle over and move the
	-- exact cost (balance delta) to that company.
	-- (a caller that bought as our own player passes the balance from before its buy)
	if bal0 == nil then
		bal0 = (company and CM.cmMode == "companies") and CM.cmBalance(CM.cmCompanyPid[CM.cmMyCompany]) or nil
	end
	pendingVehKeys[#pendingVehKeys + 1] = { key = key, depot = depotChild, since = CM.gameTime() or 0, company = company, bal0 = bal0, hint = hint }
end

-- The host's own buy is shipped one tick LATE, on purpose: once the new
-- vehicle exists here, so the wire carries its real purchaseTime. The native
-- buy applies at the click's sim-step and cannot be cancelled (the depot
-- window waits for it); the peers' replay applies at the stamp, ~3 steps
-- later -- the one host-only difference left in a buy, and purchaseTime is
-- what a vehicle keeps from its creation step. B and C (both replays) stay at
-- 0.00 m with each other while A drifts after a batch buy (2026-09-02); giving
-- every instance the same purchaseTime is the cheapest test of that link.
CM.parkedBuys = {}
function CM.shipParkedBuys()
	if #CM.parkedBuys == 0 then return end
	local now = CM.gameTime() or 0
	local claimed = {}
	local i = 1
	while i <= #CM.parkedBuys do
		local pb = CM.parkedBuys[i]
		local found, pt = nil, nil
		pcall(function()
			local best
			for _, v in ipairs(depotVehicles(pb.depot)) do
				if not knownVeh[v] and not claimed[v] then
					local vpt = vehPurchaseTime(v) or 0
					if not best or vpt < best.pt then best = { id = v, pt = vpt } end
				end
			end
			if best then found, pt = best.id, best.pt end
		end)
		if found then
			claimed[found] = true
			pb.args.pt = pt or -1
			CM.scheduleLocal("VBUY", pb.args)
			-- our own new vehicle gets the same key the peer will use; the hint
			-- binds exactly this one even when several are fresh
			expectVehicle(K.INSTANCE .. ":" .. tostring(CM.seqNo), pb.depot, nil, found)
			log(string.format("VBUY: shipped once vehicle %d existed, purchaseTime=%s (%.1f s after the click)",
				found, tostring(pt), now - pb.since))
			pcall(CM.cmColorNewVehicle, K.INSTANCE .. ":" .. tostring(CM.seqNo))
			table.remove(CM.parkedBuys, i)
		elseif now - pb.since > 1.5 then
			CM.scheduleLocal("VBUY", pb.args)
			expectVehicle(K.INSTANCE .. ":" .. tostring(CM.seqNo), pb.depot)
			log("VBUY: no new vehicle seen in the depot within 1.5 s -- shipped without purchaseTime")
			pcall(CM.cmColorNewVehicle, K.INSTANCE .. ":" .. tostring(CM.seqNo))
			table.remove(CM.parkedBuys, i)
		else
			i = i + 1
		end
	end
end

-- ---------- vehicles: BuyVehicle replication ----------
--
-- Optimistic-local like constructions: the originator's buy proceeds natively
-- (never cancelled -- a cancelled BuyVehicle is untested territory and a wrong
-- vehicle type in a depot is an uncatchable native assert), and the peer buys
-- the SAME config into the depot found at the SAME position. Model ids travel
-- as file names, depots as positions; nothing on the wire is an entity id.
-- Vehicle identity for later commands (sell / line / send-to-depot) is a
-- separate problem, not solved here.
-- ---------- names and colours ----------
--
-- SetName and SetColor take an entity, and an entity id means nothing on the
-- other machine -- so what travels is the same key the vehicle and line channels
-- already use, or a position for a construction. kind says which registry to ask,
-- because a vehicle and a line can hold the same number.
local function targetFor(kind, key)
	if kind == "veh" then return vehIdFor(key) end
	if kind == "line" then return CM.lineIdFor(key) end
	if kind == "con" then
		local rec = CM.consByKey[key]
		if rec and rec.id then
			local alive = false
			pcall(function() alive = api.engine.entityExists(rec.id) end)
			if alive then return rec.id end
		end
		local kx, ky = tostring(key):match("^(%-?[%d%.]+)/(%-?[%d%.]+)$")
		if kx then return CM.constructionAt(tonumber(kx), tonumber(ky)) end
	end
	return nil
end

-- OUR OWN COLOUR REPLAYS CAME BACK AS NEW PLAYER ACTIONS (2026-09-10). The slice
-- tells a replay from a player's click by the factory's return address: the
-- scripting wrappers sit in 0xcec000..0xcf2000. api.cmd.make.setColor is the
-- exception -- it reaches SetColor from 0xc3848e (measured, 493,256 captures;
-- make.setName returns inside the block, 0xceedbf, so names never echoed). So
-- every replayed VCOLOR was captured and shipped again as a new command, every
-- peer replayed that, and so on: with four instances one colour change grew to
-- ~100,000 queued commands in ten minutes and froze all four games. A replay
-- leaves an expectation here, and inject.lua drops the capture that matches it
-- (same entity, same colour, within 600 ticks) instead of shipping it.
CM.colorEchoes = {}
function CM.expectColorEcho(id, r, g, b)
	local now, keep = CM.ticks or 0, {}
	for _, e in ipairs(CM.colorEchoes) do
		if now - e.at <= 600 then keep[#keep + 1] = e end
	end
	keep[#keep + 1] = { id = id, r = r, g = g, b = b, at = now }
	CM.colorEchoes = keep
end
function CM.takeColorEcho(id, r, g, b)
	local now, keep, hit = CM.ticks or 0, {}, false
	for _, e in ipairs(CM.colorEchoes) do
		if now - e.at <= 600 then
			if not hit and e.id == id and math.abs(e.r - r) < 0.0005
					and math.abs(e.g - g) < 0.0005 and math.abs(e.b - b) < 0.0005 then
				hit = true
			else
				keep[#keep + 1] = e
			end
		end
	end
	CM.colorEchoes = keep
	return hit
end

function CM.execSetName(c)
	if tonumber(c.skipOrigin or 0) == 1 and c.origin == K.INSTANCE then return end
	-- A vehicle name whose key is not bound yet (the buy it follows is still
	-- draining, or its VBUY arrived behind this) retries on the same step grid
	-- and budget as a company paint: the buy's own name ships right behind the
	-- buy (shipVehicleName), and a batch of buys binds slower than that.
	if tostring(c.kind or "") == "veh" and c.key and not targetFor("veh", tostring(c.key)) then
		c.tries = (c.tries or 0) + 1
		if c.tries <= (K.VCOLOR_RETRY_MAX or 50) then
			c.notBeforeStep = (c.notBeforeStep or CM.stepOf(c.at)) + K.VLINE_RETRY_STEPS
			CM.retryQueue = CM.retryQueue or {}
			CM.retryQueue[#CM.retryQueue + 1] = c
			if c.tries == 1 or c.tries == 10 then
				log(string.format("VNAME seq=%s: vehicle key %s not bound yet -- retry %d (step %d)", tostring(c.seq), tostring(c.key), c.tries, c.notBeforeStep))
			end
			return
		end
	end
	local ok, err = pcall(function()
		local id = targetFor(tostring(c.kind or ""), tostring(c.key or ""))
		if not id then
			log(string.format("VNAME seq=%s: no local %s for key %s -- skipped%s",
				tostring(c.seq), tostring(c.kind), tostring(c.key), (c.tries or 0) > 0 and string.format(" after %d retries", c.tries) or ""))
			return
		end
		local name = CM.unescName(tostring(c.name or ""))
		api.cmd.sendCommand(api.cmd.make.setName(id, name), function(_, okc)
			log(string.format("EXEC VNAME seq=%s %s %s -> %d name=%q success=%s",
				tostring(c.seq), tostring(c.kind), tostring(c.key), id, name, tostring(okc)))
		end)
	end)
    if not ok then log("exec VNAME error: " .. tostring(err)) end
end

function CM.execSetColor(c)
	if tonumber(c.skipOrigin or 0) == 1 and c.origin == K.INSTANCE then return end
	-- A vehicle paint whose key is not bound yet (its buy is still draining, one
	-- per tick, or its VBUY arrived behind this) retries on the same step grid
	-- as a VLINE, K.VCOLOR_RETRY_MAX times: the company paint follows the buy by
	-- a few units and a batch of buys drains slower than that (2026-09-16).
	if tostring(c.kind or "") == "veh" and c.key and not targetFor("veh", tostring(c.key)) then
		c.tries = (c.tries or 0) + 1
		if c.tries <= (K.VCOLOR_RETRY_MAX or 50) then
			c.notBeforeStep = (c.notBeforeStep or CM.stepOf(c.at)) + K.VLINE_RETRY_STEPS
			CM.retryQueue = CM.retryQueue or {}
			CM.retryQueue[#CM.retryQueue + 1] = c
			if c.tries == 1 or c.tries == 10 then
				log(string.format("VCOLOR seq=%s: vehicle key %s not bound yet -- retry %d (step %d)", tostring(c.seq), tostring(c.key), c.tries, c.notBeforeStep))
			end
			return
		end
	end
	local ok, err = pcall(function()
		local id = targetFor(tostring(c.kind or ""), tostring(c.key or ""))
		if not id then
			log(string.format("VCOLOR seq=%s: no local %s for key %s -- skipped%s",
				tostring(c.seq), tostring(c.kind), tostring(c.key), (c.tries or 0) > 0 and string.format(" after %d retries", c.tries) or ""))
			return
		end
		local r, g, b = tonumber(c.r) or 0, tonumber(c.g) or 0, tonumber(c.b) or 0
		-- rgb, when the capture sent it, is the exact colour; r/g/b crossed the wire at %.4f
		local er, eg, eb = tostring(c.rgb or ""):match("^([^,]+),([^,]+),([^,]+)$")
		if tonumber(er) and tonumber(eg) and tonumber(eb) then r, g, b = tonumber(er), tonumber(eg), tonumber(eb) end
		-- the slice captures this replay as if a player had clicked (CM.expectColorEcho)
		CM.expectColorEcho(id, r, g, b)
		api.cmd.sendCommand(api.cmd.make.setColor(id, api.type.Vec3f.new(r, g, b)), function(_, okc)
			log(string.format("EXEC VCOLOR seq=%s %s %s -> %d rgb=%.2f,%.2f,%.2f success=%s",
				tostring(c.seq), tostring(c.kind), tostring(c.key), id, r, g, b, tostring(okc)))
		end)
	end)
	if not ok then log("exec VCOLOR error: " .. tostring(err)) end
end

local pendingLineOrders = {}
function CM.execVehCmd(c)
	-- A delayed automatic assignment must not undo a newer player order.
	if c.op == "VLINE" and c.key then
		if c.lineStarted then
			if pendingLineOrders[c.key] ~= c then return end
		else
			c.lineStarted = true
			pendingLineOrders[c.key] = c
		end
	elseif c.op == "VDEPOT" and c.key then
		pendingLineOrders[c.key] = nil
	elseif c.op == "VSELL" then
		for key in tostring(c.keys or ""):gmatch("[^,]+") do pendingLineOrders[key] = nil end
	end
	-- Even an uncancelled local order supersedes a pending automatic search,
	-- but it must not be applied twice (Reverse, for example, is a toggle).
	if c.origin == K.INSTANCE and (not K.STRICT_OPS[c.op] or tonumber(c.armed or 1) == 0) then
		if c.op == "VLINE" and c.key then pendingLineOrders[c.key] = nil end
		log(string.format("%s seq=%s: originator already applied locally, skipping", c.op, tostring(c.seq)))
		return
	end
	if c.origin == K.INSTANCE then
		log(string.format("%s seq=%s: STRICT -- originator replaying at stamp (local was cancelled)", c.op, tostring(c.seq)))
	end
	-- A VLINE whose vehicle key is not bound yet (its buy is still draining one
	-- per tick, or its buy callback has not fired) must WAIT, not skip: skipping
	-- left the vehicle unassigned on the peer while the host assigned it, and a
	-- setLine on the unresolved id crashed both peers on GetComponentDataIndex
	-- (2026-09-01). Same retry the "line not here yet" path uses.
	-- EVERY instance, the originator included (2026-09-16): its strict buy
	-- replays like everyone's, so its key binds a tick after the stamp too. The
	-- originator used to fall through to "unknown vehicle key" and DROP the
	-- assignment while the peers retried and assigned: seven cloned trucks
	-- stayed parked on the host and ran on the joiner (a:40..a:46, v64 vs v65).
	if c.op == "VLINE" then
		local haveAll = true
		if c.key and not vehIdFor(c.key) then haveAll = false end
		if not haveAll then
			c.tries = (c.tries or 0) + 1
			-- advance by a FIXED number of steps from this command's own
			-- (agreed) target, never from local game-time: the retry schedule
			-- is then the same sim-steps on every instance. FOR AS LONG AS IT
			-- TAKES (2026-09-16): the 30-try cap left a vehicle unassigned when a
			-- big batch's buys drained one per tick for longer than that -- a limit
			-- on how many vehicles a player may buy at once. Only a buy that failed
			-- here never binds, and that is already a missing vehicle on this game.
			c.notBeforeStep = (c.notBeforeStep or CM.stepOf(c.at)) + K.VLINE_RETRY_STEPS
			CM.retryQueue = CM.retryQueue or {}
			CM.retryQueue[#CM.retryQueue + 1] = c
			if c.tries == 1 or c.tries == 10 or c.tries % 100 == 0 then
				log(string.format("VLINE seq=%s: vehicle key %s not bound yet -- retry %d (step %d)%s", tostring(c.seq), tostring(c.key), c.tries, c.notBeforeStep,
					c.tries >= 100 and "; if its buy failed here this vehicle is missing on this game (DIVERGENCE)" or ""))
			end
			return
		end
	end
	local ok, err = pcall(function()
		local function resolve(key)
			local id = vehIdFor(key)
			if not id then log(string.format("%s seq=%s: unknown vehicle key %s", c.op, tostring(c.seq), tostring(key))) end
			return id
		end
		local cmds = {}
		if c.op == "VSELL" then
			for key in tostring(c.keys or ""):gmatch("[^,]+") do
				local id = resolve(key)
				if id then cmds[#cmds + 1] = { api.cmd.make.sellVehicle(id), "sell " .. key, id } end
			end
		elseif c.op == "VDEPOT" then
			local id = resolve(c.key)
			if id then cmds[#cmds + 1] = { api.cmd.make.sendToDepot(id, tonumber(c.sell) == 1), "sendToDepot " .. tostring(c.key) } end
		elseif c.op == "VREV" then
			local id = resolve(c.key)
			if id then cmds[#cmds + 1] = { api.cmd.make.reverseVehicle(id), "reverse " .. tostring(c.key) } end
		elseif c.op == "VSTOP" then
			-- the stop/go toggle: an absolute state, so a duplicate is harmless
			local id = resolve(c.key)
			if id then cmds[#cmds + 1] = { api.cmd.make.setUserStopped(id, tonumber(c.stopped) == 1), "setUserStopped " .. tostring(c.key) } end
		elseif c.op == "VLINE" then
			local id = resolve(c.key)
			local line = CM.lineIdFor(c.line)
			-- A line the peer has not finished building yet is not a lost cause:
			-- LCREATE and its LUPDATE stops can still be in flight, or waiting on
			-- a station that has not replicated. Retry for a while instead of
			-- dropping the assignment, which leaves that vehicle unassigned on
			-- this instance for good (seen live 2026-08-31: the line's stop could
			-- not be resolved, the line was dropped, and every VLINE for it then
			-- failed).
			if id and not line then
				c.tries = (tonumber(c.tries) or 0) + 1
				-- DETERMINISTIC retry step from the AGREED stamp, never local
				-- game-time: rewriting c.at to nowG+1 put the retry on a
				-- different sim-step on each instance, so a vehicle that needed
				-- one retry left the depot a step apart on host and peers -- the
				-- "vehicles left at different times" drift (2026-09-08). Matches
				-- the vehicle-key retry above. NOT straight back onto `queue`:
				-- the pump rebuilds that table (`queue = keep`) and would discard
				-- the append; the retry list is merged in, and the seq forgiven,
				-- at the top of the next pump. No try cap (it was 20, 2026-09-16):
				-- a line still on its way through a big batch is not a lost one.
				c.notBeforeStep = (c.notBeforeStep or CM.stepOf(c.at)) + K.VLINE_RETRY_STEPS
				CM.retryQueue = CM.retryQueue or {}
				CM.retryQueue[#CM.retryQueue + 1] = c
				if c.tries == 1 or c.tries == 10 or c.tries % 100 == 0 then
					log(string.format("VLINE seq=%s: line %s not here yet -- retry %d (step %d)%s",
						tostring(c.seq), tostring(c.line), c.tries, c.notBeforeStep,
						c.tries >= 100 and string.format("; if its LCREATE failed here vehicle %s stays unassigned on this game (DIVERGENCE)", tostring(c.key)) or ""))
				end
				return
			end
			if id and line then
				-- The script API refused -1 in earlier tests. For automatic selection
				-- try stops in line order, on agreed steps. Stop 0 alone is insufficient:
				-- a real train from the Spitzkehre depot failed at 0 and succeeded at 1.
				-- Explicit player-selected stops must never fall back to another stop.
				local stopIx = tonumber(c.stop) or 0
				if stopIx < 0 then
					stopIx = c.autoStop or 0
					local lc = api.engine.getComponent(line, api.type.ComponentType.LINE)
					local count = lc and lc.stops and #lc.stops or 0
					c.autoStopCount = math.min(c.autoStopCount or count, count)
					if stopIx >= c.autoStopCount then
						pendingLineOrders[c.key] = nil
						log(string.format("VLINE seq=%s: no remaining stop on line %s -- unassigned", tostring(c.seq), tostring(c.line)))
						return
					end
				end
				local okMake, made = pcall(api.cmd.make.setLine, id, line, stopIx)
				if okMake and made then
					cmds[#cmds + 1] = { made, "setLine " .. tostring(c.key)
						.. " line=" .. tostring(c.line) .. " stop=" .. tostring(stopIx)
						.. " requestedStop=" .. tostring(c.stop), nil, stopIx }
				else
					pendingLineOrders[c.key] = nil
					log(string.format("VLINE seq=%s: setLine(%s:%s, %s:%s, %s) refused by the maker: %s",
						tostring(c.seq), type(id), tostring(id), type(line), tostring(line),
						tostring(stopIx), tostring(made)))
				end
			end
		end
		for _, pair in ipairs(cmds) do
			local what, vid = pair[2], pair[3]
			local attemptedStop = pair[4]
			local sentTick = CM.ticks
			api.cmd.sendCommand(pair[1], function(res, success)
				local why = string.format(" step=%d +%d ticks", CM.stepOf(CM.gameTime() or 0), (CM.ticks or 0) - sentTick)
				if not success then
					-- the engine's own reason, which this callback used to discard:
					-- "success=false" alone cannot tell a refused command from a lost one
					pcall(function()
						local es = res and res.resultProposalData and res.resultProposalData.errorState
						if es then
							why = why .. " critical=" .. tostring(es.critical)
							for i = 1, #es.messages do why = why .. " '" .. tostring(es.messages[i]) .. "'" end
						end
					end)
				end
				log(string.format("EXEC %s seq=%s origin=%s at=%s %s success=%s%s",
					c.op, tostring(c.seq), tostring(c.origin), tostring(c.at), what, tostring(success), why))
				if success and c.op == "VSELL" and vid then forgetVehicle(vid) end
				if success and CM.actionSoundSuccess then pcall(CM.actionSoundSuccess, c) end
				if c.op == "VLINE" and pendingLineOrders[c.key] == c then
					if not success and (tonumber(c.stop) or 0) < 0
							and attemptedStop + 1 < (c.autoStopCount or 0) then
						c.autoStop = attemptedStop + 1
						-- Never dispatch from a callback or use local frame/game time.
						c.notBeforeStep = (c.notBeforeStep or CM.stepOf(c.at)) + K.VLINE_RETRY_STEPS
						CM.retryQueue = CM.retryQueue or {}
						CM.retryQueue[#CM.retryQueue + 1] = c
						log(string.format("VLINE seq=%s: trying stop %d on line %s at step %d",
							tostring(c.seq), c.autoStop, tostring(c.line), c.notBeforeStep))
					else
						pendingLineOrders[c.key] = nil
					end
				end
			end)
		end
	end)
	if not ok then log(string.format("exec%s error: %s", tostring(c.op), tostring(err))) end
end

-- AUTO-LOAD FLAGS ARE BITS (2026-09-10). In the engine
-- TransportVehiclePart.autoLoadConfig is a std::vector<bool>: one flag per
-- compartment of the model, packed into 32-bit words (the word array at +0x60 of
-- the 0x80-byte part record, the flag count at +0x78). The slice copies the word
-- array as if it were a vector<int>, so a one-compartment vehicle shipped {1},
-- right by luck, and the two-compartment Rigi steamer shipped {3}: one flag
-- against two load slots. Every instance's replayed buy then failed the engine
-- assert "ve.autoLoadConfig.size() == ve.part.loadConfig.size()"
-- (vehicle_util_engine.cpp, UpdateConfigFromModelIds), the boat never got its
-- key, and its line assignment was dropped: "boats can't assign a line". The
-- Lua property takes one number per compartment, so the words become exactly
-- nSlots 0/1 flags. A list that already has one 0/1 per slot passes through; an
-- empty one (older wire lines) means auto-load on, the UI's default.
function CM.autoLoadFlags(words, nSlots)
	local out = {}
	nSlots = tonumber(nSlots) or 0
	if nSlots <= 0 then return out end
	if #words == 0 then
		for j = 1, nSlots do out[j] = 1 end
		return out
	end
	local perSlot = (#words == nSlots)
	for j = 1, (perSlot and nSlots or 0) do
		local v = tonumber(words[j])
		if v ~= 0 and v ~= 1 then perSlot = false; break end
	end
	for j = 0, nSlots - 1 do
		if perSlot then
			out[j + 1] = math.floor(tonumber(words[j + 1]))
		else
			local w = tonumber(words[math.floor(j / 32) + 1]) or 0
			if w < 0 then w = w + 4294967296 end
			out[j + 1] = math.floor(w / 2 ^ (j % 32)) % 2
		end
	end
	return out
end

-- The TransportVehicleConfig a command carries, rebuilt on this instance.
--
-- VBUY and VREPL ship the SAME encoding (name~loads~colour~autoloads~reversed;...
-- plus a vehicleGroups list), so they decode it with the same code: a second copy of
-- this would drift the moment one op learned about a new field, and a wrong
-- config is a wrong vehicle in a depot -- an uncatchable native assert away.
-- A CM field (not a `local function`): the chunk is at Lua 5.1's 200-local limit.
-- It was a global, leaking into the game-script state other mods share.
--
-- RAISES on a part this peer cannot build (unknown model, malformed spec). Both
-- callers run it inside their pcall, so the command is logged and skipped
-- instead of half-applied.
--
-- `keep` (VREPL only, from CM.vehPartsOf): the replaced vehicle's own parts. A part
-- of the new consist that the vehicle already has keeps that part's purchaseTime
-- and condition; only a part it did not have is bought at the stamp. See execVReplace.
function CM.buildVehConfig(c, keep)
	local config = api.type.TransportVehicleConfig.new()
	local u = 0
	local kept = 0
	local used = {}
	for spec in tostring(c.parts or ""):gmatch("[^;]+") do
		local name, loads, col, autos, rev = spec:match("^([^~]*)~([^~]*)~([^~]*)~([^~]*)~([^~]*)$")
		if not name then
			-- a four-field spec (before the reversed flag rode along): every part forward
			name, loads, col, autos = spec:match("^([^~]*)~([^~]*)~([^~]*)~([^~]*)$")
			rev = "0"
		end
		if not name then error("bad part spec: " .. spec) end
		local mid = tonumber(name:match("^#(%-?%d+)$") or "")
		if not mid then pcall(function() mid = api.res.modelRep.find(name) end) end
		if not mid or mid < 0 then error("model not found on this peer: " .. name) end
		local part = api.type.VehiclePart.new()
		part.modelId = mid
		local lc = part.loadConfig
		local n = 0
		for v in loads:gmatch("[^/]+") do n = n + 1; lc[n] = tonumber(v) or 0 end
		-- an empty loadConfig is a native assert (`!loadConfig.empty()`), not an error
		if n == 0 then error("part without load slots: " .. spec) end
		part.loadConfig = lc
		-- the originator's flag (the slice reads it at VehiclePart+0x04); a turned
		-- wagon or an ICE's tail head used to come out facing forward on every
		-- instance, the originator's included (its buy is replayed too)
		part.reversed = (rev == "1")
		local r, g, b = col:match("^([^,]+),([^,]+),([^,]+)$")
		part.color = api.type.Vec3f.new(tonumber(r) or -1, tonumber(g) or -1, tonumber(b) or -1)
		part.logo = ""
		local tvp = api.type.TransportVehiclePart.new()
		-- purchaseTime is game-time in ms (measured on a native buy: 2771200 at
		-- t=2771.2). Zero is what every replayed vehicle carried, and every
		-- replayed buy produced a non-fatal engine assert + an ~800 KB minidump
		-- (the visible stall on a buy). The stamp is identical on every peer, so
		-- it is deterministic; it is also within a second of the originator's.
		-- the originator's real purchaseTime when the wire has it (it ships the
		-- buy once its vehicle exists); the stamp only as the fallback
		local pt = tonumber(c.pt)
		if pt and pt > 0 then tvp.purchaseTime = math.floor(pt)
		else tvp.purchaseTime = math.floor((tonumber(c.at) or 0) * 1000) end
		tvp.maintenanceState = 1.0
		tvp.targetMaintenanceState = 0
		-- the first part of the old consist with this model that no earlier part took
		local old = nil
		for j = 1, #(keep or {}) do
			if not used[j] and keep[j].modelId == mid then old = keep[j]; used[j] = true; break end
		end
		if old then
			tvp.purchaseTime = old.purchaseTime
			tvp.maintenanceState = old.maintenanceState
			tvp.targetMaintenanceState = old.targetMaintenanceState
			kept = kept + 1
		end
		-- exactly one 0/1 per load slot, or the engine asserts (CM.autoLoadFlags)
		local words = {}
		for v in autos:gmatch("[^/]+") do words[#words + 1] = tonumber(v) or 0 end
		local flags = CM.autoLoadFlags(words, n)
		local alc = tvp.autoLoadConfig
		for j = 1, #flags do alc[j] = flags[j] end
		tvp.autoLoadConfig = alc
		tvp.part = part
		u = u + 1
		config.vehicles[u] = tvp
	end
	if u == 0 then error("no parts") end
	local grp = config.vehicleGroups
	local ng = 0
	for v in tostring(c.groups or ""):gmatch("[^/]+") do ng = ng + 1; grp[ng] = tonumber(v) or 1 end
	if ng == 0 then grp[1] = u end
	config.vehicleGroups = grp
	return config, u, kept
end

-- A vehicle's parts as buildVehConfig's `keep` wants them: model id, purchaseTime and
-- condition of each part, in the order of the vehicle's own config. Empty when the
-- vehicle cannot be read (every part of the replace is then bought new, as before).
function CM.vehPartsOf(vid)
	local out = {}
	pcall(function()
		local tv = api.engine.getComponent(vid, api.type.ComponentType.TRANSPORT_VEHICLE)
		local vs = tv and tv.transportVehicleConfig and tv.transportVehicleConfig.vehicles
		for i = 1, #(vs or {}) do
			local p = vs[i]
			local mid = p and p.part and tonumber(p.part.modelId)
			local pt = p and tonumber(p.purchaseTime)
			if mid and pt then
				out[#out + 1] = { modelId = mid, purchaseTime = pt,
					maintenanceState = tonumber(p.maintenanceState) or 1.0,
					targetMaintenanceState = tonumber(p.targetMaintenanceState) or 0 }
			end
		end
	end)
	return out
end

-- A clone joins its original's line, as the game's clone does from the buy's callback
-- (vehiclemanager 0x748250 -> SetLine). NOT from our buy's callback: its result carries
-- no vehicle entity (res.resultEntity was nil live, 2026-09-11 -- the key binds a tick
-- later in pollVehKeys), and a poll-time setLine would land on a frame-tick-dependent
-- step. Instead every instance queues the same VLINE at the buy's stamp, due a fixed
-- BIND_GUARD_STEPS later; VLINE already retries an unbound key on fixed steps. Its own
-- seq (+0.5) keeps it apart from the buy in the executed set. Automatic stop
-- selection follows the same bounded stop search as a player's VLINE.
function CM.queueCloneAssign(c, key)
	local vl = { op = "VLINE", at = c.at, origin = c.origin, seq = (tonumber(c.seq) or 0) + 0.5,
	             key = key, line = tostring(c.cline), stop = -1, armed = 1,
	             notBeforeStep = CM.stepOf(c.at) + K.BIND_GUARD_STEPS }
	if c.company then vl.company = c.company end
	CM.retryQueue = CM.retryQueue or {}
	CM.retryQueue[#CM.retryQueue + 1] = vl
	log(string.format("VBUY seq=%s: a clone -- %s joins line %s at step %d",
		tostring(c.seq), key, tostring(c.cline), vl.notBeforeStep))
end

-- A construction's spatial-query position need not be its transform origin.
-- Offset mod depots (UEP catenary terminal) were captured at the transform but
-- absent from the 6 m replay query. Search globally only on a cache/local miss,
-- then match the SAME transform position and file, never the nearest arbitrary depot.
-- Keep this cache separate from consByKey: adopting a purchase target must not
-- change construction edit/parameter tracking. Validate cached ids on every buy.
--
-- The position is matched by DISTANCE (within BUY_DEPOT_TOL m), not by the rounded
-- conKey text. The buyer ships the depot's float32 transform as "%.4f", and a value
-- just past a .x5 boundary rounds to a different key after that round trip: a road
-- depot at x = -1779.550048828 is "-1779.6" where it was bought but "-1779.5" on the
-- wire, so every buy there failed on the other machine with "no depot at -1779.5,..."
-- -- 7 vehicles and 299k apart, then a desync at every hash for the rest of the
-- session (a player's companies game, 2026-11-22; 2 of the save's 43 depots are like
-- that). The wire error is at most 5e-5 m and two depots never sit 0.2 m apart.
local BUY_DEPOT_TOL = 0.2
local buyDepotCache = {}
local function findBuyDepot(x, y, want)
	local key = CM.conKey(x, y)
	local cacheKey = key .. "|" .. want
	local function matches(id)
		if type(id) ~= "number" or id < 0 then return false end
		local ok, yes = pcall(function()
			if not api.engine.entityExists(id) then return false end
			local co = api.engine.getComponent(id, api.type.ComponentType.CONSTRUCTION)
			return co and co.transf and co.depots and #co.depots > 0
				and (want == "?" or tostring(co.fileName) == want)
				and math.abs(co.transf[13] - x) <= BUY_DEPOT_TOL
				and math.abs(co.transf[14] - y) <= BUY_DEPOT_TOL
		end)
		return ok and yes
	end
	local cached = buyDepotCache[cacheKey]
	if matches(cached) then return cached end
	buyDepotCache[cacheKey] = nil
	local rec = CM.consByKey[key]
	if rec and matches(rec.id) then return rec.id end
	local function scan(area)
		local found, ambiguous
		local ok = pcall(function()
			local list = game.interface.getEntities(area, { type = "CONSTRUCTION", includeData = false }) or {}
			for _, id in pairs(list) do
				if matches(id) then
					if found and found ~= id then ambiguous = true end
					found = id
				end
			end
		end)
		if not ok or ambiguous then return nil, true end
		return found, false
	end
	local found, uncertain = scan({ pos = { x, y }, radius = 6 })
	if not found and not uncertain then found, uncertain = scan({ radius = 999999 }) end
	if uncertain then
		log("VBUY: depot lookup ambiguous or unavailable at " .. key .. " -- refusing")
		return nil
	end
	buyDepotCache[cacheKey] = found
	return found
end

function CM.execVBuy(c)
	-- The originator replays its own purchase ONLY if the buy was actually
	-- cancelled here: VBUY is a strict op (K.STRICT_OPS) and c.armed is the
	-- slice's per-command truth. Replaying on top of a purchase that really
	-- happened buys the vehicle TWICE and charges for both -- observed live
	-- 2026-09-03 when the slice armed a cancel whose completion callback then
	-- could not be fired.
	if c.origin == K.INSTANCE
			and (not K.STRICT_OPS.VBUY or tonumber(c.armed or 0) ~= 1) then
		log(string.format("VBUY seq=%s: originator already bought locally, skipping (strict=%s armed=%s)",
			tostring(c.seq), tostring(K.STRICT_OPS.VBUY and true or false), tostring(c.armed)))
		return
	end
	if c.origin == K.INSTANCE then
		log(string.format("VBUY seq=%s: STRICT -- originator replaying buy at stamp (local was cancelled)", tostring(c.seq)))
	end
	local ok, err = pcall(function()
		local x, y = tonumber(c.x), tonumber(c.y)
		if not (x and y) then log("VBUY: no depot position"); return end
		local depot = findBuyDepot(x, y, tostring(c.file or "?"))
		if not depot then
			log(string.format("EXEC VBUY seq=%s: no depot at %.1f,%.1f -- vehicle NOT bought", tostring(c.seq), x, y))
			return
		end
		-- The depot must be the same KIND as the originator's: a train into a
		-- road depot is a native assert (measured), so refuse rather than risk.
		local want = tostring(c.file or "?")
		if want ~= "?" then
			local fn = ""
			pcall(function()
				local co = api.engine.getComponent(depot, api.type.ComponentType.CONSTRUCTION)
				fn = co and co.fileName and tostring(co.fileName) or ""
			end)
			if fn ~= want then
				log(string.format("EXEC VBUY seq=%s: depot at %.1f,%.1f is '%s', expected '%s' -- refusing",
					tostring(c.seq), x, y, fn, want))
				return
			end
		end
		-- buyVehicle wants the VEHICLE_DEPOT child, not the construction
		local target
		pcall(function()
			local co = api.engine.getComponent(depot, api.type.ComponentType.CONSTRUCTION)
			if co and co.depots and #co.depots >= 1 then target = co.depots[1] end
		end)
		if not target then
			log(string.format("EXEC VBUY seq=%s: construction %d has no depot child -- vehicle NOT bought", tostring(c.seq), depot))
			return
		end
		local config, u = CM.buildVehConfig(c)
		local seq, origin, at = c.seq, c.origin, c.at
		-- COMPANIES MODE: buy AS the originating company (2026-09-09). The first
		-- argument of buyVehicle is the player entity; passing our own and then
		-- game.interface.setPlayer()ing the vehicle over asserts FATALLY in the
		-- engine (interface.cpp:2340 "Assertion false", 50 of 50 purchases in a
		-- friends' 4-company session, a minidump each). Bought under the right
		-- player the engine owns and charges it from birth, the reassign below
		-- sees the owner already right and skips, and the cost settle moves 0.
		local buyer = api.engine.util.getPlayer()
		if c.company and CM.cmMode == "companies" then
			CM.cmEnsure()
			local pid = CM.cmCompanyPid[tonumber(c.company)]
			if pid then buyer = pid
			else log(string.format("EXEC VBUY seq=%s: no player for company %s -- buying as ourselves", tostring(c.seq), tostring(c.company))) end
		end
		-- The company pays on every instance, so its wallet here should cover the price.
		-- When it does not -- a wallet out of step with the originator's (a company switch
		-- used to mint money on the switching machine only; 2026-09-10 company 2's ships
		-- were refused on the peer, success=false, and never existed there) -- the vehicle
		-- is bought as our own player instead, and the bind step hands it to the company
		-- and moves the cost, as it does for everything else a remote company builds here.
		-- A vehicle missing on one instance is a desync; a wallet a little off is not.
		local me = api.engine.util.getPlayer()
		local key = tostring(origin) .. ":" .. tostring(seq)
		local company = c.company and tonumber(c.company) or nil
		local function buyAs(who, retry)
			local okM, cmd = pcall(function() return api.cmd.make.buyVehicle(who, target, config) end)
			if not okM or not cmd then
				log(string.format("EXEC VBUY seq=%s: make.buyVehicle refused: %s", tostring(seq), tostring(cmd)))
				return
			end
			local bal0 = retry and CM.cmBalance(CM.cmCompanyPid[CM.cmMyCompany]) or nil
			local sentTick = CM.ticks
			api.cmd.sendCommand(cmd, function(res, success)
				log(string.format("EXEC VBUY seq=%s origin=%s at=%s construction=%d depot=%s parts=%d success=%s%s step=%d +%d ticks",
					tostring(seq), tostring(origin), tostring(at), depot, tostring(target), u, tostring(success),
					retry and " (as our own player)" or "", CM.stepOf(CM.gameTime() or 0), (CM.ticks or 0) - sentTick))
				if success then
					if CM.actionSoundSuccess then pcall(CM.actionSoundSuccess, c) end
					-- buyVehicle is entity-returning (same shape VREPL reads): bind
					-- this key to THAT entity, not to whichever new id sorts first
					local nid = nil
					pcall(function()
						local r = res and res.resultEntity
						if type(r) == "number" then nid = r elseif r ~= nil then nid = tonumber(tostring(r)) end
					end)
					if not (nid and nid > 0) then nid = nil end
					expectVehicle(key, depot, company, nid, bal0)
				elseif not retry and who ~= me then
					log(string.format("EXEC VBUY seq=%s: company %s could not pay for it here -- buying as our own player and handing it over",
						tostring(seq), tostring(company)))
					buyAs(me, true)
				end
			end)
		end
		buyAs(buyer, false)
		if c.cline then CM.queueCloneAssign(c, key) end
	end)
	if not ok then log("execVBuy error: " .. tostring(err)) end
end

-- ---------- vehicles: ReplaceVehicle ----------
--
-- The vehicle window's "replace" (command factory 4: r8 = the vehicle, r9 = a
-- TransportVehicleConfig with the layout VBUY already serialises) swaps a
-- vehicle's configuration in place.
--
-- OPTIMISTIC, like BuyVehicle and for the same reason: the UI waits for the
-- command's result, and cancelling a vehicle command that the UI is waiting on
-- is exactly what wedged the build tool. So the originator's replace applies
-- natively at T0, the peers apply at the stamp, and the originator skips its
-- own replay.
--
-- Identity: the vehicle travels as a cross-peer KEY (VSELL/VDEPOT/VREV all do
-- this), never an entity id. If the engine mints a NEW entity for the replaced
-- vehicle, the key must follow it or every later command for that vehicle
-- resolves to a dead id -- hence the re-registration in the callback.
--
-- A global, not a `local function`: the chunk is at Lua 5.1's 200-local limit.
function CM.execVReplace(c)
	-- Strict only when the slice actually cancelled the local replace (armed=1);
	-- a replace left to run natively and replayed on top swaps the consist twice.
	if c.origin == K.INSTANCE and (not K.STRICT_OPS.VREPL or tonumber(c.armed or 1) == 0) then
		log(string.format("VREPL seq=%s: originator already replaced locally, skipping",
			tostring(c.seq)))
		return
	end
	if c.origin == K.INSTANCE then
		log(string.format("VREPL seq=%s: STRICT -- originator replaying at stamp (local was cancelled)", tostring(c.seq)))
	end
	local ok, err = pcall(function()
		local key = tostring(c.veh or "")
		local veh = vehIdFor(key)
		if not veh then
			log(string.format("EXEC VREPL seq=%s: unknown vehicle key %s -- replace NOT applied",
				tostring(c.seq), key))
			return
		end
		-- THE PARTS THE VEHICLE KEEPS ARE NOT BOUGHT AGAIN (2026-11-28). The engine
		-- charges a replace as the value of the new consist minus the value of the
		-- vehicle's current one, and a part's value falls with its age. The game's
		-- own edit hands over the kept cars with their purchase dates; the wire
		-- carries only models, loads and colours, so every car used to be rebuilt
		-- as bought at the stamp, and adding one car to an old train charged the
		-- whole train again: 13 -> 14 cars of a train bought 4100 s earlier, and its
		-- company's wallet fell 3.8 M where it otherwise gained about 1 M, on both
		-- machines ("every time I edit a train it charges me", a companies game,
		-- 2026-11-25). The kept parts' dates and condition come from this vehicle,
		-- the same on every instance.
		-- Who pays is right already: the replace bills the vehicle's OWNER, not the
		-- executing player. Measured in the same game: the edits each player made to
		-- their own trains moved their own company's wallet alike on both machines.
		local config, u, kept = CM.buildVehConfig(c, CM.vehPartsOf(veh))
		local seq, origin, at = c.seq, c.origin, c.at
		local okM, cmd = pcall(function() return api.cmd.make.replaceVehicle(veh, config) end)
		if not okM or not cmd then
			log(string.format("EXEC VREPL seq=%s: make.replaceVehicle refused: %s",
				tostring(seq), tostring(cmd)))
			return
		end
		api.cmd.sendCommand(cmd, function(res, success)
			-- The replace may hand back a NEW entity. Take it from the result
			-- rather than assume either way; both shapes have been seen for
			-- entity-returning commands.
			local nid
			pcall(function()
				local r = res and res.resultEntity
				if type(r) == "number" then nid = r
				elseif r ~= nil then nid = tonumber(tostring(r)) end
			end)
			log(string.format("EXEC VREPL seq=%s origin=%s at=%s %s vehicle=%s parts=%d kept=%d "
				.. "result=%s success=%s",
				tostring(seq), tostring(origin), tostring(at), key, tostring(veh), u, kept or 0,
				tostring(nid), tostring(success)))
			if success and CM.actionSoundSuccess then pcall(CM.actionSoundSuccess, c) end
			if success and nid and nid > 0 and nid ~= veh then
				forgetVehicle(veh)          -- the old id is dead; ids get reused
				registerVehKey(key, nid)
				log(string.format("VREPL: key %s now names entity %d (was %d)", key, nid, veh))
			end
		end)
	end)
	if not ok then log("execVReplace error: " .. tostring(err)) end
end
end
