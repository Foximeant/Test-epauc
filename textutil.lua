-- textutil.lua — вспомогательные функции для поиска по никам.
--
-- Зачем отдельный файл: клиент 3.3.5a работает со строками в UTF-8, а
-- string.lower() понижает регистр только у ASCII. Для кириллических ников
-- («Дима» и «дима») обычный lower() не работает, поэтому поиск, написанный
-- через string.lower + string.find, не находил русские ники без точного
-- совпадения регистра. Кроме того, string.find трактует запрос как
-- Lua-pattern, и ввод символов «-», «(», «%» ломал поиск или выдавал ошибку.
--
-- Файл ничего не знает про EPGP/WoW, его можно тестировать отдельно.
--
-- API (глобальная таблица EPGP_Text):
--
-- Lower(s): приводит строку к нижнему регистру. Понимает латиницу и
--   кириллицу (включая і, ї, є, ґ, ў). Буква «ё» заменяется на «е»,
--   чтобы «Ёжик» находился по запросу «ежик».
--
-- Tokens(query): разбивает запрос на слова (по пробелам, запятым и «;»),
--   приводит их к нижнему регистру. Возвращает массив строк; пустой запрос
--   даёт пустой массив.
--
-- HasAll(haystack, tokens): true, если КАЖДОЕ слово из tokens входит в
--   haystack как подстрока. haystack должен быть уже приведён через Lower().
--   Поиск обычный (plain), без паттернов.
--
-- Key(tokens): строка-ключ для сравнения двух запросов («a b»).

EPGP_Text = EPGP_Text or {}
local T = EPGP_Text

local byte, char, gsub = string.byte, string.char, string.gsub

-- Кириллица в UTF-8: ведущий байт 0xD0/0xD1/0xD2, дальше один байт-продолжение.
--   А–П  = D0 90–9F  -> а–п = D0 B0–BF   (+0x20 ко второму байту)
--   Р–Я  = D0 A0–AF  -> р–я = D1 80–8F   (ведущий D1, второй байт -0x20)
--   Ё    = D0 81     -> е   = D0 B5      (заодно ё -> е)
--   ё    = D1 91     -> е   = D0 B5
--   І D0 86 -> і D1 96,  Ї D0 87 -> ї D1 97,  Є D0 84 -> є D1 94,
--   Ў D0 8E -> ў D1 9E,  Ґ D2 90 -> ґ D2 91
local function LowerCyrillic(pair)
  local b1, b2 = byte(pair, 1, 2)
  if b1 == 0xD0 then
    if b2 >= 0x90 and b2 <= 0x9F then
      return char(0xD0, b2 + 0x20)
    elseif b2 >= 0xA0 and b2 <= 0xAF then
      return char(0xD1, b2 - 0x20)
    elseif b2 == 0x81 then
      return char(0xD0, 0xB5)
    elseif b2 == 0x86 or b2 == 0x87 or b2 == 0x84 or b2 == 0x8E then
      return char(0xD1, b2 + 0x10)
    end
  elseif b1 == 0xD1 then
    if b2 == 0x91 then
      return char(0xD0, 0xB5)
    end
  elseif b1 == 0xD2 then
    if b2 == 0x90 then
      return char(0xD2, 0x91)
    end
  end
  return nil  -- оставить как есть
end

local function LowerAscii(c)
  return char(byte(c) + 32)
end

-- Результат Lower() для коротких строк (ники, причины) кэшируется:
-- поиск по журналу вызывает его тысячи раз на одних и тех же строках.
local lowerCache = setmetatable({}, {__mode = "k"})
local lowerCacheN = 0

function T.Lower(s)
  if type(s) ~= "string" or s == "" then return "" end
  local cached = lowerCache[s]
  if cached then return cached end
  local r = gsub(s, "[\208-\210][\128-\191]", LowerCyrillic)
  r = gsub(r, "[A-Z]", LowerAscii)
  if lowerCacheN > 4000 then
    lowerCache = setmetatable({}, {__mode = "k"})
    lowerCacheN = 0
  end
  lowerCache[s] = r
  lowerCacheN = lowerCacheN + 1
  return r
end

function T.Tokens(query)
  local tokens = {}
  if type(query) ~= "string" then return tokens end
  for tok in string.gmatch(T.Lower(query), "[^%s,;]+") do
    tokens[#tokens + 1] = tok
  end
  return tokens
end

function T.HasAll(haystack, tokens)
  for i = 1, #tokens do
    if not string.find(haystack, tokens[i], 1, true) then
      return false
    end
  end
  return true
end

function T.Key(tokens)
  return table.concat(tokens, " ")
end
