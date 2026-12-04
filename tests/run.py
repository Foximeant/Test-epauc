#!/usr/bin/env python3
"""Запуск Lua-тестов вне игры (нужен пакет lupa: pip install lupa).
Использование: python3 tests/run.py
"""
import os, sys
import lupa.lua51 as lupa

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(root)
failed = 0
for name in sorted(os.listdir("tests")):
    if not (name.startswith("test_") and name.endswith(".lua")):
        continue
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    # os.exit внутри теста не должен убивать python: подменяем
    lua.execute("os.exit = function(code) error('EXIT:'..tostring(code), 0) end")
    try:
        lua.execute(open(os.path.join("tests", name), encoding="utf-8").read())
    except lupa.LuaError as e:
        if not str(e).startswith("EXIT:0"):
            print(f"[{name}] {e}")
            failed += 1
sys.exit(1 if failed else 0)
