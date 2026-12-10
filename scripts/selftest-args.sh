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
