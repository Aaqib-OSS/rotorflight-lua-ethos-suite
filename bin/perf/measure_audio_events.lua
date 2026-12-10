-- Measure audio_events.wakeup() and the heap cost of its eight redundant
-- connected-state checks (issue #2610).
--
-- Run from the repository root:
--     lua5.4 bin/perf/measure_audio_events.lua
--
-- The baseline is the checked-in task. The prototype is created in memory by
-- removing only the eight inner checks; src/rfsuite/tasks/audio_events.lua is
-- never changed. Instruction counts include only functions compiled from that
-- task file, not the harness or the Lua stubs standing in for Ethos APIs.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local AUDIO_PATH = ROOT .. "/src/rfsuite/tasks/audio_events.lua"
local CHUNK_NAME = "@src/rfsuite/tasks/audio_events.lua"
local SAMPLES = 7
local TICKS = 200

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path)
  local source = f:read("*a")
  f:close()
  return (source:gsub("\r\n", "\n"))
end

local function replaceInFunction(source, name, old, new)
  local marker = "local function " .. name .. "("
  local first = assert(source:find(marker, 1, true), "missing " .. name)
  local nextFunction = source:find("\nlocal function ", first + #marker, true)
    or source:find("\nfunction audio_events.", first + #marker, true)
    or (#source + 1)
  local body = source:sub(first, nextFunction - 1)
  local at = assert(body:find(old, 1, true), "missing target check in " .. name)
  assert(not body:find(old, at + #old, true), "duplicate target check in " .. name)
  body = body:sub(1, at - 1) .. new .. body:sub(at + #old)
  return source:sub(1, first - 1) .. body .. source:sub(nextFunction)
end

local function prototypeOf(source)
  local p = source
  p = replaceInFunction(p, "announceGovernor",
    "  if session.connected ~= true or session.isArmed ~= true then return end",
    "  if session.isArmed ~= true then return end")
  p = replaceInFunction(p, "announceVoltage",
    "  if session.connected ~= true then\n    lowVoltageHoldStart = nil\n    return\n  end\n", "")
  p = replaceInFunction(p, "announceMainPowerLost",
    "  if session.connected ~= true then return end\n\n  local voltage = tonumber(session.voltage)",
    "  local voltage = tonumber(session.voltage)")
  p = replaceInFunction(p, "announceEscTemp",
    "  if session.connected ~= true then return end\n\n  local temp = tonumber(session.tempEsc)",
    "  local temp = tonumber(session.tempEsc)")
  p = replaceInFunction(p, "announceBecRxVoltage",
    "  if session.connected ~= true then return end\n\n  local voltage = tonumber(session.becVoltage)",
    "  local voltage = tonumber(session.becVoltage)")
  p = replaceInFunction(p, "announceSmartfuel",
    "  if session.connected ~= true then return end\n  -- A voltage-based SmartFuel",
    "  -- A voltage-based SmartFuel")
  p = replaceInFunction(p, "announceAdjustment",
    "  if session.connected ~= true then return end\n\n  local adjFunction = tonumber(session.adjFunction)",
    "  local adjFunction = tonumber(session.adjFunction)")
  p = replaceInFunction(p, "announceTimer",
    "  if session.connected ~= true then\n    resetTimerAudio()\n    return\n  end\n", "")
  assert(p ~= source, "prototype did not change")
  return p
end

local function functionBody(source, name)
  local first = assert(source:find("local function " .. name .. "(", 1, true))
  local nextFunction = source:find("\nlocal function ", first + 1, true)
    or source:find("\nfunction audio_events.", first + 1, true)
    or (#source + 1)
  return source:sub(first, nextFunction - 1)
end

local function checkPrototype(source, prototype)
  local checks, failures = 0, 0
  local function check(label, ok)
    checks = checks + 1
    if not ok then failures = failures + 1 end
    print(string.format("  %s %s", ok and "ok" or "FAIL", label))
  end

  local removed = 0
  for _, name in ipairs({
    "announceGovernor", "announceVoltage", "announceMainPowerLost",
    "announceEscTemp", "announceBecRxVoltage", "announceSmartfuel",
    "announceAdjustment", "announceTimer",
  }) do
    if functionBody(source, name) ~= functionBody(prototype, name) then
      removed = removed + 1
    end
  end
  check("prototype changes exactly the eight requested announcement functions", removed == 8)
  check("telemetry-lost announcement is unchanged",
    functionBody(source, "announceTelemetryLost") == functionBody(prototype, "announceTelemetryLost"))
  check("telemetry recovery watcher is unchanged",
    functionBody(source, "watchFlightControllerTelemetry") == functionBody(prototype, "watchFlightControllerTelemetry"))
  check("disconnect falling-edge timer reset remains",
    source:find("resetTimerAudio()\n    speakingUntil = 0", 1, true) ~= nil)
  check("disconnect falling-edge low-voltage reset remains",
    source:find("mainPowerLostActive = false\n    lowVoltageHoldStart = nil", 1, true) ~= nil)
  print(string.format("  %d checks, %d failed", checks, failures))
  assert(failures == 0, "prototype self-check failed")
end

local EVENTS = {
  governor = true,
  voltage = true,
  main_power_lost = true,
  temp_esc = true,
  bec_voltage = true,
  smartfuel = true,
  adj_v = true,
}
local TIMER = {timeraudioenable = true}

local function installStubs(events, timer)
  local handlers = {}
  local bus = {
    subscribe = function(topic, fn) handlers[topic] = fn end,
    publish = function() end,
  }
  local settingsStore = {
    load = function() return {events = events or {}, timer = timer or {}} end,
    audioEvents = function(settings) return settings.events or {} end,
    audioTimer = function(settings) return settings.timer or {} end,
  }
  local modules = {
    ["lib/bus.lua"] = bus,
    ["lib/battery_profile_index.lua"] = {index0 = function(value) return value end},
    ["lib/engine_type.lua"] = {isElectric = function() return true end},
    ["lib/settings_store.lua"] = settingsStore,
    ["lib/main_power.lua"] = {THRESHOLD_VOLTS = 1.0},
  }

  local oldRequire = package.loaded["rfsuite.lib.require"]
  local oldSystem, oldClock = _G.system, os.clock
  package.loaded["rfsuite.lib.require"] = function(name)
    return assert(modules[name], "unexpected module " .. tostring(name))
  end
  _G.system = {
    playFile = function() end,
    playNumber = function() end,
    playHaptic = function() end,
    getAudioVoice = function() return "en/default" end,
  }
  os.clock = function() return 100 end

  local function restore()
    package.loaded["rfsuite.lib.require"] = oldRequire
    _G.system, os.clock = oldSystem, oldClock
  end
  return handlers, restore
end

local function compileTask(source, useLoadfile)
  if useLoadfile then return assert(loadfile(AUDIO_PATH)) end
  return assert(load(source, CHUNK_NAME))
end

local function heapSample(source, useLoadfile)
  local _, restore = installStubs({}, {})
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  local chunk = compileTask(source, useLoadfile)
  local parsed = collectgarbage("count") - before
  local audio = chunk()
  local runtime = collectgarbage("count") - before
  audio, chunk = nil, nil
  restore()
  collectgarbage("restart")
  collectgarbage("collect")
  return parsed, runtime
end

local function median(values)
  table.sort(values)
  return values[math.floor((#values + 1) / 2)]
end

local function heapStats(source, useLoadfile)
  local parse, runtime = {}, {}
  for i = 1, SAMPLES do
    local p, r = heapSample(source, useLoadfile)
    parse[i], runtime[i] = p, r
  end
  return median(parse), median(runtime)
end

local function newRig(source, useLoadfile)
  local handlers, restore = installStubs(EVENTS, TIMER)
  local audio = compileTask(source, useLoadfile)()
  audio.setSettings({events = EVENTS, timer = TIMER})
  local snapshot = {connected = true, isArmed = true, governorMode = 1}
  handlers["session.update"](snapshot)

  local ensureSettings, rememberCurrent
  for i = 1, 40 do
    local name, value = debug.getupvalue(audio.wakeup, i)
    if not name then break end
    if name == "ensureSettings" then ensureSettings = value end
    if name == "rememberCurrent" then rememberCurrent = value end
  end
  assert(type(ensureSettings) == "function", "ensureSettings upvalue not found")
  assert(type(rememberCurrent) == "function", "rememberCurrent upvalue not found")
  return audio, handlers, snapshot, ensureSettings, rememberCurrent, restore
end

local function instructionSample(source, state, useLoadfile)
  local audio, handlers, snapshot, ensureFn, rememberFn, restore = newRig(source, useLoadfile)
  local taskSource = debug.getinfo(audio.wakeup, "S").source
  if state == "connected" then
    audio.wakeup() -- first connected tick: initialize only
  else
    snapshot = {connected = false}
    handlers["session.update"](snapshot)
    audio.wakeup() -- falling edge; exclude its one-time reset from steady state
  end

  local total, ensureCount, rememberCount = 0, 0, 0
  local hook = function()
    local info = debug.getinfo(2, "fS")
    if info and info.source == taskSource then
      total = total + 1
      if info.func == ensureFn then ensureCount = ensureCount + 1 end
      if info.func == rememberFn then rememberCount = rememberCount + 1 end
    end
  end

  debug.sethook(hook, "", 1)
  local counts, ensureCounts, rememberCounts = {}, {}, {}
  for i = 1, TICKS do
    local before, beforeEnsure, beforeRemember = total, ensureCount, rememberCount
    audio.wakeup()
    counts[i] = total - before
    ensureCounts[i] = ensureCount - beforeEnsure
    rememberCounts[i] = rememberCount - beforeRemember
  end
  debug.sethook()
  restore()

  local sum, max = 0, 0
  for _, n in ipairs(counts) do
    sum = sum + n
    if n > max then max = n end
  end
  local ensureSum, rememberSum = 0, 0
  for i = 1, #counts do
    ensureSum = ensureSum + ensureCounts[i]
    rememberSum = rememberSum + rememberCounts[i]
  end
  return sum // #counts, max, ensureSum // #counts, rememberSum // #counts
end

local function instructionStats(source, state, useLoadfile)
  local averages, maxima, ensureAverages, rememberAverages = {}, {}, {}, {}
  for i = 1, 3 do
    local avg, max, ensureAvg, rememberAvg = instructionSample(source, state, useLoadfile)
    averages[i], maxima[i] = avg, max
    ensureAverages[i], rememberAverages[i] = ensureAvg, rememberAvg
  end
  return median(averages), math.max(table.unpack(maxima)),
    median(ensureAverages), median(rememberAverages)
end

local function runtimeVersion(executable)
  executable = executable or (arg and arg[-1])
  if executable and io.popen then
    local pipe = io.popen(string.format("%q -v 2>&1", executable))
    if pipe then
      local version = pipe:read("*a")
      pipe:close()
      if version and version ~= "" then return (version:gsub("%s+$", "")) end
    end
  end
  return _VERSION
end

local function runUnderLua546()
  if runtimeVersion():find("Lua 5.4.6", 1, true) then return end

  local executable = os.getenv("LUA_546")
  if not executable then
    local temp = os.getenv("RUNNER_TEMP") or "/tmp"
    local archive = temp .. "/lua-5.4.6.tar.gz"
    local sourceDir = temp .. "/lua-5.4.6"
    executable = sourceDir .. "/src/lua"
    local build = string.format(
      "curl --fail --location --silent --show-error https://www.lua.org/ftp/lua-5.4.6.tar.gz --output %q"
        .. " && tar -xzf %q -C %q && make -C %q linux -j2",
      archive, archive, temp, sourceDir)
    local ok, _, code = os.execute(build)
    assert(ok, "could not build Lua 5.4.6 (exit " .. tostring(code) .. ")")
  end
  assert(runtimeVersion(executable):find("Lua 5.4.6", 1, true),
    "LUA_546 must point to a Lua 5.4.6 interpreter")

  local command = string.format("%q %q", executable, arg[0])
  for i = 1, #arg do command = command .. " " .. string.format("%q", arg[i]) end
  local ok, _, code = os.execute(command)
  os.exit(ok and 0 or code or 1)
end

runUnderLua546()

local source = readFile(AUDIO_PATH)
local prototype = prototypeOf(source)
if arg and arg[1] == "--self-test" then
  checkPrototype(source, prototype)
  os.exit(0)
end
checkPrototype(source, prototype)

local function measure(label, code, useLoadfile)
  local parseKB, runtimeKB = heapStats(code, useLoadfile)
  local connectedAvg, connectedMax = instructionStats(code, "connected", useLoadfile)
  local disconnectedAvg, disconnectedMax, ensureAvg, rememberAvg = instructionStats(code, "disconnected", useLoadfile)
  return {
    label = label, parse = parseKB, runtime = runtimeKB,
    connectedAvg = connectedAvg, connectedMax = connectedMax,
    disconnectedAvg = disconnectedAvg, disconnectedMax = disconnectedMax,
    ensureAvg = ensureAvg, rememberAvg = rememberAvg,
  }
end

local baseline = measure("baseline", source, true)
local prototypeResult = measure("prototype", prototype, false)
local connectedSaved = baseline.connectedMax - prototypeResult.connectedMax
local connectedPercent = baseline.connectedMax > 0
  and (connectedSaved * 100 / baseline.connectedMax) or 0

print()
print("Audio events wakeup cost (" .. runtimeVersion() .. "; heap values are KiB)")
print(string.format("%-12s %10s %12s %19s %19s %12s %14s",
  "variant", "parse", "runtime total", "connected avg/max", "disconnected avg/max",
  "ensureSettings", "rememberCurrent"))
for _, r in ipairs({baseline, prototypeResult}) do
  print(string.format("%-12s %10.2f %12.2f %8d/%-10d %8d/%-10d %12d %14d",
    r.label, r.parse, r.runtime, r.connectedAvg, r.connectedMax,
    r.disconnectedAvg, r.disconnectedMax, r.ensureAvg, r.rememberAvg))
end
print(string.format("heap delta (prototype - baseline): parse %+.2f KiB, runtime total %+.2f KiB",
  prototypeResult.parse - baseline.parse, prototypeResult.runtime - baseline.runtime))
print(string.format("connected worst-case delta: %+d instructions/tick (%+.2f%%)",
  prototypeResult.connectedMax - baseline.connectedMax, -connectedPercent))
print(string.format("disconnected steady-state delta: %+d instructions/tick",
  prototypeResult.disconnectedMax - baseline.disconnectedMax))
if connectedSaved > 0 and prototypeResult.parse <= baseline.parse
    and prototypeResult.runtime <= baseline.runtime then
  print("Recommendation: remove the eight checks; connected instructions fall and neither heap measure increases.")
elseif connectedSaved > 0 then
  print("Recommendation: the checks save connected instructions, but review the measured heap delta before removing them.")
else
  print("Recommendation: keep the checks; the prototype does not reduce worst-case connected instructions.")
end
print("Disconnected steady state is measured after the one-time falling-edge reset.")
print("No production source is modified; the prototype exists only in this process.")
