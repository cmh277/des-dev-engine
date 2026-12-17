#!/usr/bin/env bash
# 参数解析自测：守住「选项缺值时不许挂死」这条底线。
#
# 为什么要有这个文件（2026-12-10）：本仓库此前**没有任何自动化测试**，
# 修复 regress 全靠人肉回忆。这次修的是一个实测过的死循环——
# `--files` 位于参数末位时 `shift 2` 静默失败，while 循环永不退出：
#   timeout 8 des.sh route --files  →  exit 124、零输出、挂死
# 这种 bug 靠人眼读代码看不出来（`shift 2` 长得很正常），必须有机器守着。
#
# 判定原则：**用 timeout 兜底**。即使修复被人改回去了，本脚本也会在
# N 秒内判红退出，而不是自己一起挂死——否则测试会跟着 bug 一起卡住，
# 等于没有测试。
#
# 用法：
#   bash scripts/selftest-args.sh          # 全部用例
#   bash scripts/selftest-args.sh -v       # 打印每条命令
#
# 退出码：
#   0  全部通过
#   1  有用例失败
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
TIMEOUT=5
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

PASS=0
FAIL=0
FAILED_CASES=""

# run_case <用例名> <期望退出码> <命令...>
# 期望退出码写 124 表示「本用例就是要证明它不挂死」的反面：不许出现 124。
run_case() {
  local name="$1" want="$2"; shift 2
  local got out err
  [ "$VERBOSE" -eq 1 ] && echo "  \$ $*"
  out=$(timeout "$TIMEOUT" "$@" 2>&1)
  got=$?

  if [ "$got" -eq 124 ]; then
    FAIL=$((FAIL+1)); FAILED_CASES="$FAILED_CASES\n  - $name：**挂死**（${TIMEOUT}s 超时被强杀）"
    echo "  [FAIL] $name —— 挂死 ${TIMEOUT}s"
    return
  fi

  if [ "$got" -eq "$want" ]; then
    PASS=$((PASS+1))
    echo "  [PASS] $name（rc=$got）"
  else
    FAIL=$((FAIL+1))
    FAILED_CASES="$FAILED_CASES\n  - $name：期望 rc=$want，实收 rc=$got；输出「$(printf '%s' "$out" | head -1)」"
    echo "  [FAIL] $name —— 期望 rc=$want，实收 rc=$got"
    printf '        输出：%s\n' "$(printf '%s' "$out" | head -1)"
  fi
}

# 不带命令的判据（自检/子判据结论）：run_case 是「跑一条命令期望某退出码」，
# 这里是「我已经判完了，记一笔」。两者共用 PASS/FAIL 计数与失败明细格式。
ok_case()   { PASS=$((PASS+1)); echo "  [PASS] $1"; }
fail_case() { FAIL=$((FAIL+1)); FAILED_CASES="$FAILED_CASES
  - $1"; echo "  [FAIL] $1"; }

echo "des.sh / stall.sh / netcheck.sh 参数解析自测"
echo "=================================================="

# ---- 一、选项位于末位缺值：必须报错 64，绝不许挂死 ----
echo
echo "一、末位缺值（历史 bug：曾 exit 124 挂死）"

run_case "route --files 末位缺值"      64 bash "$HERE/des.sh" route --files
run_case "route --config 末位缺值"     64 bash "$HERE/des.sh" route --config
run_case "route --irreversible 末位缺值" 64 bash "$HERE/des.sh" route --irreversible
run_case "route --lane 末位缺值"       64 bash "$HERE/des.sh" route --lane
run_case "route --hygiene 末位缺值"    64 bash "$HERE/des.sh" route --hygiene
run_case "route --why 末位缺值"        64 bash "$HERE/des.sh" route --why
run_case "stall --warn 末位缺值"       64 bash "$HERE/stall.sh" /tmp --warn
run_case "stall --stop 末位缺值"       64 bash "$HERE/stall.sh" /tmp --stop
run_case "netcheck --minutes 末位缺值" 64 bash "$HERE/netcheck.sh" --minutes

# ---- 二、正常路径：行为不许变 ----
echo
echo "二、正常路径（回归：修复不得影响既有行为）"

run_case "route 完整参数 → fast" 0 \
  bash "$HERE/des.sh" route --files 1 --config no --irreversible no --hygiene new --why selftest
run_case "route --files 6 → full" 0 \
  bash "$HERE/des.sh" route --files 6 --config no --irreversible no --hygiene new --why selftest
run_case "route 不可逆 → 必 full" 0 \
  bash "$HERE/des.sh" route --files 1 --config no --irreversible yes --hygiene new --why selftest
run_case "route --lane fast 显式指定" 0 \
  bash "$HERE/des.sh" route --files 1 --config no --irreversible no --lane fast --hygiene new --why selftest

# ---- 三、原有校验不许被削弱 ----
echo
echo "三、既有校验仍然生效"

run_case "route 缺 --why → 64" 64 \
  bash "$HERE/des.sh" route --files 1 --config no --irreversible no --hygiene new
run_case "route --files -3 → 64" 64 \
  bash "$HERE/des.sh" route --files -3 --config no --irreversible no --hygiene new --why selftest
run_case "route --files abc → 64" 64 \
  bash "$HERE/des.sh" route --files abc --config no --irreversible no --hygiene new --why selftest
run_case "route --config maybe → 64" 64 \
  bash "$HERE/des.sh" route --files 1 --config maybe --irreversible no --hygiene new --why selftest
run_case "route --lane slow → 64" 64 \
  bash "$HERE/des.sh" route --files 1 --config no --irreversible no --lane slow --hygiene new --why selftest
run_case "route 未知参数 → 64" 64 \
  bash "$HERE/des.sh" route --files 1 --bogus

# ---- 四、停滞退出码独立（v2.11.2，P0-2）----
#
# 为什么要独立成一个码：改前 `STALL` 与 `lane-full.md:258` 的 `stop-limit`
# 都是 `exit 3`。调用方拿到 3 无法区分「代理停了、可以 TaskStop 后接手」和
# 「4 轮耗尽、必须交用户决策」——两种动作完全不同却共用一个码。
#
# 这两条判据是**唯一**守着这件事的东西：删掉它们，把 rc=4 改回 3 不会有
# 任何判据变红，改动会在下次重构里静默丢失。
#
# 按 N-1 教训设隔离根：stall 默认不写账本（--record 关），但不能靠这个假设。
export WORKBUDDY_RUNS_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/des-stall-self.XXXXXX")
STALLDIR=$(mktemp -d "$WORKBUDDY_RUNS_ROOT/stalled.XXXXXX")
SILENTDIR=$(mktemp -d "$WORKBUDDY_RUNS_ROOT/silent.XXXXXX")

echo
echo "四、停滞退出码：STALL 必须独享 4"

# 停滞现场：产物回拨 40 分钟（默认 --stop 25，40 ≥ 25 必判 STALL）。
# 目录 mtime 一起回拨，否则空目录兜底逻辑会取到「刚刚」。
printf '产物（造样张用，内容不重要）\n' > "$STALLDIR/01-plan.md"
touch -d '40 minutes ago' "$STALLDIR/01-plan.md" 2>/dev/null
touch -d '40 minutes ago' "$STALLDIR" 2>/dev/null

# 现场自检：回拨没生效时判据会「绿得没有意义」（实际测的是正常态）。
# 宁可红在这一条上说明原因，也不要放一条永远通过的空判据。
_stall_min=$(( ($(date +%s) - $(stat -c %Y "$STALLDIR/01-plan.md" 2>/dev/null || echo 0)) / 60 ))
if [ "$_stall_min" -ge 30 ]; then
  run_case "stall 停滞态 → rc=4" 4 bash "$HERE/stall.sh" "$STALLDIR"
else
  fail_case "stall 停滞态判据无法执行：现场回拨失败（静默仅 ${_stall_min} 分钟）——本机 touch -d 不可用？"
fi
run_case "stall 正常态 → rc=0" 0 bash "$HERE/stall.sh" "$SILENTDIR"

rm -rf "$WORKBUDDY_RUNS_ROOT" 2>/dev/null
unset WORKBUDDY_RUNS_ROOT STALLDIR SILENTDIR

# ---- 五、--help 不许把代码当帮助打印出来（v2.11.2）----
#
# 病根：帮助范围靠 `sed -n '2,Np'` 的**行号**锚定，加几行注释就静默越界。
# `prune.sh` 已实际越界过（把 SCRIPT_DIR / runs_root / confirm 当成帮助打印），
# `stall.sh` 加了 3 行退出码注释后也越界。两处都不报错——只是多印几行，
# 而这种缺陷没人会注意到，所以必须有机器守着。
#
# 判定：帮助输出里不许出现赋值语句或 `set -` 这类**代码特征**。
# 不验具体行数、不验具体文案：以后改帮助内容不该被这条拦住。
for _s in stall prune netcheck; do
  _hout=$(bash "$HERE/$_s.sh" --help 2>&1)
  if printf '%s' "$_hout" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*=|^set -|^\$\('; then
    fail_case "$_s.sh --help 越界打出代码（帮助区间又漂了）：$(printf '%s' "$_hout" | grep -E '^[A-Za-z_][A-Za-z0-9_]*=|^set -' | head -1)"
  else
    ok_case "$_s.sh --help 只含帮助文本（无代码越界）"
  fi
done
unset _s _hout

# ---------------------------------------------------------------
# 版本门槛一致性自检（v2.11.0）
#
# 实测过的病：`new_run.sh` 的 PLAN_FORMAT 与 check_contract.sh 的严格门槛
# 各写一份，一不小心就「门槛写了但没开」——新任务拿到旧格式，门禁只 WARN、
# 退出码 0，账本却记满 PASS（C3 差点就这么空转）。
# 这条自检不验具体数字，只验**两个值相等**：以后谁升门槛都得两边一起改。
# ---------------------------------------------------------------
nf_fmt=$(grep -m1 -E '^PLAN_FORMAT=' "$HERE/new_run.sh" | sed -E 's/.*=//' | tr -d ' \r')
cc_fmt=$(grep -m1 -oE '\[ "\$fmt" -lt [0-9]+ \]' "$HERE/check_contract.sh" | grep -oE '[0-9]+' | head -1)
if [ -n "$nf_fmt" ] && [ -n "$cc_fmt" ]; then
  if [ "$nf_fmt" = "$cc_fmt" ]; then
    ok_case "PLAN_FORMAT 与 check_dispatch_id 门槛一致（都是 $nf_fmt）"
  else
    fail_case "PLAN_FORMAT 不一致：new_run.sh=$nf_fmt，check_contract.sh 门槛=$cc_fmt —— 门槛与产出来源不同步，C3 会空转"
  fi
else
  fail_case "无法读取 PLAN_FORMAT（new_run.sh=$nf_fmt，门槛=$cc_fmt）"
fi

# ---------------------------------------------------------------
# 五套专项判据（C1 / C3 / C4 / marker / next）一起跑。
# 为什么由这里调用而不是各跑各的：收口要求「一次跑完、退出码 0」，
# 分成五个命令就总有人只跑其中一个，然后以为全绿。
# ---------------------------------------------------------------
for sub in c1 c3 c4 marker next; do
  sf="$HERE/selftest-$sub.sh"
  if [ ! -f "$sf" ]; then
    fail_case "缺少判据脚本 selftest-$sub.sh"
    continue
  fi
  if out=$(bash "$sf" --quiet 2>&1); then
    n=$(printf '%s' "$out" | grep -oE 'PASS=[0-9]+' | tail -1 | cut -d= -f2)
    ok_case "selftest-$sub.sh 全过（PASS=${n:-?}）"
  else
    fail_case "selftest-$sub.sh 有失败：$(printf '%s' "$out" | grep -E '\[FAIL\]' | head -2 | tr '\n' ' ')"
  fi
done

echo
echo "=================================================="
echo "PASS=$PASS  FAIL=$FAIL"

if [ "$FAIL" -gt 0 ]; then
  echo
  echo "失败明细："
  printf '%b\n' "$FAILED_CASES"
  exit 1
fi

echo "全部通过。"
exit 0
