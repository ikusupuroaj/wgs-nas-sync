#!/usr/bin/env bash
# batch-fetch.sh：HPE 從掛載的空間 1 取回有完成標記的批次 → 核對 → 通過才放進進貨區（WORK）
# 用法：batch-fetch.sh [all]          取回所有新批次
#       batch-fetch.sh retry 批次名稱  核對失敗的批次，清掉暫存後重新取回
# 結束碼：0 完成或沒有新批次；20 失敗；30 已有取回在執行
# 取回中的資料放在 WORK/.incoming，所以 WORK 裡看得到的批次都已核對過。不會刪除或覆蓋 WORK 裡的批次
set -uo pipefail
export LC_ALL=C
CONF=${WGS_CONF:-/etc/wgs-fetch.conf}
# shellcheck source=/dev/null
source "$CONF" || exit 20
# shellcheck source=/dev/null
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/wgs-nas.sh" || exit 20

MODE=${1:-all}
ONLY=${2:-}
NAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
IN=$WORK/.incoming
case $MODE in
  all) [[ -z $ONLY ]] ;;
  retry) [[ $ONLY =~ $NAME ]] ;;
  *) false ;;
esac || { echo "用法：$0 [all] 或 $0 retry 批次名稱" >&2; exit 20; }
[[ $EUID -eq 0 ]] || { echo "請用 root 執行" >&2; exit 20; }

mkdir -p "$STATE_DIR" "$IN" "$WORK/.tmp" || exit 20
exec 9>"$STATE_DIR/lock" || exit 20
flock -n 9 || { log "已有取回在執行，本次結束"; exit 30; }
find "$WORK/.tmp" -mindepth 1 -maxdepth 1 -type f -delete   # 上次中斷留下的本機暫存檔
start_watch

# 核對一個資料夾：清單對得上完成標記、每個檔案內容正確、沒有多檔或少檔
check_copy() {
  local want have
  want=$(sed -n 's/^manifest_sha256=//p' "$1/_COMPLETE")
  have=$(sha256sum < "$1/MANIFEST.sha256" | cut -d' ' -f1) || return 1
  [[ -n $want && $want == "$have" ]] || { log "$b 清單與完成標記不符"; return 1; }
  (cd "$1" && sha256sum -c --strict --quiet MANIFEST.sha256) >> "$LOG_FILE" 2>&1 || { log "$b 檔案內容不符或缺檔"; return 1; }
  diff <(sed -E 's/^[0-9a-f]{64}  //' "$1/MANIFEST.sha256" | sort) \
       <(cd "$1" && find . -type f ! -path ./MANIFEST.sha256 ! -path ./_COMPLETE -printf '%P\n' | sort) \
       >> "$LOG_FILE" || { log "$b 有清單以外的檔案"; return 1; }
}

finish() { date '+%FT%T%z' > "$STATE_DIR/$b.done" && sync -f "$STATE_DIR" || { log "$b 失敗：無法寫入完成紀錄"; return 20; }; }
fail_check() { touch "$STATE_DIR/$b.failed"; log "$b 失敗：核對不通過，沒有放進進貨區。$1"; return 20; }

run_batch() {
  local rc x ex=()
  [[ -e $STATE_DIR/$b.done ]] && return 0   # 取回過就不再取，分析完把原始資料移走也沒關係
  [[ -e $STATE_DIR/$b.failed ]] && { log "$b 先前核對失敗，等待人工處理（batch-fetch.sh retry ${b}）"; return 20; }
  if [[ -e $WORK/$b ]]; then   # 上次剛放好就斷電，或有人自己放的
    check_copy "$WORK/$b" || { fail_check "$WORK/$b 已有同名資料夾，請先確認並移走"; return 20; }
    finish || return 20
    log "$b 進貨區已有這一批，核對一致"; return 0
  fi
  nas_ready || return 20
  nas_has "$NAS_MOUNT/$b/_COMPLETE"
  case $? in
    1) log "$b 還沒有完成標記，不取回"; return 0 ;;
    2) log "$b 失敗：無法讀取完成標記"; return 20 ;;
  esac
  for x in "${NAS_EXCLUDES[@]}"; do ex+=(--exclude="$x"); done
  space_ok "$NAS_MOUNT/$b" "$IN/$b" "$WORK" || { log "$b 失敗：本機空間不足，沒有開始取回"; return 20; }
  log "$b 開始取回（$(speed "$READ_LIMIT")）"
  rsync -rt --whole-file --stats --bwlimit="$READ_LIMIT" --temp-dir="$WORK/.tmp" ${ex[@]+"${ex[@]}"} "$NAS_MOUNT/$b/" "$IN/$b/" >> "$LOG_FILE" 2>&1; rc=$?
  ((rc == 0)) || { log "$b 失敗：取回中斷，rsync 結束碼 $rc"; return 20; }
  log "$b 取回完成，開始核對"
  check_copy "$IN/$b" || { fail_check "確認 NAS 正常後，執行 batch-fetch.sh retry $b"; return 20; }
  sync -f "$IN" && mv -T "$IN/$b" "$WORK/$b" || { log "$b 失敗：無法放進進貨區"; return 20; }
  finish || return 20
  log "$b 核對一致，已放進 $WORK/${b}，可以開始分析"
}

if [[ $MODE == retry ]]; then
  b=$ONLY
  [[ -e $STATE_DIR/$b.failed ]] || { log "$b 沒有核對失敗的紀錄，不需要 retry"; exit 20; }
  [[ ! -e $WORK/$b ]] || { log "$b 失敗：$WORK/$b 已有同名資料夾，請先確認並移走"; exit 20; }
  rm -rf -- "${IN:?}/$b" && rm -f "$STATE_DIR/$b.failed" || exit 20   # 只清掉自己取回的暫存
fi

nas_ready || exit 20
list=$(find "$NAS_MOUNT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort) || { log "失敗：無法讀取空間 1"; exit 20; }
[[ $MODE == retry ]] || rm -f "$STATE_DIR"/*.last   # 舊的失敗原因，下面會重新記錄
worst=0
while IFS= read -r b; do
  [[ $b =~ $NAME && ( -z $ONLY || $b == "$ONLY" ) ]] || continue
  found=1
  LAST_LOG=
  # 失敗原因記在 .last，給 setting.sh status 顯示。成功就清掉
  if run_batch < /dev/null; then rm -f "$STATE_DIR/$b.last"
  else worst=20; printf '20\n%s\n' "${LAST_LOG#"$b "}" > "$STATE_DIR/$b.last"; fi
done <<< "$list"
[[ -z $ONLY || -n ${found:-} ]] || { log "失敗：NAS 上找不到批次 $ONLY"; exit 20; }
exit "$worst"
