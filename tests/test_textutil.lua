dofile("textutil.lua")
local T = EPGP_Text
local fails = 0
local function eq(a, b, msg)
  if a ~= b then fails = fails + 1; print("FAIL: "..msg..": got ["..tostring(a).."] expected ["..tostring(b).."]") end
end

eq(T.Lower("Дима"), "дима", "cyrillic A-P")
eq(T.Lower("ЯРОСЛАВ"), "ярослав", "cyrillic R-Ya")
eq(T.Lower("Ёжик"), "ежик", "yo folds to e")
eq(T.Lower("ёжик"), "ежик", "yo lower folds")
eq(T.Lower("Foximeant"), "foximeant", "ascii")
eq(T.Lower("Дима-Fox"), "дима-fox", "mixed")
eq(T.Lower("Ґанок Їжак Єва"), "ґанок їжак єва", "ukrainian")
eq(T.Lower("абвгд"), "абвгд", "already lower stays")
eq(T.Lower(""), "", "empty")
eq(T.Lower(nil), "", "nil")

local t = T.Tokens("  Дима, ВАСЯ;fox ")
eq(#t, 3, "token count"); eq(t[1], "дима", "tok1"); eq(t[2], "вася", "tok2"); eq(t[3], "fox", "tok3")
eq(#T.Tokens(""), 0, "empty tokens")
eq(#T.Tokens("   "), 0, "blank tokens")

-- plain search: pattern chars must not break
eq(T.HasAll(T.Lower("Вася-Alt (x)"), T.Tokens("-alt")), true, "dash")
eq(T.HasAll(T.Lower("Вася-Alt (x)"), T.Tokens("(x)")), true, "parens")
eq(T.HasAll(T.Lower("100%"), T.Tokens("%")), true, "percent")
eq(T.HasAll(T.Lower("Вася"), T.Tokens("ВАС")), true, "case-insens substring")
eq(T.HasAll(T.Lower("Вася"), T.Tokens("петя")), false, "no match")
eq(T.HasAll(T.Lower("вася петя"), T.Tokens("вася петя")), true, "AND tokens")
eq(T.HasAll(T.Lower("вася"), T.Tokens("вася петя")), false, "AND tokens fail")
eq(T.Key(T.Tokens("А  б")), "а б", "key")
print(fails == 0 and "textutil OK" or ("textutil FAILS: "..fails))
os.exit(fails == 0 and 0 or 1)
