#!/usr/bin/env bash
# P1-1 判据：next 的 done 必须跨轮，不得只看末轮
#
# 缺陷原形（2026-12-17 实测复现）：
#   r1 契约红（线上 rc=1 判 PASS）、r2 契约红、r3 干净绿
#   旧版 next 直接回 done —— 前两轮「用 PASS 掩盖没验」被彻底遗忘。
#
# 本文件的判据分两类：
#   正向（#1）：历史轮「结论 PASS 但契约红」→ 不得 done
#   反向（#2 #3 #4）：正常返工、单轮任务、历史轮结论 FAIL → 必须仍 done
#
# 为什么反向判据是必需的：把「历史轮有任何红就拦」写进去，看起来修好了 P1-1，
# 实际会把 8 个多轮任务的正常返工流程全判成未完成（它们历史轮共 10 个 FAIL）。
# 没有反向判据的收紧，比不收紧更危险。
#
# 用法：bash scripts/selftest-next.sh [--quiet]
# 退出码：0 全过；1 有失败
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SKILL_ROOT=$(cd "$HERE/.." && pwd -P)
DES="$SKILL_ROOT/scripts/des.sh"

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

PASS_N=0
FAIL_N=0
TMPROOT=$(mktemp -d 2>/dev/null) || { echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

export WORKBUDDY_RUNS_ROOT="$TMPROOT/runs"
export CONTRACT_NO_LEDGER=1     # 诊断复用，不写真实账本
mkdir -p "$WORKBUDDY_RUNS_ROOT"

ok()  { PASS_N=$((PASS_N + 1)); [ "$QUIET" -eq 1 ] || printf '  [PASS] %s\n' "$1"; }
bad() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }

# 建任务骨架：$1=任务名 → 建 00-requirement.md + .format + .lane
mk_task() {
  local name="$1"
  local d="$TMPROOT/$name"
  mkdir -p "$d"
  printf 'plan-format = 7\n' > "$d/.format"
  printf 'lane = full\n' > "$d/.lane"
  cat > "$d/00-requirement.md" <<'EOF'
# 需求

## 一、目标
判据样张

## 二、范围
只测 next 的跨轮判定。明确不做：别的

## 三、验收标准
1. 能跑
2. 有结论

## 四、约束
无

## 五、待确认
无

## 六、外部取证
需要外部资料：否
材料充分性：充分
EOF
  printf '%s\n' "$d"
}

# 建一轮 03-accept.md：$1=任务目录 $2=轮次号 $3=结论 $4=fake_green(1=线上rc1判PASS)
mk_round() {
  local d="$1" k="$2" verdict="$3" fake="${4:-0}"
  local row='| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |'
  if [ "$fake" = "1" ]; then
    # 线上 rc=1 却判 PASS —— C1 规则 (b) 会判红，即「假绿」
    row='| 1 | 线上版本 | `node live.js` | 1 | ERR_CONNECTION_TIMED_OUT | PASS |'
  fi
  mkdir -p "$d/r$k"
  cat > "$d/r$k/03-accept.md" <<EOF
# 验收报告：r$k

## 结论
$verdict

## 一、验收项逐条判定
| # | 验收项 | 我跑的命令 | 退出码 | 实际输出 | 判定 |
|---|---|---|---|---|---|
$row

## 二、五轴抽查
| 轴 | 判定 | 依据 |
|---|---|---|
| 正确性 | 通过 | 判据全绿 |
| 可读性 | 通过 | 分节清晰 |
| 架构 | 通过 | 未改结构 |
| 安全 | 通过 | 无新入口 |
| 性能 | 通过 | 无新增开销 |

## 三、问题清单
| # | 问题 | 严重度 | 处理 |
|---|---|---|---|
| 1 | 无 | 次要 | 不处理 |

## 四、风险与遗留
无
EOF
}

next_of() { bash "$DES" next "$1" 2>/dev/null | head -1; }

echo "P1-1 next 跨轮判定判据"
echo "=================================================="

# ---------- #1 正向：历史轮假绿 + 末轮真绿 → 不得 done ----------
d=$(mk_task cross_fake)
mk_round "$d" 1 PASS 1      # 假绿（线上 rc=1 判 PASS）
mk_round "$d" 2 PASS 1      # 假绿
mk_round "$d" 3 PASS 0      # 真绿
out=$(next_of "$d")
if [ "$out" != "done" ]; then
  ok "#1 r1/r2 假绿 + r3 真绿 → 不判 done（实际=$out）"
else
  bad "#1 历史两轮假绿仍判 done——前几轮的「PASS」无证据支撑却被末轮掩盖"
fi

# ---------- #2 反向：正常返工（历史轮结论 FAIL）→ 必须仍 done ----------
# 这是最容易被收紧弄坏的一档：8 个真实多轮任务历史轮共 10 个 FAIL。
d=$(mk_task normal_rework)
mk_round "$d" 1 FAIL 0
mk_round "$d" 2 FAIL 0
mk_round "$d" 3 PASS 0
out=$(next_of "$d")
if [ "$out" = "done" ]; then
  ok "#2 正常返工（历史轮 FAIL）→ 仍 done，未被误伤"
else
  bad "#2 正常返工被误判为 $out——历史轮 FAIL 是返工常态，不是缺陷"
fi

# ---------- #3 反向：单轮任务 → 必须仍 done ----------
d=$(mk_task single)
mk_round "$d" 1 PASS 0
out=$(next_of "$d")
if [ "$out" = "done" ]; then
  ok "#3 单轮任务 → 仍 done"
else
  bad "#3 单轮任务被误判为 $out"
fi

# ---------- #4 反向：历史轮假绿但**结论就是 FAIL** → 必须仍 done ----------
# 边界：结论已如实写 FAIL 的轮次，即使契约另有问题，也不该拦 done——
# 它没撒谎，只是当轮没过，后轮已修好。
d=$(mk_task honest_fail)
mk_round "$d" 1 FAIL 1      # 结论 FAIL（如实），但同时有线上假绿行
mk_round "$d" 2 PASS 0
out=$(next_of "$d")
if [ "$out" = "done" ]; then
  ok "#4 历史轮结论如实写 FAIL → 仍 done（只拦「结论PASS但契约红」）"
else
  bad "#4 历史轮如实写 FAIL 被误判为 $out——拦截条件写宽了，会拦住正常返工"
fi

# ---------- #5 反证：把假绿改真绿后，#1 必须变 done ----------
# 只验「改好了」不验「改坏会红」= 假绿。这里反向确认 #1 的红确由假绿触发。
d=$(mk_task probe_fix)
mk_round "$d" 1 PASS 0      # 改成真绿
mk_round "$d" 2 PASS 0
mk_round "$d" 3 PASS 0
out=$(next_of "$d")
if [ "$out" = "done" ]; then
  ok "#5 反证：把历史轮假绿改成真绿后 → done（证明 #1 的红确由假绿触发）"
else
  bad "#5 反证失败：全真绿仍判 $out——#1 的拦截条件可能命中了别的东西"
fi

echo
echo "=================================================="
echo "PASS=$PASS_N  FAIL=$FAIL_N"
[ "$FAIL_N" -eq 0 ] || exit 1
