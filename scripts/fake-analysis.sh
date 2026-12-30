#!/usr/bin/env bash
# fake-analysis.sh：只用於測試，模擬客戶的分析軟體。讀進貨區（WORK）的批次 → 產生 summary.tsv → 建立完成檔
# 取回與核對由 batch-fetch.sh 負責。結束碼：0 完成或沒有新批次；20 失敗；30 已有分析在執行
set -uo pipefail
export LC_ALL=C
CONF=${WGS_CONF:-/etc/wgs-analysis.conf}
# shellcheck source=/dev/null
source "$CONF" || exit 20
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }

DONE=${ANALYSIS_DONE:-RUN_COMPLETE}
mkdir -p "$WORK" "$OUT" || exit 20
exec 9>"$OUT/.lock" || exit 20
flock -n 9 || { log "已有分析在執行，本次結束"; exit 30; }

run_batch() {
  local x line tmp=$OUT/.$b.tmp
  [[ -f $OUT/$b/$DONE ]] && return 0
  log "$b 開始處理"
  rm -rf -- "$tmp" "${OUT:?}/$b"   # 只清掉本機上次沒做完的成果
  mkdir "$tmp" || return 20
  printf 'file\tsize\tsha256\n' > "$tmp/summary.tsv"
  while IFS= read -r line; do
    x=${line:66}
    printf '%s\t%s\t%s\n' "$x" "$(stat -c %s "$WORK/$b/$x")" "${line:0:64}" >> "$tmp/summary.tsv" || return 20
    [[ ${WGS_FAIL_TEST:-0} == 1 ]] && { log "$b 失敗：模擬分析中途失敗"; return 20; }
  done < "$WORK/$b/MANIFEST.sha256"
  mv "$tmp" "$OUT/$b" && date '+%FT%T%z' > "$OUT/$b/$DONE" || return 20
  log "$b 處理完成"
}

worst=0
shopt -s nullglob
for path in "$WORK"/*/; do   # 取回中的 .incoming 是隱藏資料夾，不會被掃到
  b=$(basename "$path")
  [[ $b =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
  run_batch < /dev/null || worst=20
done
exit "$worst"
