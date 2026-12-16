#!/usr/bin/env bash
# C3 dispatch-id 的可执行判据（验收 #4 #5 #6 #7 #8 #8a #8b #16 #21）
#
# 用法：bash scripts/selftest-c3.sh [--quiet]
# 退出码：0 全过；1 有失败
#
# 为什么要 --session 传假值：dispatch-id 只做字符串比对，不需要真会话。
# 用假会话让判据可复现，且不依赖「当前是哪个会话」。
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
CONTRACT="$HERE/check_contract.sh"
DES="$HERE/des.sh"
NEWRUN="$HERE/new_run.sh"

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

PASS_N=0
FAIL_N=0
TMPROOT=$(mktemp -d 2>/dev/null) || { echo "无法创建临时目录" >&2; exit 1; }
# 每个用例用独立的 runs 根，账本互不干扰——否则 #5/#6 的会话比对会被前一个用例污染。
export WORKBUDDY_RUNS_ROOT="$TMPROOT/runs"
mkdir -p "$WORKBUDDY_RUNS_ROOT"
trap 'rm -rf "$TMPROOT"' EXIT

ok()  { PASS_N=$((PASS_N + 1)); [ "$QUIET" -eq 1 ] || printf '  [PASS] %s\n' "$1"; }
bad() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }

# 造轮次目录 + 02-impl.md + 配套 01-plan.md（check_impl 会交叉校验 plan-sha256，
# 缺 plan 会让每个用例都因「找不到可对照的 plan」而红，掩盖 C3 的真实结论）。
# $1=任务名 $2=轮次号 $3=dispatch-id(空=不写) $4=plan-format
mk_impl() {
  local name=$1 rn=$2 did=$3 fmt=${4:-7}
  local d="$WORKBUDDY_RUNS_ROOT/$name"
  mkdir -p "$d/r$rn"
  printf 'plan-format = %s\n' "$fmt" > "$d/.format"
  printf 'lane = full\n' > "$d/.lane"
  # plan 只在 r1 落一份（真实流程里 plan 不随轮次复制，沿链回溯）
  if [ ! -s "$d/r1/01-plan.md" ]; then
    printf '# 方案\n\n## 一、目标\nx\n' > "$d/r1/01-plan.md"
  fi
  local pl sha
  pl="$d/r1/01-plan.md"
  sha=$(sha256sum "$pl" | cut -d' ' -f1)
  {
    if [ -n "$did" ]; then printf 'dispatch-id: %s\n' "$did"; fi
    cat <<EOF
plan-sha256: $sha

# 实现报告

## 一、改动清单
| 文件 | 改动 |
|---|---|
| a.sh | 改 |

## 二、自测记录
命令：\`bash a.sh\`；退出码 0。

## 三、与方案的偏差
无

## 四、已知问题
无
EOF
  } > "$d/r$rn/02-impl.md"
  printf '%s\n' "$d/r$rn"
}

# 跑一次 impl 契约，回显退出码。
# **不加 --quiet**：pass/WARN 提示走 buf_say 缓冲区，静默模式下通过时整段被丢弃，
# 于是「首轮」「已换会话」「跳过校验」这些关键措辞读不到，判据会误判成失败。
# 判据要验的正是「它说了什么」，所以必须留明细。
run_impl() { # $1=轮次目录
  bash "$CONTRACT" impl "$1" >"$TMPROOT/out" 2>&1
  echo $?
}

echo "== C3 dispatch-id =="

# ---------- 验收 #16：PLAN_FORMAT 真的升到 7 ----------
# 这条是防「门槛写了但没开」的唯一证据。不升则新任务拿到 6，
# check_dispatch_id 走豁免分支，C3 100% 空转而账本全 PASS。
grep -qE '^PLAN_FORMAT=7$' "$NEWRUN"
if [ $? -eq 0 ]; then ok "#16 new_run.sh 的 PLAN_FORMAT=7"
else bad "#16 new_run.sh 未升到 7：$(grep -m1 '^PLAN_FORMAT=' "$NEWRUN")"; fi

# 实建一个任务看 .format（不只读源码：源码对了但写入逻辑坏了也是空转）
# 必须给**显式路径**：new_run.sh 拒绝在临时目录/家目录下建任务（它无法确定项目根），
# 用 slug 形式会被拦下，于是 .format 读空——那是判据的用法错，不是代码错。
bash "$NEWRUN" "$TMPROOT/runs/proj/probe-fmt" full >/dev/null 2>&1
fmtval=$(grep -m1 -iE '^plan-format' "$TMPROOT/runs/proj/probe-fmt/.format" 2>/dev/null | sed -E 's/.*=[[:space:]]*//' | tr -d ' \r')
if [ "$fmtval" = "7" ]; then ok "#16 新建任务的 .format 实际读到 plan-format = 7"
else bad "#16 新建任务 .format 读到「${fmtval:-空}」，期望 7"; fi

# ---------- 验收 #8b：dispatch 幂等 ----------
d=$(mk_impl idem 1 "")
id1=$(bash "$DES" dispatch "$d" --role impl --session "aaaaaaaa-1111" 2>/dev/null)
id2=$(bash "$DES" dispatch "$d" --role impl --session "aaaaaaaa-1111" 2>/dev/null)
n=$(awk -F'\t' 'NR>1 && $2=="idem/r1" && $4=="impl"' "$WORKBUDDY_RUNS_ROOT/.dispatch-ledger.tsv" 2>/dev/null | wc -l | tr -d ' ')
if [ "$id1" = "$id2" ] && [ "$n" = "1" ]; then
  ok "#8b dispatch 幂等：两次返回同一 id（$id1），账本只 1 行"
else bad "#8b 幂等失败：id1=$id1 id2=$id2 账本行数=$n"; fi

# ---------- 验收 #4：缺字段打回 ----------
# 账本里有登记，但 impl 没写 dispatch-id → 必须 FAIL 且点名缺字段。
d=$(mk_impl nofield 1 "")
bash "$DES" dispatch "$d" --role impl --session "bbbbbbbb-2222" >/dev/null 2>&1
rc=$(run_impl "$d")
if [ "$rc" -ne 0 ] && grep -q '缺字段：dispatch-id' "$TMPROOT/out"; then
  ok "#4 缺 dispatch-id → FAIL（rc=$rc）"
else bad "#4 期望 FAIL「缺字段：dispatch-id」，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

# ---------- 验收 #8a / #21：账本里没有的 id（挡编造）----------
d=$(mk_impl fake 1 "d-deadbeef-r1-impl")
rc=$(run_impl "$d")
if [ "$rc" -ne 0 ] && grep -q '未在派发账本登记' "$TMPROOT/out"; then
  ok "#8a 编造的 id → FAIL「未在派发账本登记」（rc=$rc）"
else bad "#8a 期望 FAIL，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

# ---------- 验收 #7：首轮不比对 ----------
d=$(mk_impl first 1 "")
did=$(bash "$DES" dispatch "$d" --role impl --session "cccccccc-3333" 2>/dev/null)
# 重写 impl 带上真实 id
mk_impl first 1 "$did" >/dev/null
rc=$(run_impl "$d")
if [ "$rc" -eq 0 ] && grep -q '首轮' "$TMPROOT/out"; then
  ok "#7 首轮有账本、无上一轮 → PASS（rc=$rc）"
else bad "#7 期望 PASS，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

# ---------- 验收 #5 / #14：同会话返工 → FAIL ----------
# 构造 r1 有 accept（记 dispatch-id 会话 sess=dddddddd），r2 用同一会话。
d="$WORKBUDDY_RUNS_ROOT/same"
mkdir -p "$d/r1" "$d/r2"
printf 'plan-format = 7\n' > "$d/.format"; printf 'lane = full\n' > "$d/.lane"
printf 'dispatch-id: d-dddddddd-r1-impl\n\n# 实现\n' > "$d/r1/02-impl.md"
cat > "$d/r1/03-accept.md" <<'EOF'
# 验收报告
## 结论
PASS
dispatch-id: d-dddddddd-r1-impl

## 一、验收项逐条判定
| # | 验收项 | 我跑的命令 | 退出码 | 实际输出 | 判定 |
|---|---|---|---|---|---|
| 1 | x | `true` | 0 | ok | PASS |

## 二、五轴抽查
| 轴 | 检查项 | 结果 | 证据 |
|---|---|---|---|
| 正确性 | a | 通过 | b |
| 可读性 | a | 通过 | b |
| 架构 | a | 通过 | b |
| 安全 | a | 通过 | b |
| 性能 | a | 通过 | b |

## 三、问题清单
| # | 问题 | 位置 | 严重度 |
|---|---|---|---|
| 1 | 无 | - | 次要 |
EOF
did5=$(bash "$DES" dispatch "$d/r2" --role impl --session "dddddddd-4444" 2>/dev/null)
mk_impl same 2 "$did5" >/dev/null
# mk_impl 会重建目录，恢复 r1 的 accept
cat > "$d/r1/03-accept.md" <<'EOF'
# 验收报告
## 结论
PASS
dispatch-id: d-dddddddd-r1-impl
EOF
rc=$(run_impl "$d/r2")
if [ "$rc" -ne 0 ] && grep -q '强制重新派发' "$TMPROOT/out"; then
  ok "#5/#14 同会话返工 → FAIL「强制重新派发」（rc=$rc）"
else bad "#5 期望 FAIL「强制重新派发」，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

# ---------- 验收 #6：正常返工（换会话）→ PASS ----------
d="$WORKBUDDY_RUNS_ROOT/diff"
mkdir -p "$d/r1" "$d/r2"
printf 'plan-format = 7\n' > "$d/.format"; printf 'lane = full\n' > "$d/.lane"
cat > "$d/r1/03-accept.md" <<'EOF'
# 验收报告
## 结论
PASS
dispatch-id: d-11111111-r1-impl
EOF
did6=$(bash "$DES" dispatch "$d/r2" --role impl --session "22222222-5555" 2>/dev/null)
mk_impl diff 2 "$did6" >/dev/null
cat > "$d/r1/03-accept.md" <<'EOF'
# 验收报告
## 结论
PASS
dispatch-id: d-11111111-r1-impl
EOF
rc=$(run_impl "$d/r2")
if [ "$rc" -eq 0 ] && grep -q '返工换了会话' "$TMPROOT/out"; then
  ok "#6 换会话返工 → PASS（rc=$rc）"
else bad "#6 期望 PASS，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

# ---------- 验收 #8：旧任务（plan-format=2）豁免 ----------
# 存量任务没有该字段，绝不能因 C3 翻红。这正是 C3 挂格式门槛的全部理由。
d=$(mk_impl oldtask 1 "" 2)
rc=$(run_impl "$d")
if [ "$rc" -eq 0 ] && grep -q '跳过 dispatch-id 校验' "$TMPROOT/out"; then
  ok "#8 plan-format=2 的旧任务 → 豁免（rc=$rc）"
else bad "#8 期望豁免 PASS，实际 rc=$rc"; sed -n '1,30p' "$TMPROOT/out"; fi

echo
echo "=================================================="
echo "PASS=$PASS_N  FAIL=$FAIL_N"
if [ "$FAIL_N" -eq 0 ]; then echo "全部通过。"; exit 0; fi
echo "有失败项。"; exit 1
