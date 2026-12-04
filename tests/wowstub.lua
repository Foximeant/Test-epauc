-- Минимальные заглушки WoW API, чтобы грузить настоящие файлы аддона в
-- обычном Lua 5.1 (см. tests/run.py). Это не эмулятор игры: только то, что
-- нужно тестам.
strmatch, strgmatch, strgsub, strrep, strupper, strbyte, strchar = string.match, string.gmatch, string.gsub, string.rep, string.upper, string.byte, string.char
tinsert, tremove, getn = table.insert, table.remove, table.getn
format, strfind, strsub, strlen, strlower = string.format, string.find, string.sub, string.len, string.lower
dofile("libs/LibStub/LibStub.lua")
dofile("libs/CallbackHandler-1.0/CallbackHandler-1.0.lua")
dofile("libs/AceSerializer-3.0/AceSerializer-3.0.lua")

function wipe(t) for k in pairs(t) do t[k] = nil end return t end
function strsplit(d, s, n) local r = {} local i = 1
  while true do local a, b = string.find(s, d, i, true)
    if not a or (n and #r >= n - 1) then r[#r+1] = string.sub(s, i) break end
    r[#r+1] = string.sub(s, i, a - 1) i = b + 1 end
  return unpack(r) end
strtrim = function(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
tinsert, tremove, getn = table.insert, table.remove, table.getn
format, strfind, strsub, strlen, strlower = string.format, string.find, string.sub, string.len, string.lower
function GetAddOnMetadata() return "test" end
function UnitInRaid() return nil end
function GetNumRaidMembers() return 0 end
function UnitName() return TEST_PLAYER or "Офицер" end
function CanEditOfficerNote() return true end
function GetItemInfo(id) return "Предмет"..tostring(id), "|cffa335ee|Hitem:"..tostring(id)..":0|h[Предмет"..tostring(id).."]|h|r" end
GUILD_BANK = "Банк"
function GuildRoster() end
local now = 1700000000
function time() return now end
function TEST_SET_TIME(t) now = t end
function TEST_ADVANCE(d) now = now + d end

-- Планировщик AceTimer: таймеры запускаются вручную через TEST_RUN_TIMERS()
local timers, nextTimer = {}, 0
function TEST_RUN_TIMERS()
  local list = timers; timers = {}
  for _, t in pairs(list) do t() end
end
local fakeTimer = {
  ScheduleTimer = function(self, f, delay, ...)
    local args = {...}
    nextTimer = nextTimer + 1
    local id = nextTimer
    timers[id] = function() if type(f) == "string" then self[f](self, unpack(args)) else f(unpack(args)) end end
    return id
  end,
  CancelTimer = function(self, id) timers[id] = nil end,
}

local function stubLib(name, lib)
  local l = LibStub:NewLibrary(name, 1)
  if l then for k, v in pairs(lib) do l[k] = v end end
  return l
end

-- LibDebug
do local l = LibStub:NewLibrary("LibDebug-1.0", 1)
  setmetatable(l, {__call = function() end})
  l.EnableDebugging = function() end
  l.Debug = function() end
end
-- Локаль: L["ключ"] -> "ключ"
stubLib("AceLocale-3.0", {GetLocale = function() return setmetatable({}, {__index = function(_, k) return k end}) end})
stubLib("LibJSON-1.0", {Serialize = function() return "{}" end, Deserialize = function() return {} end})

-- Фейковое хранилище заметок гильдии (как LibGuildStorage)
GS_NOTES, GS_RANKS = {}, {}
local GS = LibStub:NewLibrary("LibGuildStorage-1.0", 1)
GS.callbacks = LibStub("CallbackHandler-1.0"):New(GS)
GS_PENDING = {}
function GS:GetNote(name) return GS_NOTES[name] end
function GS:GetRank(name) return GS_RANKS[name] end
function GS:GetClass() return "WARRIOR" end
function GS:IsCurrentState() return true end
function GS:SetNote(name, note)
  if GS_NOTES[name] == nil then return nil, false end
  if GS_PENDING[name] then return GS_NOTES[name], false end
  GS_PENDING[name] = note
  return GS_NOTES[name], true
end
function GS:GetGuildInfo() return "" end
-- «Сервер подтвердил запись заметок»
function TEST_FLUSH_NOTES()
  for name, note in pairs(GS_PENDING) do
    GS_NOTES[name] = note
    GS.callbacks:Fire("GuildNoteChanged", name, note)
  end
  GS_PENDING = {}
end
-- Задать заметку «как будто пришла с сервера»
function TEST_NOTE(name, note)
  GS_NOTES[name] = note
  GS_RANKS[name] = GS_RANKS[name] or "Рейдер"
  GS.callbacks:Fire("GuildNoteChanged", name, note)
end

-- AceAddon: только NewAddon/NewModule
local modules = {}
local addon = {callbacks = nil}
function addon:SetDefaultModuleState() end
function addon:SetDefaultModulePrototype() end
function addon:Print(...) TEST_PRINTS = TEST_PRINTS or {} TEST_PRINTS[#TEST_PRINTS+1] = table.concat({...}, " ") end
function addon:RegisterEvent() end
function addon:NewModule(name, ...)
  local m = {name = name, SendCommMessage = function(self, prefix, msg, dist, target, prio)
    TEST_SENT = TEST_SENT or {}
    TEST_SENT[#TEST_SENT+1] = {prefix = prefix, msg = msg, dist = dist, target = target}
  end, RegisterComm = function(self, prefix, handler) self.comm = self.comm or {} self.comm[prefix] = handler end}
  for k, v in pairs(fakeTimer) do m[k] = v end
  modules[name] = m
  return m
end
function addon:GetModule(name) return modules[name] end
function addon:IterateModules() return pairs(modules) end
stubLib("AceAddon-3.0", {NewAddon = function() return addon end})

-- AceDB: профиль в памяти, значения по умолчанию копируются глубоко
local function deepcopy(t)
  if type(t) ~= "table" then return t end
  local r = {} for k, v in pairs(t) do r[k] = deepcopy(v) end return r
end
local function applyDefaults(dst, defaults)
  for k, v in pairs(defaults) do
    if dst[k] == nil then dst[k] = deepcopy(v) end
  end
end
stubLib("AceDB-3.0", {New = function()
  local db = {profile = {}, global = {}}
  db.RegisterDefaults = function(self, d) applyDefaults(self.profile, d.profile or {}) end
  db.RegisterNamespace = function(self, name, d)
    local ns = {profile = {}, global = {}}
    applyDefaults(ns.profile, d.profile or {})
    return ns
  end
  db.GetCurrentProfile = function() return "guild" end
  db.SetProfile = function() end
  db.RegisterCallback = function() end
  return db
end})
function StaticPopup_Show() end
function TEST_INIT_EPGP()
  EPGP.SetupOptions = EPGP.SetupOptions or function() end
  EPGP:OnInitialize()
  EPGP.db = nil -- как в игре: EPGP.db выставляется позже в GUILD_ROSTER_UPDATE
end
date = os.date
function IsInGuild() return true end
function GetCVar() return "RU" end
function GetGuildInfo() return "Гильдия" end
function GetRealmName() return "Сирус" end
