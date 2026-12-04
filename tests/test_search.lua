dofile("tests/wowstub.lua")
dofile("textutil.lua")
dofile("epgp.lua")
local fails = 0
local function eq(a, b, msg)
  if a ~= b then fails = fails + 1; print("FAIL: "..msg..": got ["..tostring(a).."] expected ["..tostring(b).."]") end
end
TEST_INIT_EPGP()
EPGP:OnEnable()   -- подписка на события хранилища заметок

-- Мейны: заметка "ep,gp". Твинки: заметка = имя мейна.
TEST_NOTE("Дима", "1500,0")
TEST_NOTE("Вася", "300,0")
TEST_NOTE("Ёжик", "50,0")
TEST_NOTE("Дималт", "Дима")      -- твинк Димы
TEST_NOTE("Димаст", "Дима")      -- ещё твинк Димы
TEST_NOTE("Фокс", "70,0")

local fam = EPGP:GetFamilyNames("Дималт")
eq(fam[1], "Дима", "family starts with main (from alt)")
eq(#fam, 3, "family size from alt")
fam = EPGP:GetFamilyNames("Дима")
eq(#fam, 3, "family size from main")
eq(#EPGP:GetFamilyNames("Вася"), 1, "no alts")
eq(EPGP:GetFamilyNames("Неизвестный")[1], "Неизвестный", "unknown name")

local T = EPGP_Text
eq(EPGP:NameMatches("Дима", T.Tokens("ДИМА")), true, "case-insensitive cyrillic")
eq(EPGP:NameMatches("Дима", T.Tokens("димаст")), true, "main found via alt name")
eq(EPGP:NameMatches("Дималт", T.Tokens("димаст")), true, "alt found via sibling alt")
eq(EPGP:NameMatches("Вася", T.Tokens("димаст")), false, "unrelated not matched")
eq(EPGP:NameMatches("Ёжик", T.Tokens("ежик")), true, "yo folding")
eq(EPGP:NameMatches("Вася", T.Tokens("(")), false, "pattern char does not crash")
eq(EPGP:NameMatches("Вася", T.Tokens("%")), false, "percent does not crash")

-- Окно ростера
eq(EPGP:GetNumVisibleMembers(), 4, "no search: only mains (Дима, Вася, Ёжик, Фокс)")
EPGP:SetSearch("димаст")
eq(EPGP:GetNumVisibleMembers(), 1, "search by alt shows main")
eq(EPGP:GetVisibleMember(1), "Дима", "row is the main")
eq(EPGP:GetSearchHint("Дима"), "Димаст", "hint names the matched alt")
EPGP:SetSearch("ДИМ")
eq(EPGP:GetNumVisibleMembers(), 1, "prefix search")
eq(EPGP:GetSearchHint("Дима"), nil, "no hint when main name matches")
-- массовые операции НЕ зависят от поиска
eq(EPGP:GetNumMembers(), 4, "standings unfiltered during search")
EPGP:SetSearch("")
eq(EPGP:GetNumVisibleMembers(), 4, "search cleared")
eq(EPGP:GetSearch(), "", "search key cleared")
EPGP:SetSearch("несуществует")
eq(EPGP:GetNumVisibleMembers(), 0, "no results")
eq(EPGP:GetNumMembers(), 4, "standings still unfiltered with no results")
EPGP:SetSearch("")

-- Списание: твинк -> EP мейна; повторное изменение до подтверждения не проходит
local who = EPGP:IncEPBy("Дималт", "Меч", -100)
eq(who, "Дима", "IncEPBy returns main for alt")
local who2 = EPGP:IncEPBy("Дима", "Щит", -50)
eq(who2, nil, "second change before flush is rejected")
TEST_FLUSH_NOTES()
eq(select(1, EPGP:GetEPGP("Дима")), 1400, "EP applied once to main")
local who3 = EPGP:IncEPBy("Дима", "Щит", -50)
eq(who3, "Дима", "change accepted after flush")

print(fails == 0 and "search OK" or ("search FAILS: "..fails))
os.exit(fails == 0 and 0 or 1)
