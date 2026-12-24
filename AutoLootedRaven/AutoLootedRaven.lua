--[[ AutoLootedRaven — fast auto-loot for RavenCraft 1.14

     Requires RavenEra.dll for ScanCorpses / Interact (not for stop detect).
     Stop trigger is NATIVE (MoveStopProbe qe-test 2026-11-21):
       IsPlayerMoving + GetUnitSpeed("player") currentSpeed edge → still.
     DLL MoveEventsN PlayerStop is NOT used: Q/E direction change drops
     position-delta to 0 and fires false stops while cur=runSpeed.

     How it works:
       1. native stop only (not death / combat end)
       2. scan object manager for lootable corpses in range
       3. target each corpse, press interact binding
       4. loot state ~120 ms later → take every slot, close, next
       5. no auto-loot while player is in combat (lootInCombat=false)

     Group/raid:
       - party, and raid when you are NOT ML: take every free slot (same rules);
         green+ may go to roll — normal
       - raid + you are Master Looter: autoloot off (for now)
]]

local ADDON = "AutoLootedRaven"
ALR = ALR or {}

-- ─── settings ────────────────────────────────────────────────────────────────
ALR.enabled       = true    -- master switch
ALR.lootInCombat  = false   -- never start/faster-loot while UnitAffectingCombat
ALR.debug         = false   -- print decisions to chat; off by default
ALR.range         = 4.95    -- yards (interact soft cap; 5.0 printed can be 5.04)
ALR.targetDelay   = 0.10    -- after ClearTarget+TargetByGuid before pressing
ALR.pressTimeout  = 0.7     -- wait for the loot state after a press
ALR.retryThrottle = 3       -- seconds before retrying the same corpse (give-up keeps tried)
ALR.rollSkipSec   = 5       -- после grey/white + green→ролл не открывать труп N сек
ALR.stopDebounce  = 0.35    -- min gap between stop-triggered scans
ALR.scanCacheTtl  = 0.20    -- reuse one ScanCorpses result inside a loot pass
ALR.stopPoll      = 0.05    -- native move poll (20 Hz; same as MoveStopProbe)
ALR.speedEps      = 0.15    -- GetUnitSpeed currentSpeed ≤ this → standing
ALR.busyRetry     = 0.75    -- retry loot after Auto Shot / cast / live target
ALR.lootKey       = "CTRL-SHIFT-F6" -- must match DLL; bare F6 unbound (F12→backpack if mods miss)
ALR.rollSkipUntil = ALR.rollSkipUntil or {} -- guidLow → GetTime() until

-- ─── helpers ─────────────────────────────────────────────────────────────────
local now = function() return (type(GetTime) == "function" and GetTime()) or 0 end

local function log(msg)
  if ALR.debug then print("|cff9d9d9d" .. ADDON .. ":|r " .. tostring(msg)) end
end

-- timing probe (open /alr timing → Logs\\AutoLootTiming.txt)
ALR.timing = false
ALR.timingFile = "Logs\\AutoLootTiming.txt"
local timingStart
local rawGate
local function gateFn()
  if type(RavenEraGateRaw) == "function" then return RavenEraGateRaw end
  if type(rawGate) == "function" then return rawGate end
  if type(RavenEraGate) == "function" then return RavenEraGate end
  return nil
end
local function tmark(name)
  if not ALR.timing then return end
  local t = now()
  if not timingStart or name:find("^start") then timingStart = t end
  local text = string.format("%.3f|+%.3f|%s", t, t - timingStart, name)
  local fn = gateFn()
  if type(fn) == "function" then
    fn("AppendFile", ALR.timingFile .. string.char(1) .. text .. "\n")
  end
end

-- interact/loot diagnosis → Logs\\AutoLootInteract.txt (/alr log)
ALR.ilog = true
ALR.ilogFile = "Logs\\AutoLootInteract.txt"
local flog, snap  -- defined after `expected` (upvalue)

local function low(guid)
  if not guid then return nil end
  return tostring(guid):match("(%x+)$")
end

-- "Creature-...-0000277B29" and "277b29" must compare equal
local function normLow(v)
  local t = tostring(v or "")
  t = t:match("(%x+)$") or t
  t = t:gsub("^0+", "")
  if t == "" then t = "0" end
  return t:upper()
end

local function sameLow(a, b)
  if not a or not b then return false end
  return normLow(a) == normLow(b)
end

-- Direct RavenEra.dll gate via Raw C func (never a Diag Lua-wrap).
-- After each call → RDiag:Note so freeze reports still see ScanCorpses/TargetByGuid cost.
rawGate = (type(RavenEraGateRaw) == "function" and RavenEraGateRaw)
  or (type(RavenEraGate) == "function" and RavenEraGate)
  or nil

  local function gate(cmd, arg)
    local fn = gateFn()
    if type(fn) ~= "function" then return nil end
  local t0 = (debugprofilestop and debugprofilestop()) or 0
  local ok, a, b, c = pcall(fn, cmd, arg)
  local spent = ((debugprofilestop and debugprofilestop()) or 0) - t0
  local D = RavenDiag
  if D and type(D.Note) == "function" then D:Note("alr", cmd, spent) end
    if ok then return a, b, c end
    return nil
  end

  -- Same guard as RavenScan: during loading/zone reload PlayerObject can be null.
  -- Autoloot must not scan, log, or schedule retries in that state.
  local function playerAddressMissing()
    local addr = gate("GetLocalPlayer")
    return type(addr) == "string" and addr:match("^0+$") ~= nil
  end

-- ─── engine reads ────────────────────────────────────────────────────────────
function ALR.Position(unit)
  local l = low(UnitGUID(unit or "player"))
  if not l then return nil end
  local r = tostring(gate("UnitPos", l) or "")
  local okr, x, y, z = r:match("r=(%-?%d+)%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)")
  if okr ~= "1" then return nil end
  return tonumber(x), tonumber(y), tonumber(z)
end

-- returns list of { guidLow, dist, hasLoot }
-- LootAround always forces a fresh scan; scanHit/LootCorpse reuse its result for a
-- short TTL so one stop doesn't rescan the same corpses many times.
local scanCache = { at = -1, radius = nil, list = nil, count = 0 }
function ALR.Scan(radius, force)
  local rad = tostring(radius or ALR.range)
  local t = now()
  if not force and scanCache.list and scanCache.radius == rad
      and (t - scanCache.at) <= (ALR.scanCacheTtl or 0.20) then
    return scanCache.list, scanCache.count
  end
  local n, list = gate("ScanCorpses", rad)
  local out = {}
  for g, d, hl in tostring(list or ""):gmatch("(%x+):([%d%.]+):(%d)") do
    out[#out + 1] = { guidLow = g, dist = tonumber(d), hasLoot = tonumber(hl) == 1 }
  end
  local cnt = tonumber(tostring(n or 0):match("(%d+)")) or 0
  scanCache.at, scanCache.radius, scanCache.list, scanCache.count = t, rad, out, cnt
  return out, cnt
end

-- Only true when ScanCorpses places guid within ALR.range (yards).
local function scanHit(guidLow, range)
  if not guidLow then return nil end
  range = tonumber(range) or ALR.range or 4.95
  local list = ALR.Scan(range)
  for i = 1, #list do
    local c = list[i]
    if c and sameLow(c.guidLow, guidLow) and (c.dist or 0) <= range then
      return c
    end
  end
  return nil
end

function ALR.Lootable(unit)
  if type(CanLootUnit) ~= "function" then return nil end
  local g = UnitGUID(unit or "target")
  if not g then return nil end
  local ok, hasLoot, canLoot = pcall(CanLootUnit, g)
  if not ok then return nil end
  return hasLoot, canLoot
end

-- ??????? ?? GUID: UnitReaction ???????? ?????? ? ????????, ??????? ?? ???
-- ?????? ???? ?? ?????, ?????? ? ?????????? ??????? ????.
function ALR.Reaction(guidLow)
  if type(UnitReaction) ~= "function" then return nil end
  local prev = UnitGUID("target")
  ALR.ClearTarget()
  ALR.SetTarget(guidLow)
  local r = UnitReaction("player", "target")
  if prev and prev ~= "" then
    gate("TargetByGuid", prev)
  else
    ALR.ClearTarget()
  end
  return r
end

function ALR.SetTarget(guidLow)
  gate("TargetByGuid", "Creature-0-0-0-0-0-" .. tostring(guidLow))
end

function ALR.ClearTarget() gate("ClearTargetCore") end

-- DLL InteractIn/InteractKey injects CTRL+SHIFT+F6. Bind via RavenEraProxy
-- (reaches real SetBinding); plain Lua SetBinding is often blocked/tainted.
-- INTERACTTARGET has only 2 key slots — free legacy keys before binding.
-- Cache success: calling ProxyBind on every corpse/press floods ravenra.log and hitchs.
local keyBoundOk, keyBoundAt = false, 0
local LEGACY_LOOT_KEYS = {
  "F9", "F13", "CTRL-SHIFT-F9", "CTRL-SHIFT-F10", "CTRL-SHIFT-F12", "CTRL-SHIFT-F13", "CTRL-SHIFT-X",
}
local function FreeLegacyLootKeys(keep)
  if type(SetBinding) ~= "function" then return end
  for i = 1, #LEGACY_LOOT_KEYS do
    local old = LEGACY_LOOT_KEYS[i]
    if old ~= keep then
      local act = GetBindingAction and GetBindingAction(old)
      if act == "INTERACTTARGET" then
        pcall(SetBinding, old, nil)
      end
    end
  end
end
function ALR.EnsureKey(force)
  local key = ALR.lootKey or "CTRL-SHIFT-F6"
  -- Already bound in client bindings?
  if type(GetBindingKey) == "function" then
    local k1, k2 = GetBindingKey("INTERACTTARGET")
    if k1 == key or k2 == key then
      keyBoundOk = true
      return true
    end
  end
  -- Recently succeeded via proxy — do not re-bind (ProxyBind is expensive / logged).
  if not force and keyBoundOk and (now() - keyBoundAt) < 60 then
    return true
  end
  -- В бою SetBinding/ProxyBind → ADDON_ACTION_FORBIDDEN; InteractIn DLL и так жмёт CTRL-SHIFT-F6.
  local inCombat = (UnitAffectingCombat and UnitAffectingCombat("player"))
      or (InCombatLockdown and InCombatLockdown())
  if inCombat and not force then
    return keyBoundOk
  end
  FreeLegacyLootKeys(key)
  -- Сначала обычный SetBinding (это не DLL, ничего не блокирует). Proxy —
  -- только как последний шанс, и не чаще раза в минуту.
  if type(SetBinding) == "function" then
    pcall(SetBinding, key, "INTERACTTARGET")
    local k1, k2 = GetBindingKey("INTERACTTARGET")
    if k1 == key or k2 == key then
      keyBoundOk, keyBoundAt = true, now()
      return true
    end
  end
  if inCombat then
    keyBoundOk = false
    return false
  end
  local proxy = _G.RavenEraProxy
  if type(proxy) == "function" then
    local ok, r = pcall(proxy, key, "INTERACTTARGET", "bind")
    if ok and r then
      keyBoundOk, keyBoundAt = true, now()
      log("bound " .. key .. " -> INTERACTTARGET (proxy)")
      return true
    end
  end
  keyBoundOk = false
  return false
end

-- ─── target bookkeeping ──────────────────────────────────────────────────────
local prevTarget, prevWasCorpse

local function savePrevTarget()
  if prevTarget ~= nil then return end
  prevTarget = UnitGUID("target") or ""
  prevWasCorpse = UnitIsDead("target") and true or false
end

function ALR.RestoreTarget()
  local prev = prevTarget
  if prev == nil then return end
  prevTarget, prevWasCorpse = nil, nil
  if prev ~= "" and not prevWasCorpse then
    local l = low(prev)
    if l then ALR.SetTarget(l) end
  else
    ALR.ClearTarget()
  end
end

-- ─── collection ──────────────────────────────────────────────────────────────
local collecting, collected, expected
-- Слоты, по которым уже кликнули LootSlot чтобы СТАРТОВАТЬ ролл.
-- Повторный LootSlot → "That item is still being rolled for".
local touchedRoll = {}
local startedRollThisPass = false
-- Client has ONE pending bind slot (0x2BB8150). Multi BoP in one pass: keep latest,
-- Confirm after tick, then settle retries LootSlot on remaining free slots.
local bindLatest, bindFlushing
-- Unique / full bags: stop settle-retry (otherwise LootSlot × up to 9 → error spam).
local lootUnlootable

local function isUnlootableError(msg)
  msg = tostring(msg or "")
  if msg == "" then return false end
  if msg:find("can't carry any more", 1, true) then return true end
  if msg:find("Inventory is full", 1, true) then return true end
  if msg:find("unique item", 1, true) then return true end
  return false
end

local function wipeTouchedRoll()
  for k in pairs(touchedRoll) do touchedRoll[k] = nil end
  startedRollThisPass = false
end

local function scheduleBindConfirm(slot)
  bindLatest = slot
  flog("auto-bind-slot:" .. tostring(slot) .. " (defer)")
  if bindFlushing then return end
  bindFlushing = true
  C_Timer.After(0, function()
    local s = bindLatest
    bindLatest = nil
    bindFlushing = false
    if s and type(ConfirmLootSlot) == "function" then
      pcall(ConfirmLootSlot, s)
      if StaticPopup_Hide then pcall(StaticPopup_Hide, "LOOT_BIND") end
      flog("auto-bind-slot-done:" .. tostring(s))
    end
    if bindLatest ~= nil then
      scheduleBindConfirm(bindLatest)
    end
  end)
end

-- Classic: icon,name,qty,quality,locked
-- Newer:   icon,name,qty,currencyID,quality,locked
local function lootSlotQualityLocked(i)
  local _, _, _, r4, r5, r6 = GetLootSlotInfo(i)
  if r6 ~= nil then
    return tonumber(r5) or 0, r6 and true or false
  end
  return tonumber(r4) or 0, r5 and true or false
end

local function lootMethod()
  return (GetLootMethod and GetLootMethod()) or "freeforall"
end

local function lootThreshold()
  local thr = GetLootThreshold and GetLootThreshold()
  thr = tonumber(thr)
  if not thr or thr < 0 then thr = 2 end -- uncommon, если API молчит
  return thr
end

local function isGroupLootMethod(method)
  method = method or lootMethod()
  return method == "group" or method == "needbeforegreed" or method == "master"
end

-- Свободный лут — забираем. green+ в group/NBG — один клик на ролл.
-- touchedRoll blocks only when the slot stayed lootable as a roll click;
-- unlocked leftovers after LOOT_BIND are re-clicked (multi-BoP pending).
local function shouldLootSlot(i)
  if type(LootSlotHasItem) == "function" and not LootSlotHasItem(i) then
    return false
  end
  local quality, locked = lootSlotQualityLocked(i)
  if locked then return false end

  local link = (GetLootSlotLink and GetLootSlotLink(i)) or nil
  local key = link or ("slot:" .. tostring(i))
  local wasRollTouch = touchedRoll[key] or (link and touchedRoll[link])
  if wasRollTouch then
    -- Still unlocked = BoP bind pending (Confirm only keeps one pending). Retry LootSlot.
    return true
  end

  local method = lootMethod()
  if method == "freeforall" or method == "roundrobin" then
    return true
  end

  local thr = lootThreshold()
  if quality < thr then
    return true
  end

  if method == "master" then
    return false
  end

  -- group / needbeforegreed: один клик → ролл
  return true, key, true
end

local function lootOpenSlots(reason)
  startedRollThisPass = false
  local total = (GetNumLootItems and GetNumLootItems()) or 0
  local n = 0
  for i = total, 1, -1 do
    local ok, rollKey, isRoll = shouldLootSlot(i)
    if ok then
      pcall(LootSlot, i)
      n = n + 1
      if isRoll and rollKey then
        touchedRoll[rollKey] = true
        startedRollThisPass = true
      end
    end
  end
  flog(string.format("loot-slots:%s took=%s/%s rollStarted=%s",
    tostring(reason), tostring(n), tostring(total), tostring(startedRollThisPass)))
  return n, total, startedRollThisPass
end

local function leftoverIsRollOrLocked()
  if startedRollThisPass or next(touchedRoll) then return true end
  local n = (GetNumLootItems and GetNumLootItems()) or 0
  if n <= 0 then return false end
  local thr = isGroupLootMethod() and lootThreshold() or 2
  for i = 1, n do
    local quality, locked = lootSlotQualityLocked(i)
    local link = GetLootSlotLink and GetLootSlotLink(i)
    local key = link or ("slot:" .. tostring(i))
    if locked or touchedRoll[key] or quality >= thr or quality >= 2 then
      -- roll / ML / green+
    else
      return false
    end
  end
  return true
end

local function bagsHaveFreeSlot()
  if type(GetContainerNumFreeSlots) ~= "function" then return true end
  for bag = 0, 4 do
    local free = GetContainerNumFreeSlots(bag)
    if (tonumber(free) or 0) > 0 then return true end
  end
  return false
end

-- В чат — только если grey/white реально не влезли И в сумках 0 свободных слотов.
-- Иначе GetNumLootItems часто врёт на 50–200мс после LootSlot → ложный warn.
local function shouldBagBagWarn(left)
  if not left or left <= 0 then return false end
  if startedRollThisPass or next(touchedRoll) or leftoverIsRollOrLocked() then
    return false
  end
  if bagsHaveFreeSlot() then
    return false
  end
  local n = (GetNumLootItems and GetNumLootItems()) or 0
  if n <= 0 then return false end
  local thr = isGroupLootMethod() and lootThreshold() or 2
  for i = 1, n do
    local quality, locked = lootSlotQualityLocked(i)
    if not locked and quality < thr and quality < 2 then
      return true
    end
  end
  return false
end

local function windowHasRollQuality(n)
  n = n or ((GetNumLootItems and GetNumLootItems()) or 0)
  local thr = lootThreshold()
  for i = 1, n do
    local q = lootSlotQualityLocked(i)
    if q >= thr or q >= 2 then return true end
  end
  return false
end

local function markRollSkip(guidLow)
  if not guidLow then return end
  local key = normLow(guidLow)
  local sec = tonumber(ALR.rollSkipSec) or 5
  ALR.rollSkipUntil = ALR.rollSkipUntil or {}
  ALR.rollSkipUntil[key] = now() + sec
  log(string.format("roll-skip %s for %.0fs", key, sec))
  flog(string.format("roll-skip:%s sec=%s", key, tostring(sec)))
end

local function isRollSkipped(guidLow)
  if not guidLow then return false end
  local tab = ALR.rollSkipUntil
  if not tab then return false end
  local key = normLow(guidLow)
  local untilT = tab[key]
  if not untilT then return false end
  if now() >= untilT then
    tab[key] = nil
    return false
  end
  return true
end

local function finishCollect(reason, left, bagWarn)
  local corpse = ALR.current
  if CloseLoot then pcall(CloseLoot) end
  collecting = false
  if left and left > 0 then
    if bagWarn then
      print("|cffffd200" .. ADDON .. ":|r not fully looted, " .. left ..
        " item(s) left - free inventory space and move again")
    else
      -- green→ролл: skip труп. Async «ещё left» при свободных сумках — тихо, без skip.
      if startedRollThisPass or next(touchedRoll) or leftoverIsRollOrLocked() then
        markRollSkip(corpse)
        log(string.format("left %d for roll (%s)", left, tostring(reason)))
        flog("collect-rolls-left:" .. tostring(left))
      else
        flog(string.format("left-async-ignored:%s reason=%s bagsFree=1", tostring(left), tostring(reason)))
      end
    end
  end
  ALR.current = nil
  if ALR.queue then
    C_Timer.After(0.05, ALR.Next)
  else
    ALR.RestoreTarget()
  end
end

flog = function(msg)
  if not ALR.ilog then return end
  local line = string.format("%.3f|%s\n", now(), tostring(msg))
  local fn = (type(RavenEraGateRaw) == "function" and RavenEraGateRaw)
    or (type(RavenEraGate) == "function" and RavenEraGate)
  if type(fn) == "function" then
    pcall(fn, "AppendFile", ALR.ilogFile .. string.char(1) .. line)
  end
  if ALR.debug then log(msg) end
end

snap = function(tag)
  if not ALR.ilog then return end
  local tg = UnitGUID("target")
  local hasLoot, canLoot
  if type(CanLootUnit) == "function" and tg then
    local ok, a, b = pcall(CanLootUnit, tg)
    if ok then hasLoot, canLoot = a, b end
  end
  local castName = UnitCastingInfo and select(1, UnitCastingInfo("player")) or nil
  local chanName = UnitChannelInfo and select(1, UnitChannelInfo("player")) or nil
  local autoShot = false
  if IsAutoRepeatSpell then
    autoShot = IsAutoRepeatSpell("Auto Shot") or IsAutoRepeatSpell(75) or false
  end
  local lootAct = GetBindingAction and GetBindingAction(ALR.lootKey or "CTRL-SHIFT-F6") or "?"
  local ik1, ik2
  if GetBindingKey then ik1, ik2 = GetBindingKey("INTERACTTARGET") end
  local num = GetNumLootItems and GetNumLootItems() or -1
  local dist1 = CheckInteractDistance and CheckInteractDistance("target", 1) or nil
  flog(string.format(
    "%s|tgt=%s dead=%s atk=%s hp=%s|hasLoot=%s canLoot=%s dist1=%s|cast=%s chan=%s autoShot=%s combat=%s|lootKey=%s INTERACT=%s/%s|num=%s expected=%s current=%s",
    tostring(tag),
    tostring(tg and low(tg) or "-"),
    tostring(UnitIsDead("target")),
    tostring(UnitCanAttack("player", "target")),
    tostring(UnitHealth("target")),
    tostring(hasLoot), tostring(canLoot), tostring(dist1),
    tostring(castName), tostring(chanName), tostring(autoShot),
    tostring(UnitAffectingCombat("player")),
    tostring(lootAct), tostring(ik1), tostring(ik2),
    tostring(num), tostring(expected), tostring(ALR.current)
  ))
end

local function sourceMatches(guidLow)
  if type(GetLootSourceInfo) ~= "function" then return true end
  local ok, src = pcall(GetLootSourceInfo, 1)
  if not ok or src == nil then return false end
  return sameLow(src, guidLow)
end

-- Takes the open loot state. Returns true when something was actually looted.
function ALR.Collect(reason)
  if collecting or collected then return false end
  local total = (GetNumLootItems and GetNumLootItems()) or 0
  if total <= 0 then return false end
  if expected and not sourceMatches(expected) then
    log("state belongs to another corpse, waiting")
    flog("collect-skip: foreign source total=" .. tostring(total) .. " expected=" .. tostring(expected))
    return false
  end

  collecting, collected, lootUnlootable = true, true, false
  tmark("lootstate:" .. tostring(total))
  flog(string.format("collect:%s total=%s expected=%s", tostring(reason), tostring(total), tostring(expected)))
  local hadGreen = windowHasRollQuality(total)
  expected = nil

  -- Один проход: free loot + один клик green→ролл. Больше green не жмём — CloseLoot.
  local _, _, rollStarted = lootOpenSlots(reason)

  local function finishOk()
    if CloseLoot then pcall(CloseLoot) end
    if ALR.current then ALR.tried[ALR.current] = now() end
    collecting = false
    ALR.current = nil
    if ALR.queue then
      C_Timer.After(0.05, ALR.Next)
    else
      ALR.RestoreTarget()
    end
  end

  -- Unlocked item still in window (BoP waiting Confirm, or free loot).
  local function leftoverHasUnlocked()
    local n = (GetNumLootItems and GetNumLootItems()) or 0
    for i = 1, n do
      if type(LootSlotHasItem) ~= "function" or LootSlotHasItem(i) then
        local _, locked = lootSlotQualityLocked(i)
        if not locked then return true end
      end
    end
    return false
  end

  -- Ждём bind-confirm + добираем оставшиеся unlocked/BoP до CloseLoot.
  local function settle(triesLeft)
    local left = (GetNumLootItems and GetNumLootItems()) or 0
    tmark(string.format("collected:%d/%d try=%s", total - left, total, tostring(triesLeft)))

    if left <= 0 then
      finishOk()
      return
    end

    if bindFlushing or bindLatest ~= nil then
      flog(string.format("settle-wait-bind left=%s tries=%s", tostring(left), tostring(triesLeft)))
      C_Timer.After(0.05, function() settle(triesLeft) end)
      return
    end

    -- Unique / bags full: do not re-LootSlot (UI error spam).
    if lootUnlootable then
      flog(string.format("settle-unlootable left=%s", tostring(left)))
      finishCollect(reason, left, false)
      return
    end

    -- Multi-BoP: client keeps one pending; Confirm latest, then re-LootSlot unlocked.
    if triesLeft > 0 and leftoverHasUnlocked() then
      local n = lootOpenSlots(tostring(reason) .. "-retry")
      flog(string.format("settle-retry n=%s left=%s tries=%s unlocked=1",
        tostring(n), tostring(left), tostring(triesLeft)))
      C_Timer.After(0.15, function() settle(triesLeft - 1) end)
      return
    end

    -- Rolls only: everything left is locked / already rolling — safe to CloseLoot.
    if (rollStarted or hadGreen or leftoverIsRollOrLocked()) and not leftoverHasUnlocked() then
      finishCollect(reason, left, false)
      return
    end

    if triesLeft > 0 then
      C_Timer.After(0.08, function() settle(triesLeft - 1) end)
      return
    end

    -- Только тут: сумки реально битком И grey/white всё ещё в окне.
    finishCollect(reason, left, shouldBagBagWarn(left))
  end

  -- ≥1 tick after deferred ConfirmLootSlot (pending set after LOOT_BIND_CONFIRM).
  C_Timer.After(0.12, function() settle(8) end)
  return true
end


-- ─── one corpse ──────────────────────────────────────────────────────────────
function ALR.LootCorpse(guidLow)
  ALR.tried = ALR.tried or {}
  if isRollSkipped(guidLow) then
    log(guidLow .. " roll-skip active")
    flog("skip-corpse-roll:" .. tostring(guidLow))
    ALR.current = nil
    if ALR.queue then C_Timer.After(0.02, ALR.Next) else ALR.RestoreTarget() end
    return
  end
  -- No ClearTarget/TargetByGuid outside loot range (loot would not start anyway).
  local range = tonumber(ALR.range) or 4.95
  local hit = scanHit(guidLow, range)
  if not hit then
    log(guidLow .. " out of range, skip target")
    flog("skip-corpse-range:" .. tostring(guidLow) .. " range=" .. tostring(range))
    ALR.current = nil
    if ALR.queue then C_Timer.After(0.02, ALR.Next) else ALR.RestoreTarget() end
    return
  end
  local t = ALR.tried[guidLow]
  if t and (now() - t) < ALR.retryThrottle then
    log(guidLow .. " tried recently")
    ALR.current = nil
    if ALR.queue then C_Timer.After(0.02, ALR.Next) else ALR.RestoreTarget() end
    return
  end
  ALR.tried[guidLow] = now()

  local function doInteract()
    tmark("press:" .. tostring(guidLow))
    -- На всякий: если снова пошёл выстрел — снять ещё раз, не откладывать лут.
    ALR.CancelRanged()
    local defer, what = ALR.ShouldDeferLoot()
    if defer then
      flog("press-defer: " .. tostring(what) .. " guid=" .. tostring(guidLow))
      expected, collected = nil, true
      ALR.queue, ALR.current = nil, nil
      ALR.RestoreTarget()
      schedule("retry-cast", ALR.busyRetry or 0.75)
      return
    end
    local probe = tostring(gate("LootProbe", guidLow) or "")
    local found = probe:find("rc=1") ~= nil
    local hasLoot = probe:find("hasLoot=1") ~= nil
    if not found or not hasLoot then
      if sameLow(low(UnitGUID("target")), guidLow) then
        local fbHas, fbCan = ALR.Lootable("target")
        if fbHas and fbCan ~= false then found, hasLoot = true, true end
      end
    end
    if not found or not hasLoot then
      log(guidLow .. " has no loot, skipping")
      ALR.current = nil
      if ALR.queue then
        C_Timer.After(0.02, ALR.Next)
      else
        ALR.RestoreTarget()
      end
      return
    end

    local keyOk = ALR.EnsureKey(false)
    expected, collected = guidLow, false
    snap("pre-press keyOk=" .. tostring(keyOk) .. " probe=" .. probe)
    local ii = gate("InteractIn", "0")
    flog("InteractIn=" .. tostring(ii) .. " guid=" .. tostring(guidLow))
    snap("post-press")
    C_Timer.After(0.25, function()
      if not ALR.ilog then return end
      snap("t+0.25 collected=" .. tostring(collected))
    end)

    local tick = 0
    local function poll(tries)
      if collected or collecting then return end
      if ALR.Collect("poll") then return end
      local open = (GetNumLootItems and GetNumLootItems()) or 0
      if open > 0 then
        C_Timer.After(0.02, function() poll(tries - 1) end)
        return
      end
      if tries <= 0 then
        if not sameLow(expected, guidLow) then return end
        snap("give-up")
        expected, collected = nil, true
        ALR.tried[guidLow] = now()
        ALR.queue, ALR.current = nil, nil
        log(guidLow .. " no answer, giving up")
        ALR.RestoreTarget()
        return
      end
      tick = tick + 1
      if tick == 12 and open == 0 then
        ALR.CancelRanged()
        if not sameLow(low(UnitGUID("target")), guidLow) then ALR.SetTarget(guidLow) end
        snap("re-press")
        local ii2 = gate("InteractIn", "0")
        flog("InteractIn(re)=" .. tostring(ii2) .. " guid=" .. tostring(guidLow))
        log(guidLow .. " re-press")
      end
      C_Timer.After(0.02, function() poll(tries - 1) end)
    end
    C_Timer.After(0.02, function() poll(math.floor(ALR.pressTimeout / 0.02)) end)
  end

  local function arm()
    local defer, what = ALR.ShouldDeferLoot()
    if defer then
      flog("arm-defer: " .. tostring(what) .. " guid=" .. tostring(guidLow))
      ALR.queue, ALR.current = nil, nil
      schedule("retry-cast", ALR.busyRetry or 0.75)
      return
    end
    -- Порядок: снять лук → цель труп → press. Не ждать конца выстрела.
    ALR.CancelRanged()
    savePrevTarget()
    ALR.ClearTarget()
    ALR.SetTarget(guidLow)
    C_Timer.After(ALR.targetDelay, doInteract)
  end

  arm()
end

-- ─── queue ───────────────────────────────────────────────────────────────────
function ALR.Next()
  local q = ALR.queue
  if not q or #q == 0 then
    ALR.queue, ALR.current = nil, nil
    ALR.RestoreTarget()
    log("done")
    return
  end
  local c = table.remove(q, 1)
  ALR.current = c.guidLow
  ALR.LootCorpse(c.guidLow)
end

function ALR.EnqueueCorpse(c, reason)
  if not c or not c.guidLow or not ALR.enabled then return 0 end
  if isRollSkipped(c.guidLow) then return 0 end
  local range = tonumber(ALR.range) or 4.95
  local hit = scanHit(c.guidLow, range)
  if not hit then
    flog(string.format("enqueue-skip-range:%s reason=%s", tostring(c.guidLow), tostring(reason)))
    return 0
  end
  c.dist, c.hasLoot = hit.dist, hit.hasLoot
  if ALR.queue then
    for i = 1, #ALR.queue do
      if sameLow(ALR.queue[i].guidLow, c.guidLow) then return 0 end
    end
    if ALR.current and sameLow(ALR.current, c.guidLow) then return 0 end
    ALR.queue[#ALR.queue + 1] = c
    flog(string.format("enqueue-busy:%s reason=%s dist=%s", tostring(c.guidLow), tostring(reason), tostring(c.dist)))
    return 1
  end
  savePrevTarget()
  ALR.tried = ALR.tried or {}
  ALR.queue = { c }
  log(string.format("start (fallback), 1 corpse [%s]", tostring(reason)))
  flog(string.format("queue-fallback:1 reason=%s guid=%s dist=%s", tostring(reason), tostring(c.guidLow), tostring(c.dist)))
  ALR.Next()
  return 1
end

-- Loot every corpse with loot within `range` (default ALR.range).
  function ALR.LootAround(range, _rescan)
    if playerAddressMissing() then return 0 end
    range = tonumber(range) or ALR.range
    local list = ALR.Scan(range, true)
  if #list == 0 then
    -- Prefer current dead target if Scan places it in range (OM lag → rescan).
    local prefer = nil
    if UnitExists and UnitExists("target") and UnitIsDead and UnitIsDead("target") then
      prefer = low(UnitGUID("target"))
    end
    if prefer then
      local hit = scanHit(prefer, range)
      if hit and hit.hasLoot and ALR.EnqueueCorpse(hit, "prefer-in-range") > 0 then return 1 end
    end
    -- Труп часто появляется в OM с задержкой после stop — один рескан.
    if not _rescan and not ALR.queue then
      C_Timer.After(0.45, function()
        if ALR.queue or not ALR.enabled then return end
        ALR.LootAround(range, true)
      end)
    end
    return 0
  end

  local q = {}
  for i = 1, #list do
    local c = list[i]
    if c.hasLoot and (c.dist or 0) <= range and not isRollSkipped(c.guidLow) then
      q[#q + 1] = c
    elseif c.hasLoot and isRollSkipped(c.guidLow) then
      flog("queue-skip-roll:" .. tostring(c.guidLow))
    end
  end
  if #q == 0 then
    -- hasLoot=0 в скане бывает ложным рядом с трупом — рескан один раз.
    if not _rescan and not ALR.queue then
      C_Timer.After(0.45, function()
        if ALR.queue or not ALR.enabled then return end
        ALR.LootAround(range, true)
      end)
    end
    return 0
  end

  savePrevTarget()
  ALR.tried = {}   -- новый проход: retryThrottle сброс; rollSkipUntil не трогаем
  tmark("queue:" .. tostring(#q))
  ALR.queue = q
  log(string.format("start, %d corpse(s)", #q))
  flog(string.format("queue:%d range=%s", #q, tostring(range)))
  ALR.Next()
  return #q
end

-- Loot whatever the player currently has targeted.
function ALR.LootTarget()
  if not (UnitExists("target") and UnitIsDead("target")) then return nil, "no corpse target" end
  local l = low(UnitGUID("target"))
  if not l then return nil, "no guid" end
  local hasLoot, canLoot = ALR.Lootable("target")
  if not hasLoot then return nil, "no loot" end
  if canLoot == false then return nil, "not ours" end
  savePrevTarget()
  ALR.EnsureKey()
  expected, collected = l, false
  snap("LootTarget-pre")
  local ii = gate("InteractIn", "0")
  flog("LootTarget InteractIn=" .. tostring(ii) .. " guid=" .. tostring(l))
  snap("LootTarget-post")
  local function poll(tries)
    if collected then return end
    if ALR.Collect("target") then
      ALR.RestoreTarget()
      return
    end
    if tries > 0 then C_Timer.After(0.02, function() poll(tries - 1) end) end
  end
  C_Timer.After(0.02, function() poll(math.floor(ALR.pressTimeout / 0.02)) end)
  return true
end

-- ─── triggers ────────────────────────────────────────────────────────────────
local frame = CreateFrame("Frame", "AutoLootedRavenFrame")
local pending, lastStop = nil, 0

local function busy() return ALR.queue ~= nil end

-- Только рейд + я Master Looter → автолут выключен (пока).
-- Партия и рейд без ML — одинаково: забираем всё, что можем.
local function isRaidMasterLooter()
  if not (IsInRaid and IsInRaid()) then return false end
  if type(GetLootMethod) ~= "function" then return false end
  local method, partyML, raidML = GetLootMethod()
  if method ~= "master" then return false end
  if raidML and type(UnitIsUnit) == "function"
      and UnitIsUnit("player", "raid" .. tostring(raidML)) then
    return true
  end
  -- party index 0 = player (иногда отдаётся и в рейде)
  if partyML == 0 then return true end
  return false
end

-- Каст/канал. CastListN НЕ смотрим (Serpent Sting и т.п. вечно висят).
function ALR.PlayerCasting()
  if type(UnitCastingInfo) == "function" then
    local ok, name = pcall(UnitCastingInfo, "player")
    if ok and name then return true, name end
  end
  if type(UnitChannelInfo) == "function" then
    local ok, name = pcall(UnitChannelInfo, "player")
    if ok and name then return true, name end
  end
  return false
end

-- Выстрелы/автоатака: не ждём — снимаем и сразу лутаем.
local SHOT_CAST = {
  ["Auto Shot"] = true, ["Aimed Shot"] = true, ["Steady Shot"] = true,
  ["Multi-Shot"] = true, ["Arcane Shot"] = true, ["Shoot"] = true, ["Attack"] = true,
}

-- Долгий каст (Mend Pet / Opening / еда) — лут отложить. Лук — нет.
function ALR.ShouldDeferLoot()
  local casting, what = ALR.PlayerCasting()
  if casting and what and not SHOT_CAST[what] then
    return true, what
  end
  return false
end

-- Снять натяжение лука / Auto Shot / автоатаку, чтобы InteractIn не уходил в выстрел.
function ALR.CancelRanged()
  -- Immediately after combat ends InCombatLockdown can still be true for a
  -- frame even though UnitAffectingCombat already reports false. Skip during
  -- lockdown; NativeStop loot will proceed without the stop-attack attempt.
  if (InCombatLockdown and InCombatLockdown())
      or (UnitAffectingCombat and UnitAffectingCombat("player")) then
    flog("cancel-ranged skip=combat-lockdown")
    return false
  end
  local did = false
  -- SpellStopCasting is protected for addon code in 1.14.2: in the current
  -- log 54 ADDON_ACTION_FORBIDDEN vs 53 CancelRanged calls (stacks all point
  -- here, line 975). Do NOT call it. StopAttack (below) is not blocked.
  if StopAttack then
    local ok = pcall(StopAttack)
    if ok then did = true end
  end
  flog("cancel-ranged ok=" .. tostring(did)
    .. " auto=" .. tostring(IsAutoRepeatSpell and (IsAutoRepeatSpell("Auto Shot") or IsAutoRepeatSpell(75))))
  return did
end

local function playerInCombat()
  return (UnitAffectingCombat and UnitAffectingCombat("player"))
      or (InCombatLockdown and InCombatLockdown())
end

  local lastMlSkip, lastGateSkip, lastCastSkip, lastCombatSkip = 0, 0, 0, 0
  local function tryLoot(reason)
    if not ALR.enabled or busy() then return end
    if playerAddressMissing() then return end
    if not ALR.lootInCombat and playerInCombat() then
    if now() - lastCombatSkip > 5 then
      lastCombatSkip = now()
      log("skip: in combat")
      flog("skip-combat reason=" .. tostring(reason))
    end
    return
  end
  tmark("start:" .. tostring(reason))
  if isRaidMasterLooter() then
    if now() - lastMlSkip > 30 then
      lastMlSkip = now()
      log("skip: raid master looter (autoloot off)")
    end
    return
  end
  if type(gateFn()) ~= "function" then
    if now() - lastGateSkip > 30 then
      lastGateSkip = now()
      print("|cffff5555" .. ADDON .. ":|r RavenEraGate missing — autoloot idle")
    end
    return
  end
  local defer, what = ALR.ShouldDeferLoot()
  if defer then
    if now() - lastCastSkip > 2 then
      lastCastSkip = now()
      log("skip: casting " .. tostring(what))
      flog("skip-cast: " .. tostring(what) .. " reason=" .. tostring(reason))
    end
    schedule("retry-cast", ALR.busyRetry or 0.75)
    return
  end
  if (ALR.LootAround(ALR.range) or 0) == 0 then
    log("no corpses [" .. tostring(reason) .. "]")
    flog("no-corpses [" .. tostring(reason) .. "]")
  end
end

  local function onPlayerStop(reason)
    if not ALR.enabled or busy() then return end
    if playerAddressMissing() then return end
    local gap = ALR.stopDebounce or 0.35
  if now() - lastStop < gap then return end
  lastStop = now()
  tryLoot(reason or "NativeStop")
end

local function schedule(reason, delay)
  local at = now() + (delay or 0.4)
  if not pending or at < pending.at then pending = { reason = reason, at = at } end
end

-- Native move→still (IsPlayerMoving / GetUnitSpeed). No DLL Stop — Q/E false positives.
local wasMoving = nil -- nil until first poll
local movePollAcc = 0

local function nativeMoving()
  if type(IsPlayerMoving) == "function" then
    local ok, m = pcall(IsPlayerMoving)
    if ok and m then return true end
  end
  if type(GetUnitSpeed) == "function" then
    local ok, cur = pcall(GetUnitSpeed, "player")
    if ok and (tonumber(cur) or 0) > (ALR.speedEps or 0.15) then
      return true
    end
  end
  return false
end

local function pollNativeStop(dt)
  movePollAcc = movePollAcc + (dt or 0)
  local interval = ALR.stopPoll or 0.05
  if movePollAcc < interval then return end
  movePollAcc = 0
  local moving = nativeMoving()
  if wasMoving == nil then
    wasMoving = moving
    return
  end
  if wasMoving and not moving then
    onPlayerStop("NativeStop")
  end
  wasMoving = moving
end

local function reg(name)
  if pcall(frame.RegisterEvent, frame, name) then return true end
  return false
end

reg("PLAYER_LOGIN")
reg("PLAYER_ENTERING_WORLD")
reg("PLAYER_REGEN_ENABLED")
reg("COMBAT_LOG_EVENT_UNFILTERED")
reg("LOOT_READY")
reg("LOOT_OPENED")
reg("LOOT_CLOSED")
-- BoP «will bind it to you» / after Need|Greed — auto Okay (CinderTweaks LootWarnings).
-- Group green+ → roll window, not LOOT_BIND; this only fires when item goes into YOUR bags.
reg("LOOT_BIND_CONFIRM")
reg("CONFIRM_LOOT_ROLL")
reg("UI_ERROR_MESSAGE")
-- FasterLoot только на LOOT_READY; OPENED/CLOSED — только в ilog.
-- PLAYER_TARGET_CHANGED / UNIT_HEALTH не слушаем: аддон сам ставит цель на труп

-- CinderTweaks FasterLoot: слоты на LOOT_READY; ElvUI не Show при autoloot/ALR.
local lastFastLoot = -1e9
local function fasterLoot(reason)
  if isRaidMasterLooter() then return false end
  -- In combat: do not auto-grab slots (manual loot window still works).
  if not ALR.lootInCombat and playerInCombat() then return false end
  if GetCVarBool and IsModifiedClick
      and GetCVarBool("autoLootDefault") == IsModifiedClick("AUTOLOOTTOGGLE") then
    return false
  end
  local t = now()
  if t - lastFastLoot < 0.3 then return false end
  lastFastLoot = t
  -- Очередь ALR / ожидаемый труп — через Collect (проверка source GUID).
  if expected or ALR.current or ALR.queue then
    return ALR.Collect(reason or "LOOT_READY")
  end
  local total = (GetNumLootItems and GetNumLootItems()) or 0
  if total <= 0 then return false end
  lootOpenSlots(reason or "LOOT_READY")
  return true
end

frame:SetScript("OnEvent", function(_, event, arg1, arg2)
  if event == "PLAYER_LOGIN" or event == "PLAYER_ENTERING_WORLD" then
    if type(RavenEraGateRaw) == "function" then
      rawGate = RavenEraGateRaw
    elseif type(RavenEraGate) == "function" and not _G.RavenDiagHooked_RavenEraGate then
      rawGate = RavenEraGate
      if not RavenEraGateRaw then RavenEraGateRaw = RavenEraGate end
    end
    -- Не биндить в бою (FORBIDDEN); вне боя — один раз.
    if not (UnitAffectingCombat and UnitAffectingCombat("player")) then
      ALR.EnsureKey()
    end
    if event == "PLAYER_ENTERING_WORLD" then
      wasMoving = nil -- re-seed after load/zone
    end
  end
  -- Auto-confirm BoP bind. Pending written AFTER event; only one pending slot —
  -- coalesce to latest, Confirm next tick, settle retries the rest.
  if event == "LOOT_BIND_CONFIRM" then
    if ALR.enabled then scheduleBindConfirm(arg1) end
    return
  end
  if event == "CONFIRM_LOOT_ROLL" then
    if ALR.enabled and type(ConfirmLootRoll) == "function" then
      local rollId, rollType = arg1, arg2
      flog(string.format("auto-bind-roll:%s,%s (defer)", tostring(rollId), tostring(rollType)))
      C_Timer.After(0, function()
        pcall(ConfirmLootRoll, rollId, rollType)
        if StaticPopup_Hide then pcall(StaticPopup_Hide, "CONFIRM_LOOT_ROLL") end
      end)
    end
    return
  end
  if event == "UI_ERROR_MESSAGE" then
    -- Classic: message may be arg1 or arg2 depending on build.
    if collecting and (isUnlootableError(arg1) or isUnlootableError(arg2)) then
      lootUnlootable = true
      flog("ui-error-unlootable:" .. tostring(arg1) .. "|" .. tostring(arg2))
    end
    return
  end
  if event == "LOOT_OPENED" or event == "LOOT_CLOSED" or event == "LOOT_READY" then
    if ALR.ilog then
      flog(string.format("evt:%s autoloot=%s num=%s expected=%s",
        event, tostring(arg1), tostring(GetNumLootItems and GetNumLootItems() or -1), tostring(expected)))
    end
    if event == "LOOT_CLOSED" then
      wipeTouchedRoll()
    elseif event == "LOOT_READY" and ALR.enabled then
      fasterLoot(event)
    end
    return
  end
  if not ALR.enabled then return end
  if event == "PLAYER_ENTERING_WORLD" then
    pending = nil
    -- stuck queue after FORBIDDEN / reload mid-loot
    ALR.queue, ALR.current, collecting, collected, expected = nil, nil, false, false, nil
  elseif event == "PLAYER_REGEN_ENABLED" then
    -- Rebind only; do not start loot on combat end.
    ALR.EnsureKey(false)
  elseif event == "COMBAT_LOG_EVENT_UNFILTERED" then
    local sub, spellId, spellName, destGuid = arg2, nil, nil, nil
    if type(CombatLogGetCurrentEventInfo) == "function" then
      -- 2=subevent, 8=destGUID, 12=spellId, 13=spellName
      local ok, _, s, _, _, _, _, _, dest, _, _, _, sid, sname = pcall(CombatLogGetCurrentEventInfo)
      if ok then
        if sub == nil then sub = s end
        destGuid = dest
        spellId, spellName = sid, sname
      end
    end
    -- Mob death is NOT a loot trigger (user: native stop only).
    if ALR.ilog and expected and (sub == "SPELL_CAST_START" or sub == "SPELL_CAST_SUCCESS") then
      -- во время ожидания лута: ушёл ли Auto Shot / атака вместо интеракта
      if spellId == 75 or spellName == "Auto Shot" or spellName == "Shoot"
          or spellId == 5019 or spellName == "Attack" then
        flog(string.format("cast-during-loot:%s id=%s name=%s expected=%s",
          tostring(sub), tostring(spellId), tostring(spellName), tostring(expected)))
        snap("cast-during-loot")
      end
    end
  end
end)

if not (UnitAffectingCombat and UnitAffectingCombat("player")) then
  ALR.EnsureKey()
end

frame:SetScript("OnUpdate", function(_, elapsed)
  if not ALR.enabled then return end

  if pending and now() >= pending.at then
    local reason = pending.reason
    pending = nil
    tryLoot(reason)
  end

  pollNativeStop(elapsed)
end)

-- ─── public API ──────────────────────────────────────────────────────────────
function AutoLootedRaven_Enable(v)
  ALR.enabled = (v ~= false)
  print("|cff55ff55" .. ADDON .. ":|r " .. (ALR.enabled and "enabled" or "disabled"))
end

function AutoLootedRaven_Range(v)
  ALR.range = tonumber(v) or ALR.range
  print("|cff55ff55" .. ADDON .. ":|r range " .. ALR.range)
end

function AutoLootedRaven_Debug(v)
  ALR.debug = (v ~= false)
  print("|cff55ff55" .. ADDON .. ":|r debug " .. (ALR.debug and "on" or "off"))
end

SLASH_AUTOLOOTEDRAVEN1 = "/alr"
SlashCmdList["AUTOLOOTEDRAVEN"] = function(msg)
  msg = string.lower(string.trim and string.trim(msg) or (msg or ""):match("^%s*(.-)%s*$") or "")
  local cmd, arg = msg:match("^(%S+)%s*(.-)$")
  cmd = cmd or ""
  if cmd == "timing" then
    ALR.timing = not ALR.timing
    local fn = gateFn()
    if ALR.timing and type(fn) == "function" then fn("ExportFile", ALR.timingFile .. string.char(1) .. "") end
    print("|cff55ff55" .. ADDON .. ":|r timing " .. (ALR.timing and "on" or "off") .. " → " .. ALR.timingFile)
  elseif cmd == "log" then
    if arg == "clear" then
      local fn = gateFn()
      if type(fn) == "function" then pcall(fn, "ExportFile", ALR.ilogFile .. string.char(1) .. "") end
      print("|cff55ff55" .. ADDON .. ":|r log cleared → " .. ALR.ilogFile)
    elseif arg == "on" then
      ALR.ilog = true
      print("|cff55ff55" .. ADDON .. ":|r log on → " .. ALR.ilogFile)
    elseif arg == "off" then
      ALR.ilog = false
      print("|cff55ff55" .. ADDON .. ":|r log off")
    else
      ALR.ilog = not ALR.ilog
      print("|cff55ff55" .. ADDON .. ":|r log " .. (ALR.ilog and "on" or "off") .. " → " .. ALR.ilogFile)
    end
    if ALR.ilog then snap("manual") end
  else
    print("|cff55ff55" .. ADDON .. ":|r /alr timing | /alr log [on|off|clear]")
  end
end

flog("loaded ilog=" .. tostring(ALR.ilog))
log("loaded")



