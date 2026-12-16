#!/usr/bin/env bash
# C1 三态 + 双规则的可执行判据（验收 #1 #2 #3 #13 #17 #18 #19 #20 #21）
#
# 为什么单独成文件而不是塞进 selftest-args.sh：本组判据要构造完整的
# 03-accept.md 样张（含判定表、五轴、问题清单），不是「一个参数一个断言」
# 那种轻量用例。混进去会把 selftest-args 撑成两类东西。
# 收口时由 selftest-args.sh 调用本文件，保证「一次跑完」。
#
# 用法：bash scripts/selftest-c1.sh [--quiet]
# 退出码：0 全过；1 有失败
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
CONTRACT="$HERE/check_contract.sh"
LIMITS="$HERE/limits.sh"
# shellcheck disable=SC1090
. "$LIMITS"

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

PASS_N=0
FAIL_N=0
TMPROOT=$(mktemp -d 2>/dev/null) || { echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

# 账本隔离（2026-12-17 补）：gate_ledger.sh 的账本路径由 WORKBUDDY_RUNS_ROOT 决定，
# 不设它就写进**真实的** ~/.workbuddy/runs/.gate-ledger.tsv。
# 实测后果：本文件产生的 gate_log 全部落到真账本，`accept.live-blocked` 52 个样本里
# 真实任务 0 个，其余全是本文件的样张目录名（ok_blocked/blk_pass/probe_typo…）。
# 这会让「门禁拦截率」变成自测自证——用自己造的样本撞自己写的规则，不构成
# 「该门禁在真实任务上有效」的证据。c3/c4 一直有这一行，c1 漏了。
export WORKBUDDY_RUNS_ROOT="$TMPROOT/runs"
mkdir -p "$WORKBUDDY_RUNS_ROOT"

ok()  { PASS_N=$((PASS_N + 1)); [ "$QUIET" -eq 1 ] || printf '  [PASS] %s\n' "$1"; }
bad() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }

# 造一个任务目录 + r1 轮次 + 03-accept.md。
# $1=目录名 $2=结论(PASS|FAIL) $3=判定表数据行（多行） $4=追加正文(可选)
# $5=plan-format（默认 7） $6=「一、」节追加行(可选，用于放「线上项未验证」)
mk_acc() {
  local name=$1 verdict=$2 rows=$3 extra=${4:-} fmt=${5:-7} sec1note=${6:-}
  local d="$TMPROOT/$name"
  mkdir -p "$d/r1"
  printf 'plan-format = %s\n' "$fmt" > "$d/.format"
  printf 'lane = full\n' > "$d/.lane"
  cat > "$d/r1/03-accept.md" <<EOF
# 验收报告：样张 $name

## 结论
$verdict

## 一、验收项逐条判定
| # | 验收项 | 我跑的命令 | 退出码 | 实际输出 | 判定 |
|---|---|---|---|---|---|
$rows
$sec1note

## 二、五轴抽查
| 轴 | 检查项 | 结果 | 证据 |
|---|---|---|---|
| 正确性 | 边界 | 通过 | 见上 |
| 可读性 | 命名 | 通过 | 见上 |
| 架构 | 边界 | 通过 | 见上 |
| 安全 | 输入 | 通过 | 见上 |
| 性能 | 跳过理由 | 通过 | 不涉及 I/O |

## 三、问题清单
| # | 问题 | 位置 | 严重度 |
|---|---|---|---|
| 1 | 无 | - | 次要 |

## 四、风险与遗留
$extra
EOF
  # 回显**轮次目录**：check_accept 的 resolve() 只把文件名拼到给定路径后，
  # 不会自动下钻 rN/。传任务目录会让它去找 任务/03-accept.md（不存在）。
  printf '%s\n' "$d/r1"
}

# 跑一次契约，回显退出码
run() { # $1=目录
  bash "$CONTRACT" --quiet accept "$1" >"$TMPROOT/out" 2>&1
  echo $?
}

R_OK='| 1 | 本地判据全绿 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |'

echo "== C1 三态与双规则 =="

# ---------- 验收 #1：BLOCKED 可填且留痕齐全 → 契约 PASS ----------
# 注意结论行此处必须是 **FAIL**，不是 PASS：有项不可判定就不能交付。
# 「契约 PASS」说的是「这份报告格式与判定自洽」，不是「任务可交付」。
# 判成 PASS + BLOCKED 是 #3 要拦的自相矛盾形态。
d=$(mk_acc ok_blocked FAIL \
  '| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |
| 2 | 线上版本 | `node verify-live.js` | 1 | ERR_CONNECTION_TIMED_OUT | BLOCKED |' \
  '无。' 7 '线上项未验证：verify-live.js 连不上，待网络恢复后重跑。')
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then ok "#1 BLOCKED + 留痕「线上项未验证」+ 结论 FAIL → 契约 PASS（rc=$rc）"
else bad "#1 期望 PASS，实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #2：BLOCKED 缺留痕 → FAIL ----------
d=$(mk_acc no_trace PASS \
  '| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |
| 2 | 线上版本 | `node verify-live.js` | 1 | 超时 | BLOCKED |' \
  '无遗留。')
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '线上项未验证' "$TMPROOT/out"; then
  ok "#2 BLOCKED 缺留痕 → FAIL（rc=$rc）"
else bad "#2 期望 FAIL 且提到「线上项未验证」，实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #3：BLOCKED 与结论 PASS 共存 → FAIL ----------
d=$(mk_acc blk_pass PASS \
  '| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |
| 2 | 线上版本 | `node verify-live.js` | 1 | 超时 | BLOCKED |' \
  '线上项未验证：连不上。')
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '结论行判 PASS' "$TMPROOT/out"; then
  ok "#3 BLOCKED 与结论 PASS 共存 → FAIL（rc=$rc）"
else bad "#3 期望 FAIL（BLOCKED 与 PASS 共存），实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #13（反证探针）：BLOCKED 写成 BLOCKEDX → 必须变红 ----------
# 反证的对象是「引擎真的在认 BLOCKED 这个词」：拼错一格就该红。
# 若拼错仍绿，说明「写了 BLOCKED」只是自我感觉，引擎根本没识破——
# 那正是 C1 要治的「静默降级为绿」。
d=$(mk_acc probe_typo FAIL \
  '| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |
| 2 | 线上版本 | `node verify-live.js` | 1 | 超时 | BLOCKEDX |' \
  '线上项未验证：连不上。')
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '疑似把 BLOCKED 拼错' "$TMPROOT/out"; then
  ok "#13 反证：BLOCKED→BLOCKEDX 后变红且点明拼错（rc=$rc）"
else bad "#13 反证失败：BLOCKEDX 未被识破（rc=$rc）；#1 的绿是假绿"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #18：rc 非零 + 判 PASS + 涉线上（复刻 B 案）→ FAIL ----------
d=$(mk_acc bcase PASS \
  '| 1 | 本地判据 | `node t.js` | 0 | 2971 通过 / 0 失败 | PASS |
| 11 | 全量 0 失败 | `node tests/_run-all.js` | 1 | 线上 115 通过 / 2 失败 | PASS |')
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '退出码非零' "$TMPROOT/out"; then
  ok "#18 复刻 B 案：rc=1 判 PASS 且涉线上 → FAIL（rc=$rc）"
else bad "#18 期望 FAIL，实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #19：同一行 rc=1 但判 BLOCKED → (b) 不误杀三态 ----------
# 结论用 FAIL（与 #1 同理），用于证明规则 (b) 的豁免生效：rc=1 的 BLOCKED 行
# 不被判红，红的只有「BLOCKED 与结论 PASS 共存」那一条以外的原因。
# 判据写法：#1 已证明「BLOCKED+留痕+结论FAIL」能绿；#19 再验加了 rc=1 仍绿，
# 说明 (b) 确实豁免了 BLOCKED，而不是碰巧没跑到。
d=$(mk_acc blk_exempt FAIL \
  '| 1 | 本地判据 | `node t.js` | 0 | 2971 通过 / 0 失败 | PASS |
| 11 | 全量 | `node tests/_run-all.js` | 1 | 线上超时 | BLOCKED |' \
  '无。' 7 '线上项未验证：连不上。')
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then ok "#19 rc=1 判 BLOCKED → 契约 PASS（(b) 不误杀三态）"
else bad "#19 期望 PASS，实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #20：全文含「线上不计通过」且结论 PASS → FAIL ----------
d=$(mk_acc phrase PASS "$R_OK" '线上未发布，本轮不计通过，发布后重跑。')
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '不计通过' "$TMPROOT/out"; then
  ok "#20 措辞「线上不计通过」+ 结论 PASS → FAIL（rc=$rc）"
else bad "#20 期望 FAIL，实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 验收 #17：C1 一律强制，plan-format=2 也要生效 ----------
# 这是防「后续维护者把 C1 也挂上格式门槛」的锁：旧格式任务写 BLOCKED 且结论 PASS，
# 必须 FAIL，不许退化成 WARN。
d=$(mk_acc old_fmt PASS \
  '| 1 | 本地判据 | `node t.js` | 0 | 43 通过 / 0 失败 | PASS |
| 2 | 线上 | `node verify-live.js` | 1 | 超时 | BLOCKED |' \
  '线上项未验证：连不上。' 2)
rc=$(run "$d")
if [ "$rc" -ne 0 ] && grep -q '结论行判 PASS' "$TMPROOT/out"; then
  ok "#17 plan-format=2 时 C1 仍强制（非 WARN，rc=$rc）"
else bad "#17 期望 FAIL（C1 不挂格式门槛），实际 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 反向：virgin 合格样张必须绿（防「改严到全红」）----------
d=$(mk_acc virgin PASS "$R_OK" '无。')
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then ok "对照：普通合格报告仍 PASS（未过度收紧）"
else bad "对照：合格报告被判红 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

# ---------- 反向：本地行 rc 非零判 PASS 不拦（变异探针豁免）----------
# 方案收窄后只对「涉线上」生效。本地变异探针「预期变红」是正确做法，
# 若无差别拦下，引擎会逼验收器别再写反证探针。
d=$(mk_acc mutant PASS \
  '| 1 | 变异 A：注入 bug | `mut f2a` + verify | 1 | 3 红含「间距」，还原后全绿 | PASS |')
rc=$(run "$d")
if [ "$rc" -eq 0 ]; then ok "对照：本地变异探针 rc=1 判 PASS 仍 PASS（不误伤反证实践）"
else bad "对照：变异探针被误杀 rc=$rc"; sed -n '1,40p' "$TMPROOT/out"; fi

echo
echo "=================================================="
echo "PASS=$PASS_N  FAIL=$FAIL_N"
if [ "$FAIL_N" -eq 0 ]; then echo "全部通过。"; exit 0; fi
echo "有失败项。"; exit 1
