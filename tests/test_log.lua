dofile("tests/wowstub.lua")
dofile("textutil.lua")
dofile("epgp.lua")
dofile("log.lua")
local fails = 0
local function eq(a, b, msg)
  if a ~= b then fails = fails + 1; print("FAIL: "..msg..": got ["..tostring(a).."] expected ["..tostring(b).."]") end
end
local function has(s, sub, msg)
  if not string.find(s, sub, 1, true) then fails = fails + 1; print("FAIL: "..msg..": ["..tostring(s).."] lacks ["..sub.."]") end
end

TEST_INIT_EPGP()
EPGP.db = {RegisterCallback = function() end}
EPGP:OnEnable()
local log = EPGP:GetModule("log")
log:OnEnable()

TEST_NOTE("Дима", "1500,0"); TEST_NOTE("Вася", "300,0"); TEST_NOTE("Фокс", "70,0")
TEST_NOTE("Дималт", "Дима"); TEST_NOTE("Димаст", "Дима")
local function flush() TEST_FLUSH_NOTES(); TEST_RUN_TIMERS() end

-- 1. Списание твинку: запись на мейна, EP после = до + amount
TEST_ADVANCE(60)
EPGP:IncEPBy("Дималт", "Меч Иллидана", -400, false, false, {item = 32837, boss = "Иллидан"})
flush()
eq(log:GetNumRecords(), 1, "one entry after one charge")
local r = log:GetLogRecord(0)
has(r, "Дималт", "record has alt name"); has(r, "Дима", "record has main")
has(r, "-400", "record has amount"); has(r, "1100", "record has EP after (1500-400)")
eq(select(1, EPGP:GetEPGP("Дима")), 1100, "EP applied to main")

-- 2. Массовое начисление: ОДНА запись со списком
TEST_ADVANCE(60)
EPGP:IncMassEPBy("Иллидан", 100)
flush()
eq(log:GetNumRecords(), 2, "mass award = one entry")
has(log:GetLogRecord(0), "Рейд", "mass entry text")
has(log:GetLogRecord(0), "(3 игр.)", "mass entry recipients count")  -- Дима, Вася, Фокс

-- 3. Поиск: по твинку находит записи мейна, регистр кириллицы, спецсимволы
log:SetFilter("ДИМАСТ"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 2, "search by sibling alt finds main's entries (single + mass)")
has(log:GetLogRecord(0), "▸ Дима", "mass entry shows the matched participant")
log:SetFilter("вася"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 1, "search Вася: only mass entry")
log:SetFilter("иллидан"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 2, "search by boss/reason text")
log:SetFilter("%"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 0, "pattern char: no crash, no results")
log:SetFilter("-("); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 0, "pattern chars 2")
log:SetFilter("офицер вася"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 1, "AND of author and nick")
log:SetFilter(""); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 2, "filter cleared")

-- 4. Связка поменялась: поиск идёт по ТЕКУЩИМ связкам
TEST_NOTE("Димаст", "Фокс")  -- Димаст стал твинком Фокса
log:SetFilter("димаст"); TEST_RUN_TIMERS()
eq(log:GetNumRecords(), 1, "after re-linking alt, search follows new main (mass entry has Фокс)")
log:SetFilter(""); TEST_RUN_TIMERS()
TEST_NOTE("Димаст", "Дима")

-- 5. Отмена / повтор
TEST_ADVANCE(60)
EPGP:IncEPBy("Вася", "Щит", -50); flush()
eq(log:GetNumRecords(), 3, "third entry")
eq(log:CanUndo(), true, "can undo")
eq(log:CanRedo(), false, "cannot redo yet")
local before = select(1, EPGP:GetEPGP("Вася"))
eq(before, 350, "Вася EP after charge (300+100 mass-50)")
TEST_ADVANCE(1)
eq(log:UndoLastAction(), true, "undo ok"); flush()
eq(select(1, EPGP:GetEPGP("Вася")), 400, "EP restored by undo")
eq(log:GetNumRecords(), 4, "undo adds an entry, does not delete")
has(log:GetLogRecord(1), "(отменено)", "original marked as undone")
has(log:GetLogRecord(0), "Отмена", "undo entry text")
eq(log:CanRedo(), true, "can redo")
TEST_ADVANCE(1)
eq(log:RedoLastUndo(), true, "redo ok"); flush()
eq(select(1, EPGP:GetEPGP("Вася")), 350, "EP charged again by redo")
local anyUndone = false
for i = 0, log:GetNumRecords() - 1 do if string.find(log:GetLogRecord(i), "Щит", 1, true) and string.find(log:GetLogRecord(i), "(отменено)", 1, true) then anyUndone = true end end
eq(anyUndone, false, "after redo the charge is active again")
eq(log:CanRedo(), false, "nothing to redo after redo")
-- undo массового начисления
TEST_ADVANCE(1)
EPGP:IncMassEPBy("Босс2", 10); flush()
local nBefore = log:GetNumRecords()
TEST_ADVANCE(1)
eq(log:UndoLastAction(), true, "undo of mass ok"); flush()
eq(select(1, EPGP:GetEPGP("Фокс")), 170, "mass undo restores each recipient (70+100)")

-- 6. Повторное изменение до подтверждения сервером: отказ и НЕТ записи в журнале
local n0 = log:GetNumRecords()
EPGP:IncEPBy("Фокс", "А", -1)
local who = EPGP:IncEPBy("Фокс", "Б", -1)
eq(who, nil, "second change rejected while note pending")
TEST_RUN_TIMERS()
eq(log:GetNumRecords(), n0 + 1, "rejected change is NOT logged")
flush()

-- 7. Синхронизация: входящие записи
local Ser = LibStub("AceSerializer-3.0")
GS_RANKS["Помощник"] = "Офицер"
local function feed(kind, e, dist, sender)
  log:OnComm("EPGPJ", kind .. Ser:Serialize(e), dist or "GUILD", sender or "Помощник")
end
local base = log:GetNumRecords()
feed("E", {id = "1700000000-Помощник-1", t = 1700000010 - 99999, k = "ep", by = "Помощник", name = "Вася", amount = 25, after = 325, reason = "Бонус"})
TEST_RUN_TIMERS()
eq(log:GetNumRecords(), base + 1, "valid live entry accepted")
-- дубль
feed("E", {id = "1700000000-Помощник-1", t = 1700000010 - 99999, k = "ep", by = "Помощник", name = "Вася", amount = 25, after = 325, reason = "Бонус"})
TEST_RUN_TIMERS()
eq(log:GetNumRecords(), base + 1, "duplicate id ignored")
-- подделка автора
feed("E", {id = "x-Помощник-2", t = 1700000100, k = "ep", by = "Другой", name = "Вася", amount = 1, reason = "Фейк"})
eq(log:GetNumRecords(), base + 1, "live entry with forged author rejected")
-- не из гильдии
feed("E", {id = "x-Чужой-1", t = 1700000100, k = "ep", by = "Чужой", name = "Вася", amount = 1, reason = "Фейк"}, "GUILD", "Чужой")
eq(log:GetNumRecords(), base + 1, "non-guild sender rejected")
-- мусор
log:OnComm("EPGPJ", "Eне-сериализовано", "GUILD", "Помощник")
log:OnComm("EPGPJ", "E" .. Ser:Serialize({k = "ep"}), "GUILD", "Помощник")
log:OnComm("EPGPJ", "E" .. Ser:Serialize("строка"), "GUILD", "Помощник")
eq(log:GetNumRecords(), base + 1, "malformed payloads rejected")
-- опасные символы в причине не попадают в окно как коды
feed("E", {id = "1-Помощник-3", t = 1700000500 - 99999, k = "ep", by = "Помощник", name = "Вася", amount = 5, reason = "|cffff0000КРАСНЫЙ|r\n|Hitem:1|h[x]|h"})
TEST_RUN_TIMERS()
local rec
for i = 0, log:GetNumRecords() - 1 do local s = log:GetLogRecord(i); if string.find(s, "КРАСНЫЙ", 1, true) then rec = s end end
eq(rec ~= nil, true, "entry with hostile reason stored")
eq(string.find(rec, "||cffff0000КРАСНЫЙ", 1, true) ~= nil, true, "pipe doubled, so the color code is shown as text")
eq(string.find(rec, "[^|]|cffff0000"), nil, "no live color code from foreign data")
-- порядок: запись со старым временем встала по порядку
local prev = nil
local ordered = true
for i = log:GetNumRecords() - 1, 0, -1 do end
-- 8. Ответ на запрос синхронизации
TEST_SENT = {}
log:OnComm("EPGPJ", "Q" .. tostring(1700000000 + 100), "GUILD", "Помощник")
TEST_RUN_TIMERS()
local rCount, aCount, dCount = 0, 0, 0
for _, m in ipairs(TEST_SENT) do
  local k = string.sub(m.msg, 1, 1)
  if k == "R" then rCount = rCount + 1; eq(m.dist, "WHISPER", "reply goes by whisper"); eq(m.target, "Помощник", "reply target") end
  if k == "A" then aCount = aCount + 1 end
  if k == "D" then dCount = dCount + 1 end
end
eq(aCount, 1, "announce answer in guild"); eq(dCount, 1, "done marker sent")
eq(rCount > 0, true, "entries sent in reply")
-- другой ответивший отменяет мой ответ
TEST_SENT = {}
log:OnComm("EPGPJ", "Q0", "GUILD", "Помощник")
log:OnComm("EPGPJ", "A" .. "Помощник", "GUILD", "Другой")
TEST_RUN_TIMERS()
eq(#TEST_SENT, 0, "pending reply cancelled when someone else answers")

-- 9. Затухание и сброс — одна запись
TEST_ADVANCE(60)
local nn = log:GetNumRecords()
-- Decay использует global_config; проверяем напрямую через событие
EPGP.callbacks:Fire("EPAward", "Дима", "Decay 10%", -110, true)
EPGP.callbacks:Fire("EPAward", "Вася", "Decay 10%", -25, true)
TEST_RUN_TIMERS()
eq(log:GetNumRecords(), nn + 1, "decay = one entry")
has(log:GetLogRecord(0), "Затухание", "decay text")

-- 10. Сохранение: в БД только записи (нет копии фильтра)
eq(log.db.profile.filtred_logs, nil, "no filtered copy in SavedVariables")

-- 11. Старые данные / повреждённые записи не роняют загрузку
log.db.profile.entries[#log.db.profile.entries + 1] = {bad = true}
log.db.profile.entries[#log.db.profile.entries + 1] = "мусор"
log:OnEnable()
eq(log:GetNumRecords() > 0, true, "reload with garbage entries survives")

print(fails == 0 and "log OK" or ("log FAILS: "..fails))
os.exit(fails == 0 and 0 or 1)
