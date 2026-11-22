-- Reads a secrets file, like secrets.env, and returns the file's NAME=value lines as a
-- table. The file can have blank lines, comments, "export", quotes around values, and
-- comments after values, like a shell script that sets the variables.
return function(path)
    local secrets = {}
    for line in io.lines(path) do
        local name, value = string.match(line, "^%s*export%s+([%w_]+)%s*=(.*)$")
        if not name then name, value = string.match(line, "^%s*([%w_]+)%s*=(.*)$") end
        if name then
            -- A quoted value can contain " #". Outside quotes, " #" starts a comment.
            value = string.match(value, '^%s*"(.-)"') or string.match(value, "^%s*'(.-)'")
                or string.match(string.gsub(value, "%s+#.*$", ""), "^%s*(.-)%s*$")
            secrets[name] = value
        end
    end
    return secrets
end
