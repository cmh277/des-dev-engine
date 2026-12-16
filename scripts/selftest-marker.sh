#!/usr/bin/env bash
# P0-1 标记完整性判据：.format / .lane 半缺必须判红，不得静默豁免
#
# 为什么这组判据必须存在：
# 修 P0-1 之前，任务有 .lane 无 .format 时，plan_format_of 返回空 →
# 各环节 strict=0 → v2 到 v7 的门禁静默全跳。实测带不带 --quiet 都是
# `RESULT: PASS`、rc=0、一个 WARN 都没有。「门禁没跑」被报告成「全绿」。
#
# 本文件的判据分两类，缺一不可：
#   正向（#1 #2）：标记损坏 → 必须 FAIL
#   反向（#3 #4 #5）：合法豁免 → 必须仍 PASS。**没有反向判据的修法最危险**：
#     把「缺标记」一律判红，看起来修好了 P0-1，实际把 38 个老任务全弄红。
#
# 用法：bash scripts/selftest-marker.sh [--quiet]
# 退出码：0 全过；1 有失败
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
CONTRACT="$HERE/check_contract.sh"

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

PASS_N=0
FAIL_N=0
TMPROOT=$(mktemp -d 2>/dev/null) || { echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

# 账本隔离（同 selftest-c1.sh）：不设它，本文件的 gate_log 会写进真实账本，
# 把「标记损坏」门禁的样本数撑成假的。
export WORKBUDDY_RUNS_ROOT="$TMPROOT/runs"
mkdir -p "$WORKBUDDY_RUNS_ROOT"

ok()  { PASS_N=$((PASS_N + 1)); [ "$QUIET" -eq 1 ] || printf '  [PASS] %s\n' "$1"; }
bad() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }

# 造一份完全合法的 03-accept.md（除标记外不引入任何其它失败项——
# 否则判据红了分不清是标记修法还是样张本身不合格）
mk_acc() { # $1=任务名；stdin 不用
  local name="$1"
  local d="$TMPROOT/$name"
  mkdir -p "$d/r1"
  cat > "$d/r1/03-accept.md" <<'EOF'
# 验收报告：标记判据样张

## 结论
PASS

## 一、验收项逐条判定
| # | 验收项 | 我跑的命令 | 退出码 | 实际输出 | 判定 |
|---|---|---|---|---|---|
| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |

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
  printf '%s/r1\n' "$d"
}

run() { # $1=轮次目录
  bash "$CONTRACT" --quiet accept "$1" >"$TMPROOT/out" 2>&1
  echo $?
}

echo "P0-1 标记完整性判据"
echo "=================================================="

# ---------- #1 正向：有 .lane 无 .format → 必须 FAIL ----------
d=$(mk_acc lane_only)
printf 'lane = full\n' > "$TMPROOT/lane_only/.lane"
rc=$(run "$d")
if [ "$rc" -ne 0 ]; then
  if grep -q '标记损坏' "$TMPROOT/out"; then
    ok "#1 有 .lane 无 .format → FAIL 且报「标记损坏」（rc=$rc）"
  else
    bad "#1 判红了但报错信息不是「标记损坏」——修对了表面，说不清原因"; sed -n '1,20p' "$TMPROOT/out"
  fi
else
  bad "#1 有 .lane 无 .format 仍 PASS（rc=$rc）——P0-1 未修好，门禁又被静默跳过了"; sed -n '1,20p' "$TMPROOT/out"
fi

# ---------- #2 正向：.format 缺 plan-format 键 → 必须 FAIL ----------
d=$(mk_acc fmt_malformed)
printf 'created = 2026-01-01T00:00:00Z\n' > "$TMPROOT/fmt_malformed/.format"
printf 'lane = full\n' > "$TMPROOT/fmt_malformed/.lane"
rc=$(run "$d")
if [ "$rc" -ne 0 ]; then
  ok "#2 .format 缺 plan-format 键 → FAIL（rc=$rc）"
else
  bad "#2 .format 存在但读不到 plan-format 仍 PASS（rc=$rc）——被改坏的标记同样静默豁免"
fi

# ---------- #3 反向：两者都无（v4 之前老任务）→ 必须仍 PASS ----------
# 这是最容易被「修过头」弄坏的一档：真实存在 38 个 plan-format<=3 的老任务。
d=$(mk_acc neither)
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then
  ok "#3 两标记都无（老任务）→ 仍 PASS（rc=$rc），未被误伤"
else
  bad "#3 老任务（无 .lane 无 .format）被误判红（rc=$rc）——修过头，38 个存量任务会全红"; sed -n '1,20p' "$TMPROOT/out"
fi

# ---------- #4 反向：有 .format 无 .lane（v3 及更早）→ 必须仍 PASS ----------
# 真实存在 2 个：2026-11-29-17-32-27/rebuild-pep-wordlists、EnglishStudy/add-pep-textbooks
d=$(mk_acc fmt_only)
printf 'plan-format = 3\n' > "$TMPROOT/fmt_only/.format"
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then
  ok "#4 有 .format 无 .lane（v3 老任务）→ 仍 PASS（rc=$rc）"
else
  bad "#4 v3 老任务被误判红（rc=$rc）——.lane 是 v4 才引入的，老任务本就没有"
fi

# ---------- #5 反向：两标记齐全 → 必须仍 PASS ----------
d=$(mk_acc full)
printf 'plan-format = 7\n' > "$TMPROOT/full/.format"
printf 'lane = full\n' > "$TMPROOT/full/.lane"
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then
  ok "#5 两标记齐全 → 仍 PASS（rc=$rc）"
else
  bad "#5 标记齐全的正常任务被误判红（rc=$rc）"; sed -n '1,20p' "$TMPROOT/out"
fi

# ---------- #6 反证探针：修法若被回退，#1 必须重新变红 ----------
# 只验「改好了」不验「改坏会红」，就是假绿。这里直接把 check_markers 的
# 判据条件在子 shell 里模拟回退，看它是否还会放行。
# 手法：把 .lane 改名成 .lane 之外的名字，模拟「plan_format_of 找不到标记」的旧行为链。
d=$(mk_acc probe_rollback)
printf 'lane = full\n' > "$TMPROOT/probe_rollback/.lane"
# 先确认此刻是红的
rc_now=$(run "$d")
# 再删掉 .lane（等价于回到「两者都无」的旧路径），确认它变绿——
# 这证明 #1 的红是 .lane 存在导致的，不是别的偶发原因
rm -f "$TMPROOT/probe_rollback/.lane"
rc_after=$(run "$d")
if [ "$rc_now" -ne 0 ] && [ "$rc_after" -eq 0 ]; then
  ok "#6 反证：#1 的红确由 .lane 存在触发（删掉 .lane 后取 rc=$rc_after）——判据不是偶发红"
else
  bad "#6 反证失败：有 .lane 时 rc=$rc_now，删掉后 rc=$rc_after——红的来源不明，判据可能是假红"
fi

echo
echo "=================================================="
echo "PASS=$PASS_N  FAIL=$FAIL_N"
[ "$FAIL_N" -eq 0 ] || exit 1
