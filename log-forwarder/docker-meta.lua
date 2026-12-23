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

local markers = {
    { "%[EMERG%]", 0 }, { "%[emerg%]", 0 },
    { "%[ALERT%]", 1 }, { "%[alert%]", 1 },
    { "%[CRIT%]", 2 }, { "%[crit%]", 2 }, { "%[CRITICAL%]", 2 },
    { "%f[%w]PANIC:", 2 }, { "%f[%w]FATAL:", 2 }, { "%[FATAL%]", 2 }, { "%[fatal%]", 2 },
    { "%[ERROR%]", 3 }, { "%[error%]", 3 }, { "%f[%w]ERROR:", 3 },
    { "%[WARNING%]", 4 }, { "%[WARN%]", 4 }, { "%[warn%]", 4 }, { "%f[%w]WARNING:", 4 },
    { "%[NOTICE%]", 5 }, { "%[notice%]", 5 }, { "%f[%w]NOTICE:", 5 },
    { "%[INFO%]", 6 }, { "%[info%]", 6 }, { "%f[%w]LOG:", 6 }, { "%f[%w]INFO:", 6 },
    { "%[DEBUG%]", 7 }, { "%[debug%]", 7 }, { "%f[%w]DEBUG:", 7 },
}

local keyword_levels = {
    emerg = 0, emergency = 0, alert = 1, crit = 2, critical = 2, fatal = 2, panic = 2,
    err = 3, error = 3, warn = 4, warning = 4, notice = 5, info = 6, debug = 7, trace = 7,
}

local function keyword_level(msg)
    local best_pos, best
    local patterns = { "%f[%w]level=\"?(%a+)", "\"level\"%s*:%s*\"(%a+)\"" }
    for _, p in ipairs(patterns) do
        local s, _, word = string.find(msg, p)
        if s and (not best_pos or s < best_pos) then
            local lv = keyword_levels[string.lower(word)]
            if lv then
                best_pos, best = s, lv
            end
        end
    end
    return best_pos, best
end

local function project_is_dns(project)
    return string.match(project, "dns$") ~= nil
end

local function severity_of(msg, project)
    local best_pos, best = keyword_level(msg)
    for _, m in ipairs(markers) do
        local s = string.find(msg, m[1])
        if s and (not best_pos or s < best_pos) then
            best_pos, best = s, m[2]
        end
    end
    if best == nil then
        return 6
    end
    if best == 3 and project_is_dns(project) and string.find(msg, "plugin/errors:", 1, true) then
        return 4
    end
    return best
end

function enrich(tag, ts, record)
    local m = meta_for(record["source_file"])
    if not m or not included[m.project] then
        return -1, ts, record
    end
    local msg = record["log"] or ""
    msg = string.gsub(msg, "[\r\n]+$", "")
    if msg == "" then
        return -1, ts, record
    end
    return 1, ts, {
        log = msg,
        container = m.name,
        project = m.project,
        severity = severity_of(msg, m.project),
    }
end
