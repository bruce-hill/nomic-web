-- Settings for luacheck, which `make check` runs
std = "lua54"
-- Long lines are fine, like test descriptions and messages that read better unbroken
max_line_length = false
-- Nomsu reads this global to find its own library's code (see lib/nomsu_install.lua)
files["lib/nomsu_install.lua"] = {globals = {"NOMSU_PREFIX"}}
