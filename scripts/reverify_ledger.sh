#!/usr/bin/env bash
# 历史验收结果回写账本（C4，v2.11.0）
#
# 为什么需要它：DES 有 41 个任务目录，但 2026-12-16 之前的验收结论只写在
# `03-accept.md` 正文里，没有一个可统计的机器可读账本。想回答「历史上有多少
# 轮次其实没验成」得逐个翻文件。本脚本把**能够复现的历史判据**实跑一遍并记账，
# 记的是「我今天跑出来是什么」，不是「当时写了什么」。
#
# **只读取证，不改任何项目文件**：这些判据文件在项目侧，本脚本只执行并记录结果。
# 这是 D6（只改 DES、不动项目仓库）的具体落实——读不是改。
#
# 用法：
#   bash scripts/reverify_ledger.sh            # 跑全部并追加
#   bash scripts/reverify_ledger.sh --list     # 只列当前账本
#
# 账本：<runs根>/.reverify-ledger.tsv
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
LEDGER="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/.reverify-ledger.tsv"
HDR='时间\t任务\t判据\t结果\t退出码\t备注'

if [ "${1:-}" = "--list" ]; then
  [ -s "$LEDGER" ] || { echo "（回写账本尚无记录）"; exit 0; }
  cat "$LEDGER"
  exit 0
fi

PROJ="${ESA_PROJECT_ROOT:-F:/AIWork/01-Projects/EnglishStudy}"
mkdir -p "$(dirname "$LEDGER")" 2>/dev/null
[ -s "$LEDGER" ] || printf "$HDR\n" > "$LEDGER" \
  || { echo "错误：无法创建账本 $LEDGER" >&2; exit 1; }

ADD=0
record() { # $1=任务 $2=判据 $3=结果 $4=退出码 $5=备注
  local t=$1 j=$2 res=$3 rc=$4 note=$5
  # 幂等：同一任务+判据只留最新一行，重跑不堆历史。
  # 这个账本记的是「当前可复现的状态」，不是「每次都跑了」的流水账。
  if [ -s "$LEDGER" ]; then
    awk -F'\t' -v t="$t" -v j="$j" 'BEGIN{OFS="\t"} NR==1 || !($2==t && $3==j)' \
      "$LEDGER" > "$LEDGER.tmp" 2>/dev/null && mv "$LEDGER.tmp" "$LEDGER" 2>/dev/null
    rm -f "$LEDGER.tmp" 2>/dev/null
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$t" "$j" "$res" "$rc" "$note" >> "$LEDGER"
  ADD=$((ADD + 1))
  printf '  %-32s %-28s %-16s rc=%s\n' "$t" "$j" "$res" "$rc"
}

# 跑一个判据文件并记账。$1=任务 $2=判据相对路径 $3=备注
run_one() {
  local t=$1 rel=$2 note=$3 full out rc line
  full="$PROJ/$rel"
  if [ ! -s "$full" ]; then
    record "$t" "$rel" "判据文件不存在" "-" "跳过"
    return
  fi
  out=$(cd "$PROJ" && timeout 300 node "$rel" 2>&1)
  rc=$?
  # 结果摘要：取「N 通过 / M 失败」那一行；没有就取末行前 40 字。
  line=$(printf '%s\n' "$out" | grep -oE '[0-9]+ 通过[^0-9]*[0-9]+ 失败' | tail -1)
  [ -n "$line" ] || line=$(printf '%s\n' "$out" | grep -vE '^\s*$' | tail -1 | cut -c1-40)
  [ -n "$line" ] || line="(无输出)"
  record "$t" "$rel" "$line" "$rc" "$note"
}

echo "== 历史验收结果回写（只读取证，不改项目文件）=="
echo "项目：$PROJ"
echo

# 7 份 2026-12-16 实跑证据（方案 6.x 所列）。任务名用产物目录名，便于与 runs/ 对齐。
run_one "keep-unit-on-mode-switch" "tests/verify-mode-keep-unit.js" "历史PASS重验"
run_one "daily-same-day-scope"     "tests/verify-daily-scope.js"    "历史PASS重验"
run_one "daily-coverage"           "tests/verify-daily-coverage.js" "历史PASS重验"
run_one "daily-fold"               "tests/verify-daily-fold.js"     "历史PASS重验"
run_one "daily-source"             "tests/verify-daily-source.js"   "历史PASS重验"
run_one "ledger-sync"              "tests/verify-ledger-sync.js"    "历史PASS重验"
run_one "phrase-slots-1214b"       "tests/verify-slots-1214b.js"    "历史PASS重验"

# 不可追溯项：当年零命令，不伪造。记一行「不可追溯」本身就是证据——
# 它说明这份历史验收没有留下任何可复算的东西，比留空更诚实。
record "add-pep-textbooks" "(无判据文件)" "不可追溯（原验收无命令）" "-" "不伪造"

echo
echo "已写入 $ADD 行 → $LEDGER"
