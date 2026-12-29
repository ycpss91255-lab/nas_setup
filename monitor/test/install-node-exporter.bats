#!/usr/bin/env bats

load ../../onboard/test/helper

SCRIPT=/repo/monitor/client/install-node-exporter.sh
IMAGE="prom/node-exporter:v1.13.1"
FS="$(sed -n "s/^FS_EXCLUDE='\(.*\)'$/\1/p" "$SCRIPT")"
BASE="$IMAGE --path.rootfs=/host --web.listen-address=:9100 --collector.filesystem.fs-types-exclude=$FS"

setup() {
    common_setup
    : > "$T/inspect"
    cat > "$T/bin/docker" <<STUB
#!/bin/bash
echo "docker \$*" >> "$T/log/calls"
case "\$1" in
    info) exit 0 ;;
    inspect)
        [ -s "$T/inspect" ] || exit 1
        case "\$*" in
            *State.Running*) echo true ;;
            *) cat "$T/inspect" ;;
        esac ;;
    exec) echo "node_load1 0.1" ;;
esac
exit 0
STUB
    chmod +x "$T/bin/docker"
}
teardown() { common_teardown; }

run_line() { calls | grep '^docker run ' || true; }

@test "沒給 textfile 目錄:不加 textfile collector" {
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    run_line | grep -q -- '--web.listen-address=:9100'
    ! run_line | grep -q -- '--collector.textfile.directory'
}

@test "--textfile-dir:加上 textfile collector(路徑在 /host 底下)" {
    run bash "$SCRIPT" here --textfile-dir /var/lib/node-exporter-textfile
    [ "$status" -eq 0 ]
    run_line | grep -q -- '--collector.textfile.directory=/host/var/lib/node-exporter-textfile'
}

@test "環境變數 NODE_EXPORTER_TEXTFILE_DIR 也可以" {
    NODE_EXPORTER_TEXTFILE_DIR=/var/lib/node-exporter-textfile run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    run_line | grep -q -- '--collector.textfile.directory=/host/var/lib/node-exporter-textfile'
}

@test "--textfile-dir 不是絕對路徑就停下，不動容器" {
    run bash "$SCRIPT" here --textfile-dir relative/dir
    [ "$status" -ne 0 ]
    [ -z "$(run_line)" ]
}

@test "重跑沒給目錄：沿用現有容器的 textfile 目錄，不會被拿掉" {
    echo "$BASE --collector.textfile.directory=/host/var/lib/node-exporter-textfile uts=host" > "$T/inspect"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
    [ -z "$(run_line)" ]
    ! calls | grep -q '^docker rm '
}

@test "已經用相同 textfile 目錄在跑：不重建" {
    echo "$BASE --collector.textfile.directory=/host/var/lib/node-exporter-textfile uts=host" > "$T/inspect"
    run bash "$SCRIPT" here --textfile-dir /var/lib/node-exporter-textfile
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
    [ -z "$(run_line)" ]
}

@test "舊容器沒有 textfile、這次有給：重建並加上" {
    echo "$IMAGE --path.rootfs=/host --web.listen-address=:9100 uts=host" > "$T/inspect"
    run bash "$SCRIPT" here --textfile-dir /var/lib/node-exporter-textfile
    [ "$status" -eq 0 ]
    calls | grep -q '^docker rm -f nas-node-exporter'
    run_line | grep -q -- '--collector.textfile.directory=/host/var/lib/node-exporter-textfile'
}

@test "從遠端安裝:--textfile-dir 會傳給目標機器" {
    cat > "$T/bin/ssh" <<STUB
#!/bin/bash
echo "ssh \$*" >> "$T/log/calls"
case "\$*" in
    *mktemp*) echo /tmp/nas-node-exporter.x ;;
esac
exit 0
STUB
    chmod +x "$T/bin/ssh"
    stub scp
    run bash "$SCRIPT" --host 192.0.2.10 --textfile-dir /var/lib/node-exporter-textfile --yes
    [ "$status" -eq 0 ]
    calls | grep '^ssh ' | grep ' here ' | grep -q -- '--textfile-dir /var/lib/node-exporter-textfile'
}

excluded() { grep -qE "$(run_line | grep -o -- '--collector.filesystem.fs-types-exclude=[^ ]*' | sed 's/^[^=]*=//')" <<< "$1"; }

@test "node-exporter 不查詢 NFS 掛載(NAS 停機會卡住),其他類型維持預設" {
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    run_line | grep -q -- '--collector.filesystem.fs-types-exclude=.'
    for t in nfs nfs4 autofs overlay squashfs proc; do
        echo "$t"
        excluded "$t"
    done
    for t in ext4 xfs btrfs vfat tmpfs; do echo "$t"; if excluded "$t"; then false; fi; done
}

@test "已經用相同設定在跑:不重建" {
    echo "$BASE uts=host" > "$T/inspect"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
    [ -z "$(run_line)" ]
}

@test "舊容器沒有排除 NFS:重建並加上" {
    echo "$IMAGE --path.rootfs=/host --web.listen-address=:9100 uts=host" > "$T/inspect"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -q '^docker rm -f nas-node-exporter'
    run_line | grep -q -- '--collector.filesystem.fs-types-exclude=.'
}
