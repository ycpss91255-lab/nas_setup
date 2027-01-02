#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
embed=--self-contained
case "$(pandoc --help)" in *--embed-resources*) embed=--embed-resources ;; esac
cd "$WORK"
tar --no-same-owner -xf -
find . -type f -name '*.pdf' -delete
find . -type f -name '*.md' -print0 | while IFS= read -r -d '' md; do
    base="${md%.md}"
    pandoc -f gfm -t html5 -s --section-divs "$embed" --resource-path "$(dirname "$md")" --lua-filter "$HERE/links.lua" -M document-css=false -M lang=zh-Hant -M "pagetitle=${base##*/}" -o "$base.html" "$md"
    python3 -c "import sys; from weasyprint import HTML; HTML(string=open(sys.argv[2]).read()).write_pdf(sys.argv[3], stylesheets=[sys.argv[1]])" "$HERE/style.css" "$base.html" "$base.pdf"
done >&2
find . -type f -name '*.pdf' -print0 | tar -cf - --null -T -
