#!/usr/bin/env bash
set -euo pipefail
if [ "$EVENT" = merge_group ]; then base="$GROUP_BASE"; else base="$(git rev-parse HEAD^1)"; fi
changed="$(git diff --name-only "$base" HEAD)"
mapfile -t files <<<"$changed"
printf '  %s\n' "${files[@]}"
all=no
grep -qE '^(\.github/|test/ci-changed\.sh$)' <<<"$changed" && all=yes
flag() {
    local name="$1" entry="$2" dir v=false
    shift 2
    if [ ! -e "$entry" ]; then
        echo "::error::入口測試檔不存在:$name $entry"
        exit 1
    fi
    if [ "$all" = yes ]; then
        v=true
    else
        for dir in "$@"; do
            if grep -Fxq "$dir" <<<"$changed" || grep -q "^$dir/" <<<"$changed"; then v=true; fi
        done
    fi
    echo "$name=$v" >> "$GITHUB_OUTPUT"
    echo "$name=$v"
}
flag onboard onboard/test/run.sh onboard ldap syslog monitor/client tools/images-common.sh
flag jump jump/test/run.sh jump gateway
flag gateway gateway/test/run.sh gateway
flag tools tools/test/run.sh tools
flag dns dns/test/run.sh dns tools test/in-docker.sh test/in-docker
flag radius radius/test/run.sh radius test/in-docker.sh test/in-docker
flag radius-macos radius/client/test/macos.bats radius/client
flag radius-windows radius/client/test/windows.Tests.ps1 radius/client test/in-docker.sh test/in-docker
flag log-forwarder log-forwarder/test/run.sh log-forwarder tools test/in-docker.sh test/in-docker
flag monitor monitor/test/zabbix-alert.sh monitor tools test/in-docker.sh test/in-docker
flag welcome-mail welcome-mail/test/run.sh welcome-mail radius/share_link.py tools/images-common.sh
flag syslog-watch syslog-watch/test/run.sh syslog-watch
flag login-watch login-watch/test/run.sh login-watch
flag vm test/vm/run.sh test/vm onboard/apt-hold.sh onboard/docker-engine.sh ldap/install-sssd-ldap.sh ldap/install-rootless-docker.sh onboard/restore-state.sh
flag port-policy port-policy/test/run.sh port-policy
