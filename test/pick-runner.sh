#!/usr/bin/env bash
set -euo pipefail
url="repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=100"
for ((i = 0; i < ${PROBE_TRIES:-24}; i++)); do
    state="$(gh api "$url" --jq '.jobs[] | select(.name == "probe") | "\(.status)/\(.conclusion // "")"')" || state=
    echo "probe: ${state:-查不到}" >&2
    case "$state" in
        completed/success) echo cluster; exit 0 ;;
        completed/*) break ;;
    esac
    sleep 5
done
echo github
