-- Makes Nomsu's modules loadable, from where it's installed (see README.md), so require
-- this before any of them.
package.path = "/usr/local/share/nomsu/8.0.0/?.lua;" .. package.path
local NOMSU_DIRECTORY = require("nomsu_environment").NOMSU_DIRECTORY
-- Nomsu shows errors with the code where they happened, and finds the code of its own
-- library (like "lib/core/control_flow.nom") from NOMSU_PREFIX, which only nomsu's
-- command line sets. Without it, those errors become "Can't find file".
NOMSU_PREFIX = NOMSU_PREFIX or string.match(NOMSU_DIRECTORY, "^(.*)/share/nomsu/[^/]*$")
return NOMSU_DIRECTORY
