-- log.lua — журнал изменений EP (версия 2).
--
-- Что изменилось по сравнению со старым журналом:
--   * Запись — таблица с именованными полями (а не позиционный массив) и
--     уникальным id. Есть явный тип события: одиночное начисление/списание,
--     массовое начисление, затухание, сброс, отмена, повтор.
--   * Массовое начисление за босса и затухание — ОДНА запись со списком
--     получателей, а не по записи на каждого игрока (раньше 25 игроков на
--     каждого босса = 25 записей и 25 сообщений в гильдию).
--   * В записи хранится мейн получателя на момент события. Поиск по нику
--     дополнительно ходит по текущим связкам мейн–твинк: запрос по мейну
--     находит записи его твинков и наоборот.
--   * Журнал только дописывается: отмена — это отдельная запись со ссылкой
--     на исходную (ref), а не удаление. Поэтому отмена доходит до остальных
--     офицеров при синхронизации. Повтор (redo) выводится из самого журнала,
--     отдельно его хранить не нужно.
--   * Фильтр списка не пишется в SavedVariables (раньше копия отфильтрованных
--     записей лежала в EPGP_DB и раздувала файл).
--   * Синхронизация: дедупликация по id (а не по строке целиком), записи
--     вставляются в хронологическом порядке, входящие данные проверяются и
--     пересобираются из белого списка полей.
--
-- Публичный API (его использует ui.lua):
--
-- GetNumRecords(): сколько записей в текущем (отфильтрованном) списке.
--
-- GetLogRecord(i): строка для показа в окне; i от 0, 0 — самая новая.
--
-- SetFilter(text): фильтр по нику/причине/боссу. Слова через пробел, должны
--   найтись все. Регистр не важен (кириллица тоже), спецсимволы не нужны.
--
-- CanUndo()/UndoLastAction(), CanRedo()/RedoLastUndo()
--
-- TrimToOneMonth(), Export(), Import(json), Snapshot()
--
-- Сообщение LogChanged(n): список изменился (n — всего записей).
--
-- Формат записи (поля, которых нет у типа, не хранятся):
--   id      строка "время-автор-номер", уникальна
--   t       время (unix)
--   by      кто сделал (ник офицера)
--   k       тип: "ep" | "gp" | "mass" | "decay" | "reset" | "bank" | "undo" | "redo"
--   name    кому (как передал вызывающий; может быть твинк)      [ep, gp]
--   main    мейн, если name — твинк                              [ep, gp]
--   amount  изменение EP (у mass — сумма каждому, если одинаковая)
--   after   EP после изменения                                   [ep]
--   reason  причина (имя предмета / босса / текст)
--   item    itemID предмета, если его передал EPBA               [ep]
--   boss    имя босса, если его передал EPBA                     [ep]
--   list    получатели: {n=ник, m=мейн или nil, a=изменение, e=EP после}  [mass, decay, reset]
--   ref     id записи, к которой относится                       [undo, redo]

local mod = EPGP:NewModule("log", "AceComm-3.0", "AceTimer-3.0")

local L = LibStub:GetLibrary("AceLocale-3.0"):GetLocale("EPGP")
local GS = LibStub("LibGuildStorage-1.0")
local JSON = LibStub("LibJSON-1.0")
local Serializer = LibStub("AceSerializer-3.0")
local T = EPGP_Text

local CallbackHandler = LibStub("CallbackHandler-1.0")
if not mod.callbacks then
  mod.callbacks = CallbackHandler:New(mod)
end
local callbacks = mod.callbacks

-- ============================================================
-- Константы
-- ============================================================
local PREFIX = "EPGPJ"                 -- префикс сообщений журнала (старый "EPGP" не трогаем)
local MAX_ENTRIES = 3000               -- больше — самые старые записи отбрасываются при загрузке
local MAX_LIST = 300                   -- максимум получателей в одной записи
local MAX_MSG = 30000                  -- больше входящее сообщение не разбираем
local SYNC_DELAY = 20                  -- через сколько секунд после входа просим недостающее
local SYNC_OVERLAP = 2 * 24 * 3600     -- перекрытие окна синхронизации: закрывает «дыры»
local SYNC_FIRST = 14 * 24 * 3600      -- если журнал пуст — просим данные за 2 недели
local SYNC_MAX = 500                   -- максимум записей в одном ответе
local TRIM_AGE = 30 * 24 * 3600

local KINDS = {ep = true, gp = true, mass = true, decay = true, reset = true,
               bank = true, undo = true, redo = true}

local KIND_LABEL = {
  ep = "ЕП", gp = "GP", mass = "рейд массовое начисление",
  decay = "затухание", reset = "сброс", bank = "банк распыление",
  undo = "отмена", redo = "повтор",
}

mod.dbDefaults = {
  profile = {
    enabled = true,
    entries = {},   -- записи журнала, по возрастанию (t, id)
    seq = 0,        -- счётчик для id записей этого клиента
  }
}

-- ============================================================
-- Состояние в памяти (в SavedVariables не пишется)
-- ============================================================
local entries = {}          -- ссылка на mod.db.profile.entries
local byId = {}             -- id -> запись
local undoOf = {}           -- id исходной записи -> список id записей-отмен
local redoOf = {}           -- id записи-отмены -> true, если её «повторили»
local view = {}             -- записи для показа: новые первыми
local viewDirty = true
local filterTokens, filterKey = nil, ""
local filterTimer, notifyTimer
local baseHayCache = setmetatable({}, {__mode = "k"})
local pendingReply = {}     -- ник запросившего -> таймер ответа
local batches = {}          -- накопление массовых начислений до записи в журнал
local batchTimer

local ME = UnitName("player")

-- ============================================================
-- Служебные функции
-- ============================================================

-- Текст из чужих данных безопасно выводить в окно: «|» превращаем в «||»,
-- иначе в записи можно спрятать цветовые коды и ссылки. Исключение — ровно
-- одна ссылка на предмет (так выглядела причина у старых начислений GP).
local function SafeText(s)
  if type(s) ~= "string" then return "" end
  if string.find(s, "^|c%x%x%x%x%x%x%x%x|Hitem:[%d:%-]+|h%[[^%]|]+%]|h|r$") then
    return s
  end
  return (string.gsub(s, "|", "||"))
end

local function StripColors(s)
  s = string.gsub(s, "|c%x%x%x%x%x%x%x%x", "")
  s = string.gsub(s, "|r", "")
  return s
end

local function Before(a, b)
  if a.t ~= b.t then return a.t < b.t end
  return a.id < b.id
end

local function IndexEntry(e)
  byId[e.id] = e
  if e.k == "undo" then
    local l = undoOf[e.ref]
    if not l then l = {}; undoOf[e.ref] = l end
    l[#l + 1] = e.id
  elseif e.k == "redo" then
    redoOf[e.ref] = true
  end
end

local function RebuildIndex()
  wipe(byId); wipe(undoOf); wipe(redoOf)
  for _, e in ipairs(entries) do IndexEntry(e) end
  viewDirty = true
end

-- Вставка с сохранением порядка. false — запись с таким id уже есть.
local function Insert(e)
  if byId[e.id] then return false end
  local n = #entries
  if n == 0 or not Before(e, entries[n]) then
    entries[n + 1] = e
  else
    local lo, hi = 1, n + 1
    while lo < hi do
      local mid = math.floor((lo + hi) / 2)
      if Before(entries[mid], e) then lo = mid + 1 else hi = mid end
    end
    table.insert(entries, lo, e)
  end
  IndexEntry(e)
  viewDirty = true
  return true
end

local function Notify()
  viewDirty = true
  callbacks:Fire("LogChanged", #entries)
end

-- При пачке записей (синхронизация) перерисовываем окно один раз.
local function NotifyLater()
  viewDirty = true
  if not notifyTimer then
    notifyTimer = mod:ScheduleTimer(function()
      notifyTimer = nil
      Notify()
    end, 0.3)
  end
end

local function IsUndone(id)
  local l = undoOf[id]
  if l then
    for _, uid in ipairs(l) do
      if not redoOf[uid] then return true end
    end
  end
  return false
end

-- Исходная запись, к которой относится отмена/повтор (для самой записи — она сама).
local function Source(e)
  if e.k == "undo" then
    return byId[e.ref] or e
  elseif e.k == "redo" then
    local u = byId[e.ref]
    return (u and byId[u.ref]) or e
  end
  return e
end

-- ============================================================
-- Проверка входящих записей (из гильдейского канала и из ответов на запрос)
-- ============================================================
-- Обрезка строки до max байт, не разрезая UTF-8 символ посередине.
local function CutUtf8(s, max)
  if #s <= max then return s end
  local cut = max
  while cut > 0 do
    local b = string.byte(s, cut + 1)
    if b and b >= 128 and b < 192 then cut = cut - 1 else break end
  end
  return string.sub(s, 1, cut)
end

local function CleanStr(v, max)
  if type(v) ~= "string" then return nil end
  v = string.gsub(v, "%c", " ")
  return CutUtf8(v, max)
end

local function CleanNum(v)
  if type(v) == "number" and v == v and v > -1e10 and v < 1e10 then
    return math.floor(v)
  end
end

-- Пересобирает запись из белого списка полей. nil — запись некорректна.
local function Sanitize(e)
  if type(e) ~= "table" then return nil end
  local id, t, k = CleanStr(e.id, 80), CleanNum(e.t), e.k
  if not id or #id < 3 or not t or t <= 0 or not KINDS[k] then return nil end
  local c = {
    id = id, t = t, k = k, by = CleanStr(e.by, 40) or "?",
    name = CleanStr(e.name, 40), main = CleanStr(e.main, 40),
    amount = CleanNum(e.amount), after = CleanNum(e.after),
    reason = CleanStr(e.reason, 120), item = CleanNum(e.item),
    boss = CleanStr(e.boss, 60), ref = CleanStr(e.ref, 80),
  }
  if (k == "ep" or k == "gp") and (not c.name or not c.amount) then return nil end
  if (k == "undo" or k == "redo") and not c.ref then return nil end
  if k == "mass" or k == "decay" or k == "reset" then
    if type(e.list) ~= "table" then return nil end
    local list = {}
    for i, it in ipairs(e.list) do
      if i > MAX_LIST then break end
      if type(it) == "table" then
        local n = CleanStr(it.n, 40)
        if n then
          list[#list + 1] = {n = n, m = CleanStr(it.m, 40), a = CleanNum(it.a) or 0, e = CleanNum(it.e)}
        end
      end
    end
    if #list == 0 then return nil end
    c.list = list
  end
  return c
end

-- ============================================================
-- Создание записей
-- ============================================================
local function NewId(t, by)
  local p = mod.db.profile
  p.seq = (p.seq or 0) + 1
  return string.format("%d-%s-%d", t, by, p.seq)
end

local function Broadcast(e)
  mod:SendCommMessage(PREFIX, "E" .. Serializer:Serialize(e), "GUILD", nil, "BULK")
end

-- Добавляет запись в журнал и рассылает её гильдии.
local function Commit(e)
  e.t = e.t or time()
  e.by = e.by or ME
  e.id = e.id or NewId(e.t, e.by)
  if Insert(e) then
    Broadcast(e)
    Notify()
  end
  return e
end

-- Одиночное начисление/списание. kind: "ep" или "gp".
-- ВАЖНО: событие приходит сразу после записи офицерской заметки, а EP в
-- кэше аддона обновляется только после её сохранения на сервере. Поэтому
-- EPGP:GetEPGP здесь ещё возвращает значение ДО изменения, и «после» = до + amount.
local function AddSingle(kind, name, reason, amount, meta)
  local main = EPGP:GetMain(name)
  if main == name then main = nil end
  local e = {k = kind, name = name, main = main, amount = amount, reason = reason}
  if kind == "ep" then
    local ep = EPGP:GetEPGP(name)
    if ep then e.after = ep + amount end
  end
  if type(meta) == "table" then
    e.item = tonumber(meta.item)
    e.boss = type(meta.boss) == "string" and meta.boss or nil
  end
  Commit(e)
end

local function KindOfMass(reason)
  if reason == "Reset" then return "reset" end
  if type(reason) == "string" and string.find(reason, "^Decay") then return "decay" end
  return "mass"
end

-- Массовые события приходят подряд по одному игроку в одном кадре.
-- Собираем их и через долю секунды записываем одной записью.
function mod:FlushBatches()
  batchTimer = nil
  local pending = batches
  batches = {}
  for _, b in pairs(pending) do
    local uniform = b.list[1].a
    for _, it in ipairs(b.list) do
      if it.a ~= uniform then uniform = nil break end
    end
    Commit({k = b.k, reason = b.reason, amount = uniform, list = b.list})
  end
end

local function AddToBatch(name, reason, amount)
  local b = batches[reason]
  if not b then
    b = {reason = reason, k = KindOfMass(reason), list = {}}
    batches[reason] = b
  end
  local main = EPGP:GetMain(name)
  if main == name then main = nil end
  local ep = EPGP:GetEPGP(name)
  b.list[#b.list + 1] = {n = name, m = main, a = amount, e = ep and (ep + amount) or nil}
  if not batchTimer then
    batchTimer = mod:ScheduleTimer("FlushBatches", 0.2)
  end
end

local function OnEPAward(kind, event, name, reason, amount, mass, undo, meta)
  if undo then return end   -- отмены пишет сам журнал (см. UndoLastAction)
  if mass then
    AddToBatch(name, reason, amount)
  else
    AddSingle("ep", name, reason, amount, meta)
  end
end

local function OnGPAward(kind, event, name, reason, amount, mass, undo)
  if undo then return end
  AddSingle("gp", name, reason, amount)
end

local function OnBankedItem(kind, event, name, reason, amount, mass, undo)
  if undo then return end
  Commit({k = "bank", reason = reason})
end

-- ============================================================
-- Показ записей
-- ============================================================
local function Fmt(n)
  n = n or 0
  if n >= 0 then return "|cff40ff40+" .. n .. "|r" end
  return "|cffff6060" .. n .. "|r"
end

local function Short(s, max)
  if #s <= max then return s end
  return CutUtf8(s, max - 3) .. "…"
end

-- Название предмета/причины для показа: ссылка на предмет, если известен itemID.
local function ReasonText(e)
  if e.item then
    local _, link = GetItemInfo(e.item)
    if link then return link end
  end
  return SafeText(Short(e.reason or "", 60))
end

-- Участники записи: массив {имя, мейн}. Для отмены/повтора — участники исходной записи.
local function Participants(e)
  local s = Source(e)
  local result = {}
  if s.list then
    for _, it in ipairs(s.list) do
      result[#result + 1] = {it.n, it.m}
    end
  elseif s.name then
    result[1] = {s.name, s.main}
  end
  return result
end

-- Строка «семьи» ника (мейн + твинки по текущим связкам), в нижнем регистре.
local function FamilyHay(name, memo)
  local h = memo[name]
  if not h then
    h = T.Lower(table.concat(EPGP:GetFamilyNames(name), "\1"))
    memo[name] = h
  end
  return h
end

-- Для строки списка: участник, который подошёл под фильтр (чтобы показать «его» цифры).
local function MatchedParticipant(e, memo)
  if not filterTokens then return nil end
  local s = Source(e)
  if not s.list then return nil end
  for _, it in ipairs(s.list) do
    if T.HasAll(FamilyHay(it.n, memo), filterTokens) then
      return it
    end
  end
end

local function Body(e, memo)
  local k = e.k
  if k == "ep" or k == "gp" then
    local who = SafeText(e.name)
    if e.main then who = who .. " |cff999999(" .. SafeText(e.main) .. ")|r" end
    local s = string.format("%s  %s %s — %s", who, Fmt(e.amount), k == "gp" and "GP" or "EP", ReasonText(e))
    if e.after then s = s .. " → |cffffffff" .. e.after .. "|r" end
    return s
  elseif k == "mass" then
    local amount = e.amount and (Fmt(e.amount) .. " EP") or "EP (разные суммы)"
    local s = string.format("Рейд  %s — %s  (%d игр.)", amount, ReasonText(e), #e.list)
    local it = MatchedParticipant(e, memo)
    if it then s = s .. "  ▸ " .. SafeText(it.n) .. (it.e and (" → " .. it.e) or "") end
    return s
  elseif k == "decay" then
    local s = string.format("Затухание — %s  (%d игр.)", ReasonText(e), #e.list)
    local it = MatchedParticipant(e, memo)
    if it then s = s .. "  ▸ " .. SafeText(it.n) .. " " .. Fmt(it.a) .. (it.e and (" → " .. it.e) or "") end
    return s
  elseif k == "reset" then
    local s = string.format("Сброс EP  (%d игр.)", #e.list)
    local it = MatchedParticipant(e, memo)
    if it then s = s .. "  ▸ " .. SafeText(it.n) .. " " .. Fmt(it.a) end
    return s
  elseif k == "bank" then
    return "Банк/распыление — " .. ReasonText(e)
  elseif k == "undo" or k == "redo" then
    local label = (k == "undo") and "Отмена: " or "Повтор: "
    local orig = Source(e)
    if orig == e then return "|cffffd100" .. label .. "|r запись удалена" end
    return "|cffffd100" .. label .. "|r" .. StripColors(Body(orig, memo))
  end
  return "?"
end

local function Render(e, memo)
  local body = Body(e, memo)
  if IsUndone(e.id) then
    body = "|cff808080" .. StripColors(body) .. " (отменено)|r"
  end
  return string.format("%s  %s  |cff808080[%s]|r",
                       date("%Y-%m-%d %H:%M", e.t), body, SafeText(e.by or "?"))
end

-- ============================================================
-- Фильтр (поиск по журналу)
-- ============================================================

-- Нормализованный текст полей записи; кэшируется (кроме отмен/повторов:
-- они зависят от исходной записи, которая может прийти позже).
local function BaseHay(e)
  local cached = baseHayCache[e]
  if cached then return cached end
  local s = Source(e)
  local parts = {}
  local function add(v)
    if type(v) == "string" then parts[#parts + 1] = v end
  end
  add(e.by); add(e.reason); add(KIND_LABEL[e.k])
  add(s.by); add(s.reason); add(s.boss); add(s.name); add(s.main); add(KIND_LABEL[s.k])
  if s.list then
    for _, it in ipairs(s.list) do
      add(it.n); add(it.m)
    end
  end
  local hay = T.Lower(table.concat(parts, "\1"))
  if e.k ~= "undo" and e.k ~= "redo" then
    baseHayCache[e] = hay
  end
  return hay
end

local function EntryMatches(e, tokens, memo)
  local fam = {}
  for _, p in ipairs(Participants(e)) do
    fam[#fam + 1] = FamilyHay(p[1], memo)
    if p[2] then fam[#fam + 1] = FamilyHay(p[2], memo) end
  end
  return T.HasAll(BaseHay(e) .. "\1" .. table.concat(fam, "\1"), tokens)
end

local function EnsureView()
  if not viewDirty then return end
  wipe(view)
  local memo = {}
  for i = #entries, 1, -1 do
    local e = entries[i]
    if not filterTokens or EntryMatches(e, filterTokens, memo) then
      view[#view + 1] = e
    end
  end
  viewDirty = false
end

function mod:ApplyFilter()
  filterTimer = nil
  Notify()
end

function mod:SetFilter(text)
  local tokens = T.Tokens(text or "")
  local key = T.Key(tokens)
  if key == filterKey then return end
  filterKey = key
  filterTokens = (#tokens > 0) and tokens or nil
  -- Окно может вызывать это на каждый символ: перерисовываем с небольшой задержкой.
  if filterTimer then self:CancelTimer(filterTimer) end
  filterTimer = self:ScheduleTimer("ApplyFilter", 0.15)
end

function mod:GetFilter()
  return filterKey
end

function mod:GetNumRecords()
  EnsureView()
  return #view
end

function mod:GetLogRecord(i)
  EnsureView()
  local e = view[i + 1]
  if not e then return "" end
  return Render(e, {})
end

-- ============================================================
-- Отмена / повтор
-- ============================================================

-- Самая новая запись, которую можно отменить (ещё не отменённая).
local function FindUndoable()
  for i = #entries, 1, -1 do
    local e = entries[i]
    local k = e.k
    if k ~= "undo" and k ~= "redo" and k ~= "reset" and not IsUndone(e.id) then
      return e
    end
  end
end

-- Отмену можно «повторить», пока после неё не было новых действий.
local function FindRedoable()
  for i = #entries, 1, -1 do
    local e = entries[i]
    if e.k == "undo" then
      if not redoOf[e.id] and byId[e.ref] then return e, byId[e.ref] end
    elseif e.k ~= "redo" then
      return nil
    end
  end
end

-- Применяет изменение записи (sign = -1 — отменить, +1 — повторить).
-- Возвращает сколько изменений прошло и сколько не удалось.
local function ApplyEntry(e, sign)
  local done, failed = 0, 0
  local prefix = (sign < 0) and L["Undo"] or L["Redo"]
  local function one(name, amount, reason, mass)
    if amount == 0 then return end
    local ok
    if e.k == "gp" then
      ok = EPGP:IncGPBy(name, prefix .. " " .. reason, amount, mass, true)
    else
      ok = EPGP:IncEPBy(name, prefix .. " " .. reason, amount, mass, true)
    end
    if ok then done = done + 1 else failed = failed + 1 end
  end
  if e.k == "ep" or e.k == "gp" then
    one(e.name, sign * e.amount, e.reason or "", false)
  elseif e.list then
    for _, it in ipairs(e.list) do
      one(it.n, sign * it.a, e.reason or "", true)
    end
  elseif e.k == "bank" then
    done = 1   -- банк на EP не влияет: меняется только пометка в журнале
  end
  return done, failed
end

function mod:CanUndo()
  if not CanEditOfficerNote() or not GS:IsCurrentState() then
    return false
  end
  return FindUndoable() ~= nil
end

function mod:UndoLastAction()
  local e = FindUndoable()
  if not e then return false end
  local done, failed = ApplyEntry(e, -1)
  if done == 0 then
    EPGP:Print("Отмена не выполнена: изменения EP не прошли (прошлая запись заметки ещё не сохранена?). Повторите через несколько секунд.")
    return false
  end
  if failed > 0 then
    EPGP:Print(string.format("Отмена выполнена частично: не прошло %d из %d.", failed, done + failed))
  end
  Commit({k = "undo", ref = e.id, reason = e.reason})
  return true
end

function mod:CanRedo()
  if not CanEditOfficerNote() or not GS:IsCurrentState() then
    return false
  end
  return FindRedoable() ~= nil
end

function mod:RedoLastUndo()
  local u, orig = FindRedoable()
  if not u then return false end
  local done, failed = ApplyEntry(orig, 1)
  if done == 0 then
    EPGP:Print("Повтор не выполнен: изменения EP не прошли. Повторите через несколько секунд.")
    return false
  end
  if failed > 0 then
    EPGP:Print(string.format("Повтор выполнен частично: не прошло %d из %d.", failed, done + failed))
  end
  Commit({k = "redo", ref = u.id, reason = orig.reason})
  return true
end

-- ============================================================
-- Обслуживание
-- ============================================================

-- This is kept for historical reasons: see
-- http://code.google.com/p/epgp/issues/detail?id=350.
function mod:Snapshot()
  local t = self.db.profile.snapshot
  if not t then
    t = {}
    self.db.profile.snapshot = t
  end
  t.time = time()
  GS:Snapshot(t)
end

function mod:TrimToOneMonth()
  local cutoff = time() - TRIM_AGE
  local kept = {}
  for _, e in ipairs(entries) do
    if e.t >= cutoff then kept[#kept + 1] = e end
  end
  wipe(entries)
  for i, e in ipairs(kept) do entries[i] = e end
  RebuildIndex()
  Notify()
end

function mod:Export()
  local d = {}
  d.region = GetCVar("portal")
  d.guild = select(1, GetGuildInfo("player"))
  d.realm = GetRealmName()
  d.base_gp = EPGP:GetBaseGP()
  d.min_ep = EPGP:GetMinEP()
  d.decay_p = EPGP:GetDecayPercent()
  d.extras_p = EPGP:GetExtrasPercent()
  d.timestamp = time()

  d.roster = EPGP:ExportRoster()

  -- Выдачи предметов (если EPBA передал itemID): {время, ник, itemID, потрачено EP, EP после}
  d.loot = {}
  for _, e in ipairs(entries) do
    if e.k == "ep" and e.item and e.amount and e.amount < 0 and not IsUndone(e.id) then
      table.insert(d.loot, {e.t, e.name, e.item, -e.amount, e.after or 0})
    end
  end

  return JSON.Serialize(d):gsub("\124", "\124\124")
end

function mod:Import(jsonStr)
  local success, d = pcall(JSON.Deserialize, jsonStr)
  if not success then
    EPGP:Print(L["The imported data is invalid"])
    return
  end

  if d.region and d.region ~= GetCVar("portal") then
    EPGP:Print(L["The imported data is invalid"])
    return
  end

  if d.guild ~= select(1, GetGuildInfo("player")) or
     d.realm ~= GetRealmName() then
    EPGP:Print(L["The imported data is invalid"])
    return
  end

  local types = {
    timestamp = "number",
    roster = "table",
    decay_p = "number",
    extras_p = "number",
    min_ep = "number",
    base_gp = "number",
  }
  for k,t in pairs(types) do
    if type(d[k]) ~= t then
      EPGP:Print(L["The imported data is invalid"])
      return
    end
  end

  for _, entry in pairs(d.roster) do
    if type(entry) ~= "table" then
      EPGP:Print(L["The imported data is invalid"])
      return
    else
      local types = {
        [1] = "string",
        [2] = "number",
        [3] = "number",
      }
      for k,t in pairs(types) do
        if type(entry[k]) ~= t then
          EPGP:Print(L["The imported data is invalid"])
          return
        end
      end
    end
  end

  EPGP:Print(L["Importing data snapshot taken at: %s"]:format(
               date("%Y-%m-%d %H:%M", d.timestamp)))
  EPGP:SetGlobalConfiguration(d.decay_p, d.extras_p, d.base_gp, d.min_ep)
  EPGP:ImportRoster(d.roster, d.base_gp)

  -- Записи новее снимка уже не соответствуют восстановленному состоянию.
  local kept = {}
  for _, e in ipairs(entries) do
    if e.t <= d.timestamp then kept[#kept + 1] = e end
  end
  wipe(entries)
  for i, e in ipairs(kept) do entries[i] = e end
  RebuildIndex()
  Notify()
end

-- ============================================================
-- Синхронизация между клиентами
-- ============================================================
--
-- Сообщения (префикс EPGPJ, первый символ — тип):
--   E<запись>   новая запись, рассылается в GUILD сразу при создании
--   Q<время>    «пришлите всё новее <время>» (GUILD, при входе в игру)
--   A<ник>      «я уже отвечаю <ник>» (GUILD): остальные отменяют свой ответ
--   R<запись>   запись из ответа (WHISPER запросившему)
--   D<число>    ответ закончен (WHISPER)
--
-- Окно запроса начинается раньше последней записи на SYNC_OVERLAP: запись,
-- пропущенную, пока клиент был офлайн, а затем «перекрытую» более поздней
-- записью от другого офицера, всё равно получится догрузить. Дубли
-- отбрасываются по id.

local function InGuildMember(sender)
  return sender and GS:GetRank(sender) ~= nil
end

function mod:SendEntriesTo(sender, since)
  local list = {}
  for i = #entries, 1, -1 do
    local e = entries[i]
    if e.t <= since or #list >= SYNC_MAX then break end
    table.insert(list, 1, e)
  end
  if #list > 0 then
    -- Сообщаем остальным, что запрос обслуживается (чтобы не отвечали все сразу).
    self:SendCommMessage(PREFIX, "A" .. sender, "GUILD", nil, "ALERT")
  end
  for _, e in ipairs(list) do
    self:SendCommMessage(PREFIX, "R" .. Serializer:Serialize(e), "WHISPER", sender, "BULK")
  end
  self:SendCommMessage(PREFIX, "D" .. #list, "WHISPER", sender, "BULK")
end

function mod:RequestSync()
  if not IsInGuild() then return end
  local now = time()
  local since = now - SYNC_FIRST
  if #entries > 0 then
    since = math.min(entries[#entries].t, now - SYNC_OVERLAP)
  end
  self:SendCommMessage(PREFIX, "Q" .. tostring(since), "GUILD", nil, "BULK")
end

local function AcceptEntry(raw)
  local ok, obj = Serializer:Deserialize(raw)
  if not ok then return nil end
  return Sanitize(obj)
end

function mod:OnComm(prefix, msg, distribution, sender)
  if sender == ME or type(msg) ~= "string" or #msg < 1 or #msg > MAX_MSG then return end
  local kind, body = string.sub(msg, 1, 1), string.sub(msg, 2)

  if kind == "E" then
    if distribution ~= "GUILD" or not InGuildMember(sender) then return end
    local e = AcceptEntry(body)
    -- Живые записи принимаем только от их автора.
    if e and e.by == sender and Insert(e) then
      NotifyLater()
    end

  elseif kind == "Q" then
    if distribution ~= "GUILD" or not InGuildMember(sender) then return end
    if pendingReply[sender] then return end
    local since = tonumber(body) or 0
    -- Офицеры отвечают быстрее остальных; случайная добавка разводит ответы по времени.
    local delay = (CanEditOfficerNote() and 0.5 or 6) + math.random() * 4
    pendingReply[sender] = self:ScheduleTimer(function()
      pendingReply[sender] = nil
      mod:SendEntriesTo(sender, since)
    end, delay)

  elseif kind == "A" then
    if distribution ~= "GUILD" then return end
    local t = pendingReply[body]
    if t then
      self:CancelTimer(t)
      pendingReply[body] = nil
    end

  elseif kind == "R" then
    if distribution ~= "WHISPER" or not InGuildMember(sender) then return end
    local e = AcceptEntry(body)
    if e and Insert(e) then
      NotifyLater()
    end
  end
  -- "D" (конец ответа) отдельной обработки не требует.
end

-- ============================================================
-- Запуск
-- ============================================================
function mod:OnEnable()
  EPGP.RegisterCallback(mod, "EPAward", OnEPAward, "EP")
  EPGP.RegisterCallback(mod, "GPAward", OnGPAward, "GP")
  EPGP.RegisterCallback(mod, "BankedItem", OnBankedItem, "BI")
  mod:RegisterComm(PREFIX, "OnComm")

  local profile = self.db.profile
  -- Копия отфильтрованного журнала из старой версии занимала место в SavedVariables.
  profile.filtred_logs = nil
  entries = profile.entries
  ME = UnitName("player")

  -- Защита от повреждённых данных в SavedVariables.
  for i = #entries, 1, -1 do
    local e = entries[i]
    if type(e) ~= "table" or type(e.id) ~= "string" or type(e.t) ~= "number" or not KINDS[e.k] then
      table.remove(entries, i)
    end
  end
  table.sort(entries, Before)
  if #entries > MAX_ENTRIES then
    local excess = #entries - MAX_ENTRIES
    for _ = 1, excess do table.remove(entries, 1) end
  end
  RebuildIndex()

  -- Недостающее просим не сразу: к этому моменту должен загрузиться список гильдии.
  self:ScheduleTimer("RequestSync", SYNC_DELAY)

  -- This is kept for historical reasons. See:
  -- http://code.google.com/p/epgp/issues/detail?id=350.
  EPGP.db.RegisterCallback(self, "OnDatabaseShutdown", "Snapshot")
end
