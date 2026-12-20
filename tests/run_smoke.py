#!/usr/bin/env python3
"""Byte-compile every plugin file under LuaJIT 2.1 and run tests/smoke.lua.

Uses a system `luajit` when present; otherwise lupa's bundled LuaJIT
(`pip install lupa`, or put an unpacked lupa wheel on PYTHONPATH).
"""
import glob
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)
FILES = sorted(glob.glob("orbitreader.koplugin/*.lua")) + ["tests/smoke.lua"]

luajit = shutil.which("luajit")
if luajit:
    for f in FILES:
        subprocess.run([luajit, "-bl", f], check=True, stdout=subprocess.DEVNULL)
        print("compiled", f)
    sys.exit(subprocess.run([luajit, "tests/smoke.lua"]).returncode)

try:
    import lupa.luajit21 as lj
except ImportError:
    sys.exit("Neither `luajit` nor lupa (with LuaJIT 2.1) is available.")

rt = lj.LuaRuntime()
compile_ = rt.eval("function(src, name) local f, e = loadstring(src, '@' .. name); "
                   "if not f then return e end; string.dump(f); return nil end")
bad = 0
for f in FILES:
    err = compile_(open(f, encoding="utf-8").read(), f)
    print("compiled" if err is None else "ERROR", f, "" if err is None else err)
    bad += err is not None
if bad:
    sys.exit(1)
runner = rt.eval("function(src) local f = assert(loadstring(src, '@tests/smoke.lua')); f() end")
runner(open("tests/smoke.lua", encoding="utf-8").read())
