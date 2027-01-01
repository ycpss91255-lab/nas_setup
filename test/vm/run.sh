#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
UBUNTU="${UBUNTU:-26.04}"
CACHE="${VM_CACHE:-$HOME/.cache/nas-setup-vm}"
IMAGE=nas-setup-vm-test
[ -e /dev/kvm ] || { echo "沒有 /dev/kvm,不能跑虛擬機測試" >&2; exit 1; }
if [ $# -eq 0 ]; then
    mapfile -t cases < <(find test/vm/cases -name '*.sh' -printf '%f\n' | sed 's/\.sh$//' | sort)
else
    cases=("$@")
fi
[ ${#cases[@]} -gt 0 ] || { echo "沒有任何虛擬機案例" >&2; exit 1; }
for c in "${cases[@]}"; do
    [ -f "test/vm/cases/$c.sh" ] || { echo "沒有這個測試:$c" >&2; exit 1; }
done
mkdir -p "$CACHE"
docker build -q -t "$IMAGE" test/vm >/dev/null
docker run --rm --device /dev/kvm --tmpfs /run -v "$PWD:/repo:ro" -v "$CACHE:/cache" -e "UBUNTU=$UBUNTU" "$IMAGE" \
    timeout -k 10 1080 bash /repo/test/vm/vm.sh "${cases[@]}"
