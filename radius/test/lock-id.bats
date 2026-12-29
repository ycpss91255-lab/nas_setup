#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    mkdir "$T/bin"
    cat > "$T/bin/docker" <<'STUB'
#!/bin/bash
[ "$1" = info ] || exit 1
if [ "${FAKE_CONTAINERD:-0}" = 1 ]; then
    echo '[[driver-type io.containerd.snapshotter.v1]]'
else
    echo '[[Backing Filesystem extfs] [Supports d_type true]]'
fi
STUB
    chmod +x "$T/bin/docker"
    PATH="$T/bin:$PATH"
}

teardown() { rm -rf "$T"; }

@test "傳統映像檔儲存：比對 images.lock 的 Image ID" {
    source /repo/radius/test/lock-id.sh
    [ "$(lock_expected_id sha256:digest sha256:imageid)" = sha256:imageid ]
}

@test "containerd 映像檔儲存:.Id 是 manifest digest,改比對 images.lock 的 registry digest" {
    source /repo/radius/test/lock-id.sh
    [ "$(FAKE_CONTAINERD=1 lock_expected_id sha256:digest sha256:imageid)" = sha256:digest ]
}
