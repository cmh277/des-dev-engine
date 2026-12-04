#!/usr/bin/env bash
# 解析「项目根」目录的绝对路径。供 new_run.sh 决定过程文件归属哪个项目。
#
# 优先级：
#   1. git 仓库 → git rev-parse --show-toplevel
#   2. 从 PWD 向上找最近的「项目根标记」，返回该目录
#   3. 都没有 → PWD
#
# 只输出一行绝对路径，退出码 0。
# 若 PWD 本身不适合做项目根（系统目录 / 家目录 / 临时目录）→ 退出码 64，不输出。
#
# 为什么需要这个：只用 basename "$PWD" 会让同一项目在子目录启动时散成多个
# runs 目录（cd proj → proj/，cd proj/sub → sub/），返工沿链回溯就断了。
#
# 边界（重要）：向上搜索必须有上界，否则会一路走到文件系统根。实测 Git Bash
# 的 // 根下就有 AGENTS.md，不设边界会让无标记目录被误判成「项目根 = 根」。
# 且**兜底分支也必须过同一道检查**——早先版本只在标记匹配阶段检查，兜底出口
# 直接返回 /、/tmp、$HOME，与自己的声明冲突，还让产物落到 runs 根层。
set -uo pipefail

STEPS=8

# 项目根标记：命中任一即认为是项目根
MARKERS=(
  .git
  .workbuddy
  AGENTS.md
  package.json
  pyproject.toml
  CMakeLists.txt
  Makefile
  go.mod
  Cargo.toml
  pom.xml
  build.gradle
)

# 额外按扩展名匹配的标记（只匹配当前层，不递归）
EXT_MARKERS=(pro sln)

# 该目录是否被禁止作为项目根
is_forbidden() {
  local d=$1
  # 文件系统根（含 //、/// 这类规范化后的形态）
  [ -z "$d" ] && return 0
  [ "$d" = "/" ] && return 0
  # 盘根：/c /d ... 必须是单字符；早先写成 /? 会误伤 /x 这类单字母目录
  case "$d" in
    /[A-Za-z]) return 0 ;;
  esac
  # 家目录本身：否则 $HOME 下所有无标记目录都归成一个大项目
  if [ -n "${HOME:-}" ]; then
    local h
    h=$(cd "$HOME" 2>/dev/null && pwd -P)
    [ -n "$h" ] && [ "$d" = "$h" ] && return 0
  fi
  # 临时目录与系统目录
  case "$d" in
    /tmp|/var/tmp|/private/tmp|/private/var/tmp) return 0 ;;
    /usr|/etc|/var|/opt|/bin|/sbin|/boot|/dev|/proc|/sys) return 0 ;;
    /usr/*|/etc/*|/var/*|/opt/*|/bin/*|/sbin/*|/boot/*|/dev/*|/proc/*|/sys/*) return 0 ;;
    /c/Windows|/c/Windows/*|/c/Program\ Files|/c/Program\ Files/*) return 0 ;;
    /c/Program\ Files\ \(x86\)|/c/Program\ Files\ \(x86\)/*) return 0 ;;
  esac
  return 1
}

find_by_marker() {
  local dir=$1 p m i=0
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  while [ "$i" -lt "$STEPS" ]; do
    if ! is_forbidden "$dir"; then
      for m in "${MARKERS[@]}"; do
        if [ -e "$dir/$m" ]; then
          printf '%s\n' "$dir"
          return 0
        fi
      done
      for m in "${EXT_MARKERS[@]}"; do
        if compgen -G "$dir/*.$m" >/dev/null 2>&1; then
          printf '%s\n' "$dir"
          return 0
        fi
      done
    fi
    local up
    up=$(dirname "$dir")
    [ "$up" = "$dir" ] && return 1
    dir=$up
    i=$((i + 1))
  done
  return 1
}

# 1. git 仓库
toplevel=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -n "$toplevel" ]; then
  real=$(cd "$toplevel" 2>/dev/null && pwd -P) || real=$toplevel
  if ! is_forbidden "$real"; then
    printf '%s\n' "$real"
    exit 0
  fi
fi

# 2. 向上找标记
if found=$(find_by_marker "$PWD"); then
  printf '%s\n' "$found"
  exit 0
fi

# 3. 兜底：返回 PWD，但必须过同一道边界检查
pwd_real=$(cd "$PWD" 2>/dev/null && pwd -P) || exit 64
if is_forbidden "$pwd_real"; then
  exit 64
fi
printf '%s\n' "$pwd_real"
