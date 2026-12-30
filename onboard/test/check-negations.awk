function guarded(cmd,    branch) {
    if (!index(cmd, "||")) return 0
    branch = substr(cmd, index(cmd, "||"))
    if (branch ~ /^\|\|[[:space:]]*false$/) return 1
    if (branch !~ /^\|\|[[:space:]]*(return|exit)[[:space:]]+[0-9]+$/) return 0
    sub(/^.*[[:space:]]/, "", branch)
    return branch % 256 != 0
}

FNR == 1 { in_test = 0; prefix = ""; pending = "" }
!in_test && !/^[[:space:]]*@test[[:space:]]/ { next }
{
    if (prefix == "") start = FNR
    line = prefix $0
    if (sub(/\\$/, "", line)) {
        prefix = line
        next
    }
    prefix = ""
    original = line
    gsub(/"([^"\\]|\\.)*"|'[^']*'/, "Q", line)
    sub(/(^|[[:space:]])#.*/, "", line)
    if (!in_test) {
        if (!sub(/^[[:space:]]*@test[^{]*\{/, "", line)) next
        in_test = 1
    }
    n = split(line, commands, ";")
    for (i = 1; i <= n; i++) {
        cmd = commands[i]
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", cmd)
        if (cmd == "") continue
        if (cmd == "}") {
            pending = ""
            in_test = 0
            break
        }
        if (pending != "") {
            print pending
            failed = 1
            pending = ""
        }
        if (cmd ~ /^![[:space:]]/ && !guarded(cmd))
            pending = FILENAME ":" start ":" original
    }
}
END { exit failed }
