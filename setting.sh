#!/usr/bin/env bash
# setting.sh：編輯設定、掛載 NAS、安裝同步程式、開關排程。P2i 與 HPE 各執行一次
# 用法：sudo bash setting.sh [edit|mount|install|enable|disable|status|notify-test|uninstall]    不加參數會顯示選單
# 建議放在 /opt/wgs-kit。也可以放別的地方：這支檔案在哪裡，程式就從哪裡執行
#       bash setting.sh help                                              每個參數的說明
#       sudo bash setting.sh set NAS_IP=192.168.1.50 BWLIMIT=30m           一行改值
set -uo pipefail
export LC_ALL=C.UTF-8
VERSION=2026.12.30.1
HERE=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)
PROG=$HERE/scripts
ETC=/etc; BIN=/usr/local/bin; LIB=/usr/local/lib; MOUNTS=/proc/self/mounts
GATE=/mnt/wgs   # 大門：NAS 空間都掛在這裡面，只有 root（含 sudo）能進入
B='# wgs-kit BEGIN（由 setting.sh 管理，不要手動修改）'; E='# wgs-kit END'

die() { echo "停止：$*" >&2; exit 1; }
ok() { echo "完成：$*"; }

# ── 變數的預設值。實際值用 edit 修改，存在 /etc/wgs-kit.conf ──
defaults() {
  ROLE=p2i                       # 這台是 p2i 還是 hpe
  NAS_IP=                        # NAS 的固定 IP
  SPACE1=/volume1/space1         # NAS 空間 1 的 NFS 路徑（原始資料）
  SPACE2=/volume1/space2         # NAS 空間 2 的 NFS 路徑（分析成果）
  MOUNT1=/mnt/wgs/space1         # 空間 1 掛載到本機哪裡
  MOUNT2=/mnt/wgs/space2         # 空間 2 掛載到本機哪裡
  RUNS=/data/runs                # P2i：定序資料的資料夾
  RUN_DEPTH=1                    # P2i：每次定序的資料夾在 RUNS 底下第幾層
  RESULTS=/data/results          # HPE：分析成果的資料夾
  WORK=/data/work                # HPE：從空間 1 取回的原始資料
  DONE_FILE=                     # 完成檔名稱；空白代表改看 QUIET_MINUTES
  SINCE=                         # 只傳這天以後的資料；空白代表全部都傳
  EVERY=15                       # 上一輪結束後，幾分鐘再檢查一次
  BWLIMIT=50m                    # 傳到 NAS 的速度上限，50m 約為每秒 50 MiB
  READ_LIMIT=50m                 # 從 NAS 讀取的速度上限（讀回比對、HPE 取回）
  NOTIFY_URL=                    # 失敗時通知的 webhook 網址
  NOTIFY_MAIL=                   # 失敗時通知的信箱
  SMTP_SERVER=                   # 寄信用的內部郵件主機
  NOTIFY_FROM=                   # 通知信的寄件人；空白代表用收件信箱
  FAKE=n                         # 安裝模擬程式，只能用在測試機
  QUIET_MINUTES=60               # 沒有完成檔時，幾分鐘沒變動才算寫完
  STABLE_CHECKS=3                # 靜止檢查幾次
  STABLE_INTERVAL=10             # 每次檢查間隔幾秒
  RESERVE_GIB=1                  # 磁碟至少保留多少 GiB
  WATCH_SECONDS=30               # 傳輸中幾秒檢查一次 NAS
  WARN_REPEAT=600                # NAS 沒回應時，幾秒重複警告一次
  NAS_CHMOD=D0750,F0640          # 存到 NAS 的權限；空白代表由 NAS 決定
  NFS_EXTRA=                     # 額外的掛載選項，例如 nosharecache
}
VARS=(ROLE NAS_IP SPACE1 SPACE2 MOUNT1 MOUNT2 RUNS RUN_DEPTH RESULTS WORK DONE_FILE SINCE EVERY BWLIMIT READ_LIMIT NOTIFY_URL NOTIFY_MAIL SMTP_SERVER NOTIFY_FROM FAKE QUIET_MINUTES
  STABLE_CHECKS STABLE_INTERVAL RESERVE_GIB WATCH_SECONDS WARN_REPEAT NAS_CHMOD NFS_EXTRA)

# 每個設定的說明與範例
about() {
  case $1 in
    ROLE) TEXT="這台是哪一台";
      DETAIL="決定這台要掛載哪些空間、把資料送去哪裡。p2i 是定序端，hpe 是分析端"
      SAMPLE="p2i 或 hpe" ;;
    NAS_IP) TEXT="NAS 的固定 IP";
      DETAIL="兩台都要連到同一台 NAS。NAS 換 IP 時就改這一項"
      SAMPLE="192.168.1.50" ;;
    SPACE1) TEXT="NAS 空間 1 的 NFS 路徑（原始資料）";
      DETAIL="P2i 把原始資料送到這裡，HPE 從這裡讀"
      SAMPLE="/volume1/space1，請 NAS 管理者提供" ;;
    SPACE2) TEXT="NAS 空間 2 的 NFS 路徑（分析成果）";
      DETAIL="HPE 把分析成果送到這裡"
      SAMPLE="/volume1/space2，請 NAS 管理者提供" ;;
    RUNS) TEXT="本機放定序資料的資料夾";
      DETAIL="定序軟體把資料存在哪裡，就填哪裡。直接放在這層的單一檔案不會被傳送"
      SAMPLE="/data/runs，底下每一批各有一個資料夾" ;;
    RUN_DEPTH) TEXT="每次定序的資料夾在第幾層";
      DETAIL="從上一題的資料夾往下數。大於 1 時一定要填完成檔，NAS 上的批次名稱會是各層名稱用 __ 接起來"
      SAMPLE="1 是 /data/runs/批次；3 是 /data/實驗/樣本/批次" ;;
    RESULTS) TEXT="本機放分析成果的資料夾";
      DETAIL="成品區：分析做完的結果放這裡，之後會自動送到 NAS 空間 2"
      SAMPLE="/data/results" ;;
    WORK) TEXT="本機放取回資料的資料夾";
      DETAIL="進貨區：程式會自動從 NAS 空間 1 取回原始資料，核對過才放進這裡。分析軟體從這裡讀資料"
      SAMPLE="/data/work" ;;
    DONE_FILE) TEXT="完成檔的名稱（可以不填）";
      DETAIL="有些軟體全部做完時，會多寫一個檔案，看到它就知道可以傳了。檔名中每次會變的部分用 * 代替。不知道就留空白，不要用猜的；填錯會永遠不傳"
      SAMPLE="不知道就留空白；檔名會變時像 final_summary_*.txt；測試機用 RUN_COMPLETE" ;;
    QUIET_MINUTES) TEXT="幾分鐘沒有變動才算寫完";
      DETAIL="沒有完成檔可以看時，資料夾連續這麼久都沒有變動，就當作寫完了"
      SAMPLE="60" ;;
    SINCE) TEXT="只傳哪一天以後的資料（可以不填）";
      DETAIL="一批資料的所有檔案都在這天以前，就當作舊資料不傳。看的是檔案的修改時間。留空白代表資料夾裡的全部都傳"
      SAMPLE="2027-01-01；全部都要傳就留空白" ;;
    NOTIFY_URL) TEXT="失敗時通知的 webhook 網址（可以不填）";
      DETAIL="失敗、NAS 沒回應、恢復正常時，會把文字送到這個網址。這台主機要連得到它。網址等同密碼，不要貼給別人"
      SAMPLE="https://開頭，要能接收 {\"text\": \"內容\"} 格式；沒有就留空白" ;;
    NOTIFY_MAIL) TEXT="失敗時通知的信箱（可以不填）";
      DETAIL="失敗、NAS 沒回應、恢復正常時寄信。要給很多人就填群組信箱"
      SAMPLE="it-team@example.com；沒有就留空白" ;;
    SMTP_SERVER) TEXT="寄信用的內部郵件主機";
      DETAIL="要允許這台主機不用帳號密碼就能寄信，請客戶 IT 提供"
      SAMPLE="192.168.1.25:25" ;;
    NOTIFY_FROM) TEXT="通知信的寄件人（可以不填）";
      DETAIL="收信時看到的寄件人，方便分類。不一定要有這個信箱，但郵件主機要允許用它寄信，請先問客戶 IT"
      SAMPLE="ubuntu-alert@example.com；留空白就用收件信箱" ;;
    EVERY) TEXT="每輪結束後，幾分鐘再檢查一次";
      DETAIL="上一輪跑完後，隔多久再檢查有沒有新資料"
      SAMPLE="15" ;;
    BWLIMIT) TEXT="傳到 NAS 的速度上限";
      DETAIL="避免佔滿網路。只管傳送，讀取的上限是下一項"
      SAMPLE="50m，約為每秒 50 MB" ;;
    READ_LIMIT) TEXT="從 NAS 讀取的速度上限";
      DETAIL="傳完後讀回比對、HPE 取回資料時使用。越慢越不影響別人，但要花更久"
      SAMPLE="50m，約為每秒 50 MB" ;;
    MOUNT1) TEXT="空間 1 掛載到本機哪裡";
      DETAIL="NAS 空間 1 會變成本機的這個資料夾。只有 root 和有 sudo 權限的人能進入"
      SAMPLE="/mnt/wgs/space1" ;;
    MOUNT2) TEXT="空間 2 掛載到本機哪裡";
      DETAIL="NAS 空間 2 會變成本機的這個資料夾。只有 root 和有 sudo 權限的人能進入"
      SAMPLE="/mnt/wgs/space2" ;;
    STABLE_CHECKS) TEXT="靜止檢查幾次";
      DETAIL="傳送前，連續幾次檢查都沒變動才開始傳"
      SAMPLE="3" ;;
    STABLE_INTERVAL) TEXT="每次靜止檢查間隔幾秒";
      DETAIL="兩次靜止檢查中間隔多久"
      SAMPLE="10" ;;
    RESERVE_GIB) TEXT="磁碟至少保留多少 GiB";
      DETAIL="剩餘空間不夠放這批資料再加上這個數字，就不開始傳"
      SAMPLE="1" ;;
    WATCH_SECONDS) TEXT="傳輸中幾秒檢查一次 NAS";
      DETAIL="傳到一半時，多久確認一次 NAS 還在"
      SAMPLE="30" ;;
    WARN_REPEAT) TEXT="NAS 沒回應時，幾秒重複警告一次";
      DETAIL="NAS 一直沒回應時，多久在日誌再提醒一次"
      SAMPLE="600" ;;
    NAS_CHMOD) TEXT="存到 NAS 的權限";
      DETAIL="檔案放到 NAS 後，誰可以讀寫。和 Synology 的權限衝突時才清空"
      SAMPLE="D0750,F0640；輸入 - 由 NAS 決定" ;;
    NFS_EXTRA) TEXT="額外的 NFS 掛載選項";
      DETAIL="一般不用填，掛載有問題時才由工程師調整"
      SAMPLE="nosharecache；不需要就留空白" ;;
    FAKE) TEXT="安裝模擬程式，只能用在測試機";
      DETAIL="用假的定序與分析程式來練習流程"
      SAMPLE="n，客戶環境一律用 n" ;;
  esac
}

# 日期格式正確，而且那一天真的存在
valid_date() {
  [[ $1 =~ ^(2[0-9]{3})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]] || return 1
  local y=${BASH_REMATCH[1]} m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]})) max=(0 31 28 31 30 31 30 31 31 30 31 30 31)
  ((y % 4 == 0 && (y % 100 != 0 || y % 400 == 0))) && max[2]=29
  ((d <= max[m]))
}

# 檢查單一設定。有問題就把原因寫進 WHY 並回傳 1
check() {
  local v=${!1}
  WHY=
  case $1 in
    ROLE) [[ $v == p2i || $v == hpe ]] || WHY="只能填 p2i 或 hpe" ;;
    NAS_IP)
      if [[ ! $v =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then WHY="不能空白，格式要像 192.168.1.50"
      elif [[ $v =~ ^[0-9.]+$ ]]; then
        local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
        [[ $v =~ ^$o\.$o\.$o\.$o$ ]] || WHY="IP 要有四組 0 到 255 的數字"
      fi ;;
    MOUNT1|MOUNT2) [[ ${v%/*} == "$GATE" && ${v##*/} =~ ^[A-Za-z0-9_-]+$ ]] || WHY="要直接放在 $GATE 底下，例如 $GATE/space1" ;;
    SPACE1|SPACE2|RUNS|RESULTS|WORK)
      [[ $v =~ ^(/[A-Za-z0-9_@+-][A-Za-z0-9._@+-]*)+$ ]] || WHY="要以 / 開頭、結尾不加 /，而且不能有空格或中文" ;;
    EVERY|QUIET_MINUTES|STABLE_CHECKS|STABLE_INTERVAL|RESERVE_GIB|WATCH_SECONDS|WARN_REPEAT)
      [[ $v =~ ^[1-9][0-9]{0,5}$ ]] || WHY="要是大於 0 的整數" ;;
    RUN_DEPTH) [[ $v =~ ^[1-5]$ ]] || WHY="要是 1 到 5 的整數" ;;
    SINCE) [[ -z $v ]] || valid_date "$v" || WHY="要像 2027-01-01，而且真的有這一天" ;;
    NOTIFY_URL) [[ $v =~ ^(https?://[]A-Za-z0-9._~:/?#@!$\&\'()*+,\;=%[-]+)?$ ]] || WHY="要以 http:// 或 https:// 開頭，不能有空格或中文" ;;
    NOTIFY_MAIL|NOTIFY_FROM) [[ $v =~ ^([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+)?$ ]] || WHY="只能填一個信箱，例如 it-team@example.com" ;;
    SMTP_SERVER) [[ $v =~ ^([A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?)?$ ]] || WHY="格式要像 192.168.1.25:25"
      [[ -n $v || -z $NOTIFY_MAIL ]] || WHY="填了信箱就一定要填郵件主機" ;;
    BWLIMIT|READ_LIMIT) [[ $v =~ ^[1-9][0-9]{0,5}[kmg]$ ]] || WHY="要是數字加上 k、m 或 g，例如 50m" ;;
    DONE_FILE) [[ $v =~ ^([A-Za-z0-9][A-Za-z0-9._-]*[*]?[A-Za-z0-9._-]*)?$ ]] || WHY="只填檔名，不含路徑、空格或中文；* 最多一個，而且不能放在開頭" ;;
    NAS_CHMOD) [[ $v =~ ^[A-Za-z0-9,=+-]*$ ]] || WHY="格式要像 D0750,F0640" ;;
    NFS_EXTRA)
      if [[ ! $v =~ ^[A-Za-z0-9,=._-]*$ ]]; then WHY="用逗號分隔，不能有空格"
      elif [[ ",$v," == *,soft,* || ",$v," == *,softerr,* ]]; then WHY="不可使用 soft，NAS 斷線時會留下不完整的檔案"; fi ;;
    FAKE) [[ $v == y || $v == n ]] || WHY="只能填 y 或 n" ;;
  esac
  [[ -z $WHY ]]
}

# 檢查全部設定，包括彼此有沒有衝突
validate() {
  local v bad=0
  no() { echo "設定有誤：$*" >&2; bad=1; }
  for v in "${VARS[@]}"; do check "$v" || { about "$v"; no "${v}（${TEXT}）${WHY}"; }; done
  [[ $SPACE1 != "$SPACE2" && $MOUNT1 != "$MOUNT2" ]] || no "空間 1 與空間 2 不能相同"
  [[ $RESULTS/ != "$WORK"/* && $WORK/ != "$RESULTS"/* ]] || no "RESULTS 與 WORK 不能相同，也不能一個放在另一個裡面"
  [[ $ROLE != p2i || $RUN_DEPTH == 1 || -n $DONE_FILE ]] || no "RUN_DEPTH 大於 1 時一定要填 DONE_FILE，否則不相關的資料夾會被當成一批傳出去"
  [[ -z $NOTIFY_MAIL && -z $SMTP_SERVER || -n $NOTIFY_MAIL && -n $SMTP_SERVER ]] || no "NOTIFY_MAIL 和 SMTP_SERVER 要一起填，或一起留空白"
  [[ -z $NOTIFY_FROM || -n $NOTIFY_MAIL ]] || no "只填寄件人 NOTIFY_FROM 不會寄信，要連 NOTIFY_MAIL 一起填，或把它清空"
  for v in RUNS RESULTS WORK; do
    [[ ${!v}/ != "$GATE"/* ]] || no "$v 必須在本機，不能放在 NAS 掛載點裡"
  done
  return "$bad"
}

load() {
  defaults
  [[ -f $ETC/wgs-kit.conf ]] || die "還沒有設定，請先執行 edit 或 set"
  # shellcheck source=/dev/null
  source "$ETC/wgs-kit.conf" || die "無法讀取 $ETC/wgs-kit.conf"
  validate || die "請執行 edit 或 set 修正"
}

save() {
  local v
  (umask 077; for v in "${VARS[@]}"; do printf '%s=%q\n' "$v" "${!v}"; done > "$ETC/wgs-kit.conf.new") &&
    chmod 0600 "$ETC/wgs-kit.conf.new" && mv "$ETC/wgs-kit.conf.new" "$ETC/wgs-kit.conf" || die "無法存檔"
}

# 讀取現有設定；第一次使用就用預設值
load_or_defaults() {
  defaults
  # shellcheck source=/dev/null
  [[ ! -f $ETC/wgs-kit.conf ]] || source "$ETC/wgs-kit.conf" || die "無法讀取現有設定"
}

# 顯示用。webhook 網址等同密碼，不直接印出來
shown() { if [[ $1 == NOTIFY_URL && -n $2 ]]; then echo "已設定（不顯示）"; else echo "${2:-空白}"; fi; }

# 問一個設定：Enter 沿用，- 清空。填錯就說明原因並重問
ask() {
  local ans old=${!1}
  ASKED+=("$1"); about "$1"
  printf '\n%s（%s）\n  說明：%s\n  範例：%s\n' "$TEXT" "$1" "$DETAIL" "$SAMPLE"
  while :; do
    read -r -p "  目前 [$(shown "$1" "$old")]：" ans || die "已取消，沒有存檔"
    case $ans in '') ans=$old ;; -) ans= ;; esac
    printf -v "$1" '%s' "$ans"
    check "$1" && return
    echo "  填的內容不對：${WHY}。請重新輸入"
    printf -v "$1" '%s' "$old"
  done
}

ask_all() {
  local more v
  ASKED=()
  for v in ROLE NAS_IP SPACE1; do ask "$v"; done
  if [[ $ROLE == hpe ]]; then for v in SPACE2 WORK RESULTS; do ask "$v"; done; else ask RUNS; ask RUN_DEPTH; fi
  ask DONE_FILE
  [[ -n $DONE_FILE ]] || ask QUIET_MINUTES
  ask SINCE; ask EVERY; ask BWLIMIT; ask READ_LIMIT
  ask NOTIFY_URL; ask NOTIFY_MAIL
  if [[ -n $NOTIFY_MAIL ]]; then ask SMTP_SERVER; ask NOTIFY_FROM; else SMTP_SERVER=; NOTIFY_FROM=; fi
  echo; read -r -p "要調整進階設定嗎？平常不用（y/N）：" more || die "已取消，沒有存檔"
  [[ $more == [yY] ]] || return 0
  ask MOUNT1
  [[ $ROLE != hpe ]] || ask MOUNT2
  for v in STABLE_CHECKS STABLE_INTERVAL RESERVE_GIB WATCH_SECONDS WARN_REPEAT NAS_CHMOD NFS_EXTRA FAKE; do ask "$v"; done
}

# 排程用 root 執行這個資料夾裡的程式，所以只有 root 能改。不符合就先停下來
check_home() {
  local d=$HERE bad
  [[ $HERE =~ ^(/[A-Za-z0-9_@+-][A-Za-z0-9._@+-]*)+$ ]] || die "工具的路徑不能有空格或中文：${HERE}。建議放在 /opt/wgs-kit"
  case $HERE/ in /home/*|/tmp/*|/var/tmp/*|/run/*|/dev/*|"$GATE"/*) die "工具不能放在 ${HERE}。請放在主機自己的硬碟，建議 /opt/wgs-kit" ;; esac
  case $(findmnt -n -o FSTYPE -T "$HERE") in nfs*|cifs|smb*|fuse*|autofs|tmpfs) die "$HERE 不是主機自己的硬碟。請改放別處，建議 /opt/wgs-kit" ;; esac
  while :; do
    bad=$(find "$d" -maxdepth 0 \( ! -user root -o -perm /022 \)) || die "無法檢查 $d 的權限"
    [[ -z $bad ]] || break
    [[ $d != / ]] || break
    d=$(dirname "$d")
  done
  [[ -z $bad || $bad == "$HERE" ]] || die "$bad 不是只有 root 能修改，工具不能放在它底下。建議放在 /opt/wgs-kit"
  bad=$(find "$HERE" \( -type l -o ! -user root -o -perm /022 \) -print -quit) || die "無法檢查 $HERE 的權限"
  [[ -z $bad ]] || die "$bad 不是只有 root 能修改（也不能是捷徑）。請執行：sudo chown -R root:root $HERE && sudo chmod -R go-w $HERE"
}

NEXT="還沒生效。請依序執行 disable、mount、install、enable"
do_edit() {
  local ans v
  check_home
  load_or_defaults
  echo "直接按 Enter 會沿用括號裡的值；輸入 - 會清空。最後確認才會存檔。"
  while :; do
    ask_all
    if ! validate; then echo "請重新檢查，剛才填的值會保留。"; continue; fi
    printf '\n── 請確認\n'
    for v in "${ASKED[@]}"; do about "$v"; echo "${TEXT}：$(shown "$v" "${!v}")"; done
    [[ $FAKE == n ]] || echo "注意：會安裝模擬程式，不可用在客戶環境"
    read -r -p "存檔嗎？（y 存檔／r 重填／其他鍵取消）：" ans || die "已取消，沒有存檔"
    case $ans in [yY]) break ;; [rR]) ;; *) die "已取消，沒有存檔" ;; esac
  done
  save
  ok "設定已存到 $ETC/wgs-kit.conf，但${NEXT}"
}

# 目前的設定是不是已經從這個資料夾安裝（只存檔還不算）
installed() { [[ -f $ETC/wgs-sync.conf && ! $ETC/wgs-kit.conf -nt $ETC/wgs-sync.conf ]] && same_home; }
# 排程執行的是不是這個資料夾裡的程式。工具搬過位置就會不同
same_home() { grep -qxF "ExecStart=$PROG/batch-sync.sh all" "$ETC/systemd/system/wgs-sync.service" 2> /dev/null; }

# 一行改值：set 名稱=值 [名稱=值 ...]。有一個不對就全部不存
do_set() {
  local arg name v old=() i=0 changed=0
  [[ $# -gt 0 ]] || die "用法：sudo bash setting.sh set NAS_IP=192.168.1.50 BWLIMIT=30m"
  check_home; load_or_defaults
  for v in "${VARS[@]}"; do old+=("${!v}"); done
  for arg in "$@"; do
    name=${arg%%=*}
    [[ $arg == *=* && " ${VARS[*]} " == *" $name "* ]] || die "不認得「${arg}」，沒有存檔。格式是 名稱=值，可用的名稱：${VARS[*]}"
    printf -v "$name" '%s' "${arg#*=}"
  done
  validate || die "沒有存檔"
  for v in "${VARS[@]}"; do
    [[ ${old[$i]} == "${!v}" ]] || { echo "${v}：$(shown "$v" "${old[$i]}") → $(shown "$v" "${!v}")"; changed=1; }
    i=$((i + 1))
  done
  if ((!changed)) && [[ -f $ETC/wgs-kit.conf ]]; then
    if installed; then ok "內容沒有變，不用重新安裝"; else ok "內容沒有變，但之前存的設定${NEXT}"; fi
    return
  fi
  save
  ok "設定已存到 $ETC/wgs-kit.conf，但${NEXT}"
}

TIMERS=(wgs-notify wgs-sync wgs-fetch wgs-analysis)   # 失敗通知、傳送、HPE 取回、模擬分析（只有測試機）
notify_on() { [[ -n $NOTIFY_URL || -n $NOTIFY_MAIL ]]; }
# 改掛載或程式之前，確定沒有東西在跑
need_idle() {
  local t
  for t in "${TIMERS[@]}"; do ! systemctl is-active --quiet "$t.timer" || die "排程還開著，請先執行 disable"; done
  ! pgrep -f '/(batch-sync|batch-fetch|fake-analysis)\.sh' > /dev/null || die "同步、取回或分析還在執行，請等它結束，不要強制中斷。若 NAS 已換 IP 或連不上，會一直等不到，請看 README 的「NAS 換 IP」"
}

# 掛載點目前的 NFS 來源。只讀 /proc，NAS 斷線也不會卡住
source_of() { awk -v m="$1" '$2 == m { s = $1; t = $3 } END { if (t == "nfs4") print s }' "$MOUNTS"; }
in_mounts() { awk -v m="$1" '$2 == m { f = 1 } END { exit !f }' "$MOUNTS"; }
unit() { systemd-escape -p --suffix="$2" "$1"; }

old_block() { awk -v b="$B" -v e="$E" '$0 == b { on = 1; next } $0 == e { on = 0 } on' "$ETC/fstab"; }
fstab_line() { echo "$NAS_IP:$1 $2 nfs4 $3,hard,nofail,_netdev,x-systemd.automount,x-systemd.mount-timeout=30${NFS_EXTRA:+,$NFS_EXTRA} 0 0"; }

# fstab 裡不屬於 setting.sh 的內容，放進 REST
other_fstab() {
  [[ $(grep -cxF "$B" "$ETC/fstab") == "$(grep -cxF "$E" "$ETC/fstab")" ]] || die "$ETC/fstab 裡的 wgs-kit 區塊不完整，請人工檢查"
  REST=$(awk -v b="$B" -v e="$E" '$0 == b { on = 1 } !on { print } $0 == e { on = 0 }' "$ETC/fstab") || die "無法讀取 fstab"
}
save_fstab() { chmod 0644 "$ETC/fstab.new" && sync "$ETC/fstab.new" && mv "$ETC/fstab.new" "$ETC/fstab" || die "無法更新 fstab"; }

# 只換掉 setting.sh 自己的區塊，其他行原封不動
write_fstab() {
  local rest m
  other_fstab; rest=$REST
  for m in "$MOUNT1" "$MOUNT2"; do
    ! awk -v m="$m" '$1 !~ /^#/ && $2 == m { f = 1 } END { exit !f }' <<< "$rest" || die "$ETC/fstab 已有人手動設定 ${m}，請先確認並移除那一行"
  done
  [[ -e $ETC/fstab.before-wgs-kit ]] || cp -p "$ETC/fstab" "$ETC/fstab.before-wgs-kit" || die "無法備份 fstab"
  {
    printf '%s\n' "$rest" "$B"
    if [[ $ROLE == p2i ]]; then fstab_line "$SPACE1" "$MOUNT1" rw
    else fstab_line "$SPACE1" "$MOUNT1" ro; fstab_line "$SPACE2" "$MOUNT2" rw; fi
    echo "$E"
  } > "$ETC/fstab.new" || die "無法更新 fstab"
  save_fstab
}

# 大門只給 root。一般帳號就算知道路徑也進不去，不受 NAS 端權限影響
make_gate() { [[ ! -L $GATE ]] && install -d -o root -g root -m 0700 "$GATE"; }

# 寫入測試。NAS 剛重開機時，寫入可能會等一陣子，所以上限放寬到 120 秒
check_write() {
  local rc
  echo "正在測試能不能寫入 ${1}。NAS 剛重開機時可能要等約 2 分鐘，請不要中斷"
  timeout -s KILL 120 bash -c 'touch "$0/.wgs-test" && rm -f "$0/.wgs-test"' "$1"; rc=$?
  case $rc in
    0) ;;
    124|137) die "$1 等了 120 秒還不能寫入，NAS 沒有回應。NAS 剛重開機的話，等 2 分鐘再執行一次；仍然不行，請檢查 NAS 與網路" ;;
    *) die "$1 掛載了但不能寫入。請檢查 NAS 的權限與 Squash；空間 2 唯讀時，把進階設定的 NFS 選項填 nosharecache" ;;
  esac
}

check_mount() {   # 掛載點、NAS 路徑、rw 或 ro
  timeout -s KILL 45 stat "$1/." > /dev/null 2>&1
  [[ $(source_of "$1") == "$NAS_IP:$2" ]] || die "$1 沒有掛載成功。請 NAS 管理者檢查允許的 IP、NFS 路徑與防火牆"
  if [[ $3 == rw ]]; then
    check_write "$1"
  elif timeout -s KILL 45 touch "$1/.wgs-test" 2> /dev/null; then
    rm -f "$1/.wgs-test"; die "$1 應該是唯讀，卻可以寫入"
  fi
  ok "$NAS_IP:$2 已掛載到 ${1}（${3}）"
}

# 卸下 setting.sh 之前掛的空間
unmount_old() {
  local m
  while read -r _ m _; do
    [[ -n $m ]] && in_mounts "$m" || continue
    echo "正在卸載舊的 ${m}。NAS 連不上時可能要等約 3 分鐘，請不要中斷"
    timeout 180 systemctl stop "$(unit "$m" automount)" "$(unit "$m" mount)" || die "無法卸載 ${m}。NAS 換過 IP 或連不上時會這樣，請看 README 的「NAS 換 IP」；NAS 正常的話，請確認有沒有人正在使用這個資料夾"
  done <<< "$(old_block)"
}

do_mount() {
  local m list
  check_home; load; need_idle
  if ! dpkg -s nfs-common rsync > /dev/null 2>&1; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y nfs-common rsync || die "套件安裝失敗"
  fi
  modprobe nfs || die "目前的核心沒有 NFS 功能，不要自行更換核心"
  timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/2049"' "$NAS_IP" 2> /dev/null || die "連不到 $NAS_IP 的 2049 埠。請檢查 NAS 是否開啟 NFS，以及防火牆"
  unmount_old
  list=("$MOUNT1"); [[ $ROLE != hpe ]] || list+=("$MOUNT2")
  make_gate || die "無法設定 $GATE 的權限"
  for m in "${list[@]}"; do
    ! in_mounts "$m" || die "$m 已經掛載了其他東西，請先確認"
    mkdir -p "$m" || die "無法建立 $m"
    [[ -z $(ls -A "$m") ]] || die "$m 裡已有本機檔案，請先確認並移走"
    chattr +i "$m" || die "無法鎖定 $m"   # 沒掛載時，連 root 都寫不進本機
  done
  write_fstab
  systemctl daemon-reload || die "無法重新載入 systemd"
  for m in "${list[@]}"; do systemctl start "$(unit "$m" automount)" || die "無法啟動 $m 的自動掛載"; done
  if [[ $ROLE == p2i ]]; then check_mount "$MOUNT1" "$SPACE1" rw
  else check_mount "$MOUNT1" "$SPACE1" ro; check_mount "$MOUNT2" "$SPACE2" rw; fi
}

common_conf() { printf '%s\n' "RESERVE_GIB=$RESERVE_GIB" "WATCH_SECONDS=$WATCH_SECONDS" "WARN_REPEAT=$WARN_REPEAT" "NAS_EXCLUDES=('@eaDir')"; }
sync_conf() {
  local depth=$RUN_DEPTH src=$RUNS from=$SPACE1 to=$MOUNT1
  [[ $ROLE == p2i ]] || { src=$RESULTS; from=$SPACE2; to=$MOUNT2; depth=1; }
  cat <<CONF
# 由 setting.sh 產生，要改請執行 setting.sh edit
SRC_ROOT=$src
RUN_DEPTH=$depth
SINCE=$SINCE
DONE_FILE=\${DONE_FILE-$DONE_FILE}
QUIET_MINUTES=\${QUIET_MINUTES:-$QUIET_MINUTES}
NAS_SOURCE=$NAS_IP:$from
NAS_MOUNT=$to
STATE_DIR=/var/lib/wgs-sync
LOG_FILE=/var/log/wgs-sync.log
BWLIMIT=\${BWLIMIT:-$BWLIMIT}
READ_LIMIT=\${READ_LIMIT:-$READ_LIMIT}
NAS_CHMOD=$NAS_CHMOD
STABLE_CHECKS=$STABLE_CHECKS
STABLE_INTERVAL=$STABLE_INTERVAL
CONF
  common_conf
}
fetch_conf() {
  printf '%s\n' "# 由 setting.sh 產生" "NAS_SOURCE=$NAS_IP:$SPACE1" "NAS_MOUNT=$MOUNT1" "WORK=$WORK" \
    "STATE_DIR=/var/lib/wgs-fetch" "LOG_FILE=/var/log/wgs-fetch.log" "READ_LIMIT=\${READ_LIMIT:-$READ_LIMIT}"
  common_conf
}
notify_conf() {
  printf '%s\n' "# 由 setting.sh 產生" "ROLE=$ROLE" "STATE_DIR=/var/lib/wgs-notify" "LOG_FILE=/var/log/wgs-notify.log"
  printf '%s=%q\n' NOTIFY_URL "$NOTIFY_URL" NOTIFY_MAIL "$NOTIFY_MAIL" SMTP_SERVER "$SMTP_SERVER" NOTIFY_FROM "$NOTIFY_FROM"
}
analysis_conf() {
  local done=${DONE_FILE:-RUN_COMPLETE}
  printf '%s\n' "# 由 setting.sh 產生" "WORK=$WORK" "OUT=$RESULTS" "LOG_FILE=/var/log/wgs-analysis.log" "ANALYSIS_DONE=${done//\*/test}"
}

put() {   # 從標準輸入寫檔，第二個參數是權限；第一次覆蓋別人的檔案前先備份
  [[ ! -e $1 || -e $1.before-wgs-kit ]] || grep -q "由 setting.sh 產生" "$1" || cp -p "$1" "$1.before-wgs-kit" || die "無法備份 $1"
  (umask 077; cat > "$1.new") && chmod "${2:-0644}" "$1.new" && mv "$1.new" "$1" || die "無法寫入 $1"
}
put_units() {   # 名稱、程式、可接受的結束碼
  put "$ETC/systemd/system/$1.service" <<UNIT
# 由 setting.sh 產生
[Unit]
Description=$1
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$2
SuccessExitStatus=$3
Nice=10
IOSchedulingClass=idle
UNIT
  put "$ETC/systemd/system/$1.timer" <<UNIT
# 由 setting.sh 產生
[Unit]
Description=Run $1 regularly

[Timer]
OnBootSec=2min
OnUnitInactiveSec=${EVERY}min

[Install]
WantedBy=timers.target
UNIT
}

# 讓程式可以執行，並在 /usr/local/bin 放捷徑，才能直接打 sudo batch-sync.sh all
use() {
  chmod 0755 "$PROG/$1" && [[ -x $PROG/$1 ]] || die "$PROG/$1 不能執行。請確認這個磁碟允許執行程式"
  ln -sfn "$PROG/$1" "$BIN/$1" || die "無法建立捷徑 $BIN/$1"
}

do_install() {
  local f try="sudo batch-sync.sh all"
  check_home; load; need_idle
  for f in wgs-nas.sh wgs-notify.sh batch-sync.sh batch-fetch.sh fake-analysis.sh fake-sequencer.sh; do bash -n "$PROG/$f" || die "$f 不完整，請重新取得落地包"; done
  if [[ $ROLE == p2i ]]; then [[ -d $RUNS ]] || die "找不到定序資料夾 ${RUNS}，請先確認路徑"
  else mkdir -p "$RESULTS" "$WORK" || die "無法建立資料夾"; fi
  # 先清掉舊的捷徑，以及舊版複製到系統資料夾的程式
  rm -f "$LIB/wgs-nas.sh" "$BIN"/{batch-sync,batch-fetch,wgs-notify,fake-sequencer,fake-analysis}.sh || die "無法移除舊程式"
  use batch-sync.sh
  sync_conf | put "$ETC/wgs-sync.conf" || exit 1
  put_units wgs-sync "$PROG/batch-sync.sh all" "10 30"
  if [[ $ROLE == hpe ]]; then
    use batch-fetch.sh
    fetch_conf | put "$ETC/wgs-fetch.conf" || exit 1
    put_units wgs-fetch "$PROG/batch-fetch.sh all" 30
    try="sudo batch-fetch.sh all，再執行 $try"
  fi
  if notify_on; then
    if ! command -v curl > /dev/null; then apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y curl || die "curl 安裝失敗"; fi
    use wgs-notify.sh
    notify_conf | put "$ETC/wgs-notify.conf" 0600 || exit 1
    EVERY=$((EVERY < 5 ? EVERY : 5)) put_units wgs-notify "$PROG/wgs-notify.sh" 0
  else rm -f "$ETC/wgs-notify.conf"; fi   # 不通知了就不留網址
  if [[ $FAKE == y && $ROLE == p2i ]]; then use fake-sequencer.sh; fi
  if [[ $FAKE == y && $ROLE == hpe ]]; then
    use fake-analysis.sh
    analysis_conf | put "$ETC/wgs-analysis.conf" || exit 1
    put_units wgs-analysis "$PROG/fake-analysis.sh" 30
  fi
  systemctl daemon-reload || die "無法重新載入 systemd"
  sync -f "$ETC"
  ok "程式已安裝，排程還沒啟用。先手動執行 ${try}，確認沒有失敗後再執行 enable"
}

do_enable() {
  check_home; load
  installed || die "設定或工具位置改過但還沒安裝，請先執行 mount 與 install"
  if [[ $ROLE == p2i ]]; then check_mount "$MOUNT1" "$SPACE1" rw
  else check_mount "$MOUNT1" "$SPACE1" ro; check_mount "$MOUNT2" "$SPACE2" rw; fi
  systemctl enable --now wgs-sync.timer || die "無法啟用排程"
  if [[ $ROLE == hpe ]]; then systemctl enable --now wgs-fetch.timer || die "無法啟用取回排程"; fi
  if [[ $ROLE == hpe && $FAKE == y ]]; then systemctl enable --now wgs-analysis.timer || die "無法啟用分析排程"; fi
  if notify_on; then systemctl enable --now wgs-notify.timer || die "無法啟用通知排程"
  else echo "提醒：沒有設定失敗通知，要自己定期執行 status 查看"; fi
  sync -f "$ETC"   # 立刻寫進硬碟，剛啟用就斷電也不會失效
  ok "排程已啟用，每輪結束後 $EVERY 分鐘再檢查一次"
}

do_disable() {
  local t
  for t in "${TIMERS[@]}"; do
    [[ -e $ETC/systemd/system/$t.timer ]] || continue
    # 確定已經停用才略過，NAS 連不上時不用再等一次
    [[ $(systemctl is-enabled "$t.timer" 2> /dev/null) != disabled || $(systemctl is-active "$t.timer") != inactive ]] || continue
    echo "正在停用 $t.timer。NAS 連不上時可能要等約 2 分鐘，請不要中斷"
    systemctl disable --now "$t.timer" || die "無法停用 $t.timer"
  done
  ok "排程已停用。正在執行的這一輪會跑完，不會被中斷"
}

# 送一則測試通知
do_notify_test() {
  load
  notify_on || die "還沒設定 NOTIFY_URL 或 NOTIFY_MAIL"
  installed && [[ -x $PROG/wgs-notify.sh ]] || die "設定或工具位置改過但還沒安裝，請先執行 mount 與 install"
  "$PROG/wgs-notify.sh" test || die "測試通知送不出去。請檢查網址、信箱與郵件主機，以及這台主機連不連得到"
  ok "測試通知已送出，請確認真的有收到"
}

# 移除程式、排程、設定與掛載。資料、日誌、傳送紀錄都留著
do_uninstall() {
  local ans f t m
  echo "會移除：程式的捷徑、排程、設定，以及 NAS 的掛載"
  echo "會保留：NAS 和本機的所有批次資料、日誌、傳送紀錄（/var/lib/wgs-*），以及工具資料夾 $HERE"
  read -r -p "確定要移除嗎？請輸入 yes：" ans || die "已取消，沒有移除"
  [[ $ans == yes ]] || die "已取消，沒有移除"
  load_or_defaults
  other_fstab   # 先確認 fstab 沒問題才動手
  do_disable; need_idle; unmount_old
  other_fstab; printf '%s\n' "$REST" > "$ETC/fstab.new" || die "無法更新 fstab"
  save_fstab
  for t in "${TIMERS[@]}"; do rm -f "$ETC/systemd/system/$t.service" "$ETC/systemd/system/$t.timer" || die "無法移除 $t"; done
  systemctl daemon-reload || die "無法重新載入 systemd"
  for t in "${TIMERS[@]}"; do systemctl reset-failed "$t.service" 2> /dev/null; done
  for m in "$MOUNT1" "$MOUNT2"; do
    [[ -d $m ]] || continue
    ! in_mounts "$m" || die "$m 還掛載著，請先確認"
    chattr -i "$m" 2> /dev/null
    rmdir "$m" 2> /dev/null || echo "提醒：$m 裡面有檔案，沒有移除"
  done
  [[ ! -d $GATE ]] || rmdir "$GATE" 2> /dev/null || echo "提醒：$GATE 裡面還有東西，沒有移除"
  for f in batch-sync batch-fetch wgs-notify fake-sequencer fake-analysis; do rm -f "$BIN/$f.sh"; done
  rm -f "$LIB/wgs-nas.sh" "$ETC/wgs-sync.conf" "$ETC/wgs-fetch.conf" "$ETC/wgs-notify.conf" "$ETC/wgs-analysis.conf" "$ETC/wgs-kit.conf" || die "無法移除設定"
  sync -f "$ETC"
  echo "工具資料夾 $HERE 還在。確定不再使用時，再自己刪除"
  ok "已移除。套件 nfs-common、rsync、curl 沒有移除，可能有其他程式在用"
}

do_help() {
  local v
  cat <<'TXT'
用法：sudo bash setting.sh 動作

  help      顯示這份說明
  edit      一題一題問，最後確認才存檔
  set       一行改值，例如 set NAS_IP=192.168.1.50 BWLIMIT=30m
  mount     把 NAS 空間掛載到這台主機
  install   安裝同步程式，並套用設定
  enable    啟用排程，開始自動執行
  disable   停用排程
  status    查看設定、掛載、排程與最近紀錄
  notify-test  送一則測試通知
  uninstall    移除捷徑、排程、設定與掛載，保留所有資料與工具資料夾

第一次安裝：edit → mount → install → enable
之後改設定：edit 或 set → disable → mount → install → enable

可以修改的設定：
TXT
  for v in "${VARS[@]}"; do about "$v"; printf '\n  %s：%s\n    說明：%s\n    範例：%s\n' "$v" "$TEXT" "$DETAIL" "$SAMPLE"; done
}

do_status() {
  local v m
  load
  echo "── 工具位置與版本"; echo "${HERE}（${VERSION}）"
  if [[ -e $ETC/systemd/system/wgs-sync.service ]] && ! same_home; then echo "注意：排程執行的不是這個資料夾。請在這裡依序執行 disable、mount、install、enable"; fi
  echo "── 設定"; for v in "${VARS[@]}"; do if [[ -n ${!v} ]]; then echo "$v=$(shown "$v" "${!v}")"; else echo "$v="; fi; done
  echo "── 掛載"
  for m in "$MOUNT1" "$MOUNT2"; do [[ $ROLE == p2i && $m == "$MOUNT2" ]] || echo "$m ← $(source_of "$m" | grep . || echo 尚未掛載，用到時會自動掛載)"; done
  echo "── 誰能進入 NAS 空間（應為 root 700）"; stat -c '%U %a' "$GATE" 2> /dev/null || echo "還沒建立"
  echo "── 有 sudo 權限的帳號（sudo 群組）"; getent group sudo | cut -d: -f4
  echo "── 排程"; systemctl list-timers --all 'wgs-*' --no-pager
  echo "── 最近的傳送紀錄"; tail -n 10 /var/log/wgs-sync.log 2> /dev/null | tr -d '\000' || true
  notify_on || echo "── 沒有設定失敗通知"
  [[ $ROLE != hpe ]] || { echo "── 最近的取回紀錄"; tail -n 10 /var/log/wgs-fetch.log 2> /dev/null | tr -d '\000' || true; }
}

menu() {
  local n
  printf '%s\n' "1) 編輯設定" "2) 掛載 NAS" "3) 安裝程式" "4) 啟用排程" "5) 停用排程" "6) 查看狀態" "7) 參數說明" "8) 送測試通知" "9) 移除" "其他鍵離開"
  read -r -p "請選擇：" n || exit 0
  case $n in 1) do_edit ;; 2) do_mount ;; 3) do_install ;; 4) do_enable ;; 5) do_disable ;; 6) do_status ;; 7) do_help ;; 8) do_notify_test ;; 9) do_uninstall ;; esac
}

# 主機自己的螢幕（TERM=linux）畫不出中文，會變成方塊。所以改用英文提醒
console_notice() {
  [[ ${TERM:-} == linux ]] || return 0
  echo "NOTE: This screen cannot display Chinese text." >&2
  echo "Please log in from another computer with SSH (UTF-8), then run this script again." >&2
  case $1 in menu|help|edit|uninstall) exit 1 ;; esac   # 要閱讀中文的動作先擋下，其他照常執行
}

main() {
  console_notice "${1:-menu}"
  [[ ${1:-} != help ]] || { do_help; return; }
  [[ $EUID -eq 0 ]] || die "請用 sudo 執行"
  case ${1:-menu} in
    menu) menu ;;
    set) shift; do_set "$@" ;;
    edit|mount|install|enable|disable|status|uninstall) "do_$1" ;;
    notify-test) do_notify_test ;;
    *) die "用法：sudo bash setting.sh [help|edit|set|mount|install|enable|disable|status|notify-test|uninstall]" ;;
  esac
}
[[ ${BASH_SOURCE[0]} != "$0" ]] || main "$@"
