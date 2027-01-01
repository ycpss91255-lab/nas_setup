#!/usr/bin/env bash
set -euo pipefail
if [ $# -ne 1 ] || [ ! -d "$1" ]; then
    echo "用法:bash to-pdf.sh <資料夾>   把裡面每份 .md 轉成旁邊的同名 .pdf(要能執行 docker)" >&2
    exit 2
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE=nas-setup-kit-pdf
docker build -q -t "$IMAGE" "$HERE" >/dev/null
find "$1" -type f \( -name '*.md' -o -name '*.png' \) -printf '%P\0' | tar -C "$1" --null -T - -cf - | docker run --rm -i --network none "$IMAGE" | tar -C "$1" --no-same-owner -xf -
find "$1" -type f -name '*.md' -print0 | while IFS= read -r -d '' md; do
    [ -s "${md%.md}.pdf" ] || { echo "錯誤:PDF 不存在或是空檔:${md%.md}.pdf" >&2; exit 1; }
done
