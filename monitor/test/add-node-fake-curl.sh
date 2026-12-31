#!/bin/bash
echo "curl $*" >> "$FAKE/argv"
for arg; do
    case "$arg" in
        http://*:9835/metrics|http://*:9101/metrics)
            echo "$arg" >> "$FAKE/probes"
            [ "$arg" = "${GPU_URL:-}" ] || exit 7
            echo 'gpu_info 1'
            exit 0 ;;
    esac
done
exit 2
