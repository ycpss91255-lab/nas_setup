local cache = {}
local included = {}

for p in string.gmatch(os.getenv("INCLUDE_PROJECTS") or "", "[^%s,]+") do
    included[p] = true
end

local function read_meta(dir, id)
    local f = io.open(dir .. "/config.v2.json", "r")
    if not f then
        return nil
    end
    local body = f:read("*a")
    f:close()
    local name = string.match(body, '"Name":"/([^"]+)"')
    local project = string.match(body, '"com%.docker%.compose%.project":"([^"]*)"')
    if not name then
        return nil
    end
    return { name = name, project = project or "" }
end

local function meta_for(path)
    local dir, id = string.match(path or "", "^(.*/([0-9a-f]+))/[^/]+$")
    if not id then
        return nil
    end
    local m = cache[id]
    if m == nil then
        m = read_meta(dir, id)
        if not m then
            return nil
        end
        cache[id] = m
    end
    return m
end

local prefixes = {
    "^%d%d%d%d[-/]%d%d[-/]%d%d[ T]%d%d:%d%d:%d%d[%.,]?%d*Z?",
    "^[+-]%d%d:?%d%d%f[%s]",
    "^%u%u%u%u?%f[%s]",
    "^%[%d+%]",
    "^%[%d%d%-%a%a%a%-%d%d%d%d %d%d:%d%d:%d%d%]",
    "^%d+:%d%d%d%d%d%d%d%d:%d%d%d%d%d%d%.%d+",
    "^time=%S+",
    "^ts=%S+",
}

local markers = {
    { "^%[EMERG%]", 0 }, { "^%[emerg%]", 0 },
    { "^%[ALERT%]", 1 }, { "^%[alert%]", 1 },
    { "^%[CRIT%]", 2 }, { "^%[crit%]", 2 }, { "^%[CRITICAL%]", 2 },
    { "^PANIC:", 2 }, { "^FATAL:", 2 }, { "^%[FATAL%]", 2 }, { "^%[fatal%]", 2 },
    { "^%[ERROR%]", 3 }, { "^%[error%]", 3 }, { "^ERROR:", 3 }, { "^error:", 3 },
    { "^Traceback %(most recent call last%):", 3 }, { "^[%w_-]+ failed:", 3 },
    { "^%[WARNING%]", 4 }, { "^%[WARN%]", 4 }, { "^%[warn%]", 4 }, { "^WARNING:", 4 }, { "^warning:", 4 },
    { "^%[NOTICE%]", 5 }, { "^%[notice%]", 5 }, { "^NOTICE:", 5 },
    { "^%[INFO%]", 6 }, { "^%[info%]", 6 }, { "^LOG:", 6 }, { "^INFO:", 6 },
    { "^%[DEBUG%]", 7 }, { "^%[debug%]", 7 }, { "^DEBUG:", 7 },
}

local keyword_levels = {
    emerg = 0, emergency = 0, alert = 1, crit = 2, critical = 2, fatal = 2, panic = 2,
    err = 3, error = 3, warn = 4, warning = 4, notice = 5, info = 6, debug = 7, trace = 7,
}

local downgrades = {
    { "^%[ERROR%] plugin/errors:", 4 },
    { "^%[error%] %d+#%d+: %*%d+ open%(%) \".-\" failed %(2:", 4 },
    { "^%[error%] %d+#%d+: %*%d+ access forbidden by rule", 4 },
    { "^%[error%] %d+#%d+: %*%d+ directory index of \".-\" is forbidden", 4 },
}

local function strip_prefix(msg)
    local rest = msg
    for _ = 1, 8 do
        rest = string.gsub(rest, "^%s+", "")
        local cut = false
        for _, p in ipairs(prefixes) do
            local s, e = string.find(rest, p)
            if s then
                rest = string.sub(rest, e + 1)
                cut = true
                break
            end
        end
        if not cut then
            break
        end
    end
    return rest
end

local function structured_level(head)
    local word
    if string.find(head, "^{") then
        word = string.match(head, "\"level\"%s*:%s*\"(%a+)\"")
    elseif string.find(head, "^[%w_.]+=") then
        word = string.match(head, "^level=\"?(%a+)") or string.match(head, "%slevel=\"?(%a+)")
    end
    if word then
        return keyword_levels[string.lower(word)]
    end
    return nil
end

local function severity_of(msg)
    if string.find(msg, "^%S+ %- %S+ %[") then
        return 6
    end
    local head = strip_prefix(msg)
    local level = structured_level(head)
    if level then
        return level
    end
    for _, m in ipairs(markers) do
        if string.find(head, m[1]) then
            level = m[2]
            break
        end
    end
    if level == nil then
        return 6
    end
    if level == 3 then
        for _, d in ipairs(downgrades) do
            if string.find(head, d[1]) then
                return d[2]
            end
        end
    end
    return level
end

function enrich(tag, ts, record)
    local m = meta_for(record["source_file"])
    if not m or not included[m.project] then
        return -1, ts, record
    end
    local msg = record["log"] or ""
    msg = string.gsub(msg, "[\r\n]+$", "")
    msg = string.gsub(msg, "%c", " ")
    if string.find(msg, "^%s*$") then
        return -1, ts, record
    end
    return 1, ts, {
        log = msg,
        container = m.name,
        program = m.name,
        severity = severity_of(msg),
    }
end
