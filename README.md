# NAS 資料同步工具：操作指南

把定序資料自動、安全地送完一圈：**P2i → NAS → HPE → NAS**。檔案寫完才傳，傳完從 NAS 讀回比對，全部一致才放完成標記。

> **目前是試裝版（2026.12.31）。** 前一版（2026.12.30.1）的整套流程已在測試機通過（P2i 20.04，HPE 24.04 與 20.04，以 Ubuntu 模擬的 NAS）。以下還沒有測過，第一次到客戶現場要先用小批資料試傳：
>
> - 這一版新增的 `status` 版面、日誌自動輪替與不限速（填 `0`），只在開發電腦上檢查過。
> - 真實的 Synology、P2i、Windows 跳板，以及真正的郵件主機或通訊軟體。
> - HPE 用 20.04 時的正常重開機、大檔案、NAS 換 IP、失敗通知與移除。

![三台機器各放什麼程式、資料往哪裡走](docs/architecture.svg)

## 你現在要做什麼

| 情況 | 看這份 |
|---|---|
| **第一次到客戶現場安裝** | [安裝手冊](docs/1-install-manual.pdf)，從第 1 節照順序做 |
| 已經裝好，要改設定、更新、加人、NAS 換 IP 或移除 | 這份，往下找對應的段落。[PDF 版](docs/2-operation-guide.pdf) |
| 讓使用者從筆電經 Windows 登入主機 | [Windows 跳板設定](docs/3-windows-jump-host.pdf) |
| 出問題了 | 先執行 `sudo bash setting.sh status`，再看安裝手冊第 7 節 |

## 三個重點

1. **平常只執行 `setting.sh`**，其他程式由排程自動執行。
2. **看到「完成」才做下一步。** 看到「停止」就先處理它說的問題，再重跑同一步。
3. **程式不會刪除任何批次資料。** 不確定時，先停用排程再問人：`sudo bash setting.sh disable`。處理完要記得執行 `enable`，否則不會再自動傳。

## 資料夾裡有什麼

| 位置 | 內容 |
|---|---|
| `README.md` | 這份操作指南 |
| `setting.sh` | 設定、掛載、安裝、開關排程、測試通知、移除 |
| `scripts/batch-sync.sh` | 傳送：P2i → 空間 1、HPE → 空間 2 |
| `scripts/batch-fetch.sh` | HPE 取回：空間 1 → `WORK`，核對通過才放進去 |
| `scripts/wgs-notify.sh` | 失敗、NAS 沒回應或恢復時通知 |
| `scripts/wgs-nas.sh` | NAS 檢查，由其他程式使用 |
| `scripts/fake-*.sh` | 模擬定序與分析，只用於測試機，**客戶環境不會啟用** |
| `docs/` | PDF 手冊與架構圖，請在自己的電腦上看 |

## 把工具放到主機

P2i 和 HPE 都要放，預設位置是 `/opt/wgs-kit`。兩種方式的內容相同，擇一即可。

**方式一：離線包**，適合客戶內網。先把 `wgs-kit.tar.gz` 和 `wgs-kit.tar.gz.sha256` 複製到主機的家目錄，登入主機後執行：

```bash
cd ~ && sha256sum -c wgs-kit.tar.gz.sha256
```

看到 `OK` 才解開：

```bash
sudo tar -xzf wgs-kit.tar.gz -C /opt --no-same-owner
```

**方式二：git**，適合能連到儲存庫的主機。把 `<儲存庫網址>` 換成實際網址：

```bash
sudo git clone <儲存庫網址> /opt/wgs-kit
```

放好之後進入資料夾，確認看得到 `README.md`、`setting.sh`、`scripts`、`docs`：

```bash
cd /opt/wgs-kit && ls
```

**後面所有 `setting.sh` 指令都在這個資料夾執行。**

**想放在別的位置**：把整個 `wgs-kit` 放過去，再從那裡執行 `setting.sh` 就好，不用另外設定。位置要符合下面的條件，否則 `setting.sh` 會停下來：

- 資料夾和它的每一層上層都屬於 root，而且只有 root 能修改。排程用 root 執行這些程式，別人能改檔案就等於拿到 root 權限。
- 在主機自己的硬碟，不在 NAS、`/home` 或 `/tmp`。
- 路徑沒有空格或中文。

## 開始前

- **用 SSH 從另一台電腦連進來操作**。直接接在主機上的螢幕（黑底文字畫面）畫不出中文，會變成方塊，這和有沒有安裝中文語系無關。`setting.sh` 偵測到時會改用英文提醒，並擋下 `edit`、選單、`help` 與移除。
- 客戶的必要條件都已取得書面同意，見安裝手冊第 1 節。
- NAS 管理者已開啟 NFS、建立兩個空間，並允許 P2i 與 HPE 的 IP。
- 準備好 NAS 的 IP，以及兩個空間的 NFS 路徑。路徑不能有空格或中文。
- P2i 的定序資料夾已經存在，而且每一批資料都有自己的資料夾。先數好它在第幾層，見 `RUN_DEPTH`。

## 安裝

在 `/opt/wgs-kit` 執行。**P2i 先做，HPE 再做一次**，步驟相同：

1. 編輯設定。每題都附範例；直接按 Enter 沿用括號裡的值，輸入 `-` 清空。填錯會當場說明並重問，最後列出全部設定，按 `y` 才存檔：

   ```bash
   sudo bash setting.sh edit
   ```

2. 掛載 NAS。P2i 只掛空間 1；HPE 掛空間 1（唯讀）與空間 2：

   ```bash
   sudo bash setting.sh mount
   ```

3. 安裝程式。這時還不會自動執行：

   ```bash
   sudo bash setting.sh install
   ```

4. 先手動跑一次，確認日誌沒有「失敗」。**只有 HPE** 要先執行取回：

   ```bash
   sudo batch-fetch.sh all; echo "rc=$?"
   ```

   接著兩台都要執行傳送：

   ```bash
   sudo batch-sync.sh all; echo "rc=$?"
   ```

5. 啟用排程：

   ```bash
   sudo bash setting.sh enable
   ```

每一步看到「完成」才做下一步。忘記參數的意思時，執行 `bash setting.sh help`。看到「停止」就先處理它說的問題，再重跑同一步。也可以執行 `sudo bash setting.sh`，用選單操作。

## 每台機器會自動做什麼

| 順序 | 哪一台 | 程式 | 做什麼 |
|---|---|---|---|
| 1 | P2i | `batch-sync.sh` | 確認定序資料寫完，傳到空間 1，核對後放完成標記 |
| 2 | HPE | `batch-fetch.sh` | 看到完成標記才從空間 1 取回，核對通過才放進 `WORK`（進貨區） |
| 3 | HPE | **客戶的分析軟體** | 從 `WORK/批次名稱` 讀資料，結果寫到 `RESULTS/批次名稱`（成品區） |
| 4 | HPE | `batch-sync.sh` | 確認成果寫完，傳到空間 2，核對後放完成標記 |

第 3 步不在落地包裡，由客戶的分析軟體接手。和客戶約定三件事：

- **`WORK` 裡看得到的批次都已核對過，可以直接使用**。還在取回的資料放在隱藏的 `.incoming`，不要去讀。
- 成果要放在 `RESULTS` 裡、每批一個資料夾，資料夾內至少有一個檔案。軟體有固定的完成檔時，HPE 的 `DONE_FILE` 填它的檔名。
- 取回的檔案只有 root 能讀寫。分析軟體用一般帳號執行時，要先決定怎麼授權。

程式不會刪除 `WORK` 的資料，要定期清理以免硬碟滿了。分析完移走的批次不會再取回。

### 取回後核對失敗

日誌 `/var/log/wgs-fetch.log` 會寫「核對不通過」，這一批不會放進 `WORK`，也不會自動重試。確認 NAS 正常後，清掉暫存並重新取回：

```bash
sudo batch-fetch.sh retry run001
```

顯示「已有同名資料夾」時，代表 `WORK` 裡有別人放的資料，先確認並移走。

## 失敗時通知

設定後，每台主機約每 5 分鐘檢查一次自己的傳送與取回，用寄信或 webhook 通知。兩種可以都用，至少一種送到就算成功。

| 方式 | 要填什麼 | 前提 |
|---|---|---|
| 寄信 | `NOTIFY_MAIL`（收件人）、`SMTP_SERVER`（郵件主機），`NOTIFY_FROM`（寄件人）可以不填 | 內部郵件主機允許這台不用帳號密碼就能寄信 |
| webhook | `NOTIFY_URL` | 主機連得到該網址，對方能接收 `{"text": "內容"}` 格式 |

- **會通知**：傳送或取回失敗、傳輸中 NAS 沒有回應、恢復正常。
- 同一個問題只通知一次，超過 24 小時還沒好才再提醒。
- **不會通知**：主機關機、網路全斷，或排程已停用。這些情況主機自己送不出通知。
- `NOTIFY_FROM` 是收信時看到的寄件人，例如 `ubuntu-alert@example.com`。不一定要有這個信箱，但郵件主機要允許用它寄信。留空白時，寄件人和收件人是同一個信箱。
- webhook 網址等同密碼。設定檔只有 root 能讀，`status` 也不會顯示。填這一項請用 `edit`，用 `set` 會留在指令紀錄裡。

套用設定後，送一則測試通知，並確認真的有收到：

```bash
sudo bash setting.sh notify-test
```

## 只傳某一天以後的資料

`RUNS` 裡已經有很多舊資料、不想全部傳到 NAS 時，設定起始日期：

```bash
sudo bash setting.sh set SINCE=2027-01-01
```

程式看**檔案的修改時間**：一批裡只要有一個檔案是那天以後的，整批都會傳；全部都是以前的才略過，日誌會記一次。HPE 也能設定，作用在 `RESULTS`。

之後想補傳某一批舊資料，直接指定名稱：

```bash
sudo batch-sync.sh all run001
```

## 更新或搬動工具

排程直接執行工具資料夾裡的程式，所以**一定要先停用排程，再換檔案**。設定存在 `/etc`，不會因為更新而不見。

1. 停用排程，等正在跑的那一輪結束：

   ```bash
   cd /opt/wgs-kit && sudo bash setting.sh disable
   ```

   再查看有沒有程式還在跑：

   ```bash
   pgrep -af 'batch-sync|batch-fetch'
   ```

   沒有顯示任何內容，才代表已經結束。

2. 換成新版，兩種擇一。

   用 git 安裝的：

   ```bash
   sudo git -C /opt/wgs-kit pull
   ```

   用離線包安裝的，先把舊的改名留著，再解開新的：

   ```bash
   cd ~ && sudo mv -T /opt/wgs-kit /opt/wgs-kit.old
   ```

   先照「把工具放到主機」核對新的離線包，看到 `OK` 再解開：

   ```bash
   sudo tar -xzf wgs-kit.tar.gz -C /opt --no-same-owner
   ```

3. 進入工具資料夾，依序執行 `mount`、`install`、`enable`。新版正常運作後，再刪除 `/opt/wgs-kit.old`；沒有刪除，下次更新會停在改名那一步。

**要搬到別的位置**：做完第 1 步後搬移資料夾，再從新位置執行第 3 步。忘記重新套用時，`status` 會提醒「排程執行的不是這個資料夾」。

## 移除

會移除程式的捷徑、排程、設定與 NAS 的掛載。**NAS 和本機的批次資料、日誌、傳送紀錄，以及工具資料夾都會保留。** 正在傳輸時會先擋下。

```bash
sudo bash setting.sh uninstall
```

輸入 `yes` 才會執行。之後重新安裝，已完成的批次不會重傳。`nfs-common`、`rsync`、`curl` 這些套件不會移除。確定不再使用時，再自己刪除工具資料夾。

## 新增可以使用 NAS 空間的人

NAS 空間只有 **root 和有完整 `sudo` 權限的人**能使用。一般帳號進不去。

**開始前**：在 P2i 新增帳號，要先取得 ONT 與客戶同意。每個人用自己的帳號，不共用。P2i 和 HPE 要各做一次。

> **完整 `sudo` 等於 root**：這個人可以改系統，也能刪除 NAS 上的資料。只給真正需要的管理者，建議 2 人。

1. 新增帳號，把 `alice` 換成真正的帳號名稱。過程會要求設定密碼，其他欄位可以按 Enter 跳過：

   ```bash
   sudo adduser alice
   ```

2. 給這個帳號 `sudo` 權限：

   ```bash
   sudo usermod -aG sudo alice
   ```

   `-aG` 的 `a` 不能漏掉，否則會把這個人從其他群組移除。

3. 要求第一次登入時改成自己的密碼：

   ```bash
   sudo chage -d 0 alice
   ```

4. 請本人**重新登入**，再執行下面的指令。空間 1 在兩台都有，空間 2 只有 HPE 有：

   ```bash
   sudo ls /mnt/wgs/space1
   ```

   **正常會看到**：輸入自己的密碼後，列出 NAS 上的批次。

5. 確認沒有 `sudo` 就進不去：

   ```bash
   ls /mnt/wgs/space1
   ```

   **正常會看到**：`Permission denied`。有 `sudo` 權限的人，也要在指令前加 `sudo` 才能使用。

查看目前誰有 `sudo` 權限：

```bash
getent group sudo
```

這只列出 `sudo` 群組。若主機曾在 `/etc/sudoers` 或 `/etc/sudoers.d/` 另外授權，要一併檢查。

**有人離職或不再需要時**，先收回 `sudo`：

```bash
sudo deluser alice sudo
```

再停用帳號，密碼和 SSH 金鑰都會失效。資料不會刪除：

```bash
sudo usermod --expiredate 1 alice
```

已經登入的連線不會立刻中斷，要請對方登出，或重開主機。

**還要注意**：這裡只管 NAS 空間。HPE 的 `RESULTS`、`WORK` 和 P2i 的 `RUNS` 是本機資料夾，誰能讀取要另外設定。

## 之後要改設定

已經知道要改哪一項時，用 `set` 一行改完，不必重答全部問題。例如 NAS 換了 IP：

```bash
sudo bash setting.sh set NAS_IP=192.168.1.50
```

一次可以改好幾項，用空格隔開。等號後面留空白就是清空：

```bash
sudo bash setting.sh set BWLIMIT=30m EVERY=30
```

值裡面有 `*` 時，要用單引號包起來：

```bash
sudo bash setting.sh set 'DONE_FILE=final_summary_*.txt'
```

`set` 會列出改了什麼。名稱或格式有一個不對，就全部不存。可用的名稱見下方變數表。

**`edit` 和 `set` 都只存設定，還沒生效。** 存好後依序執行：

```bash
sudo bash setting.sh disable
```

```bash
sudo bash setting.sh mount
```

```bash
sudo bash setting.sh install
```

```bash
sudo bash setting.sh enable
```

正在傳輸時會被擋下，等它跑完，不要強制中斷。

### NAS 換 IP

> 已在測試機通過（2026-12-30）。測試後又補了等待提示、略過已停用的排程，這兩處只在本機檢查過。

P2i 和 HPE **都要改**。NAS 管理者也要確認新 IP 上的 NFS 已開啟，而且仍允許這兩台連線。

**有事先安排（建議）**：

1. 兩台先執行 `disable`，等正在傳輸的那一輪跑完。
2. NAS 管理者換 IP。NAS 重開機後，先等約 2 分鐘。
3. 兩台各自執行 `set NAS_IP=新的IP`，再依序執行 `mount`、`install`、`enable`。

**NAS 已經突然換掉**：

1. 兩台先執行 `disable`，再執行 `set NAS_IP=新的IP`。舊 IP 連不上時，`disable` 可能要等 1.5～3 分鐘，不要中斷。
2. 執行 `mount`，卸載舊的空間最多等 3 分鐘。看到「完成」，就接著執行 `install`、`enable`。
3. 如果顯示「同步或分析還在執行」或「無法卸載」，等再久通常也不會好。這時要**重開這台主機**，開機後從 `mount` 繼續。

**重開主機的做法**：

1. **重開前先確認**：P2i 沒有正在定序，HPE 沒有正在分析。開始關機後就可能連不進去，沒辦法再確認。
2. 執行 `sudo reboot`，等 10 分鐘。測試時有兩次超過 5 分鐘還關不掉。
3. 超過 10 分鐘仍關不掉，才用電源鍵或遠端管理介面強制重開。第 1 步沒有確認過，就不可以強制重開。

重開不會弄丟 P2i 上的原始資料。傳到一半的批次，下次會自動重傳。

`mount` 測試寫入時最多等 120 秒。顯示「NAS 沒有回應」時，等 2 分鐘再執行一次；顯示「不能寫入」才需要檢查 NAS 的權限。

換成**另一台新的 NAS** 時，要先把舊資料搬過去。已完成的批次不會自動補傳。

## 查看狀態

```bash
sudo bash setting.sh status
```

最上面先看「目前狀況」和「每一批的狀態」：

```text
==== 目前狀況 ====

目前沒有在傳送
最近放到 NAS：run105（2026-12-31 17:47:49）
最近的失敗：沒有

==== 每一批的狀態 ====

批次                        檔案數    狀態                    時間
run106                      -         還沒寫完                -
run105                      6         已放到 NAS              2026-12-31 17:47:49

沒完成的原因：
  run106：尚未就緒：沒有完成檔 RUN_COMPLETE
```

- 失敗和沒完成的排最前面，最多列 20 批。HPE 會分成「從 NAS 取回、分析成果、成果放到 NAS」三欄。
- 顯示「失敗，下一輪會再試」不用處理；「失敗，要人工處理」要照原因處理。
- 這是主機自己的紀錄，不會連到 NAS。事後在 NAS 上刪除的資料，仍會顯示已完成。
- 有檔案沒放進批次資料夾時，會列出來提醒。這些檔案不會被傳送。

### 日誌

| 日誌 | 內容 |
|---|---|
| `/var/log/wgs-sync.log` | 傳送 |
| `/var/log/wgs-fetch.log` | HPE 取回 |
| `/var/log/wgs-notify.log` | 失敗通知 |

日誌每週換一個新檔，保留 12 週，舊的自動壓縮，更早的會刪除。由系統內建的 `logrotate` 執行，設定在 `/etc/logrotate.d/wgs-kit`。`uninstall` 會移除這個設定，日誌會留著。

## 可以改的變數

| 變數 | 預設值 | 意思 |
|---|---|---|
| `ROLE` | `p2i` | 這台是 `p2i` 還是 `hpe` |
| `NAS_IP` | 空白，必填 | NAS 的固定 IP |
| `SPACE1`、`SPACE2` | `/volume1/space1`、`/volume1/space2` | NAS 上兩個空間的 NFS 路徑 |
| `RUNS` | `/data/runs` | P2i 放定序資料的資料夾 |
| `RUN_DEPTH` | `1` | 只用在 P2i：每次定序的資料夾在 `RUNS` 底下第幾層，可填 1 到 5。`/data/實驗/樣本/批次` 要填 `RUNS=/data`、`RUN_DEPTH=3`。大於 1 時一定要填 `DONE_FILE`，NAS 上的批次名稱會變成 `實驗__樣本__批次` |
| `WORK` | `/data/work` | HPE 的**進貨區**：自動從空間 1 取回、核對過的原始資料。分析軟體從這裡讀 |
| `RESULTS` | `/data/results` | HPE 的**成品區**：分析做完的結果，會送到空間 2 |
| `DONE_FILE` | 空白 | 軟體全部做完時會多寫的檔案，要在批次資料夾的最上層。檔名每次不同時，用 `*` 代替會變的部分，例如 `final_summary_*.txt`。**不知道就留空白，填錯會永遠不傳**。測試機用 `RUN_COMPLETE` |
| `QUIET_MINUTES` | `60` | 沒有完成檔時，幾分鐘沒變動才算寫完 |
| `SINCE` | 空白 | 只傳這天以後的資料，例如 `2027-01-01`。空白代表全部都傳 |
| `EVERY` | `15` | 每輪做完後，隔幾分鐘再檢查一次。不是每天固定時間，不能填 `0` |
| `BWLIMIT` | `50m` | 傳到 NAS 的速度上限，`50m` 約為每秒 50 MB。`0` 是不限速，可能佔滿網路 |
| `READ_LIMIT` | `50m` | 從 NAS 讀取的速度上限，用在讀回比對與 HPE 取回。`0` 是不限速 |
| `NOTIFY_URL` | 空白 | 失敗時通知的 webhook 網址 |
| `NOTIFY_MAIL`、`SMTP_SERVER` | 空白 | 失敗時通知的信箱，以及寄信用的內部郵件主機，要一起填 |
| `NOTIFY_FROM` | 空白 | 通知信的寄件人。留空白就用 `NOTIFY_MAIL` |

進階設定，平常不用改：

| 變數 | 預設值 | 意思 |
|---|---|---|
| `MOUNT1`、`MOUNT2` | `/mnt/wgs/space1`、`/mnt/wgs/space2` | 掛載到本機哪裡，必須直接放在 `/mnt/wgs` 底下 |
| `STABLE_CHECKS`、`STABLE_INTERVAL` | `3`、`10` | 靜止檢查幾次、間隔幾秒 |
| `RESERVE_GIB` | `1` | 磁碟至少保留多少 GiB |
| `WATCH_SECONDS`、`WARN_REPEAT` | `30`、`600` | 幾秒檢查一次 NAS、幾秒重複警告一次 |
| `NAS_CHMOD` | `D0750,F0640` | 存到 NAS 的權限。清空代表由 NAS 決定 |
| `NFS_EXTRA` | 空白 | 額外的掛載選項。不可使用 `soft` |
| `FAKE` | `n` | 安裝模擬程式，只能用在測試機 |

完成標記 `_COMPLETE` 與清單 `MANIFEST.sha256` 的名稱故意不開放修改，因為 P2i 和 HPE 必須一致，改錯一邊就會失效。

## setting.sh 會動到哪些地方

| 位置 | 改什麼 |
|---|---|
| `/etc/wgs-kit.conf` | 你填的設定，只有 root 能讀 |
| `/etc/fstab` | 只增減標示 `wgs-kit` 的區塊。原檔備份在 `/etc/fstab.before-wgs-kit` |
| `/etc/wgs-sync.conf`、`/etc/wgs-fetch.conf`、`/etc/wgs-notify.conf`、`/etc/systemd/system/wgs-*` | 由設定產生。**不要直接改，下次安裝會被蓋掉** |
| `/etc/logrotate.d/wgs-kit` | 日誌輪替設定，由 `install` 產生 |
| `/usr/local/bin/` | 放捷徑，指向工具資料夾裡的程式 |
| `WORK`、`RESULTS` | 只有 HPE：資料夾不存在時建立 |
| `/mnt/wgs` | 建立並設成只有 root 能進入 |
| `/mnt/wgs/space1`、`/mnt/wgs/space2` | 建立並鎖定，避免沒掛載時誤寫進本機 |

需要時會安裝 `nfs-common` 與 `rsync`；有設定通知時，也會安裝 `curl`。它不會刪除任何批次資料，也不會更動 NAS 的設定。
