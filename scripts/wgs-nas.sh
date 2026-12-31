# wgs-nas.sh：batch-sync.sh 與 batch-fetch.sh 共用的 NAS 掛載檢查（由程式載入，不單獨執行）
# 需要設定：NAS_SOURCE（例如 192.0.2.10:/volume1/space1）、NAS_MOUNT、LOG_FILE
# LAST_LOG 是最後寫進日誌的內容，用來記錄每一批沒完成的原因
# 可省略：READ_LIMIT（從 NAS 讀取的速度上限，格式同 BWLIMIT，例如 50m；0 代表不限速）
# 可選設定：RESERVE_GIB（保留空間）、WATCH_SECONDS（幾秒檢查一次 NAS）、WARN_REPEAT（幾秒重複警告一次）

log() { LAST_LOG=$*; printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }

READ_LIMIT=${READ_LIMIT:-50m}
if [[ $READ_LIMIT == 0 ]]; then READ_RATE=0
elif [[ $READ_LIMIT =~ ^([1-9][0-9]{0,5})([kmg])$ ]]; then
  case ${BASH_REMATCH[2]} in k) READ_RATE=1024 ;; m) READ_RATE=1048576 ;; g) READ_RATE=1073741824 ;; esac
  READ_RATE=$((BASH_REMATCH[1] * READ_RATE))   # 每秒幾個位元組
else log "失敗：READ_LIMIT 格式不對（${READ_LIMIT}），要像 50m"; exit 20; fi

speed() { if [[ $1 == 0 ]]; then echo 不限速; else echo "限速 $1"; fi; }

# NAS 的 NFS 服務（2049 埠）有沒有回應，最多等 5 秒
nas_port() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/2049"' "${NAS_SOURCE%%:*}" 2>/dev/null; }

# 掛載點上目前的 NFS 來源；沒有掛載就是空的。只讀 /proc，NAS 斷線也不會卡住
nas_mounted_source() { awk -v m="$NAS_MOUNT" '$2 == m { s = $1; t = $3 } END { if (t ~ /^nfs4?$/) print s }' /proc/self/mounts; }

# 開工前必過：NAS 有回應，而且掛載點上真的是指定的 NAS 空間。否則資料會寫進本機硬碟
nas_ready() {
  local src
  nas_port || { log "失敗：NAS 連不上（${NAS_SOURCE%%:*}）"; return 1; }
  timeout -s KILL 45 stat "$NAS_MOUNT/." > /dev/null 2>&1   # 觸發自動掛載
  src=$(nas_mounted_source)
  [[ $src == "$NAS_SOURCE" ]] || { log "失敗：$NAS_MOUNT 沒有掛載指定的 NAS 空間（目前：${src:-未掛載}）"; return 1; }
}

# 檔案在不在 NAS 上：0 在；1 不在；2 無法判斷
nas_has() {
  local msg
  msg=$(LC_ALL=C stat "$1" 2>&1 > /dev/null) && return 0
  [[ $msg == *"No such file or directory"* ]] && return 1
  return 2
}

# 直接向 NAS 讀檔並計算 SHA-256，不使用本機暫存（O_DIRECT）
nas_sha() { nas_read "$1" 3>&1 | sha256sum | cut -d' ' -f1; }

# 每次讀 16 MiB，讀太快就等一下，讓平均速度不超過 READ_LIMIT。內容送到檔案代號 3
# 一定讀到檔案真正的結尾，不看事先查到的大小，才能發現檔案變長或變短
nas_read() {
  local skip=0 msg n start pause
  while :; do
    start=$(now_us)
    msg=$(dd if="$1" iflag=direct,fullblock bs=4M skip="$skip" count=4 2>&1 >&3) || { printf '%s\n' "$msg" >> "$LOG_FILE"; return 1; }
    [[ ${msg##*$'\n'} =~ ^([0-9]+)\ byte ]] || { log "失敗：無法判斷讀了多少資料"; return 1; }
    n=${BASH_REMATCH[1]}
    if ((READ_RATE > 0 && n > 0)); then
      pause=$((n * 1000000 / READ_RATE - ($(now_us) - start)))
      ((pause > 0)) && sleep "$(printf '%d.%06d' $((pause / 1000000)) $((pause % 1000000)))"
    fi
    ((n == 16777216)) || return 0
    skip=$((skip + 4))
  done
}
now_us() { echo "${EPOCHREALTIME/./}"; }   # 現在時間，單位是百萬分之一秒

# 空間夠不夠：來源資料夾、目的批次資料夾、目的磁碟。扣掉已傳的部分，並保留 RESERVE_GIB
space_ok() {
  local need have avail
  need=$(du -sB1 --apparent-size "$1" | cut -f1)
  have=$(du -sB1 --apparent-size "$2" 2> /dev/null | cut -f1)
  avail=$(df -B1 --output=avail "$3" | tail -n 1)
  [[ -n $need && -n $avail ]] && ((avail > need - ${have:-0} + ${RESERVE_GIB:-1} * 1073741824))
}

# 背景看守：NAS 中途沒回應時寫進日誌。傳輸本身會等待，NAS 恢復後自動接續
nas_watch() {
  exec 8>&- 9>&-
  local ok=$SECONDS down=0 last=0
  while sleep "${WATCH_SECONDS:-30}" > /dev/null 2>&1 && kill -0 "$1" 2> /dev/null; do
    if nas_port; then
      ((down)) && log "NAS 已恢復回應，傳輸會自動接續"
      down=0; ok=$SECONDS
    else
      if ((down == 0 || SECONDS - last >= ${WARN_REPEAT:-600})); then
        log "警告：NAS 沒有回應（距離上次正常約 $((SECONDS - ok)) 秒），等待恢復中，請通知 NAS 管理者"
        last=$SECONDS
      fi
      down=1
    fi
  done
}
start_watch() { nas_watch $$ & WATCH_PID=$!; trap 'kill "$WATCH_PID" 2>/dev/null' EXIT; }
