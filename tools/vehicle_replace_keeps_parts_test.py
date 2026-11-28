"""A replayed vehicle edit keeps the cars the vehicle already had (Lua 5.2, offline).

The engine charges a ReplaceVehicle as the value of the new consist minus the value
of the vehicle's current one, and a car's value falls with its age. VREPL carries
only models, loads and colours, so buildVehConfig rebuilt every car as bought at
the stamp: adding one car to a 13-car train bought 4100 s earlier dropped its
company's wallet 3.8 M where it otherwise gained about 1 M, on both machines
(companies game, 2026-11-25, "every time I edit or sell a train it charges me").
execVReplace now hands buildVehConfig the vehicle's own parts
(CM.vehPartsOf), and each part of the new consist that the vehicle already has keeps
that part's purchaseTime and condition.

  1. buildVehConfig with `keep`: kept parts take the old part's purchaseTime,
     maintenanceState and targetMaintenanceState, matched by model in order, each
     old part used once; a part the vehicle did not have is bought at the stamp
  2. buildVehConfig without `keep` (VBUY): unchanged -- c.pt, else the stamp
  3. execVReplace: the config it sends carries the old parts' dates, and the
     EXEC line says how many parts were kept

    python tools/vehicle_replace_keeps_parts_test.py
"""
import os
import sys

import lupa.lua52 as lupa

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VEH = os.path.join(REPO, "mod", "mp_lockstep_1", "res", "scripts", "mp", "vehicles.lua")

fails = []


def check(name, cond, extra=""):
    print(("ok   " if cond else "FAIL ") + name + (f"  ({extra})" if extra else ""))
    if not cond:
        fails.append(name)


HARNESS = r'''
local function vec() return setmetatable({}, { __index = function() return nil end }) end
local sent, logs = {}, {}
local CT = { CONSTRUCTION = 1, TRANSPORT_VEHICLE = 2 }
-- the replaced vehicle 549375: wagon_1, wagon_1, wagon_2, bought at 706 s, worn
local OLD = {
  { part = { modelId = 1 }, purchaseTime = 706000, maintenanceState = 0.61, targetMaintenanceState = 0.5 },
  { part = { modelId = 1 }, purchaseTime = 706100, maintenanceState = 0.62, targetMaintenanceState = 0.5 },
  { part = { modelId = 2 }, purchaseTime = 706200, maintenanceState = 0.63, targetMaintenanceState = 0.5 },
}
api = {
  type = {
    ComponentType = CT,
    TransportVehicleConfig = { new = function() return { vehicles = {}, vehicleGroups = vec() } end },
    VehiclePart = { new = function() return { loadConfig = vec() } end },
    TransportVehiclePart = { new = function() return { autoLoadConfig = vec() } end },
    Vec3f = { new = function(r, g, b) return { r, g, b } end },
  },
  res = { modelRep = { find = function(name) return name:match("wagon_(%d+)") and tonumber(name:match("wagon_(%d+)")) or -1 end } },
  engine = {
    util = { getPlayer = function() return 1 end },
    getComponent = function(id, t)
      if id == 549375 and t == CT.TRANSPORT_VEHICLE then return { transportVehicleConfig = { vehicles = OLD } } end
    end,
  },
  cmd = {
    make = { replaceVehicle = function(veh, config) return { veh = veh, config = config } end },
    sendCommand = function(cmd, cb) sent[#sent + 1] = cmd; if cb then cb({ resultEntity = nil }, true) end end,
  },
}
game = { interface = {} }
local CM = { consByKey = {}, ticks = 10 }
local K = { INSTANCE = "a", STRICT_OPS = { VBUY = true, VREPL = true } }
function CM.autoLoadFlags(words, n) return words end
function CM.gameTime() return 4806.8 end
function CM.stepOf(t) return math.floor((t or 0) / 0.2 + 0.5) end
assert(load(VEH_SRC, "@vehicles.lua"))()(CM, K, function(s) logs[#logs + 1] = s end)

local H = {}
local function dump(cfg)
  local out = {}
  for i, tvp in ipairs(cfg.vehicles) do
    out[i] = string.format("%d:%d:%.2f:%.2f", tvp.part.modelId, tvp.purchaseTime, tvp.maintenanceState, tvp.targetMaintenanceState)
  end
  return table.concat(out, " ")
end
local function spec(models)
  local s = {}
  for m in models:gmatch("%d+") do s[#s + 1] = "vehicle/train/wagon_" .. m .. ".mdl~0~-1,-1,-1~1~0" end
  return table.concat(s, ";")
end
function H.build(models, withKeep, pt)
  local keep = withKeep and CM.vehPartsOf(549375) or nil
  local ok, cfg, u, kept = pcall(CM.buildVehConfig, { parts = spec(models), at = 4806.8, pt = pt }, keep)
  if not ok then return "ERR " .. tostring(cfg) end
  return dump(cfg) .. " | kept=" .. tostring(kept)
end
function H.parts(vid) return #CM.vehPartsOf(vid) end
function H.replace(models)
  CM.primedVeh[549375] = true   -- a save vehicle: key s:549375 on every instance
  CM.execVReplace({ op = "VREPL", seq = 233, origin = "b", at = 4806.8, veh = "s:549375", parts = spec(models), armed = 1 })
  local cmd = sent[#sent]
  return cmd and (tostring(cmd.veh) .. " " .. dump(cmd.config)) or "nothing sent", table.concat(logs, "\n")
end
return H
'''


def runtime():
    L = lupa.LuaRuntime(unpack_returned_tuples=True)
    L.globals().VEH_SRC = open(VEH, encoding="utf-8").read()
    return L.execute(HARNESS)


def main():
    print("== buildVehConfig keeps the parts the vehicle has")
    H = runtime()
    check("the old vehicle's three parts are read", H.parts(549375) == 3, str(H.parts(549375)))
    check("an unreadable vehicle gives no parts", H.parts(1) == 0, str(H.parts(1)))
    r = H.build("1 1 2 1", True)
    check("one car added: three keep their dates and wear, the new one is bought at the stamp",
          r == "1:706000:0.61:0.50 1:706100:0.62:0.50 2:706200:0.63:0.50 1:4806800:1.00:0.00 | kept=3", r)
    r = H.build("2 1", True)
    check("cars removed: the rest keep theirs, matched by model",
          r == "2:706200:0.63:0.50 1:706000:0.61:0.50 | kept=2", r)
    r = H.build("3 3", True)
    check("a different model is a new car", r == "3:4806800:1.00:0.00 3:4806800:1.00:0.00 | kept=0", r)

    print("== a buy is unchanged")
    r = H.build("1 2", False)
    check("no keep: every part at the stamp", r == "1:4806800:1.00:0.00 2:4806800:1.00:0.00 | kept=0", r)
    r = H.build("1", False, 705000)
    check("no keep: the originator's purchaseTime when the wire has it", r == "1:705000:1.00:0.00 | kept=0", r)

    print("== execVReplace sends the kept dates")
    H = runtime()
    sent, logs = H.replace("1 1 2 1")
    check("the replace names the vehicle and keeps its three cars",
          sent == "549375 1:706000:0.61:0.50 1:706100:0.62:0.50 2:706200:0.63:0.50 1:4806800:1.00:0.00", sent)
    check("the EXEC line says how many were kept", "parts=4 kept=3" in logs, logs[-400:])

    print()
    if fails:
        print(f"{len(fails)} FAILED")
        for f in fails:
            print("  - " + f)
        sys.exit(1)
    print("all passed")


if __name__ == "__main__":
    main()
