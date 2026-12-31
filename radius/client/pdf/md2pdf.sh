#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
tar --no-same-owner -xf -
find . -type f -name '*.pdf' -delete
find . -type f -name '*.md' -print0 | while IFS= read -r -d '' md; do
    base="${md%.md}"
    pandoc -f gfm -t html5 -s --self-contained --resource-path="$(dirname "$md")" --lua-filter "$HERE/links.lua" -M lang=zh-Hant -M "pagetitle=${base##*/}" -o "$base.html" "$md"
    weasyprint -s "$HERE/style.css" -u '' - "$base.pdf" < "$base.html"
done >&2
find . -type f -name '*.pdf' -print0 | tar -cf - --null -T -
