#!/usr/bin/env bash
# C4 账本可追溯的可执行判据（验收 #9 #10 #11）
#
# 用法：bash scripts/selftest-c4.sh [--quiet]
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
DES="$HERE/des.sh"

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1
PASS_N=0
FAIL_N=0
TMPROOT=$(mktemp -d 2>/dev/null) || exit 1
trap 'rm -rf "$TMPROOT"' EXIT

ok()  { PASS_N=$((PASS_N + 1)); [ "$QUIET" -eq 1 ] || printf '  [PASS] %s\n' "$1"; }
bad() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }

echo "== C4 账本可追溯 =="

# ---------- 验收 #9：第 7 列落盘 ----------
export WORKBUDDY_RUNS_ROOT="$TMPROOT/runs"
mkdir -p "$WORKBUDDY_RUNS_ROOT/proj/task-a/r1"
bash "$DES" lane-log full "显示名 A" PASS "备注" "$WORKBUDDY_RUNS_ROOT/proj/task-a" >/dev/null 2>&1
last=$(tail -1 "$WORKBUDDY_RUNS_ROOT/.lane-ledger.tsv")
nf=$(printf '%s' "$last" | awk -F'\t' '{print NF}')
col7=$(printf '%s' "$last" | awk -F'\t' '{print $7}')
if [ "$nf" = "7" ] && [ "$col7" = "proj/task-a" ]; then
  ok "#9 lane-log 末列落 run_dir（相对 runs/）：$col7"
else bad "#9 第 7 列异常：NF=$nf col7=[$col7]"; fi

# run_dir 必须是相对路径（绝对路径含用户名，换机器不可比）
case "$col7" in
  /*|[A-Za-z]:*) bad "#9 run_dir 是绝对路径（$col7），换机器后不可比" ;;
  *) ok "#9 run_dir 已归一化为相对路径" ;;
esac

# ---------- 验收 #11：回写账本含 7 行证据 + 1 行不可追溯 ----------
LED="$HOME/.workbuddy/runs/.reverify-ledger.tsv"
if [ -s "$LED" ]; then
  evi=$(awk -F'\t' 'NR>1 && $2!="add-pep-textbooks"' "$LED" | wc -l | tr -d ' ')
  untr=$(awk -F'\t' '$2=="add-pep-textbooks" && $4 ~ /不可追溯/' "$LED" | wc -l | tr -d ' ')
  if [ "$evi" -ge 7 ] && [ "$untr" -ge 1 ]; then
    ok "#11 回写账本：$evi 行证据 + $untr 行「不可追溯」"
  else bad "#11 回写账本不足：证据 $evi 行（需≥7）、不可追溯 $untr 行（需≥1）"; fi
  # 不可追溯项必须明确标「不可追溯」，不能伪造一个通过
  if awk -F'\t' '$2=="add-pep-textbooks" && $4 ~ /PASS|通过/' "$LED" | grep -q .; then
    bad "#11 不可追溯项被伪造成了通过——必须记「不可追溯」"
  else ok "#11 不可追溯项未被伪造为通过"; fi
else
  bad "#11 回写账本不存在：$LED（先跑 scripts/reverify_ledger.sh）"
fi

# ---------- 验收 #10：真实账本旧 43 行逐字节不变 ----------
# 这是「只追加不改旧行」的唯一硬证据。基线 sha256 取自改前存档。
BASE="F:/AIWork/01-Projects/DES引擎/baseline-1216/ledger-head43-before.tsv"
REAL="$HOME/.workbuddy/runs/.lane-ledger.tsv"
if [ -s "$BASE" ] && [ -s "$REAL" ]; then
  now=$(head -43 "$REAL" | sha256sum | cut -d' ' -f1)
  want=$(sha256sum "$BASE" | cut -d' ' -f1)
  if [ "$now" = "$want" ]; then
    ok "#10 真实账本 head -43 逐字节未变（sha256 ${now:0:12}…）"
  else bad "#10 旧账本行被改动了！now=${now:0:12}… want=${want:0:12}…"; fi
else
  bad "#10 缺少基线或真实账本，无法比对"
fi

echo
echo "=================================================="
echo "PASS=$PASS_N  FAIL=$FAIL_N"
if [ "$FAIL_N" -eq 0 ]; then echo "全部通过。"; exit 0; fi
echo "有失败项。"; exit 1
