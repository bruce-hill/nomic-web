-- Settings for luacheck, which `make check` runs
std = "lua54"
-- The fork of Lua in vendor/lua adds these functions (see vendor/lua/CHANGES-FROM-LUA.md)
read_globals = {"transaction", "changedkeys"}
-- Lines are at most 120 characters long
max_line_length = 120
-- Nomsu reads this global to find its own library's code (see lib/nomsu_install.lua)
files["lib/nomsu_install.lua"] = {globals = {"NOMSU_PREFIX"}}
