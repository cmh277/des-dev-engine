#!/usr/bin/env bash
# 一次性解析执行上下文，供各步骤 eval 使用。
#
# 解决的问题：SKILL.md 里步骤 2/4/6/7 各自重写了一遍
# 「校验 RUN 不是占位符 + 校验 N 是纯数字 + 沿链回溯找 plan」这套守卫，
# 四份重复代码既占篇幅又容易改漏一处。
#
# 用法：
#   eval "$(bash ctx.sh <任务目录>)"                # 自动取磁盘最大轮次；plan 可缺
#   eval "$(bash ctx.sh <任务目录> <轮次>)"         # 指定轮次
#   eval "$(bash ctx.sh --need-plan <任务目录>)"    # plan 必须存在，否则 rc=1
#
# 为什么默认允许 plan 缺失：步骤 2（派方案器）调用本脚本时，plan 还没产出——
# 它正是要建出 rN/ 目录供方案器写入。早先版本无条件要求 plan 存在，
# 导致首次运行必然失败（先有鸡先有蛋）。
# 需要 plan 的环节（步骤 4 派执行器、步骤 6 派验收器、步骤 7 分支）显式加 --need-plan。
#
# 成功时输出三行赋值（供 eval）：
#   N=1
#   RUN_R='...'
#   PLAN='...'      # 未找到时为空串
# 失败时不输出任何内容，错误写 stderr，退出码：
#   64 参数错 / RUN 是占位符 / N 非法
#    1 加了 --need-plan 但找不到任何 01-plan.md
#    2 任务目录不存在
set -uo pipefail

usage() { echo "用法: ctx.sh [--need-plan] <任务目录> [轮次]" >&2; exit 64; }

NEED_PLAN=0
if [ "${1:-}" = "--need-plan" ]; then
  NEED_PLAN=1
  shift
fi

RUN=${1:-}
N=${2:-}
[ -n "$RUN" ] || usage

# RUN 不得仍是文档里的尖括号占位符——原样拷进命令会建出带 <> 的目录，
# 后续每条路径都带病，而且这种目录名很难看出是错的。
case "$RUN" in
  *'<'*|*'>'*)
    printf 'ERROR: 任务目录里含尖括号，看起来占位符没替换：%s\n' "$RUN" >&2
    exit 64
    ;;
esac

[ -d "$RUN" ] || { printf 'ERROR: 任务目录不存在：%s\n' "$RUN" >&2; exit 2; }

RUN=$(cd "$RUN" && pwd -P)

if [ -z "$N" ]; then
  N=$(bash "$(dirname "${BASH_SOURCE[0]}")/latest_round.sh" "$RUN")
fi

case "$N" in
  ''|*[!0-9]*) printf 'ERROR: 轮次必须是纯数字，实际为「%s」\n' "$N" >&2; exit 64 ;;
esac

RUN_R="$RUN/r$N"

# plan 沿链回溯：本轮 → r(N-1) → … → r1
# 不变式：plan 不随轮次复制，返工轮沿用最近一份。只认上一轮会让 r3 起恒 FAIL。
PLAN=""
if [ -s "$RUN_R/01-plan.md" ]; then
  PLAN="$RUN_R/01-plan.md"
else
  for ((k = N - 1; k >= 1; k--)); do
    if [ -s "$RUN/r$k/01-plan.md" ]; then PLAN="$RUN/r$k/01-plan.md"; break; fi
  done
fi

if [ -z "$PLAN" ] && [ "$NEED_PLAN" -eq 1 ]; then
  printf 'ERROR: 找不到任何 01-plan.md（r1 至 r%s 全链都没有）\n' "$N" >&2
  exit 1
fi

printf 'N=%s\n' "$N"
printf 'RUN_R=%q\n' "$RUN_R"
printf 'PLAN=%q\n' "$PLAN"
