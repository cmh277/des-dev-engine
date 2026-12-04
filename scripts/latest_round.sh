#!/usr/bin/env bash
# 取任务目录下最大的轮次号（纯数字，不带 r 前缀、不带路径）
#
# 用法：bash scripts/latest_round.sh <任务目录>
# 输出：轮次号，如 10；目录下没有任何 rN 时输出 1
#
# 为什么独立成脚本：
#   `ls -d "$RUN"/r* | tail -1` 这类写法在字符串排序下会把 r10 排在 r2 前面，
#   且容易把完整路径当轮次号用，进而拼出 r1/r2/r10 这种嵌套野路径。
#   这里用 sort -n 数值排序，并严格只输出数字。
#
# 为什么排除 r0：
#   轮次从 r1 起（SKILL.md「首轮也叫 r1，不存在根目录裸文件形态」），r0 是
#   手工建错的目录。旧版 `tail -1` 会把它当最新轮次返回 0，ctx.sh 随即拼出
#   "$RUN/r0"，后续每条产物路径都指向这个非法轮次——而报错信息里只会显示
#   一个看起来很正常的路径，很难看出是轮次号错了。实测：目录只含 r0 时
#   旧版输出 0，已改为一律取 >=1 的轮次，无合法轮次时回落 1。
set -uo pipefail

RUN="${1:-}"
if [ -z "$RUN" ]; then
  echo "用法: latest_round.sh <任务目录>" >&2
  exit 64
fi
if [ ! -d "$RUN" ]; then
  echo "错误：任务目录不存在：$RUN" >&2
  exit 64
fi

latest=$(find "$RUN" -maxdepth 1 -type d -name 'r[0-9]*' 2>/dev/null \
         | sed 's#.*/r##' \
         | grep -E '^[0-9]+$' \
         | awk '$1 + 0 >= 1' \
         | sort -n \
         | tail -1)

printf '%s\n' "${latest:-1}"
