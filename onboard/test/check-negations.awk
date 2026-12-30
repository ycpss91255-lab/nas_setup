function guarded(cmd,    branch) {
    if (!index(cmd, "||")) return 0
    branch = substr(cmd, index(cmd, "||"))
    if (branch ~ /^\|\|[[:space:]]*false$/) return 1
    if (branch !~ /^\|\|[[:space:]]*(return|exit)[[:space:]]+[0-9]+$/) return 0
    sub(/^.*[[:space:]]/, "", branch)
    return branch % 256 != 0
}

function mask(line,    result, token) {
    while (match(line, /"([^"\\]|\\.)*"|'[^']*'|(^|[[:space:]])#.*|<<<|<<-?[[:blank:]]*['"\\]?[[:alnum:]_]+['"]?/)) {
        result = result substr(line, 1, RSTART - 1)
        token = substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH)
        if (token ~ /^[[:space:]]*#/) return result
        if (token ~ /^<</ && token != "<<<") {
            strip_tabs = token ~ /^<<-/
            sub(/^<<-?[[:blank:]]*['"\\]?/, "", token)
            sub(/['"]$/, "", token)
            delimiter = token
        }
        result = result "Q"
    }
    return result line
}

FNR == 1 {
    depth = strip_tabs = 0
    prefix = pending = delimiter = ""
}
delimiter != "" {
    if (strip_tabs) sub(/^\t+/, "")
    if ($0 == delimiter) delimiter = ""
    next
}
{
    if (prefix == "") start = FNR
    line = prefix $0
    if (sub(/\\$/, "", line)) {
        prefix = line
        next
    }
    prefix = ""
    original = line
    line = mask(line)
    if (!depth) {
        if (!sub(/^[[:space:]]*@test[[:space:]][^{]*\{/, "", line) &&
            !sub(/^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*\([[:space:]]*\)[[:space:]]*\{/, "", line)) next
        depth = 1
    }
    gsub(/\|\|?[[:space:]]*[{]([[:space:]]|$)/, ";{ ", line)
    n = split(line, commands, /;|&&/)
    for (i = 1; i <= n; i++) {
        cmd = commands[i]
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", cmd)
        while (cmd != "") {
            if (sub(/^[{]([[:space:]]+|$)/, "", cmd)) depth++
            else if (!sub(/^(then|else|do)([[:space:]]+|$)|^\([[:space:]]*/, "", cmd)) break
        }
        if (cmd == "") continue
        if (cmd == "}") {
            if (--depth) continue
            pending = ""
            break
        }
        if (pending != "") {
            print pending
            failed = 1
            pending = ""
        }
        sub(/[[:space:]]*[)]+$/, "", cmd)
        if (cmd ~ /^![[:space:]]/ && !guarded(cmd))
            pending = FILENAME ":" start ":" original
    }
}
END { exit failed }
