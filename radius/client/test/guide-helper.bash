GUIDE=/repo/radius/guide
test_guide() {
    local real256 real1
    real256="$(grep --include="*.md" -rhoE '([0-9A-F]{2}:){31}[0-9A-F]{2}' "$GUIDE" | head -n1)"
    real1="$(grep --include="*.md" -rhoE '`[0-9A-F]{40}`' "$GUIDE" | head -n1 | tr -d '`')"
    [ -n "$real256" ] && [ -n "$real1" ]
    cp -r "$GUIDE" "$T/guide"
    find "$T/guide" -name '*.md' -exec sed -i -e "s/$real256/$(openssl x509 -in "$CA" -noout -fingerprint -sha256 | sed 's/.*=//')/g" -e "s/$real1/$(openssl x509 -in "$CA" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')/g" {} +
}
PATH="/repo/radius/client/test/fake-docker:$PATH"
pdf_text() { pdftotext "$1" - | tr -d '[:space:]'; }
chapter() {
    mkdir -p "$T/chapter"
    awk -v h="## $1" '$0 == h { on = 1; print "# " substr(h, 4); next } on && /^## / { exit } on { sub(/^###/, "##"); print }' "${2:-$GUIDE/README.md}" > "$T/chapter/$1.md"
    [ -s "$T/chapter/$1.md" ] || { echo "說明沒有 $1 這一章" >&2; return 1; }
    echo "$T/chapter/$1.md"
}
chapter_dir() { case "$1" in macOS|iPhone) echo macOS與iPhone ;; *) echo "$1" ;; esac; }
