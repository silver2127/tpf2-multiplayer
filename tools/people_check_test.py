"""The STATELESS PEOPLE CHECK (mod/.../mp/people.lua): logs what a save came with,
then every person who loses all state components, in slices, reading only.

Lua 5.2, mocked engine boundary.

    python tools/people_check_test.py
"""
from pathlib import Path
import lupa.lua52 as lupa

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "mod/mp_lockstep_1/res/scripts/mp/people.lua").read_text(encoding="utf-8")


def runtime(n_people):
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    lua.globals().SOURCE = SOURCE
    lua.globals().N = n_people
    return lua.execute(r'''
local CT = {SIM_PERSON=1, SIM_ENTITY_AT_BUILDING=2, SIM_ENTITY_MOVING=3, SIM_ENTITY_AT_VEHICLE=4,
            SIM_ENTITY_AT_TERMINAL=5, SIM_ENTITY_IDLE=6, CONSTRUCTION=7}
local comps, logs, calls = {}, {}, 0
for id = 1, N do comps[id] = {[1] = {destinations = {9000 + id, 2, 3}, targetOrAtEntity = 9000 + id}, [2] = true} end
comps[9001] = {[7] = {fileName = "building/era_a/res_1_1x2_01.con", transf = {[13] = 3494, [14] = -876}}}
api = {type = {ComponentType = CT}, engine = {
  forEachEntityWithComponent = function(fn, t) local ids = {} for id, c in pairs(comps) do if c[t] then ids[#ids + 1] = id end end table.sort(ids) for _, id in ipairs(ids) do fn(id) end end,
  getComponent = function(id, t) calls = calls + 1; local c = comps[id]; return c and c[t] or nil end,
  entityExists = function(id) return comps[id] ~= nil end}}
game = {interface = {getEntity = function() return nil end}}
local CM, K = {ticks = 0}, {}
local now = 100
function CM.gameTime() return now end
assert(load(SOURCE, "@people.lua"))()(CM, K, function(s) logs[#logs + 1] = s end)
local H = {CM = CM}
function H.tick(k) for _ = 1, k or 1 do CM.ticks = CM.ticks + 1; CM.peopleTick() end end
function H.strip(id) comps[id][2] = nil end
function H.move(id) comps[id][3] = true end
function H.remove(id) comps[id] = nil end
function H.setTime(t) now = t end
function H.logs() return table.concat(logs, "\n") end
function H.nlogs() return #logs end
function H.calls() return calls end
return H
''')


def check(label, fn):
    fn()
    print("ok  " + label)


def clean_save():
    h = runtime(5000)
    h.tick()
    assert h.nlogs() == 0, "one slice of 2000 must not finish a pass of 5000"
    h.tick(2)
    assert h.nlogs() == 1 and "all 5000 people have a state" in h.logs(), h.logs()
    assert h.CM.statelessCount == 0


def damaged_save():
    h = runtime(10)
    h.strip(1)
    h.tick()
    out = h.logs()
    assert "this save already has 1 of 10 people with NO state" in out, out
    assert "1 (destinations=9001,2,3 at=9001 home=building/era_a/res_1_1x2_01.con at 3494,-876)" in out, out
    assert h.CM.statelessCount == 1


def lost_later():
    h = runtime(10)
    h.strip(1)
    h.tick()
    h.setTime(250)
    h.strip(7)
    h.tick(1499)
    assert h.nlogs() == 1, "no pass before PASS_EVERY ticks"
    h.tick()
    out = h.logs().split("\n")[-1]
    assert out.startswith("!! STATELESS PEOPLE: 1 more people lost their state between game time 100.0 and 250.0 (2 now)"), out
    assert "7 (destinations=9007,2,3" in out and " 1 (" not in out, out
    h.move(7)
    h.tick(1500)
    assert h.nlogs() == 2 and h.CM.statelessCount == 1, h.logs()


def gone_mid_pass():
    h = runtime(3000)
    h.tick()
    h.remove(2500)
    h.tick()
    assert "all 3000 people have a state" in h.logs(), h.logs()


def reads_only():
    h = runtime(100)
    h.tick()
    assert h.calls() <= 100 + 5, h.calls()   # one getComponent per person with a state found first


if __name__ == "__main__":
    for name, test in [("a clean save: one line, in slices", clean_save),
                       ("a damaged save is named at load, with the person's home", damaged_save),
                       ("a person losing their state later is logged once, with the time window", lost_later),
                       ("a person gone mid-pass is skipped", gone_mid_pass),
                       ("about one component read per person", reads_only)]:
        check(name, test)
