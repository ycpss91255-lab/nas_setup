local function local_address(h)
    h = string.lower(h)
    if h == "localhost" or h == "localhost6" or h == "ip6-localhost" or h == "ip6-loopback" or h == "0.0.0.0"
        or string.find(h, "^localhost6?%.") or string.find(h, "^127%.") or string.find(h, "^0+177%.")
        or string.find(h, "^0x0*7f%.") then
        return true
    end
    if string.find(h, ":", 1, true) then
        return string.find(h, "^[0:]*1?$") ~= nil or string.find(h, "^[0:]*ffff:127%.") ~= nil
            or string.find(h, "^[0:]*ffff:7f%x%x:") ~= nil
    end
    local n
    if string.find(h, "^0x%x+$") then
        n = tonumber(string.sub(h, 3), 16)
    elseif string.find(h, "^0[0-7]+$") then
        n = tonumber(h, 8)
    elseif string.find(h, "^%d+$") then
        n = tonumber(h, 10)
    end
    return n ~= nil and (n == 0 or math.floor(n / 16777216) == 127)
end

local syslog_host = os.getenv("SYSLOG_HOST") or ""
if syslog_host == "" then
    error("缺少環境變數 SYSLOG_HOST:請填 NAS 的區網 IP", 0)
end
if local_address(syslog_host) then
    error("SYSLOG_HOST 不能是本機位址(" .. syslog_host .. "):QNAP 的 Syslog 伺服器會丟掉 127.0.0.1 送來的紀錄，請填 NAS 的區網 IP", 0)
end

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

local function local_offset(ts)
    local t = math.floor(ts)
    local u = os.date("!*t", t)
    u.isdst = os.date("*t", t).isdst
    return t - os.time(u)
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
    return 1, ts + local_offset(ts), {
        log = msg,
        container = m.name,
        program = m.name,
        severity = math.max(severity_of(msg), 4),
    }
end

local routers = {}
for entry in string.gmatch(os.getenv("ROUTER_IP") or "", "[^,]+") do
    local ip, name = string.match(entry, "^([^=]+)=?(.*)$")
    if ip then
        routers[ip] = name
    end
end

local facilities = {
    kern = 0, user = 1, mail = 2, daemon = 3, auth = 4, security = 4, syslog = 5,
    lpr = 6, news = 7, uucp = 8, cron = 9, authpriv = 10, ftp = 11,
    ntp = 12, audit = 13, alert = 14, clock = 15,
    local0 = 16, local1 = 17, local2 = 18, local3 = 19,
    local4 = 20, local5 = 21, local6 = 22, local7 = 23,
}

local function source_ip(s)
    s = string.gsub(s or "", "^%a+://", "")
    local ip = string.match(s, "^%[([^%]]+)%]") or string.match(s, "^([^:]+):%d+$") or s
    return ip
end

function router(tag, ts, record)
    local name = routers[source_ip(record["source"])]
    if not name then
        return -1, ts, record
    end
    local host = record["host"]
    local facility = facilities[string.lower(record["facility"] or "")]
    local severity = keyword_levels[string.lower(record["level"] or "")]
    local pri = tonumber(record["pri"] or "")
    if pri then
        if pri > 191 then
            return -1, ts, record
        end
        if record["facility"] and not (facility and severity) then
            host = record["facility"] .. "." .. record["level"]
        end
        facility = math.floor(pri / 8)
        severity = pri % 8
        if facility == 1 and severity == 0 then
            severity = 6
        end
    elseif not record["facility"] then
        return -1, ts, record
    elseif not facility or not severity then
        facility, severity = 1, 6
    end
    if severity < 4 then
        severity = 4
    end
    local msg = record["message"] or ""
    msg = string.gsub(msg, "[\r\n]+$", "")
    msg = string.gsub(msg, "%c", " ")
    if string.find(msg, "^%s*$") then
        return -1, ts, record
    end
    return 1, ts + local_offset(ts), {
        log = msg,
        host = name ~= "" and name or host or "router",
        program = record["ident"] or "router",
        facility = facility,
        severity = severity,
    }
end
