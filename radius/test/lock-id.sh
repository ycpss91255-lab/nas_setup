#!/usr/bin/env bash
lock_expected_id() {
    if docker info -f '{{.DriverStatus}}' 2>/dev/null | grep -q 'io.containerd.snapshotter'; then
        echo "$1"
    else
        echo "$2"
    fi
}
