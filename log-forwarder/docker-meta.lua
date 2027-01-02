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
    local service = string.match(body, '"com%.docker%.compose%.service":"([^"]*)"')
    return { name = name, project = project or "", service = service or "" }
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

local datetime = "%d%d%d%d[-/]%d%d[-/]%d%d[ T]%d%d:%d%d:%d%d[%.,]?%d*"
local timestamp = "^" .. datetime .. "Z?"
local bracketed_time = "^%[" .. datetime .. "%]"
local months = " Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec "

local prefixes = {
    timestamp, bracketed_time,
    "^[+-]%d%d:?%d%d%f[%s]",
    "^[+-]%d%d%f[%s]",
    "^%[%d+%]",
    "^%[%d%d%-%a%a%a%-%d%d%d%d %d%d:%d%d:%d%d%]",
    "^%d+:%d%d%d%d%d%d%d%d:%d%d%d%d%d%d%.%d+",
    '^time=[^%s"]+',
    '^time="[^"]*"',
    '^ts=[^%s"]+',
    '^ts="[^"]*"',
}

local markers = {
    { "^%[EMERG%]", 0 }, { "^%[emerg%]", 0 },
    { "^%[ALERT%]", 1 }, { "^%[alert%]", 1 },
    { "^%[CRIT%]", 2 }, { "^%[crit%]", 2 }, { "^%[CRITICAL%]", 2 },
    { "^PANIC:", 2 }, { "^FATAL:", 2 }, { "^%[FATAL%]", 2 }, { "^%[fatal%]", 2 },
    { "^panic:", 2 }, { "^Fatal error:", 2 }, { "^PHP Fatal error:", 2 },
    { "^%[ERROR%]", 3 }, { "^%[error%]", 3 }, { "^ERROR:", 3 }, { "^error:", 3 },
    { "^Traceback %(most recent call last%):", 3 }, { "^provision failed:", 3 }, { "^ERROR%s", 3 },
    { "^%[WARNING%]", 4 }, { "^%[WARN%]", 4 }, { "^%[warn%]", 4 }, { "^WARNING:", 4 }, { "^warning:", 4 },
    { "^%[NOTICE%]", 5 }, { "^%[notice%]", 5 }, { "^NOTICE:", 5 },
    { "^%[INFO%]", 6 }, { "^%[info%]", 6 }, { "^LOG:", 6 }, { "^INFO:", 6 },
    { "^%[DEBUG%]", 7 }, { "^%[debug%]", 7 }, { "^DEBUG:", 7 },
}

local keyword_levels = {
    emerg = 0, emergency = 0, alert = 1, crit = 2, critical = 2, fatal = 2, panic = 2,
    err = 3, error = 3, warn = 4, warning = 4, notice = 5, info = 6, debug = 7, trace = 7,
}

local klog_levels = { I = 6, W = 4, E = 3, F = 2 }

local downgrades = {
    { "^%[ERROR%] plugin/errors:", 4 },
    { "^%[error%] %d+#%d+: %*%d+ open%(%) \".-\" failed %(2:", 4 },
    { "^%[error%] %d+#%d+: %*%d+ access forbidden by rule", 4 },
    { "^%[error%] %d+#%d+: %*%d+ directory index of \".-\" is forbidden", 4 },
}

local function strip_prefix(msg)
    local rest, timed = msg, false
    local month, pos = string.match(msg, "^(%a%a%a) +%d%d? %d%d:%d%d:%d%d %S+ ()")
    if month and string.find(months, " " .. month .. " ", 1, true) then
        rest = string.match(msg, "^[^%s%[%]:]+%[%d+%]:%s+(.*)", pos)
            or string.match(msg, "^[^%s%[%]:]+:%s+(.*)", pos) or msg
    end
    for _ = 1, 8 do
        rest = string.gsub(rest, "^%s+", "")
        local cut = false
        for _, p in ipairs(prefixes) do
            local s, e = string.find(rest, p)
            if s then
                rest = string.sub(rest, e + 1)
                timed = timed or string.find(p, "=", 1, true) ~= nil
                if p == timestamp or p == bracketed_time then
                    local zone = string.match(rest, "^%s+(%u%u%u%u?)%f[%s]")
                    if zone and zone ~= "LOG" and not keyword_levels[string.lower(zone)] then
                        rest = string.gsub(rest, "^%s+%u+", "")
                    end
                end
                cut = true
                break
            end
        end
        if not cut then
            break
        end
    end
    return rest, timed
end

local function quote_end(s, i)
    i = i + 1
    while i <= #s do
        local c = string.sub(s, i, i)
        if c == '"' then
            return i
        end
        i = i + (c == "\\" and 2 or 1)
    end
end

local function logfmt_level(s)
    local i = 1
    while i <= #s do
        local key, start = string.match(s, "^%s*([^%s=\"]+)=()", i)
        while not key do
            i = string.match(s, "^%s*[^%s=\"]+%s()", i)
            if not i then
                return nil
            end
            key, start = string.match(s, "^%s*([^%s=\"]+)=()", i)
        end
        local value
        if string.sub(s, start, start) == '"' then
            local last = quote_end(s, start)
            if not last or string.find(s, "^%S", last + 1) then
                return nil
            end
            value, i = string.sub(s, start + 1, last - 1), last + 1
        else
            value, i = string.match(s, "^(%S*)()", start)
        end
        if key == "level" then
            return keyword_levels[string.lower(string.match(value, "^%a*"))]
        end
    end
end

local function json_level(s)
    local depth, i = 1, 2
    while i <= #s do
        local c = string.sub(s, i, i)
        if c == '"' then
            local last = quote_end(s, i)
            if not last then
                return nil
            end
            if depth == 1 and string.sub(s, i, last) == '"level"' then
                local word = string.match(s, '^%s*:%s*"(%a+)"', last + 1)
                if word then
                    return keyword_levels[string.lower(word)]
                end
            end
            i = last
        elseif c == "{" or c == "[" then
            depth = depth + 1
        elseif c == "}" or c == "]" then
            depth = depth - 1
            if depth == 0 then
                return nil
            end
        end
        i = i + 1
    end
end

local function severity_of(msg)
    if string.find(msg, '^%S+ %- %S+ %[%d%d?/%a%a%a/%d%d%d%d:%d%d:%d%d:%d%d [+-]%d%d%d%d%] "') then
        return 6
    end
    local head, timed = strip_prefix(msg)
    local level
    if string.find(head, "^{") then
        level = json_level(head)
    elseif string.find(head, "^[%w_.-]+=") then
        level = logfmt_level(head)
    end
    if level then
        return level
    end
    local klog = string.match(head, "^([IWEF])%d%d%d%d %d%d:%d%d:%d%d%.%d+%s")
    if klog then
        return klog_levels[klog]
    end
    for _, m in ipairs(markers) do
        if string.find(head, m[1]) then
            level = m[2]
            break
        end
    end
    if level == nil then
        return timed and logfmt_level(head) or 6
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

local pg_log = "^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d%.%d+ %u+ %[%d+%] LOG:  checkpoint "
local pg_done = pg_log .. "complete: wrote %d+ buffers %(%d+%.%d+%%%); %d+ WAL file%(s%) added, %d+ removed, %d+ recycled; "
    .. "write=%d+%.%d+ s, sync=%d+%.%d+ s, total=%d+%.%d+ s; sync files=%d+, longest=%d+%.%d+ s, average=%d+%.%d+ s"
local zbx_log = "^ *%d+:%d%d%d%d%d%d%d%d:%d%d%d%d%d%d%.%d+ "
local access_log = "^%d+%.%d+%.%d+%.%d+ %- %- %[[^%]]+%] "

local polls = {}
for _, path in ipairs({
    "zabbix%.php%?action=notifications%.get&output=ajax",
    "zabbix%.php%?action=dashboard%.config%.hash",
    "zabbix%.php%?action=widget%.%a+%.view",
    "jsrpc%.php%?output=json%-rpc",
}) do
    local request = access_log .. '"POST /' .. path .. ' HTTP/1%.1" 200 %d+ "[^"]*" "Mozilla/[^"]*"'
    table.insert(polls, request .. "$")
    table.insert(polls, request .. ' "[^"]*"$')
end

local routine = {
    db = {
        pg_log .. "starting: time$",
        pg_done .. "$",
        pg_done .. "; distance=%d+ kB, estimate=%d+ kB; lsn=%x+/%x+, redo lsn=%x+/%x+$",
    },
    server = {
        zbx_log .. "executing housekeeper$",
        zbx_log .. "housekeeper %[deleted %d+ hist/trends, %d+ events, %d+ problems, %d+ sessions, %d+ alarms, "
            .. "%d+ audit, %d+ autoreg_host, %d+ records, %d+ sets, %d+ expired device authentication records "
            .. "in %d+%.%d+ sec, idle for %d+ hour%(s%)%]$",
    },
    web = polls,
    frontend = {
        '^127%.0%.0%.1 %- %- %[[^%]]+%] "GET / HTTP/1%.1" 200 %d+ "%-" "curl/[%d%.]+" "127%.0%.0%.1"$',
        unpack(polls),
    },
}

local function is_routine(m, msg)
    if not (string.find(m.project, "zabbix$") or string.find(m.project, "zabbix%-https$")) then
        return false
    end
    for _, p in ipairs(routine[m.service] or {}) do
        if string.find(msg, p) then
            return true
        end
    end
    return false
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
    local head = string.gsub(msg, "\027%[[%d;:]*m", "")
    head = string.gsub(head, "%c", " ")
    msg = string.gsub(msg, "%c", " ")
    if string.find(msg, "^%s*$") or is_routine(m, msg) then
        return -1, ts, record
    end
    return 1, ts + local_offset(ts), {
        log = msg,
        container = m.name,
        program = m.name,
        severity = math.max(severity_of(head), 4),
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
