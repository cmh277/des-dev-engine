#!/usr/bin/env bash
# 网络故障诊断：任务中断后回答「刚才是不是网络问题」。
#
# **这是诊断工具，不是前置关卡。** 一开始打算做成「每次派发前先探活」，
# 实测后否掉了，两个理由：
#   1. 太慢。Windows 下 nslookup 单域名 3 秒以上，两个端点串行 6.6 秒；
#      为了防网络问题先给每一步加 6 秒固定开销，等于自己制造了一个更大的问题。
#   2. 会误判。本机 curl 走 HTTPS 返回 35（TLS 被中间层拦截），但客户端本身
#      工作正常——拿 TLS 探测当门禁，会把每次派发都判成「断网」。
# 诊断工具没有这两个问题：只在出事时跑，慢一点无所谓，而且以历史日志为主证据，
# 不依赖「现在这一刻能不能连通」这种既不可靠又易变的信号。
#
# 用法：
#   netcheck.sh              # 读最近 30 分钟故障日志 + 一次实时 DNS 检查
#   netcheck.sh --log-only   # 只读日志，不联网（秒出）
#   netcheck.sh --minutes 60 # 改回看窗口
#
# 退出码：
#   0  没发现网络问题（或无法判断）
#   1  发现明确网络故障（可直接归因）
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
LOG="${WB_NET_LOG:-$HOME/.workbuddy/logs/network-failover.jsonl}"

# 取选项值前的护栏：参数不足时立即报错退出，避免 while 循环反复取同一选项挂死。
# 同 des.sh 的同名函数；这里是 `set -u` 无 `-e`，`shift 2` 同样会静默失败。
need_val() {
  if [ "$2" -lt 2 ]; then
    echo "错误：$1 缺少值（例：$1 60）" >&2
    exit 64
  fi
}

MINUTES=30
LOG_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --log-only) LOG_ONLY=1; shift ;;
    --minutes)  need_val --minutes "$#"; MINUTES=${2:-30}; shift 2 ;;
    # 帮助取「第 2 行到 set 行之前」——不写死行号，加注释不会再越界打出代码。
    -h|--help)  sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

echo "网络故障诊断（回看最近 $MINUTES 分钟）"
echo

# 时区陷阱：日志里是 UTC（tz 后缀 Z），本机是 UTC+8。
# 用 date -u 算窗口，再用字符串比较前缀匹配，避开解析时间戳——
# Windows Git Bash 的 date 对 ISO8601 的 -d 支持不稳，硬解析容易静默算错。
now_utc=$(date -u +%Y-%m-%dT%H:%M:%S)
window_start=$(date -u -d "$MINUTES minutes ago" +%Y-%m-%dT%H:%M 2>/dev/null)

if [ ! -s "$LOG" ]; then
  echo "  找不到日志：$LOG"
  echo "  无法从日志判断。若任务刚中断，先看客户端是否提示网络异常。"
  exit 0
fi

# 统计窗口内的失败。日志是 JSONL，用 grep 取时间戳前缀做窗口过滤，
# 不引 jq——本机不一定有，而这里只需要「哪类失败、多少次」这种粗粒度结论。
if [ -n "$window_start" ]; then
  recent=$(awk -v start="$window_start" '
    { if (match($0, /"ts":"[^"]*"/)) {
        ts = substr($0, RSTART + 6, RLENGTH - 7)
        if (ts >= start) print
      } }' "$LOG" 2>/dev/null)
else
  recent=$(tail -200 "$LOG" 2>/dev/null)
fi

total=$(printf '%s' "$recent" | grep -c . || true)
total=${total:-0}

# 只统计真正的失败事件。日志里还有大量 config.fetch success 之类的成功记录，
# 全算进去会让「有 71 条记录」被误读成「出了 71 次故障」。
# 失败事件按**行**计，不按字段计。
# 踩过的坑：一行 JSON 里 "code" 会出现两次（attempt 记录与 audit 记录），
# 用 grep -oE 会把同一行算成 2 次，出现「失败事件 5 次，但分布里 ECONNABORTED 有 9 次」
# 这种自相矛盾的数字。改成按行计数、每行只取一个 code，两者才对得上。
FAIL_RE='"(code|outcome)":"(ENOTFOUND|EHOSTUNREACH|ECONNABORTED|ETIMEDOUT|ECONNRESET|rejected|failed)"'
fail_events=$(printf '%s\n' "$recent" | grep -cE "$FAIL_RE" || true)
fail_events=${fail_events:-0}

if [ "$total" -eq 0 ]; then
  echo "  窗口内无网络日志记录。"
  echo "  这本身也是线索：若任务确实中断了，更可能是客户端侧问题（模型限流、"
  echo "  上下文超限、任务被手动停止），而非网络。"
  exit 0
fi

echo "  窗口内日志 $total 条，其中失败事件 $fail_events 次"
echo

if [ "$fail_events" -gt 0 ]; then
  echo "  失败类型分布（按行计）："
  # 每行只取第一个失败码，与上面的 fail_events 同口径。
  # 不一致的话两个数字会打架，读者不知道该信哪个。
  printf '%s\n' "$recent" \
    | grep -E "$FAIL_RE" \
    | sed -E 's/.*"(ENOTFOUND|EHOSTUNREACH|ECONNABORTED|ETIMEDOUT|ECONNRESET)".*/\1/' \
    | grep -E '^(ENOTFOUND|EHOSTUNREACH|ECONNABORTED|ETIMEDOUT|ECONNRESET)$' \
    | sort | uniq -c | sort -rn \
    | while IFS= read -r l; do echo "    $l"; done
  echo
  echo "  涉及的端点："
  printf '%s\n' "$recent" \
    | grep -oE '"(to|observedOrigin|selectedOrigin)":"[^"]*"' \
    | sed -E 's/.*:"//; s/"$//; s#https?://##' | sort | uniq -c | sort -rn | head -5 \
    | while IFS= read -r l; do echo "    $l"; done
  echo
  echo "  最近一次失败："
  printf '%s\n' "$recent" | grep -E '"(ENOTFOUND|EHOSTUNREACH|ECONNABORTED|ETIMEDOUT|ECONNRESET)"' \
    | tail -1 | grep -oE '"ts":"[^"]*"|"(operation|code)":"[^"]*"' \
    | while IFS= read -r l; do echo "    $l"; done
  echo

  # 定性：ENOTFOUND / EHOSTUNREACH 是 DNS 与路由层，属于「整条链路断」；
  # ECONNABORTED / ETIMEDOUT 是请求发出后中途断，属于「长请求更容易撞上」。
  # 两者对 DES 的影响不同：后者正是 DES 长 prompt 的软肋。
  if printf '%s\n' "$recent" | grep -qE '"ENOTFOUND"|"EHOSTUNREACH"'; then
    echo "  判定：DNS / 路由层故障 —— 属于网络中断，与 DES 无关。"
    echo "  建议：等待恢复后 des.sh next <任务目录> 从断点续跑，已产出文件不会丢。"
    echo
  fi
  if printf '%s\n' "$recent" | grep -qE '"ECONNABORTED"|"ETIMEDOUT"|"ECONNRESET"'; then
    echo "  判定：长请求中途断流 —— DES 一轮要发 3 次 12–17KB 的流式请求，"
    echo "        请求越长越容易撞上。这是 DES 结构上放大的部分。"
    echo
  fi
else
  echo "  窗口内没有失败事件。任务中断更可能是客户端侧原因："
  echo "    模型侧限流 / 上下文超限 / 任务被停止 / 派发内容触发安全拦截"
  exit 0
fi

if [ "$LOG_ONLY" -eq 1 ]; then
  exit 1
fi

echo "  实时 DNS 复核（仅确认当前是否仍不通）："
for h in www.workbuddy.cn wb.tencentbuddy.com; do
  out=$(nslookup "$h" 2>/dev/null)
  if printf '%s\n' "$out" | grep -qE '^Address:[[:space:]]*[0-9]+\.' \
  || printf '%s\n' "$out" | grep -qiE 'Addresses:'; then
    echo "    [OK]   $h 当前可解析"
  elif printf '%s\n' "$out" | grep -qiE "can't find|NXDOMAIN|找不到"; then
    echo "    [FAIL] $h 当前仍解析失败"
  else
    echo "    [ ? ]  $h 无法判断（nslookup 不可用或无输出）"
  fi
done
echo
exit 1
