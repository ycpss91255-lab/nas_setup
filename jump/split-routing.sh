#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
跳板機(閘道)分流路由:實驗室與本機的一般上網走上行(例如手機熱點),
只有公司網段與公司網域解析出的位址走公司側網卡。上行斷線時一般流量直接被拒絕,不會經過公司。

用法(在跳板機上,用 root 執行):
  sudo bash split-routing.sh here    --config 檔案 [--takeover] [--dry-run]
  sudo bash split-routing.sh check   --config 檔案
  sudo bash split-routing.sh confirm [--config 檔案]
  sudo bash split-routing.sh remove  --config 檔案 [--full] [--dry-run]
  bash split-routing.sh      render  --config 檔案 --out 目錄 [--lab-if 網卡]

  here      檢查、備份、安裝並套用;先排好自動還原計時器(ROLLBACK_MIN 分鐘),任一檢查失敗立刻還原
  check     唯讀檢查,逐項印出 OK/NG,有 NG 時結束碼非零
  confirm   驗證通過後執行:取消自動還原計時器,開機時啟用
  remove    還原;預設保留 lab_egress(公司側只出公司),--full 才移除
  render    只產生檔案到目錄(檢查用)
  load      給 lab-split.service 與 NetworkManager dispatcher 用:依 MAC 找實驗室網卡並載入 lab_split
  uplink-check  檢查上行網段有沒有和公司、實驗室網段重疊

  --config  設定檔,格式見 split-routing.conf.example
  --dry-run 只顯示會做什麼,不修改
  --takeover 接手手動安裝的舊版:舊檔移到 /var/lib/lab-split/legacy-<時間>
TXT
    exit "${1:-1}"
}

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/setup.sh"

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)    parse "$@"; load_config; cmd_here ;;
    check)   parse "$@"; load_config; cmd_check ;;
    remove)  parse "$@"; load_config; cmd_remove ;;
    confirm) parse "$@"; cmd_confirm ;;
    load)    parse "$@"; load_config; split_load ;;
    uplink-check) parse "$@"; load_config; uplink_overlap ;;
    render)
        parse "$@"; load_config
        [ -n "$OUT" ] || die "要給 --out"
        render_all "$OUT" "$LAB_IF"
        log "已產生到 $OUT" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
