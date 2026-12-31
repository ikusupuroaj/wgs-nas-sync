#!/usr/bin/env bash
# wgs-notify.sh：由排程執行，檢查傳送與取回有沒有失敗，有問題就寄信或送到 webhook
# 用法：wgs-notify.sh          檢查一次
#       wgs-notify.sh test     寄一則測試通知
# 同一個問題只通知一次，超過 24 小時還沒好才再提醒；恢復正常也會通知
# 結束碼：0 正常；20 通知送不出去（下一輪會再試）
set -uo pipefail
export LC_ALL=C.UTF-8
CONF=${WGS_CONF:-/etc/wgs-notify.conf}
# shellcheck source=/dev/null
source "$CONF" || exit 20
HOST=$(hostname)
FROM=${NOTIFY_FROM:-$NOTIFY_MAIL}   # 沒指定寄件人，就用收件信箱
[[ $EUID -eq 0 ]] || { echo "請用 root 執行" >&2; exit 20; }
mkdir -p "$STATE_DIR" || exit 20
exec 9>"$STATE_DIR/lock" || exit 20
[[ ${1:-} == test ]] || flock -n 9 || exit 0   # 測試通知不用等檢查跑完，否則會沒寄出卻回報成功
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }

to_json() {   # 把文字變成 {"text": "..."}
  local t
  t=$(tr -d '\000-\010\013-\037' <<< "$1")
  t=${t//\\/\\\\}; t=${t//\"/\\\"}; t=${t//$'\t'/ }; t=${t//$'\n'/\\n}
  printf '{"text":"%s"}' "$t"
}

# 網址放在設定檔代號裡，不會出現在程式清單。錯誤訊息只記結束碼，不記網址
send_url() { to_json "$1" | curl -fsS --max-time 20 -o /dev/null -K <(printf 'url = "%s"\n' "$NOTIFY_URL") -H 'Content-Type: application/json' --data-binary @- 2> /dev/null; }
send_mail() {
  { printf 'From: <%s>\nTo: <%s>\nSubject: [wgs] %s %s\nDate: %s\n' "$FROM" "$NOTIFY_MAIL" "$HOST" "$2" "$(date -R)"
    printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n'
    base64 <<< "$1"
  } | curl -sS --crlf --max-time 60 --url "smtp://$SMTP_SERVER" --mail-from "$FROM" --mail-rcpt "$NOTIFY_MAIL" -T - > /dev/null 2>&1
}
# 內容、英文主旨。只要有一個管道送到就算成功
send() {
  local rc sent=1
  FAILED=
  if [[ -n $NOTIFY_URL ]]; then send_url "$1"; rc=$?; if ((rc == 0)); then sent=0; else FAILED=1; log "失敗：webhook 送不出去（curl 結束碼 ${rc}）"; fi; fi
  if [[ -n $NOTIFY_MAIL ]]; then send_mail "$1" "$2"; rc=$?; if ((rc == 0)); then sent=0; else FAILED=1; log "失敗：信寄不出去（curl 結束碼 ${rc}）"; fi; fi
  return "$sent"
}

show() { systemctl show -p "$2" "$1.service" | cut -d= -f2-; }

# 判斷一個服務目前的問題，寫進 KEY。空白是正常；回傳 1 代表這次無法判斷，維持原狀
problem() {
  local since state result nas
  since=$(show "$1" ExecMainStartTimestamp | awk '{ print $2, $3 }')
  [[ $since == ????-??-??\ * ]] || return 1   # 開機後還沒跑過
  state=$(show "$1" ActiveState)
  # 日誌每週換新檔，剛換過時原因還在前一個檔（.1），所以兩個都看
  nas=$(tail -qn 2000 "$2.1" "$2" 2> /dev/null | tr -d '\000' | awk -v s="$since" 'substr($0, 1, 19) >= s && /警告：NAS 沒有回應/ { d = 1 } substr($0, 1, 19) >= s && /NAS 已恢復回應/ { d = 0 } END { print d + 0 }')
  if [[ $state == activating ]]; then
    if [[ $nas == 1 ]]; then KEY="NAS 沒有回應，傳輸停住等待中。請通知 NAS 管理者"; return 0; fi
    [[ $3 == "NAS 沒有回應"* ]] && { KEY=; return 0; }
    return 1
  fi
  result=$(show "$1" Result)
  if [[ $result == success ]]; then
    [[ $(show "$1" ExecMainStatus) != 30 ]] || return 1   # 撞到手動執行，沒有真的跑
    KEY=; return 0
  fi
  KEY=$(tail -qn 2000 "$2.1" "$2" 2> /dev/null | tr -d '\000' | awk -v s="$since" 'substr($0, 1, 10) ~ /^[0-9]+-[0-9]+-[0-9]+$/ && substr($0, 1, 19) >= s && /失敗|異常/ { print substr($0, 21) }' | head -n 10)
  KEY=${KEY:-程式沒有正常結束（${result}），日誌沒有寫原因}
}

check_one() {   # 服務、中文名稱、日誌
  local f=$STATE_DIR/$1 old='' KEY='' now age
  [[ ! -e $f ]] || old=$(< "$f")
  problem "$1" "$3" "$old" || KEY=$old
  now=$(date '+%F %T')
  if [[ -z $KEY ]]; then
    [[ -n $old ]] || return 0
    send "【恢復】$HOST 的$2已恢復正常（${now}）" RECOVERED && rm -f "$f" || return 20
    log "$1 已通知恢復"; return 0
  fi
  if [[ $KEY == "$old" ]]; then
    age=$(($(date +%s) - $(stat -c %Y "$f")))
    ((age >= 86400)) || return 0
  fi
  send "【失敗】$HOST 的$2有問題（${now}）
$KEY
完整日誌：$3" FAILED || return 20
  printf '%s\n' "$KEY" > "$f" || return 20
  log "$1 已通知失敗"
}

if [[ ${1:-} == test ]]; then
  send "【測試】這是 $HOST 送出的測試通知，看到就代表設定正確" TEST && [[ -z $FAILED ]] || exit 20
  log "測試通知已送出"; exit 0
fi
[[ $# -eq 0 ]] || { echo "用法：$0 [test]" >&2; exit 20; }
worst=0
check_one wgs-sync 傳送 /var/log/wgs-sync.log || worst=20
[[ $ROLE != hpe ]] || check_one wgs-fetch 取回 /var/log/wgs-fetch.log || worst=20
exit "$worst"
