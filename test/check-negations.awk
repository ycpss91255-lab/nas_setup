function guarded(branch, chained) {
    if (ending[depth] == ")" && sub(/[[:space:]]*[)]+$/, "", branch)) chained = 0
    if (branch ~ /^\|\|[[:space:]]*false$/) return !chained
    if (branch !~ /^\|\|[[:space:]]*(return|exit)[[:space:]]+[0-9]+$/) return 0
    sub(/^.*[[:space:]]/, "", branch)
    return branch % 256 != 0
}

function simplify_guards(line,    result, block) {
    while (match(line, /\|\|[[:space:]]*[{][[:space:]]+((echo|printf)[[:space:]]+[^;&|{}]+;[[:space:]]*)*(return|exit)[[:space:]]+[0-9]+[[:space:]]*;[[:space:]]*}/)) {
        block = substr(line, RSTART, RLENGTH)
        result = result substr(line, 1, RSTART - 1)
        line = substr(line, RSTART + RLENGTH)
        sub(/^.*(return|exit)[[:space:]]+/, "|| return ", block)
        sub(/[[:space:]]*;.*/, "", block)
        result = result block
    }
    return result line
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

function error_at(n, message) {
    print file ":" n ": " message
    failed = 1
}

function mask(line,    result, token, i, c, pair, top) {
    for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        pair = substr(line, i, 2)
        top = closing[level]
        if (c == "\\" && top != "'") {
            i++
            if (!level) result = result "Q"
        } else if (c == top) {
            level--
        } else if (top == "'" || (top == "\"" && pair != "$(")) {
            continue
        } else if (c ~ /['"]/ || pair ~ /^[$=<>]\(/ || pair == "((" || (level && c == "(")) {
            if (!level) {
                literal_line = start
                result = result "Q"
            }
            closing[++level] = c ~ /['"]/ ? c : ")"
            substitution[level] = pair ~ /^[$<>]\(/
            if (pair ~ /^[$=<>]\(/) i++
        } else if (level && !(substitution[level] && pair == "<<")) {
            continue
        } else if (c == "#" && (i == 1 || result ~ /[[:space:];|&]$/)) {
            break
        } else if (pair == "<<") {
            token = substr(line, i)
            if (!match(token, /^(<<<|<<-?[[:blank:]]*('[^']*'|"([^"\\]|\\.)*"|\\.|[^[:space:];&|<>()'"\\])+)/)) {
                error_at(start, "heredoc 分隔符異常")
                break
            }
            token = substr(token, 1, RLENGTH)
            i += RLENGTH - 1
            if (token != "<<<") {
                if (heredoc) error_at(start, "多重 heredoc")
                strip_tabs = token ~ /^<<-/
                sub(/^<<-?[[:blank:]]*/, "", token)
                delimiter = unquote(token)
                heredoc = start
            }
            if (!level) result = result "Q"
        } else if (pair == "||") {
            result = result pair
            i++
        } else if (c == "|" && substr(line, i + 1) ~ /^[[:space:]]*[{]([[:space:]]|$)/) {
            result = result ";"
        } else result = result c
    }
    return result
}

function finish_file() {
    if (depth) error_at(opened[depth], "區塊深度異常 depth=" depth)
    if (heredoc) error_at(heredoc, "heredoc 未關閉 " delimiter)
    if (level) error_at(literal_line, "引號或展開未關閉")
    if (condition) error_at(condition_line[condition], "條件未結束")
    if (definition) error_at(definition, "函式缺少本體")
    if (cases) error_at(case_line[cases], "case 未結束")
    if (prefix != "") error_at(start, "續行未結束")
}

FNR == 1 {
    finish_file()
    file = FILENAME
    depth = condition = heredoc = level = definition = cases = 0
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
    line = simplify_guards(line)
    while (line != "") {
        if (match(line, /;;|;|&&/)) {
            rest = substr(line, 1, RSTART - 1)
            sep = substr(line, RSTART, RLENGTH)
            line = substr(line, RSTART + RLENGTH)
        } else {
            rest = line
            sep = line = ""
        }
        while (rest != "") {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", rest)
            pos = index(rest, "||")
            cmd = pos ? substr(rest, 1, pos - 1) : rest
            branch = pos ? substr(rest, pos) : ""
            rest = substr(branch, 3)
            sub(/[[:space:]]+$/, "", cmd)
            scan(cmd, branch, sep == "&&")
        }
        if (cases && sep == ";;") pattern[cases] = 1
    }
}

function report_pending() {
    if (pending != "") {
        print pending
        failed = 1
        pending = ""
    }
}

function enter_block(end_token, scope) {
    depth++
    opened[depth] = start
    ending[depth] = end_token
    local_status[depth] = scope
    baseline[depth] = condition
    negated[depth] = ""
}

function leave_block(token, branch, chained) {
    if (!depth || ending[depth] != token) {
        error_at(start, "區塊結尾異常 " token)
        return
    }
    if (condition != baseline[depth]) {
        error_at(start, "條件未結束")
        condition = baseline[depth]
    }
    if (local_status[depth]) pending = ""
    if (negated[depth] && !guarded(branch, chained)) {
        report_pending()
        pending = negated[depth]
    }
    depth--
}

function scan(cmd, branch, chained,    location, token, tail) {
    location = FILENAME ":" start ":" original
    while (cmd != "") {
        if (definition) {
            definition = 0
            token = substr(cmd, 1, 1)
            if (!sub(/^[{(][[:space:]]*/, "", cmd)) {
                error_at(start, "函式本體異常")
                return
            }
            enter_block(token == "(" ? ")" : "}", 1)
        } else if (sub(/^@test[[:space:]][^{]*/, "", cmd) ||
                   sub(/^(function[[:space:]]+)?[[:alpha:]_][-[:alnum:]_]*[[:space:]]*\([[:space:]]*\)[[:space:]]*/, "", cmd) ||
                   sub(/^function[[:space:]]+[[:alpha:]_][-[:alnum:]_]*[[:space:]]*/, "", cmd)) {
            report_pending()
            definition = start
        } else if (cases && cmd == "esac") {
            report_pending()
            cases--
            return
        } else if (cases && pattern[cases]) {
            if (!sub(/^[^)]*\)[[:space:]]*/, "", cmd)) {
                error_at(start, "case 樣式異常")
                return
            }
            pattern[cases] = 0
        } else if (sub(/^case[[:space:]]+[^[:space:]]+[[:space:]]+in([[:space:]]+|$)/, "", cmd)) {
            report_pending()
            case_line[++cases] = start
            pattern[cases] = 1
        } else if (cmd ~ /^case([[:space:]]|$)/) {
            error_at(start, "case 缺少 in")
            return
        } else if (cmd ~ /^}([[:space:]]|[)<>|&]|$)/ || cmd ~ /^\)/) {
            leave_block(substr(cmd, 1, 1), branch, chained)
            sub(/^.[[:space:]]*/, "", cmd)
            if (cmd !~ /^(}|\)|then|do)/) return
        } else if (sub(/^\([[:space:]]*/, "", cmd)) {
            report_pending()
            enter_block(")", 1)
        } else if (sub(/^[{]([[:space:]]+|$)/, "", cmd)) {
            enter_block("}", 0)
        } else if (sub(/^(if|elif|while|until)([[:space:]]+|$)/, "", cmd)) {
            condition_line[++condition] = start
        } else if (sub(/^(then|do)([[:space:]]+|$)/, "", cmd)) {
            if (condition > baseline[depth]) condition--
        } else if (condition > baseline[depth] && cmd ~ /^Q[[:space:]]+(then|do)([[:space:]]|$)/) {
            sub(/^Q[[:space:]]+/, "", cmd)
        } else if (!depth) {
            return
        } else if (sub(/^![[:space:]]+[{]([[:space:]]+|$)/, "", cmd)) {
            report_pending()
            enter_block("}", 0)
            if (!condition) negated[depth] = location
        } else if (!sub(/^else([[:space:]]+|$)/, "", cmd)) break
    }
    if (cmd == "") return
    if (ending[depth] == ")" && match(cmd, /\)/)) {
        tail = substr(cmd, RSTART)
        cmd = substr(cmd, 1, RSTART - 1)
        branch = ""
    }
    report_pending()
    if (!condition && cmd ~ /^![[:space:]]/ && !guarded(branch, chained))
        pending = location
    if (tail != "") scan(tail, "", 0)
}
END {
    finish_file()
    exit failed
}
