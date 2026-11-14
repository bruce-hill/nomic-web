-- Reads a secrets file (like secrets.env), which has NAME=value lines, and returns them
-- as a table. Blank lines, comments, "export", quotes around values, and comments after
-- them are allowed, like in a shell script that sets them.
return function(path)
    local secrets = {}
    for line in io.lines(path) do
        local name, value = string.match(line, "^%s*export%s+([%w_]+)%s*=(.*)$")
        if not name then name, value = string.match(line, "^%s*([%w_]+)%s*=(.*)$") end
        if name then
            value = string.match(value, "^%s*(.-)%s*$")
            value = string.match(value, "^(.-)%s+#") or value
            value = string.match(value, '^"(.*)"$') or string.match(value, "^'(.*)'$") or value
            secrets[name] = value
        end
    end
    return secrets
end
