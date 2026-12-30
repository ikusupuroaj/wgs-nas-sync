#!/usr/bin/env bash
# fake-sequencer.sh：模擬定序儀產生一批資料，全部寫完才建立完成檔
# 用法：fake-sequencer.sh 批次名稱 [small|big|many]    small 約 200 MiB；big 含一個 10 GiB 檔案；many 有 5000 個小檔
# 測試用：NO_DONE=1 表示不建立完成檔
set -euo pipefail
# shellcheck source=/dev/null
source /etc/wgs-sync.conf
batch=${1:?請提供批次名稱}; size=${2:-small}; dir=$SRC_ROOT/$batch
mkdir "$dir"
mkdir -p "$dir/pod5" "$dir/fastq pass"
if [[ $size == big ]]; then
  head -c 10G /dev/urandom > "$dir/pod5/big.pod5"
elif [[ $size == many ]]; then
  head -c 100000K /dev/urandom | split -b 20K -a 4 -d - "$dir/pod5/small_"
  head -c 1M /dev/urandom > "$dir/fastq pass/reads 1.fastq"
else
  for i in 1 2 3; do head -c 40M /dev/urandom > "$dir/pod5/part_$i.pod5"; sleep 2; done
  for i in 1 2; do head -c 40M /dev/urandom > "$dir/fastq pass/reads $i.fastq"; sleep 2; done
fi
[[ ${NO_DONE:-0} == 1 || -z $DONE_FILE ]] || date '+%FT%T%z' > "$dir/${DONE_FILE//\*/test}"
echo "已產生 $dir"
