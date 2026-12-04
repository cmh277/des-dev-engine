#!/usr/bin/env bash
# 产物存在性硬校验（独立可执行，不依赖 source 状态）
#
# 用法：bash scripts/require_artifact.sh [--quiet] <环节名> <交接文件路径>
#
# --quiet：通过时不打印「产物校验通过」这行。失败信息不受影响，全量照出。
#
# 为什么独立成可执行脚本而不是 source 的函数：
#   Bash 工具每次调用都是新 shell，source 的函数状态传不过去。
#   写成函数时，忘记 source 就会 command not found，然后「命令失败但流程继续」，
#   比完全没有护栏更危险。可执行脚本没有状态，调一次跑一次，不会假通过。
#
# 退出码：0 = 通过；5 = 产物缺失/为空；64 = 用法错误
set -uo pipefail

QUIET=0
if [ "${1:-}" = "--quiet" ] || [ "${1:-}" = "-q" ]; then
  QUIET=1
  shift
fi

STAGE="${1:-}"
FILE="${2:-}"

if [ -z "$STAGE" ] || [ -z "$FILE" ]; then
  echo "用法: require_artifact.sh [--quiet] <环节名> <交接文件路径>" >&2
  exit 64
fi

# 目录会通过 -s 判定（目录的 size 通常 > 0），必须提前挡掉，
# 否则「传了个目录」会被误判成「产物已就绪」。
if [ -d "$FILE" ]; then
  echo "错误：$STAGE 期望的是文件，实际是目录：$FILE" >&2
  echo "流程中止：不自动重试，不降级继续。" >&2
  exit 5
fi

if [ -s "$FILE" ]; then
  bytes=$(wc -c < "$FILE" 2>/dev/null | tr -d ' \r')
  # 必须校验是纯数字：只挡空值不够，wc 异常时会返回脏值（如 "abc"），
  # 那样会打印出「校验通过（abc 字节）」这种假象。
  case "$bytes" in
    ''|*[!0-9]*)
      echo "错误：$STAGE 无法读取 $FILE（字节数异常：$bytes）" >&2
      echo "流程中止：不自动重试，不降级继续。" >&2
      exit 5
      ;;
  esac
  [ "$QUIET" -eq 0 ] && echo "[产物校验通过] $STAGE → $FILE（${bytes} 字节）"
  exit 0
fi

if [ -e "$FILE" ]; then
  echo "错误：$STAGE 空跑 —— 期望 $FILE，实际文件存在但为 0 字节" >&2
else
  echo "错误：$STAGE 空跑 —— 期望 $FILE，实际文件不存在" >&2
fi
echo "流程中止：不自动重试，不降级继续。" >&2
exit 5
