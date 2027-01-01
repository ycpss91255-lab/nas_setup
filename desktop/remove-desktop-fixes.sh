#!/usr/bin/env bash
set -euo pipefail

DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

usage() {
    cat <<'USAGE'
移除 install-desktop-fixes.sh 套用的桌面雜訊修正,還原成原本的狀態:
刪除 drop-in 與設定檔(內容和 repo 不同的保留不刪)、unmask spice-vdagent、
重新載入 fusermount3 的 AppArmor profile、刪除補建的 malcontent 系統帳號
(malcontent 套件自己有提供帳號時不刪)、pam-auth-update --remove greeter-dynamic-users。
說明見 desktop/README.md。

在你自己的電腦上執行(先顯示每台要移除的項目,輸入 y 後才動,多台時同時移除):
  bash remove-desktop-fixes.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
在目標機器上直接執行:
  sudo bash remove-desktop-fixes.sh here

  --hosts-file FILE   機器清單,每行「名稱 [SSH 目標]」,可重複
  --jobs N            多台時同時執行的上限,1 到 50,預設 10
  --yes, -y    跳過最後的確認
  -h, --help   顯示這份說明
USAGE
    exit "${1:-1}"
}

case "${1:-}" in
    -h|--help) usage 0 ;;
    "") usage 1 ;;
    here) shift; exec bash "$DIR/install-desktop-fixes.sh" remove "$@" ;;
esac
exec bash "$DIR/install-desktop-fixes.sh" --remove "$@"
