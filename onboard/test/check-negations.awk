function guarded(branch) {
    if (branch ~ /^\|\|[[:space:]]*false$/) return 1
    if (branch !~ /^\|\|[[:space:]]*(return|exit)[[:space:]]+[0-9]+$/) return 0
    sub(/^.*[[:space:]]/, "", branch)
    return branch % 256 != 0
}

function unquote(word,    result, quote, j, c) {
    for (j = 1; j <= length(word); j++) {
        c = substr(word, j, 1)
        if (c == quote) quote = ""
        else if (!quote && c ~ /['"]/) quote = c
        else {
            if (c == "\\" && (!quote || (quote == "\"" && substr(word, j + 1, 1) ~ /["$\\`]/)))
                c = substr(word, ++j, 1)
            result = result c
        }
    }
    return result
}

function mask(line,    result, token) {
    while (match(line, /"([^"\\]|\\.)*"|'[^']*'|(^|[[:space:]])#.*|<<<|<<-?[[:blank:]]*('[^']*'|"([^"\\]|\\.)*"|\\.|[^[:space:];&|<>()'"\\])+/)) {
        result = result substr(line, 1, RSTART - 1)
        token = substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH)
        if (token ~ /^[[:space:]]*#/) return result
        if (token ~ /^<</ && token != "<<<") {
            strip_tabs = token ~ /^<<-/
            sub(/^<<-?[[:blank:]]*/, "", token)
            delimiter = unquote(token)
            heredoc = 1
        }
        result = result "Q"
    }
    return result line
}

function finish_file() {
    if (depth != 0) {
        print file ": 大括號深度異常 depth=" depth
        failed = 1
    }
    if (heredoc) {
        print file ": heredoc 未關閉 " delimiter
        failed = 1
    }
}

FNR == 1 {
    finish_file()
    delete scope
    delete negated
    file = FILENAME
    depth = condition = heredoc = 0
    prefix = pending = ""
}
heredoc {
    if (strip_tabs) sub(/^\t+/, "")
    if ($0 == delimiter) heredoc = 0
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
    gsub(/\|\|?[[:space:]]*[{]([[:space:]]|$)/, ";{ ", line)
    n = split(line, commands, /;|&&/)
    for (i = 1; i <= n; i++) {
        rest = commands[i]
        while (rest != "") {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
            pos = index(rest, "||")
            cmd = pos ? substr(rest, 1, pos - 1) : rest
            branch = pos ? substr(rest, pos) : ""
            rest = substr(branch, 3)
            sub(/[[:space:]]+$/, "", cmd)
            scan(cmd, branch)
        }
    }
}

function report_pending() {
    if (pending != "") {
        print pending
        failed = 1
        pending = ""
    }
}

function scan(cmd, branch,    location) {
    location = FILENAME ":" start ":" original
    while (cmd != "") {
        if (sub(/^@test[[:space:]][^{]*[{][[:space:]]*/, "", cmd) ||
            sub(/^(function[[:space:]]+)?[[:alpha:]_][[:alnum:]_]*[[:space:]]*\([[:space:]]*\)[[:space:]]*[{][[:space:]]*/, "", cmd) ||
            sub(/^function[[:space:]]+[[:alpha:]_][[:alnum:]_]*[[:space:]]+[{][[:space:]]*/, "", cmd)) {
            report_pending()
            scope[++depth] = 1
        } else if (!depth) {
            return
        } else if (sub(/^(if|elif|while|until)([[:space:]]+|$)/, "", cmd)) {
            condition++
        } else if (sub(/^(then|do)([[:space:]]+|$)/, "", cmd)) {
            if (condition) condition--
        } else if (sub(/^![[:space:]]+[{]([[:space:]]+|$)/, "", cmd)) {
            report_pending()
            depth++
            if (!condition) negated[depth] = location
        } else if (sub(/^[{]([[:space:]]+|$)/, "", cmd)) {
            depth++
        } else if (!sub(/^else([[:space:]]+|$)|^\([[:space:]]*/, "", cmd)) break
    }
    if (cmd == "") return
    sub(/[[:space:]]*[)]+$/, "", branch)
    if (cmd ~ /^}([[:space:]]|[)>|]|$)/) {
        if (scope[depth]) pending = ""
        if (negated[depth] && !guarded(branch)) {
            report_pending()
            pending = negated[depth]
        }
        delete scope[depth]
        delete negated[depth]
        if (--depth == 0) condition = 0
        return
    }
    report_pending()
    if (!condition && cmd ~ /^![[:space:]]/ && !guarded(branch))
        pending = location
}
END {
    finish_file()
    exit failed
}
