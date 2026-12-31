#!/usr/bin/env bash
# batch-sync.sh：確認批次靜止 → rsync 到掛載的 NAS 空間 → 從 NAS 讀回比對 → 最後才放完成標記
# 用法：batch-sync.sh [all|send|verify|mark] [批次名稱]
# RUN_DEPTH 大於 1 時，批次名稱是各層資料夾用 __ 接起來，例如 exp1/s1/run1 → exp1__s1__run1
# 結束碼：0 完成或沒有待傳批次；10 尚未就緒；20 失敗；30 已有同步在執行
# 不刪除任何批次資料；只會清掉自己上次中斷時留在 .wgs-tmp 的暫存檔。
set -uo pipefail
export LC_ALL=C
CONF=${WGS_CONF:-/etc/wgs-sync.conf}
# shellcheck source=/dev/null
source "$CONF" || exit 20
# shellcheck source=/dev/null
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/wgs-nas.sh" || exit 20

MODE=${1:-all}
ONLY=${2:-}
TMP=$NAS_MOUNT/.wgs-tmp
RS=(rsync -rt --omit-dir-times --whole-file --temp-dir="$TMP")
[[ -n ${NAS_CHMOD:-} ]] && RS+=(--chmod="$NAS_CHMOD")

snapshot() { (cd "$1" && find . -type f -printf '%P\t%s\t%T@\n' | sort); }
sha_of() { sha256sum < "$1" | cut -d' ' -f1; }

case $MODE in all|send|verify|mark) ;; *) echo "用法：$0 [all|send|verify|mark] [批次名稱]" >&2; exit 20 ;; esac
[[ $MODE == all || -n $ONLY ]] || { echo "$MODE 必須指定批次名稱" >&2; exit 20; }
[[ $EUID -eq 0 ]] || { echo "請用 root 執行，否則看不到其他帳號開啟的檔案" >&2; exit 20; }
mkdir -p "$STATE_DIR" || exit 20
[[ -d $SRC_ROOT ]] || { log "失敗：找不到來源 $SRC_ROOT"; exit 20; }
SRC_REAL=$(realpath "$SRC_ROOT") || exit 20
exec 9>"$STATE_DIR/lock" || exit 20
flock -n 9 || { log "已有同步在執行，本次結束"; exit 30; }
CANARY=$(realpath "$STATE_DIR")/canary
exec 8>"$CANARY" || exit 20   # 自己開著的檔案，用來確認「開啟檢查」真的有效
start_watch

# 0 沒有人開啟；1 有人開啟；2 檢查本身失效
check_open() {
  local list
  list=$(find /proc/[0-9]*/fd \( -lname "$CANARY" -o -lname "$1/*" \) -printf '%l\n' 2>/dev/null)
  grep -qxF "$CANARY" <<< "$list" || return 2
  grep -qvxF "$CANARY" <<< "$list" && return 1
  return 0
}

# 關卡 1：檔案已靜止。DONE_FILE 可用 * 代表會變的部分，例如 final_summary_*.txt；只看批次資料夾的最上層
check_ready() {
  local dir=$1 before now i skip=()
  if [[ -n $DONE_FILE ]]; then
    [[ -n $(find "$dir" -maxdepth 1 -type f -name "$DONE_FILE" -print -quit) ]] || { log "$b 尚未就緒：沒有完成檔 $DONE_FILE"; return 10; }
  elif [[ -n $(find "$dir" \( -mmin "-$QUIET_MINUTES" -o -cmin "-$QUIET_MINUTES" \) -print -quit) ]]; then
    log "$b 尚未就緒：最近 $QUIET_MINUTES 分鐘內仍有變動"; return 10
  fi
  [[ ! -e $dir/_COMPLETE && ! -e $dir/MANIFEST.sha256 ]] || { log "$b 失敗：來源不可有 _COMPLETE 或 MANIFEST.sha256"; return 20; }
  [[ -z $(find "$dir" ! -type f ! -type d -print -quit) ]] || { log "$b 失敗：含有捷徑或特殊檔案，需人工處理"; return 20; }
  [[ -z $(find "$dir" \( -name $'*\n*' -o -name '*\\*' \) -print -quit) ]] || { log "$b 失敗：檔名含有換行或反斜線，需人工處理"; return 20; }
  [[ -z $DONE_FILE ]] || skip=(! -name "$DONE_FILE")   # 只有完成檔、沒有資料，不算就緒
  [[ -n $(find "$dir" -mindepth 2 -type f -print -quit) || -n $(find "$dir" -maxdepth 1 -type f ${skip[@]+"${skip[@]}"} -print -quit) ]] || { log "$b 尚未就緒：沒有資料檔"; return 10; }
  before=$(snapshot "$dir") || { log "$b 失敗：無法讀取來源"; return 20; }
  for ((i = 1; i <= STABLE_CHECKS; i++)); do
    check_open "$dir"
    case $? in
      1) log "$b 尚未就緒：檔案仍被程式開啟"; return 10 ;;
      2) log "$b 失敗：無法檢查檔案是否被開啟"; return 20 ;;
    esac
    now=$(snapshot "$dir") || { log "$b 失敗：無法讀取來源"; return 20; }
    [[ $now == "$before" ]] || { log "$b 尚未就緒：檔案仍在變動"; return 10; }
    ((i < STABLE_CHECKS)) && sleep "$STABLE_INTERVAL"
  done
  log "$b 已靜止：連續 $STABLE_CHECKS 次檢查都沒有變動"
}

# 建立 SHA-256 清單；來源沒變就沿用，避免大檔每次重算
make_manifest() {
  local dir=$1
  snapshot "$dir" > "$st.snap.new" || return 20
  if [[ -s $st.sha256 ]] && cmp -s "$st.snap" "$st.snap.new"; then return 0; fi
  log "$b 建立 SHA-256 清單"
  if ! (cd "$dir" && find . -type f -printf '%P\0' | sort -z | xargs -0 sha256sum --) > "$st.sha256.new"; then
    log "$b 失敗：無法建立 SHA-256 清單"; return 20
  fi
  sync "$st.sha256.new" "$st.snap.new" || return 20   # 先寫進硬碟，斷電才不會留下半份清單
  mv "$st.sha256.new" "$st.sha256" && mv "$st.snap.new" "$st.snap" || return 20
}

# 記下「這批已完成」。先寫進硬碟再改名，斷電才不會留下半份紀錄
save_done() { cp "$st.snap" "$st.done.new" && sync "$st.done.new" && mv "$st.done.new" "$st.done"; }

# 關卡 2：傳送
do_send() {
  local dir=$1 rc
  rm -f "$st.verified"
  make_manifest "$dir" || return 20
  nas_ready || return 20
  # 執行鎖保證沒有其他同步，所以下面清掉的都是自己上次中斷留下的暫存檔
  mkdir -p "$TMP" && find "$TMP" -mindepth 1 -maxdepth 1 -type f -delete || { log "$b 失敗：NAS 無法寫入"; return 20; }
  space_ok "$dir" "$NAS_MOUNT/$b" "$NAS_MOUNT" || { log "$b 失敗：NAS 空間不足，沒有開始傳送"; return 20; }
  log "$b 開始傳送（$(speed "$BWLIMIT")）"
  "${RS[@]}" --stats --bwlimit="$BWLIMIT" "$dir/" "$NAS_MOUNT/$b/" >> "$LOG_FILE" 2>&1; rc=$?
  if ((rc == 0)) && [[ -s $st.bad ]]; then
    log "$b 重傳上次比對不一致的檔案"
    tr '\n' '\0' < "$st.bad" | "${RS[@]}" --ignore-times --bwlimit="$BWLIMIT" --from0 --files-from=- "$dir/" "$NAS_MOUNT/$b/" >> "$LOG_FILE" 2>&1; rc=$?
  fi
  ((rc == 0)) || { log "$b 失敗：傳送中斷，rsync 結束碼 $rc"; return 20; }
  log "$b 傳送完成"
}

# 關卡 3：從 NAS 讀回每個檔案比對 SHA-256，再比對檔案清單
do_verify() {
  local dir=$1 line f x prune=()
  rm -f "$st.verified"
  [[ -s $st.sha256 ]] || { log "$b 失敗：沒有 SHA-256 清單，請先執行 send"; return 20; }
  nas_ready || return 20
  log "$b 開始從 NAS 讀回比對（$(speed "$READ_LIMIT")）"
  : > "$st.bad.new"
  while IFS= read -r line; do
    f=${line:66}
    [[ $(nas_sha "$NAS_MOUNT/$b/$f") == "${line:0:64}" ]] || printf '%s\n' "$f" >> "$st.bad.new"
  done < "$st.sha256"
  nas_ready || return 20
  mv "$st.bad.new" "$st.bad" || return 20
  if [[ -s $st.bad ]]; then
    log "$b 失敗：內容不一致或讀不到：$(head -n 3 "$st.bad" | tr '\n' ';')"; return 20
  fi
  for x in "${NAS_EXCLUDES[@]}"; do prune+=(-name "$x" -prune -o); done
  if ! (cd "$NAS_MOUNT/$b" && find . ${prune[@]+"${prune[@]}"} ! -type d ! -path ./_COMPLETE ! -path ./MANIFEST.sha256 -printf '%P\n' | sort) > "$st.remote"; then
    log "$b 失敗：無法取得 NAS 檔案清單"; return 20
  fi
  (cd "$dir" && find . -type f -printf '%P\n' | sort) > "$st.local"
  if ! diff "$st.local" "$st.remote" >> "$LOG_FILE"; then
    log "$b 失敗：NAS 多出或缺少檔案，差異見 $LOG_FILE"; return 20
  fi
  sha_of "$st.sha256" > "$st.verified"
  log "$b 比對一致"
}

# 關卡 4：先放清單並確認，成功後才放完成標記
do_mark() {
  local dir=$1 sum
  sum=$(sha_of "$st.sha256") || return 20
  [[ -s $st.verified && $(< "$st.verified") == "$sum" ]] || { log "$b 失敗：尚未通過比對，不可放標記"; return 20; }
  if ! cmp -s <(snapshot "$dir") "$st.snap"; then
    rm -f "$st.verified"; log "$b 失敗：傳送期間來源有變動，不放標記"; return 20
  fi
  nas_ready || return 20
  "${RS[@]}" --ignore-times "$st.sha256" "$NAS_MOUNT/$b/MANIFEST.sha256" >> "$LOG_FILE" 2>&1 || { log "$b 失敗：清單寫入失敗"; return 20; }
  [[ $(nas_sha "$NAS_MOUNT/$b/MANIFEST.sha256") == "$sum" ]] || { log "$b 失敗：NAS 上的清單不正確"; return 20; }
  printf 'batch=%s\nmanifest_sha256=%s\ncompleted_at=%s\n' "$b" "$sum" "$(date '+%FT%T%z')" > "$st.complete" || return 20
  "${RS[@]}" --ignore-times "$st.complete" "$NAS_MOUNT/$b/_COMPLETE" >> "$LOG_FILE" 2>&1 || { log "$b 失敗：完成標記寫入失敗"; return 20; }
  save_done || return 20
  log "$b 完成：已放完成標記"
}

# 整批都是起始日期以前的舊資料。指定批次名稱時一律照傳；讀不到就當作不是舊資料，交給後面的檢查
too_old() {
  local hit
  [[ -n $SINCE && -z $ONLY ]] || return 1
  hit=$(find "$1" -type f -newermt "$SINCE" -print -quit) || return 1
  [[ -z $hit ]]
}

run_batch() {
  local dir=$1
  st=$STATE_DIR/$b
  case $MODE in verify) do_verify "$dir"; return ;; mark) do_mark "$dir"; return ;; esac
  if [[ -e $st.done ]]; then
    if cmp -s <(snapshot "$dir") "$st.done"; then
      [[ -n $ONLY ]] && log "$b 先前已完成，本次沒有傳送"
      return 0
    fi
    log "$b 異常：完成後來源又有變動，不覆蓋 NAS，需人工處理"; return 20
  fi
  if too_old "$dir"; then
    [[ -e $st.old && $(< "$st.old") == "$SINCE" ]] || { log "$b 沒有 $SINCE 以後的檔案，不傳送。要傳請執行 batch-sync.sh all $b"; printf '%s\n' "$SINCE" > "$st.old"; }
    return 0
  fi
  check_ready "$dir" || return
  nas_ready || return 20
  nas_has "$NAS_MOUNT/$b/_COMPLETE"
  case $? in
    0) log "$b NAS 已有完成標記，但本機沒有紀錄，改為只比對"
       make_manifest "$dir" && do_verify "$dir" && save_done && return 0
       log "$b 失敗：已有標記的批次不會自動重傳，需人工處理"; return 20 ;;
    2) log "$b 失敗：無法確認 NAS 上有沒有完成標記"; return 20 ;;
  esac
  do_send "$dir" || return
  [[ $MODE == send ]] && return 0
  do_verify "$dir" && do_mark "$dir"
}

# 完成檔出現在別層，多半是 RUN_DEPTH 設錯。只提醒，同樣的內容不重複寫
hint_depth() {
  local hit
  [[ -n $DONE_FILE && $MODE == all && -z $ONLY ]] || return 0
  hit=$({ find "$SRC_REAL" -mindepth 1 -maxdepth "$RUN_DEPTH" -type f -name "$DONE_FILE"
    find "$SRC_REAL" -mindepth $((RUN_DEPTH + 2)) -maxdepth $((RUN_DEPTH + 4)) -type f -name "$DONE_FILE"; } 2> /dev/null | sort | head -n 1)
  [[ $hit != "$(cat "$STATE_DIR/depth.hint" 2> /dev/null)" ]] || return 0
  printf '%s\n' "$hit" > "$STATE_DIR/depth.hint"
  [[ -z $hit ]] || log "注意：完成檔不在第 $RUN_DEPTH 層的批次資料夾裡，請檢查 RUN_DEPTH：$hit"
}

# 記下這批為什麼還沒完成，給 setting.sh status 顯示。完成就清掉
save_reason() {
  [[ $MODE == all ]] || return 0
  if (($1 == 0)); then rm -f "$st.last"; else printf '%s\n' "$1" "${LAST_LOG#"$b "}" > "$st.last"; fi
}

worst=0; seen='|'
RUN_DEPTH=${RUN_DEPTH:-1}
[[ $RUN_DEPTH =~ ^[1-5]$ ]] || { log "失敗：RUN_DEPTH 要是 1 到 5"; exit 20; }
[[ $RUN_DEPTH == 1 || -n $DONE_FILE ]] || { log "失敗：RUN_DEPTH 大於 1 時一定要設定 DONE_FILE"; exit 20; }
SINCE=${SINCE:-}
[[ -z $SINCE || $(date -d "$SINCE" +%F 2> /dev/null) == "$SINCE" ]] || { log "失敗：SINCE 日期不對（${SINCE}）"; exit 20; }
hint_depth
shopt -s nullglob
paths=("$SRC_REAL"/*/)
for ((d = 1; d < RUN_DEPTH; d++)); do
  next=(); for path in ${paths[@]+"${paths[@]}"}; do next+=("$path"*/); done
  paths=(${next[@]+"${next[@]}"})
done
for path in ${paths[@]+"${paths[@]}"}; do
  path=${path%/}
  b=${path#"$SRC_REAL"/}; b=${b//\//__}
  [[ -z $ONLY || $b == "$ONLY" ]] || continue
  found=1
  if [[ ! $b =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then log "失敗：批次名稱只能用英數字、點、底線、減號：$b"; worst=20; continue; fi
  ((${#b} <= 200)) || { log "失敗：批次名稱超過 200 個字：$b"; worst=20; continue; }
  [[ $seen != *"|$b|"* ]] || { log "失敗：兩個資料夾會變成同一個批次名稱：$b"; worst=20; continue; }
  seen+="$b|"
  LAST_LOG=
  run_batch "$path"; rc=$?
  ((rc == 0 || rc == 10)) || rc=20
  save_reason "$rc"
  ((rc > worst)) && worst=$rc
done
[[ -z $ONLY || -n ${found:-} ]] || { log "失敗：找不到批次 $ONLY"; exit 20; }
exit "$worst"
