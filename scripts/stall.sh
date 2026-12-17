#!/usr/bin/env bash
# 停滞检测：回答「这个轮次还在推进，还是已经停了」。
#
# **这是诊断工具，不是门禁。** 与 netcheck.sh / precheck 同族：
# 只在「看起来不对」时跑，跑完不改变任何流程状态。
#
# 来历（2026-12-09 GH-ESA-DEV-1209B）：16:25:11 plan 落盘后，下一次落盘是
# 17:12:34 的 03-test.md —— **47 分钟静默**。这 47 分钟里主控只能反复
# `ls -la` 和 `wc -c` 猜进度，最后靠一条催促消息（且那条消息根本没送达，
# 见 2026-12-09 清单 #2 的受控实验）。
#
# 为什么判据是「产物 mtime 最大值」而不是派发计数：
#   .attempts 只在 verify 失败时变，它是失败计数器不是心跳——执行器正常干活时
#   它恒为 0，用它判停滞等于永远判不出。
# 为什么不让执行器自己写心跳文件：1.4.0 的教训是「流程里没有任何一步会记得写
#   标记，漏写等于门禁永久失效」。而这里写标记的人必须是被服务的人自己，
#   动机才自洽 —— 所以豁免标记（.expect-long）由**主控**写，不是执行器写。
#
# 用法：
#   stall.sh <轮次目录>                 # 默认 --warn 10 --stop 25
#   stall.sh <轮次目录> --warn 10 --stop 25
#   stall.sh <轮次目录> --json          # 单行 JSON，供脚本消费
#   stall.sh <轮次目录> --record        # 额外记一行到 .stall-ledger.tsv（默认关）
#
# 退出码：
#   0  SILENT / WARN —— 继续等。WARN 只表示「该开始怀疑」，**不许**据此 TaskStop
#   4  STALL —— 允许 TaskStop 后主控接手
#      **不用 3**：3 被 `lane-full.md` 的 `stop-limit`（4 轮上限仍 FAIL）占着，
#      两者调用方动作不同（4=停代理自己接手，3=交用户决策），共码会让主控
#      看到 3 时分不清该不该自己动手。v2.11.2 起独立（P0-2）。
#  64  参数错误 / 目录不存在 / **无法判定**
#      「无法判定」指产物存在但一个都读不到 mtime（stat 全失败）。它与 4 必须分开：
#      4 是「代理停了，去接手」，64 是「我这次没看成，去查环境」。v2.11.3 起（P1-3）。
#
# 已知边界（不假装没有）：
#   - `touch` 会让装死的进程看起来活着：它只能证明「有人在写」，不能证明「写得对」。
#   - mtime 在未来（时钟回拨 / 网络盘）一律按「刚写过」处理，不报假停滞。
#   - 空轮次目录用目录自身 mtime 兜底。
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# 取选项值前的护栏：参数不足时立即报错退出，避免 while 循环反复取同一选项挂死。
# 同 des.sh 的同名函数；这里是 `set -u` 无 `-e`，`shift 2` 同样会静默失败。
need_val() {
  if [ "$2" -lt 2 ]; then
    echo "错误：$1 缺少值（例：$1 30）" >&2
    exit 64
  fi
}

WARN=10
STOP=25
JSON=0
RECORD=0
DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --warn)   need_val --warn "$#"; WARN=${2:-10}; shift 2 ;;
    --stop)   need_val --stop "$#"; STOP=${2:-25}; shift 2 ;;
    --json)   JSON=1; shift ;;
    --record) RECORD=1; shift ;;
    # 帮助取「第 2 行到 set 行之前」——不写死行号：v2.11.2 加三行注释时
    # 写死的 '2,40p' 就把 `set -uo pipefail` 当帮助打印了出来。
    -h|--help) sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "未知参数：$1" >&2; exit 64 ;;
    *)  DIR=$1; shift ;;
  esac
done

case "$WARN" in ''|*[!0-9]*) echo "错误：--warn 必须是非负整数，实收「$WARN」" >&2; exit 64 ;; esac
case "$STOP" in ''|*[!0-9]*) echo "错误：--stop 必须是非负整数，实收「$STOP」" >&2; exit 64 ;; esac

# WARN 必须 ≤ STOP（v2.11.3，P2-5）。孤立地看两个值都「合法」——都是非负整数，
# 所以旧版放行，然后 WARN 区间被 STOP 挤掉：`--warn 30 --stop 10` 下任何静默
# 都直接 STALL，warn 那一档等于不存在。**参数各自合法但组合无意义**这类错误
# 最容易被逐项校验漏掉，必须在两个值都就位之后再判一次。
if [ "$WARN" -gt "$STOP" ]; then
  echo "错误：--warn（$WARN）不能大于 --stop（$STOP）——否则 WARN 区间不存在，静默一下就报 STALL" >&2
  exit 64
fi
[ -n "$DIR" ] || { echo "用法：des.sh stall <轮次目录> [--warn 10] [--stop 25] [--json] [--record]" >&2; exit 64; }
[ -d "$DIR" ] || { echo "错误：目录不存在 $DIR" >&2; exit 64; }
DIR=$(cd "$DIR" && pwd -P)

# 产物集合 = 交接文件（*.md）+ 校验缓存（.verified）+ 失败计数（.attempts）。
# 排除两样：
#   .expect-long —— 豁免声明是我们自己写的，写它不算「执行器在推进」；
#   04-usage.md  —— 任务收尾才写，与新轮次进度无关。
# 口径必须与 des.sh 的 status 静默列一致，否则两处会给出互相矛盾的分钟数。
files=$(find "$DIR" -maxdepth 1 -type f 2>/dev/null \
  | grep -E '\.md$|/\.(verified|attempts)$' \
  | grep -v '/04-usage\.md$' | sort)

now=$(date +%s)
max_epoch=0
max_name=""
max_when=""
report=""

if [ -n "$files" ]; then
  # stat 成功计数：区分「没有产物」与「有产物但读不到」。
  # 两者的 max_epoch 都会停在 0，但含义完全相反——前者是正常空轮次（用目录
  # mtime 兜底），后者是**环境故障**。v2.11.2 不区分，实测 stat 全失败时输出
  # 「静默 29958002 分钟」并判 STALL，主控会据此 TaskStop 一个还在正常干活的
  # agent（P1-3）。诊断没做成 ≠ 代理停了，必须分流。
  ok_cnt=0
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    e=$(stat -c %Y "$f" 2>/dev/null) || continue
    case "$e" in ''|*[!0-9]*) continue ;; esac
    ok_cnt=$((ok_cnt+1))
    name=$(basename "$f")
    when=$(stat -c %y "$f" 2>/dev/null | cut -c1-16)
    report="$report$e	$name	$when
"
    if [ "$e" -gt "$max_epoch" ]; then max_epoch=$e; max_name=$name; max_when=$when; fi
  done <<EOF
$files
EOF
  if [ "$ok_cnt" -eq 0 ]; then
    echo "错误：产物存在但一个都读不到 mtime（stat 全失败），本次停滞判定无效" >&2
    echo "      目录：$DIR" >&2
    echo "      这不是停滞——是环境读不了盘。先查磁盘/权限/stat 是否被顶替，不要 TaskStop。" >&2
    exit 64
  fi
else
  # 空轮次：用目录自身 mtime 兜底，否则会算出一个荒谬的「静默几十年」。
  max_epoch=$(stat -c %Y "$DIR" 2>/dev/null || echo 0)
  case "$max_epoch" in ''|*[!0-9]*) max_epoch=0 ;; esac
  # 名字与时间必须成对赋值：只在别处 stat 文件名的话，这里会因为
  # "$DIR/（空目录）" 不存在而输出一个「?」，与上一行的目录时间对不上。
  max_name="（空目录）"
  max_when=$(stat -c %y "$DIR" 2>/dev/null | cut -c1-16)
  report="$max_epoch	（目录）	$max_when
"
fi

silence=$(( (now - max_epoch) / 60 ))
[ "$silence" -lt 0 ] && silence=0        # mtime 在未来：按「刚写过」处理

last_when="$max_when"

# 有效阈值：默认 --stop，若有 .expect-long 声明 minutes=N 则取 max(stop, N+5)。
# +5 是缓冲，不是拍脑袋：声明值本身是估计，卡在临界点报红等于把估计误差
# 变成误报；而误报的代价是主控去 TaskStop 一个正常工作的 agent。
eff_stop=$STOP
relax_note=""
if [ -f "$DIR/.expect-long" ]; then
  # 取值**不做字符过滤**：v2.11.2 用 `tr -dc '0-9'` 洗数字，把 `minutes=-30`
  # 洗成了「30」，于是负数被当成正数采信，有效阈值从 25 抬到 35，
  # 把本该 STALL/rc=4 的现场降成 WARN/rc=0（P1-2）。
  # 方向错在「漏报停滞」——正是这套工具最不该错的方向，所以改为**先验格式**：
  # 只有纯数字才算声明，其余一律判定为非法并显式说出被忽略的值。
  # 降级到默认阈值只会更吵、不会漏报，失败方向是安全的。
  mins_raw=$(grep -m1 -iE '^[[:space:]]*minutes[[:space:]]*=' "$DIR/.expect-long" 2>/dev/null \
    | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*$//' | tr -d '\r')
  if [ -n "$mins_raw" ]; then
    case "$mins_raw" in
      *[!0-9]*)
        relax_note=".expect-long 声明无效（minutes=${mins_raw}），已忽略并按默认阈值 ${eff_stop} 判"
        mins_raw="" ;;
    esac
  fi
  if [ -n "$mins_raw" ]; then
    mins=$mins_raw
    cand=$((mins + 5))
    if [ "$cand" -gt "$eff_stop" ]; then
      eff_stop=$cand
      relax_note="已按 .expect-long 声明放宽到 ${eff_stop} 分钟（声明 ${mins} + 5 缓冲）"
    else
      relax_note=".expect-long 声明 ${mins} 分钟，未超过默认阈值 ${eff_stop}，按 ${eff_stop} 判"
    fi
  fi
fi

if [ "$silence" -ge "$eff_stop" ]; then
  verdict=STALL; rc=4
elif [ "$silence" -ge "$WARN" ]; then
  verdict=WARN; rc=0
else
  verdict=SILENT; rc=0
fi

# 最近 3 个产物，按时间倒序
top3=$(printf '%s' "$report" | awk -F'\t' 'NF>=3 && $1+0>0 {print $1"\t"$2"\t"$3}' | sort -rn | head -3)

if [ "$JSON" -eq 1 ]; then
  esc=$(printf '%s' "$max_name" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '{"verdict":"%s","silence_minutes":%d,"warn":%d,"stop":%d,"effective_stop":%d,"last_artifact":"%s","last_write":"%s","exit":%d}\n' \
    "$verdict" "$silence" "$WARN" "$STOP" "$eff_stop" "$esc" "${last_when:-}" "$rc"
else
  case "$verdict" in
    SILENT)
      printf 'SILENT: 静默 %d 分钟 < %d（warn，最近产物 %s %s）\n' \
        "$silence" "$WARN" "$max_name" "${max_when:-?}" ;;
    WARN)
      printf 'WARN: 静默 %d 分钟，已过 warn %d、未到 stop %d（最近产物 %s %s）\n' \
        "$silence" "$WARN" "$eff_stop" "$max_name" "${max_when:-?}" ;;
    *)
      printf 'STALL: 静默 %d 分钟 ≥ %d（最近产物 %s %s）\n' \
        "$silence" "$eff_stop" "$max_name" "${max_when:-?}" ;;
  esac
  printf '       产物（近 3）：'
  first=1
  while IFS='	' read -r _e n w; do
    [ -n "${n:-}" ] || continue
    if [ "$first" -eq 1 ]; then printf '%s %s' "$n" "$w"; first=0
    else printf ' / %s %s' "$n" "$w"; fi
  done <<EOF
$top3
EOF
  printf '\n'
  [ -n "$relax_note" ] && printf '       %s\n' "$relax_note"
  if [ "$verdict" = "STALL" ]; then
    echo '       建议：TaskStop 后主控接手。**不要发 SendMessage** —— 运行期消息不投递，'
    echo '             你以为催到了，其实它要在跑完后才收到，只会多烧一轮上下文。'
  elif [ "$verdict" = "WARN" ]; then
    echo '       建议：先别动手。再等一个窗口，若仍无新产物再跑一次 stall（届时会判 STALL）。'
  fi

  # TSV 账本只用于「阈值校准」这一个目的：没有分布，10/25 这两个数一个月后
  # 仍然只能靠感觉——那正是 1.5.0 立门禁账本想解决的问题。
  # 默认关、必须显式 --record：stall 是只读诊断，默认写盘会污染「只读」这条性质。
  if [ "$RECORD" -eq 1 ]; then
    ledger="${WORKBUDDY_RUNS_ROOT:-${RUNS_ROOT:-$HOME/.workbuddy/runs}}/.stall-ledger.tsv"
    mkdir -p "$(dirname "$ledger")" 2>/dev/null
    [ -s "$ledger" ] || printf '时间\t任务\t轮次\t判定\t静默分钟\t阈值\t最近产物\n' > "$ledger" 2>/dev/null
    task=$(basename "$(dirname "$DIR")")
    round=$(basename "$DIR")
    printf '%s\t%s\t%s\t%s\t%d\t%d\t%s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$task" "$round" "$verdict" "$silence" "$eff_stop" "$max_name" \
      >> "$ledger" 2>/dev/null || echo "   （账本写入失败，判定不受影响）" >&2
  fi
fi

exit "$rc"
