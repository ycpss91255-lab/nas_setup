#!/bin/sh
set -eu

base=$(cd "$(dirname "$0")" && pwd)
tpl="$base/dashboard-templates"
out="$base/dashboards"
prov="$base/provisioning"
orgs="$base/orgs"

die() { echo "error: $*" >&2; exit 1; }

[ -f "$orgs" ] || die "$orgs not found (copy orgs.example)"
for f in overview.json host.json; do
    [ -f "$tpl/$f" ] || die "$tpl/$f not found"
done

list=$(grep -v '^[[:space:]]*#' "$orgs" | grep -v '^[[:space:]]*$' | tr -d '\r' || true)
[ -n "$list" ] || die "$orgs has no org"

seen=" "
echo "$list" | while read -r id re rest; do
    case "$id" in
        ''|*[!0-9]*) die "bad org id: $id" ;;
    esac
    [ -z "$rest" ] || die "org $id: regex must not contain spaces"
    case "$re" in
        *[\"\\\#\&]*) die "org $id: regex must not contain \" \\ # &" ;;
    esac
    case "$seen" in
        *" $id "*) die "org $id listed twice" ;;
    esac
    seen="$seen$id "
done

mkdir -p "$prov/dashboards" "$prov/datasources"
db_tmp="$prov/dashboards/.orgs.yaml.tmp"
ds_tmp="$prov/datasources/.orgs.yaml.tmp"
printf 'apiVersion: 1\nproviders:\n' > "$db_tmp"
printf 'apiVersion: 1\ndatasources:\n' > "$ds_tmp"

echo "$list" | while read -r id re rest; do
    dir="$out/org$id"
    mkdir -p "$dir"
    for f in overview.json host.json; do
        sed "s#(HOSTS#$re#g" "$tpl/$f" > "$dir/.$f.tmp"
        mv "$dir/.$f.tmp" "$dir/$f"
    done
    echo "wrote $dir (hosts =~ \"$re\")"
    printf '  - name: org%s\n    orgId: %s\n    type: file\n    options:\n      path: /var/lib/grafana/dashboards/org%s\n' "$id" "$id" "$id" >> "$db_tmp"
    printf '  - name: Prometheus\n    type: prometheus\n    uid: prom\n    orgId: %s\n    url: http://prometheus:9090\n    isDefault: true\n' "$id" >> "$ds_tmp"
done

mv "$db_tmp" "$prov/dashboards/orgs.yaml"
mv "$ds_tmp" "$prov/datasources/orgs.yaml"
echo "wrote $prov/dashboards/orgs.yaml $prov/datasources/orgs.yaml"
