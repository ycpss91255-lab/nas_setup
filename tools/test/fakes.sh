#!/usr/bin/env bash
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/nasbin" "$WORK/qpkg/bin" "$WORK/registry" "$WORK/local" "$WORK/nas" "$WORK/tmp" "$WORK/locks"
export TMPDIR="$WORK/tmp"

D1="sha256:$(printf '1%.0s' $(seq 64))"
I1="sha256:$(printf 'a%.0s' $(seq 64))"
D2="sha256:$(printf '2%.0s' $(seq 64))"
I2="sha256:$(printf 'b%.0s' $(seq 64))"
R1="example.org/team/app:1.0"
R2="tool:2.0-alpine"

registry_add() { echo "$2" > "$WORK/registry/${1#sha256:}"; }
key() { printf '%s' "$1" | tr '/:@' '___'; }

cat > "$WORK/bin/docker" <<STUB
#!/bin/bash
set -e
echo "\$*" >> "$WORK/local.log"
key() { printf '%s' "\$1" | tr '/:@' '___'; }
case "\$1" in
    pull)
        shift
        [ "\$1" = "--platform" ] && shift 2
        d="\${1##*@}"
        [ -f "$WORK/registry/\${d#sha256:}" ] || { echo "not found" >&2; exit 1; }
        cp "$WORK/registry/\${d#sha256:}" "$WORK/local/\$(key "\$1")" ;;
    tag)
        [ -f "$WORK/local/\$(key "\$2")" ] || exit 1
        cp "$WORK/local/\$(key "\$2")" "$WORK/local/\$(key "\$3")" ;;
    image)
        [ "\$2" = inspect ] || exit 1
        cat "$WORK/local/\$(key "\${@: -1}")" ;;
    save)
        f="$WORK/local/\$(key "\$2")"
        case "\$2" in sha256:*) f="\$(grep -lxF "\$2" "$WORK/local/"* | head -n1)" ;; esac
        [ -f "\$f" ] || exit 1
        id="\$(cat "\$f")"
        tags=""
        shift
        for t in "\$@"; do
            case "\$t" in sha256:*) continue ;; esac
            [ "\$(cat "$WORK/local/\$(key "\$t")" 2>/dev/null)" = "\$id" ] || exit 1
            tags="\$tags\${tags:+,}\"\$t\""
        done
        s="\$(mktemp -d)"
        printf '[{"Config":"blobs/sha256/%s","RepoTags":[%s],"Layers":[]}]' "\${id#sha256:}" "\$tags" > "\$s/manifest.json"
        tar -C "\$s" -cf - manifest.json
        rm -rf "\$s" ;;
    *) exit 1 ;;
esac
STUB

cat > "$WORK/nasbin/getcfg" <<STUB
#!/bin/sh
[ -e "$WORK/no-cs" ] || echo "$WORK/qpkg"
STUB

cat > "$WORK/qpkg/bin/docker" <<STUB
#!/bin/bash
set -e
echo "\$*" >> "$WORK/nas.log"
key() { printf '%s' "\$1" | tr '/:@' '___'; }
case "\$1" in
    tag)
        case "\$2" in
            sha256:*) [ "\$(cat "$WORK/nas-fail-tag" 2>/dev/null)" != "\$3" ] || exit 1; grep -qxF "\$2" "$WORK/nas/"* || exit 1; echo "\$2" > "$WORK/nas/\$(key "\$3")" ;;
            *) cp "$WORK/nas/\$(key "\$2")" "$WORK/nas/\$(key "\$3")" ;;
        esac ;;
    rmi)
        rm "$WORK/nas/\$(key "\$2")" ;;
    load)
        [ ! -e "$WORK/nas-load-fail" ] || { echo "load error" >&2; exit 1; }
        s="\$(mktemp -d)"
        tar -C "\$s" -xf - manifest.json
        m="\$(cat "\$s/manifest.json")"
        rm -rf "\$s"
        hex="\$(printf '%s' "\$m" | sed 's/.*"Config":"[^"]*\([0-9a-f]\{64\}\)[^"]*".*/\1/')"
        [ ! -e "$WORK/nas-corrupt" ] || hex="\$(printf 'f%.0s' \$(seq 64))"
        [ -n "\$(printf '%s' "\$m" | sed 's/.*"RepoTags":\[\([^]]*\)\].*/\1/')" ] || echo "sha256:\$hex" > "$WORK/nas/untagged-\$hex"
        for ref in \$(printf '%s' "\$m" | sed 's/.*"RepoTags":\[\([^]]*\)\].*/\1/' | tr -d '"' | tr ',' ' '); do
            [ "\$(cat "$WORK/nas-fail-tag" 2>/dev/null)" != "\$ref" ] || exit 1
            echo "sha256:\$hex" > "$WORK/nas/\$(key "\$ref")"
            echo "Loaded image: \$ref"
        done ;;
    image)
        [ "\$2" = inspect ] || exit 1
        ref="\${@: -1}"
        f="$WORK/nas/\$(key "\$ref")"
        [ -f "\$f" ] || { echo "No such image: \$ref" >&2; exit 1; }
        cat "\$f" ;;
    *) exit 1 ;;
esac
STUB

cat > "$WORK/bin/fake-ssh" <<STUB
#!/bin/sh
while [ "\$1" = "-o" ]; do shift 2; done
[ "\$1" = "nas" ] || exit 255
shift
PATH="$WORK/nasbin:\$PATH" exec sh -c "\$*"
STUB
chmod +x "$WORK/bin/"* "$WORK/nasbin/"* "$WORK/qpkg/bin/docker"
export PATH="$WORK/bin:$PATH"

FAILED=0
check() {
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$2"
        echo "        實際:$3"
        FAILED=1
    fi
}
has() { grep -qF -- "$1" <<<"$2" && echo yes || echo no; }
count() { local n=0; [ ! -f "$2" ] || n="$(grep -cF -- "$1" "$2")"; echo "${n:-0}"; }
nas_id() { cat "$WORK/nas/$(key "$1")" 2>/dev/null || echo none; }
reset_nas() { rm -f "$WORK/nas/"* "$WORK/nas.log" "$WORK/local.log" "$WORK/nas-corrupt" "$WORK/nas-load-fail" "$WORK/nas-fail-tag"; }
