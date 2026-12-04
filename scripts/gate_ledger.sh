#!/usr/bin/env bash
# 门禁埋点：记录 plan 格式门禁的每一次判定，用来算门禁到底有没有用。
#
# 为什么需要它：plan 子块门禁（v1.4.0 起 v2 任务硬拦）到底有没有用，
# 光看代码看不出来——拦下的可能是真问题，也可能只是方案器忘了填格式。
# 没有数据就只能靠感觉，而感觉在「这机制是我自己加的」这件事上必然偏向乐观。
#
# **只记事件，不改判定**：本脚本永远以 0 退出，任何失败都只提示不阻塞。
# 埋点搞挂流程比没有埋点更糟——那是把观测手段变成了新的故障源。
#
# 用法：
#   gate_ledger.sh record <轮次目录> <门禁名> <PASS|FAIL> [备注] [文件指纹]
#   gate_ledger.sh report                      # 汇总：曾拦率 + 遗留率 + 样本量
#   gate_ledger.sh path                        # 打印账本路径
#
# 指纹（v2.8.0 第 9 列）：产物文件 sha256 前 12 位。同一「任务/轮次/门禁」
# 的结论与指纹都没变时不重复记账——内容没改，结论不可能变，重复记只是在
# 给「事件总数」掺水。要强制全量记账（取证）时置 GATE_LEDGER_NO_DEDUPE=1。
#
# 门禁名（与 check_contract.sh 里的检查项一一对应）：
#   plan.global-constraints    全局约束子块缺失/条数不足
#   plan.implicit-risk         隐含风险子块缺失
#   plan.implicit-risk-empty   隐含风险填了行但验收项列留空
#
# 退出码：恒为 0（埋点失败不影响主流程）
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# 账本根变量统一为 WORKBUDDY_RUNS_ROOT（v2.1.0，问题清单 #6），
# RUNS_ROOT 保留为兼容别名。旧版只认 RUNS_ROOT，与其余三个脚本
# （new_run/usage/prune 都用 WORKBUDDY_RUNS_ROOT）不一致——
# 曾三次导致「任务落在隔离目录、门禁事件却写进真实账本」的污染。
runs_root=${WORKBUDDY_RUNS_ROOT:-${RUNS_ROOT:-"$HOME/.workbuddy/runs"}}
LEDGER="$runs_root/.gate-ledger.tsv"
HDR=$'时间\t项目\t任务\t轮次\t格式\t门禁\t结果\t备注\t指纹'

# 从轮次目录反推「项目/任务/轮次」三元组。
# 目录形态是 runs/<项目>/<任务>/r<N>；显式路径模式可能不在 runs 下，
# 那时退化成「取最后三层」，宁可标签不准也不丢事件。
locate() { # $1=轮次目录
  local d=$1 p t n
  d=$(cd "$d" 2>/dev/null && pwd -P) || { printf '%s\t%s\t%s\n' "-" "-" "-"; return; }
  n=$(basename "$d")
  case "$n" in
    r[0-9]*) : ;;
    *) n="-" ;;
  esac
  t=$(basename "$(dirname "$d")")
  p=$(basename "$(dirname "$(dirname "$d")")")
  [ -n "$p" ] || p="-"
  [ -n "$t" ] || t="-"
  printf '%s\t%s\t%s\n' "$p" "$t" "$n"
}

# 读任务层 .format 的 plan-format 值。与 check_contract.sh 的 plan_format_of
# 保持同一口径——两处口径不一致的话，报表里的「格式」列就对不上门禁行为。
fmt_of() { # $1=轮次目录
  local d=$1 base v
  for base in "$d" "$d/.."; do
    if [ -f "$base/.format" ]; then
      v=$(grep -m1 -iE '^[[:space:]]*plan-format[[:space:]]*=' "$base/.format" 2>/dev/null \
        | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r"\047')
      case "$v" in
        ''|*[!0-9]*) echo "?" ;;
        *) echo "$v" ;;
      esac
      return 0
    fi
  done
  echo "-"
}

cmd_record() { # $1=轮次目录 $2=门禁名 $3=PASS|FAIL $4=备注 [$5=文件指纹]
  local dir=${1:-} gate=${2:-} result=${3:-} note=${4:-} fp=${5:-}
  { [ -n "$dir" ] && [ -n "$gate" ] && [ -n "$result" ]; } || exit 0

  local proj task round fmt
  IFS=$'\t' read -r proj task round <<< "$(locate "$dir")"
  fmt=$(fmt_of "$dir")

  # 备注里的 tab / 换行会毁掉 TSV 的列对齐，统一压成空格。
  # 这是唯一必须做的清洗：不清洗的话一行坏数据会让 report 的全部统计错位。
  note=$(printf '%s' "$note" | tr '\t\n' '  ')
  fp=$(printf '%s' "$fp" | tr '\t\n' '  ')

  mkdir -p "$runs_root" 2>/dev/null || exit 0
  [ -s "$LEDGER" ] || printf '%s\n' "$HDR" > "$LEDGER" 2>/dev/null || exit 0

  # 同一份产物 + 同一道门禁 + 同一结论 → 不重复记账（v2.8.0）。
  # 实测 456 行里 361 行（79%）是这种重复，单个门禁最高重复 24 次：
  # 主控反复 verify 同一份没改过的产物，结论不可能变，账本却每次都长一行。
  # 判据用**文件指纹**而不是只看结论：内容真改了但结论仍 PASS 时必须记新行，
  # 否则「改完复核过」这段证据就丢了。旧行没有指纹列时一律照记，不静默吞。
  if [ -n "$fp" ] && [ "${GATE_LEDGER_NO_DEDUPE:-}" != "1" ]; then
    local last
    last=$(awk -F'\t' -v p="$proj" -v t="$task" -v r="$round" -v g="$gate" '
      $2==p && $3==t && $4==r && $6==g {res=$7; sha=$9}
      END { if (res!="") printf "%s\t%s", res, sha }' "$LEDGER" 2>/dev/null)
    if [ "$last" = "$result	$fp" ]; then
      exit 0
    fi
  fi

  printf '%s\t%s\t%s\t%s\tv%s\t%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$proj" "$task" "$round" "$fmt" "$gate" "$result" "$note" "$fp" \
    >> "$LEDGER" 2>/dev/null
  exit 0
}

cmd_report() {
  if [ ! -s "$LEDGER" ]; then
    echo "暂无埋点数据：$LEDGER"
    echo "等有 v2 任务跑过 plan 校验后自动产生。"
    return 0
  fi

  echo "门禁埋点：$LEDGER"
  echo

  # 统计口径：**按「任务 + 门禁」去重，同时给出两个互不替代的指标**。
  #
  # 为什么必须去重：一次 verify 会记 PASS 和 FAIL 两类行，同一任务重试又会再记一遍。
  # 若按事件行直接统计，分母会变成「校验次数」——重试越多的任务权重越大，
  # 触发率被反复重试放大。实测 2 个真实任务攒出 72 行，算出的 3% 全无意义。
  #
  # ── 为什么是两个指标而不是一个 ──────────────────────────────────
  # v1.9.0 及以前只有一个「拦截率」，口径是「取任务最后一次结果，还是 FAIL 才算拦截」。
  # 实测证明这个口径把**最成功的情况**排除在外：
  #   拦下 → 当场改好 → PASS   ← 门禁真正起作用了，却记 0 拦截
  #   拦下 → 一直不改 → 废弃     ← 门禁没促成修复，反而记 1 拦截
  # 于是报表只统计「拦下但没修好」，指标名为「拦截率」，实为「遗留违规率」。
  # v1.9.0 的 B 方案（全局约束要求至少一条实值）正是基于「36 次检查 0 次拦截
  # = 门禁纯成本」而加的，而那个 0 有一部分就是这个口径造成的假象。
  #
  # 现在两个都报，各自回答不同的问题：
  #   曾拦截率（ever）  = 曾经出现过 FAIL 的任务数 ÷ 受约束任务数
  #                       → 门禁有没有约束到实际行为。这是「门禁有没有用」。
  #   遗留违规率（resid）= 最后一次仍是 FAIL 的任务数 ÷ 受约束任务数
  #                       → 拦下之后有没有真被修好。这是「门禁严不严」。
  #
  # 「ever」用粘性标记：一旦 FAIL 过就永久记 1，后续 PASS 不覆盖。
  # 「resid」仍取最后一次结果：任务后来修好了就该算通过，否则修好也白修。
  # 两个值都不含对方的信息，任何一个单独看都会得出错误结论。
  echo "  门禁                          样本  曾拦  曾拦率  遗留  遗留率"
  echo "  ----------------------------  ----  ----  ------  ----  ------"
  awk -F'\t' 'NR>1 {
      k = $2 "/" $3 "/" $6
      gate[k] = $6
      if ($7 == "FAIL") ever[k] = 1     # 粘性：拦过就一直算拦过
      last[k] = $7                      # 后来者覆盖，取最后一次
    }
    END {
      for (k in last) {
        g = gate[k]; tot[g]++
        if (ever[k])  ev[g]++
        if (last[k] == "FAIL") rs[g]++
      }
      for (g in tot) {
        er = tot[g] ? sprintf("%.0f%%", ev[g]*100/tot[g]) : "-"
        rr = tot[g] ? sprintf("%.0f%%", rs[g]*100/tot[g]) : "-"
        printf "  %-28s  %4d  %4d  %6s  %4d  %6s\n", \
               g, tot[g]+0, ev[g]+0, er, rs[g]+0, rr
      }
    }' "$LEDGER" | sort

  local tasks
  tasks=$(awk -F'\t' 'NR>1 {print $2"/"$3}' "$LEDGER" | sort -u | wc -l | tr -d ' ')

  echo
  echo "  事件总数：$(awk 'NR>1' "$LEDGER" | wc -l | tr -d ' ') 行"
  echo "  去重后任务数：$tasks 个"
  echo
  echo "  判读（三个指标要一起看，缺一个都会得出反向结论）："
  echo "    曾拦率 = 0      → 门禁从未触发。先查是不是没被真正检验过（样本太少），"
  echo "                       确认没触发才说明这道门禁是纯成本。"
  echo "    曾拦率 > 0 且遗留率 = 0 → 门禁有效：拦下之后都改好了。**这是最好的状态**，"
  echo "                       不要因为「没遗留」就当成没起作用。"
  echo "    遗留率 > 0      → 拦下的没修好。要么方案器一直漏填（改 planner.md 的措辞），"
  echo "                       要么门禁判据本身有问题。"
  echo
  if [ "$tasks" -lt 10 ]; then
    echo "  ⚠ 样本量 $tasks 个任务 < 10，百分比只能当参考，**不足以支撑「撤销/保留门禁」的决定**。"
    echo "    要拿它做取舍，先攒够样本。"
  else
    echo "  样本量 $tasks 个任务，可做趋势判断。"
  fi
}

case "${1:-}" in
  record) shift; cmd_record "$@" ;;
  report) shift; cmd_report ;;
  path)   echo "$LEDGER" ;;
  *)      echo "用法: gate_ledger.sh <record|report|path> ..." >&2; exit 2 ;;
esac
exit 0
