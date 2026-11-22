-- Makes Nomsu's modules loadable from Nomsu's install directory (see README.md). Require
-- this module before any of Nomsu's modules.
package.path = "/usr/local/share/nomsu/8.0.0/?.lua;" .. package.path
local NOMSU_DIRECTORY = require("nomsu_environment").NOMSU_DIRECTORY
-- Nomsu shows each error with the code where it happened. Nomsu finds the code of its
-- own library, like "lib/core/control_flow.nom", from NOMSU_PREFIX. Only Nomsu's
-- command line sets NOMSU_PREFIX. Without NOMSU_PREFIX, errors in Nomsu's library become
-- "Can't find file".
NOMSU_PREFIX = NOMSU_PREFIX or string.match(NOMSU_DIRECTORY, "^(.*)/share/nomsu/[^/]*$")
return NOMSU_DIRECTORY
