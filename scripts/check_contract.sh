#!/usr/bin/env bash
# 交接文件的机器约束。字段要求硬编码在本脚本内，不依赖任何外部文档。
#
# 用法：
#   check_contract.sh [--quiet] requirement <轮次目录 或 任务目录>  # 校验 00-requirement.md
#   check_contract.sh [--quiet] recon       <轮次目录>              # 校验 00-recon.md
#   check_contract.sh [--quiet] plan        <轮次目录>              # 校验 01-plan.md（含字数上限）
#   check_contract.sh [--quiet] impl        <轮次目录>              # 校验 02-impl.md（含 plan-sha256 交叉校验）
#   check_contract.sh [--quiet] test        <轮次目录>              # 校验 03-test.md（含结论门禁）
#   check_contract.sh [--quiet] accept      <轮次目录>              # 校验 03-accept.md
#   check_contract.sh [--quiet] <mode> <某个.md>                    # 也可直接指向文件
#
# --quiet：通过时只打一行 RESULT，失败时仍输出完整逐条报告。
#   为什么默认不静默、由调用方决定：人工排查时要看逐条；流程里跑几十次时
#   那 26 行 [OK] 全是噪音——它们只说明「哪条规则跑过了」，不携带任何结论。
#   静默不能做成「失败也不说」，那样报错就得靠猜。
#
# 退出码：0 全部通过；1 有缺失/违规（逐条打印缺什么）；2 用法错误
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# 字数上限唯一来源（v2.1.0，问题清单 #7）。缺文件时宁可报错也不静默用旧值——
# 上限悄悄变了，所有校验结果都会跟着错。
[ -f "$HERE/limits.sh" ] || { echo "错误：$HERE/limits.sh 缺失（字数上限唯一来源）" >&2; exit 2; }
# shellcheck disable=SC1090
. "$HERE/limits.sh"

# 当前正在校验的文件路径。给 strict_or_warn 反推轮次目录用（埋点记账需要）。
# 用全局变量而不是层层传参：调用链是 check_plan → strict_or_warn，
# 中间还有 av 之类的局部逻辑，多传一个参数每处都得改，容易漏。
CONTRACT_FILE=""

QUIET=0
if [ "${1:-}" = "--quiet" ] || [ "${1:-}" = "-q" ]; then
  QUIET=1
  shift
fi

MODE=${1:-}
TARGET=${2:-}

usage() {
  echo "用法: check_contract.sh [--quiet] <requirement|recon|plan|impl|test|accept> <轮次目录 或 文件路径>" >&2
  exit 2
}

[ -n "$MODE" ] && [ -n "$TARGET" ] || usage

resolve() { # $1=期望文件名
  if [ -d "$TARGET" ]; then
    echo "${TARGET%/}/$1"
  else
    echo "$TARGET"
  fi
}

# requirement 在任务层（rN/ 之外）。若给的是轮次目录，须上跳一层。
# 判据是目录名形如 r<数字>，而不是「上一级存在」——后者在任务层目录上会再上跳一层到 runs 根。
resolve_requirement() {
  if [ -d "$TARGET" ]; then
    local d=${TARGET%/}
    if [[ "$(basename "$d")" =~ ^r[0-9]+$ ]]; then
      d=$(dirname "$d")
    fi
    echo "$d/00-requirement.md"
  else
    echo "$TARGET"
  fi
}

FAILED=0

# 输出缓冲：静默模式下不能边跑边打，否则通过时 [OK] 已经出去了。
# 全部写进 BUFFER，结尾按 QUIET 与 FAILED 决定吐不吐。
# 用变量而不是临时文件：内容最多十几行，且退出路径有多处，变量不会漏清理。
BUFFER=""
buf_say() { BUFFER="$BUFFER$*"$'\n'; }

fail() { buf_say "  [FAIL] $*"; FAILED=1; }
pass() { buf_say "  [OK]   $*"; }

# 字数上限校验。超限直接判失败，**不截断**——自动截断会切掉结论，比超长更危险。
# 上限值硬编码在此，与各角色卡末尾的「输出格式」段一致。
check_size() { # $1=文件 $2=上限字节 $3=环节名
  local f=$1 lim=$2 who=$3 sz
  sz=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  [ -n "$sz" ] || { fail "无法读取文件大小：$f"; return; }
  if [ "$sz" -gt "$lim" ]; then
    fail "$who 超字数上限：${sz} 字节 > ${lim} 字节（超 $((sz - lim)) 字节）"
    size_hint "$f" "$sz" "$lim"
  else
    pass "字数 ${sz}/${lim} 字节"
  fi
}

# 超限时的可执行提示（v2.9.0，来历见 2026-12-09 清单 #3）。
#
# 旧版只报「超 2 字节」，方案器于是进入「删几个字 → 重写全文 → 再超 2 字节」
# 的死循环，三轮无进展。它缺的不是「超了多少」，是「删哪一段最快」。
# 三件事必须一起给，缺任何一件都会把它送回重写全文的老路：
#   ① 分节字节分布（定位最胖的节）② 一句「先删哪」的建议 ③ 明确禁止整份重写。
#
# 输出走 buf_say 而不是 echo >&2：旧版两行提示是直接写 stderr 的，结果它
# 先于缓冲报告打印，与自己解释的那条 [FAIL] 隔了二十多行——等于没给。
size_hint() { # $1=文件 $2=实际字节 $3=上限字节
  local f=$1 sz=$2 top fat_bytes fat_name
  # LC_ALL=C：让 awk 的 length() 按**字节**计数。UTF-8 locale 下它返回字符数，
  # 中文每字 3 字节，用字符数算分布会把最胖的节判错（最多差 3 倍）。
  top=$(LC_ALL=C awk '
    /^## /{ if (n) printf "%d\t%s\n", bytes, title; title=$0; bytes=0; n=1; next }
    { bytes += length($0) + 1 }
    END { if (n) printf "%d\t%s\n", bytes, title }
  ' "$f" 2>/dev/null | sort -rn | head -3)

  if [ -n "$top" ]; then
    local line="         分节字节（Top3）：" first=1 b t tt
    while IFS=$'\t' read -r b t; do
      [ -n "${b:-}" ] || continue
      tt=$(printf '%s' "$t" | sed 's/^## //')
      if [ "$first" -eq 1 ]; then line="$line${tt} ${b} B"; first=0
      else line="$line ｜ ${tt} ${b} B"; fi
    done <<EOF
$top
EOF
    buf_say "$line"
    fat_bytes=$(printf '%s\n' "$top" | head -1 | cut -f1)
    fat_name=$(printf '%s\n' "$top" | head -1 | cut -f2 | sed 's/^## //')
    # 只指向一节。给三个选项等于让它再纠结一轮——这正是这次事故的形态。
    buf_say "         建议：先删「${fat_name}」——它占全文 $(( fat_bytes * 100 / sz ))%（${fat_bytes}/${sz} 字节），是当前最胖的一节。"
  else
    buf_say "         分节字节：该文件没有 ## 小节，无法按节定位（先确认是不是整篇缺小节标题）。"
  fi
  buf_say "         做法：用 Edit 删整段，**不要 Write 全文重写** —— 重写一次的成本是删几句的几百倍，"
  buf_say "               且每次重写都会重新踩一遍上限。过程内容挪去 00-recon.md。"
}

# 判定 plan 的格式版本，决定「全局约束 / 隐含风险」两个子块是硬门禁还是仅提示。
#
# 判据只有一处：任务目录（rN/ 的上一层）的 .format 文件，由 new_run.sh 在
# 任务诞生时写入。**不猜、不看 mtime、不看内容特征**：
#   - mtime 会被 touch / cp -a / git checkout / 云同步改掉，猜错两个方向都静默；
#   - 内容特征（有没有四个子块）会自我强化——漏写一个子块就自动被判成旧格式，
#     于是「漏写」永远没法被拦下，门禁形同虚设。
#
# 返回：2 = 新格式（子块必填）
#       1 = 旧格式（子块仅提示，历史任务要能复检）
#       空 = 无标记（等同旧格式，保守起见不硬拦）
plan_format_of() { # $1=01-plan.md 路径
  local f=$1 d base
  d=$(dirname "$f")
  # plan 在轮次目录里，标记在任务层；也允许 plan 直接放任务层（测试/手工场景）
  for base in "$d" "$d/.."; do
    if [ -f "$base/.format" ]; then
      # 取 plan-format 的值，去掉空格与可能的引号；非数字一律当无标记
      local v
      v=$(grep -m1 -iE '^[[:space:]]*plan-format[[:space:]]*=' "$base/.format" 2>/dev/null \
        | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r"\047')
      case "$v" in
        ''|*[!0-9]*) echo "" ;;
        *) echo "$v" ;;
      esac
      return 0
    fi
  done
  echo ""
}

# 判定任务的车道（v2.0.0 三车道：fast / standard / full）。
# 判据只有一处：任务层的 .lane 文件，由 new_run.sh 在任务诞生时写入——
# 与 .format 完全同机制：不猜、不看 mtime、不看产物特征。
# 缺省/缺失一律按 full：引入车道前的全部历史任务没有本文件，必须保持
# 旧契约行为（六阶段全套判定），否则历史任务复检会被静默改严。
lane_of() { # $1=任务内某文件路径
  local f=$1 d base
  d=$(dirname "$f")
  for base in "$d" "$d/.."; do
    if [ -f "$base/.lane" ]; then
      local v
      v=$(grep -m1 -iE '^[[:space:]]*lane[[:space:]]*=' "$base/.lane" 2>/dev/null \
        | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r"\047')
      case "$v" in
        standard|full) echo "$v" ;;
        *) echo "full" ;;   # 取值损坏时按最严车道处理，宁错勿宽
      esac
      return 0
    fi
  done
  echo "full"
}

# 标记完整性：.format / .lane 的**半缺**是「新任务但标记丢了」，不是「老任务」。
#
# 为什么必须单独判（P0-1，2026-12-17 实测）：
#   new_run.sh 先写 .format（:435）再写 .lane（:446）。所以：
#     · 两者齐全        → 新任务，走格式门禁
#     · 两者都无        → v4 之前的老任务，豁免（合法）
#     · 有 .lane 无 .format → **只可能是 .format 被误删**（先写的那个丢了，
#                            后写的还在），不可能是老任务——老任务根本没有 .lane
#     · 有 .format 无 .lane → v3 及更早的老任务（.lane 是 v4 才引入），合法
#     · .format 在但 plan-format 键丢了 → .format 被改坏，同属标记损坏
#
# 不判的后果（实测）：造一份完全合法的 03-accept.md，任务有 .lane 无 .format，
# 带不带 --quiet 都是 `RESULT: PASS`、rc=0、**一个 WARN 都没有**。因为
# plan_format_of 返回空 → 各环节 strict=0 → v2 到 v7 的门禁**静默全跳**。
# 这不是「宽松」，是「门禁没跑，却报告全绿」——比拦错更坏，因为它无处可查。
#
# 产出：往 BUFFER 写一条 fail 或 pass；返回 0=标记完好或合法豁免，1=标记损坏。
# 调用方拿到 1 后仍继续跑其余检查（一次报全，不要只报第一条就退出）。
check_markers() { # $1=轮次内某文件路径（或任务层文件）
  local f=$1 d base has_lane=0 has_fmt=0 fmt_key=""
  d=$(dirname "$f")
  for base in "$d" "$d/.."; do
    if [ -f "$base/.format" ]; then
      has_fmt=1
      fmt_key=$(grep -m1 -iE '^[[:space:]]*plan-format[[:space:]]*=' "$base/.format" 2>/dev/null \
        | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r"\047')
    fi
    if [ -f "$base/.lane" ]; then has_lane=1; fi
    # 两个都在就别再往上找了（任务层是终点）
    [ "$has_lane" -eq 1 ] && [ "$has_fmt" -eq 1 ] && break
  done

  if [ "$has_lane" -eq 1 ] && [ "$has_fmt" -eq 0 ]; then
    fail "标记损坏：存在 .lane 但缺 .format——.format 被误删（new_run 先写 .format 后写 .lane，故必是新任务丢了标记）。已按「标记损坏」判红，不再当老任务静默豁免。修法：重写 .format（plan-format = 当前版本号）后重跑；若确属老任务请删掉 .lane"
    gate_log "marker.format-missing" FAIL "有 .lane 无 .format"
    return 1
  fi
  if [ "$has_fmt" -eq 1 ] && [ -z "$fmt_key" ]; then
    fail "标记损坏：.format 存在但读不到 plan-format 键（内容被改坏）。已判红，不再静默按老格式豁免。修法：补回 plan-format = <版本号>"
    gate_log "marker.format-malformed" FAIL "缺 plan-format 键"
    return 1
  fi
  case "$fmt_key" in
    ''|*[!0-9]*) ;;   # 无 .format（合法老任务）或已在上方处理
    *) pass "标记完好：plan-format=${fmt_key}$([ "$has_lane" -eq 1 ] && echo '，lane 存在')" ;;
  esac
  return 0
}

# 沿链回溯定位 plan：本轮目录 → r(N-1)/ → … → r1/。check_impl 与 check_accept 共用。
# 不变式：plan 一旦产出即不随轮次复制，返工轮沿用最近一份——
# 若只回退一轮，r3 找不到 r2/01-plan.md 就会恒 FAIL，门禁死锁。
find_plan_of() { # $1=轮次内某文件路径；找到回显路径并返回 0，找不到返回 1
  local d base n k prev
  d=$(cd "$(dirname "$1")" && pwd) || return 1
  base=$(basename "$d")
  if [ -s "$d/01-plan.md" ]; then
    echo "$d/01-plan.md"                # 本轮重出过 plan
    return 0
  fi
  if [[ "$base" =~ ^r([0-9]+)$ ]]; then
    n=${BASH_REMATCH[1]}
    for ((k = n - 1; k >= 1; k--)); do
      prev="$d/../r$k/01-plan.md"
      if [ -s "$prev" ]; then
        echo "$prev"                    # 沿链回溯到最近一份 plan
        return 0
      fi
    done
  fi
  return 1
}

# 门禁埋点。**必须 PASS 与 FAIL 都记**——只记 FAIL 的话分母恒等于分子，
# 触发率永远是 100%，这个指标就废了。真实的「这道门禁拦下了多少」必须
# 用「拦下的次数 / 这道门禁被检查的总次数」算。
#
# 埋点失败一律静默：观测手段不能变成新的故障源。
# 用 $? 兜住，任何异常都不影响主流程的判定结果。
gate_log() { # $1=门禁名 $2=PASS|FAIL $3=备注
  [ -n "${CONTRACT_FILE:-}" ] || return 0
  # 诊断复用（des.sh status / next / verdict 调契约取判定结果）时置
  # CONTRACT_NO_LEDGER=1：判定逻辑一字不差，但不写门禁账本——
  # 诊断不是流程事件，记进去会让「被检查总次数」分母被重复检查稀释。
  [ -z "${CONTRACT_NO_LEDGER:-}" ] || return 0
  # 文件指纹（2.8.0）：同一份产物被反复校验时，结论不可能变——
  # 实测账本 456 行里 361 行是同一份文件同一道门禁的重复 PASS（79%），
  # 单个门禁最多重复 24 次。指纹随行落盘，账本据此跳过「内容没变的重判」，
  # 内容真改了仍会记新行（旧行指纹不同，不会被误吞）。
  local fp=""
  [ -s "${CONTRACT_FILE:-}" ] && fp=$(sha256sum "$CONTRACT_FILE" 2>/dev/null | cut -c1-12)
  bash "$HERE/gate_ledger.sh" record "$(dirname "$CONTRACT_FILE")" "$1" "$2" "${3:-}" "$fp" 2>/dev/null || true
}

# 未通过判定。strict=1 时升级为 FAIL，否则只 WARN（历史任务兼容）。
# 第 3 参数是门禁名，传了才记账——不传的调用点（如验收项条数）不是实验门禁，
# 记进去只会稀释真实数据。
strict_or_warn() { # $1=strict $2=消息 [$3=门禁名]
  if [ "$1" -eq 1 ]; then
    fail "$2"
    [ -n "${3:-}" ] && gate_log "$3" FAIL "$2"
  else
    buf_say "  [WARN] $2"
    # 旧格式任务的 WARN 是设计内的正常路径，**不记分母**：
    # 它们本来就不受这道门禁约束，计进去会让触发率失真。
  fi
}

# 逐节检查标题存在性。接受的标题写成「主标题|旧标题」表示兼容旧格式。
check_sections() { # $1=文件 剩余参数=期望节（可用 | 分隔兼容写法）
  local f=$1; shift
  local s missing=0 alts hit
  for s in "$@"; do
    hit=0
    IFS='|' read -ra alts <<< "$s"
    for alt in "${alts[@]}"; do
      if grep -qE "^## ${alt}" "$f"; then hit=1; break; fi
    done
    if [ "$hit" -eq 1 ]; then
      :
    else
      fail "缺节：## ${s%%|*}"
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] && pass "节标题齐全"
  return "$missing"
}

# 缺节时的可执行修复提示。
#
# 为什么需要它：实测最常见的失败不是「内容不对」，而是「内容全对、节标题自拟」。
# 执行器把「测试通过了吗」当自由创作，写成「一、通过项 / 二、未通过 / 三、结论」，
# 契约按模板判 FAIL。此时只输出「缺节：## 一、功能测试」，主控和用户都会以为是
# 真实质量问题，而实际只需要改四个标题。把「该长什么样」直接打出来，
# 一次重试就能修好，而不是反复重派执行器重写整份报告。
section_hint() { # $1=环节 $2=文件 剩余=期望节
  local stage=$1 f=$2; shift 2
  local s line
  buf_say ""
  buf_say "  ---- 修复提示（$stage）----"
  buf_say "  该文件缺上述节标题。**大概率是标题写法不符模板，不是内容不合格。**"
  buf_say "  请把现有小节标题改成下列名称（保留正文，只改标题）："
  for s in "$@"; do
    line=${s%%|*}
    buf_say "    ## $line"
  done
  if [ "$stage" = "test" ]; then
    buf_say "  「## 三、性能测试」若无数据，写一行「跳过：<具体原因>」，不许留空。"
    buf_say "  「## 四、测试结论」只允许 PASS 或 FAIL，独占一行。"
    if [ "$(lane_of "$f")" = "standard" ]; then
      buf_say "  标准道任务另需「## 五、完成前验证」，四行缺一不可："
      buf_say "    验证命令：<全量验证实际跑的命令> / 退出码：<真实读到的值> / 输出比对 / 结论"
    fi
  elif [ "$stage" = "impl" ]; then
    buf_say "  「## 三、与方案的偏差」无偏差也要写一行「无」，不许省略该节。"
    buf_say "  「## 四、已知问题」没有也写一行「无」。"
  elif [ "$stage" = "plan" ]; then
    buf_say "  七节缺一不可。子块（**全局约束** / **隐含风险**）是加粗子标题，"
    buf_say "  不许写成 ## 标题——## 会让「六、验收项清单」的表格范围被提前截断。"
  elif [ "$stage" = "requirement" ]; then
    buf_say "  「## 二、范围」必须含「明确不做」——范围没有下界等于没有边界。"
    buf_say "  「## 三、验收标准」至少 2 行表格。"
  elif [ "$stage" = "recon" ]; then
    buf_say "  「## 四、构建与测试」必须写「任务目录是 git 仓库：是/否」。"
  fi
  buf_say "  现有节标题（对照上述清单改名即可）："
  local cur
  cur=$(grep -oE '^## .+' "$f" 2>/dev/null | head -12)
  if [ -n "$cur" ]; then
    # here-string 而不是 `printf | while`：管道会把 while 放进子 shell，
    # buf_say 写的是子 shell 里的 BUFFER，出了循环就丢了——这段提示会整段空白。
    # 同一个坑在 v1.1.0 踩过一次（见 pitfalls 第二十三节），这里不能重犯。
    while IFS= read -r l; do buf_say "    $l"; done <<< "$cur"
  else
    buf_say "    （无任何 ## 级标题）"
  fi
  buf_say ""
}

# 计算文件 sha256，回显小写十六进制哈希。
# 优先 GNU sha256sum；缺它时退回 Windows 自带的 certutil（无 coreutils 的环境）。
# 两者都不可用 → 打印明确错误并返回 127，绝不回显空串冒充哈希。
hash_of() { # $1=文件路径
  local f=$1 out
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum -- "$f" 2>/dev/null | cut -d' ' -f1 | tr 'A-F' 'a-f')
    # 必须校验格式：64 位十六进制。否则 coreutils 异常/被替换时会返回脏值，
    # 后面拿脏值和声明值比较会得出「哈希不符」的错误结论，掩盖真实故障。
    case "$out" in
      *) [ "${#out}" -eq 64 ] || return 1
         case "$out" in
           *[!0-9a-f]*) return 1 ;;
         esac
         ;;
    esac
    printf '%s\n' "$out"
    return 0
  fi
  if command -v certutil >/dev/null 2>&1; then
    # certutil 输出三行：标题 / 哈希 / 完成提示。哈希在第 2 行，含空格与 \r
    out=$(certutil -hashfile "$f" SHA256 2>/dev/null \
      | sed -n '2p' \
      | tr -d ' \r\n' \
      | tr 'A-F' 'a-f')
    [ "${#out}" -eq 64 ] || return 1
    case "$out" in
      *[!0-9a-f]*) return 1 ;;
    esac
    printf '%s\n' "$out"
    return 0
  fi
  echo "错误：无可用的哈希工具（既无 sha256sum 也无 certutil），无法计算 $f" >&2
  return 127
}

# 不可判定措辞黑名单。只统计「真正陈述」的出现：
# 反引号内的代码片段先剔除；被 「」 “” '' 包裹的算「提及」而非「使用」。
# 后半段（大概可以|应该可以|…）是追加的口语化模糊表述——早先只拦书面语，
# 实测「大概可以吧」「应该没问题」这类照样能过，而它们同样不可判定。
BLACKLIST='逻辑正确|符合预期|性能良好|基本通过|大致没问题|基本可用|大概可以|应该可以|应该没问题|差不多|基本可行'

strip_code_spans() {
  # 删除行内反引号包裹的片段
  sed -E 's/`[^`]*`//g' "$1"
}

check_blacklist() { # $1=file
  local f=$1 hits
  hits=$(strip_code_spans "$f" \
    | grep -nE "$BLACKLIST" \
    | grep -vE '(「|“|'"'"')('"$BLACKLIST"')(」|”|'"'"')' || true)
  if [ -n "$hits" ]; then
    # 必须用 here-string 而不是 `echo | while`：管道会开子 shell，
    # 子 shell 里对 FAILED 与 BUFFER 的写入出不来，失败明细会静默丢失。
    while IFS= read -r line; do
      fail "命中不可判定措辞：$line"
    done <<< "$hits"
    FAILED=1
  else
    pass "无不可判定措辞（黑名单：$BLACKLIST）"
  fi
}

# 提取某节正文（到下一个 `## ` 为止）。
# 为什么单独封装：外部取证一节要多次取同一段内容做不同判定，
# 每次重写一遍 awk 边界条件，早晚有一处写错（写错的方向通常是「多取到了下一节」，
# 于是下一节里出现的「充分」两个字会把本节判成合法）。
section_body() { # $1=文件 $2=节标题正则（不含 ## ）
  awk -v pat="^## $2" '$0 ~ pat {f=1;next} f&&/^## /{exit} f' "$1"
}

# 表格数据行计数：跳过表头分隔行与表头本身。
# 三处判定共用（验收标准条数、取证表格行数、隐含风险行数），
# 早先三处各写一份，其中一处把表头也算成数据行，条数恒多 1。
table_rows() { # stdin=表格文本
  grep -E '^\|' \
    | grep -vE '^\|[[:space:]]*:?-{2,}' \
    | grep -vE '^\|[[:space:]]*#?[[:space:]]*\|' \
    | grep -cE '\|'
}

# 「需要外部资料：是 / 否」的取值提取，委托 field_of.sh。
# 为什么要走外部脚本而不是在这里写正则：des.sh 的衔接判定要读同一批字段，
# 两处各写一份提取逻辑必然出现「契约说充分、判定说不足」——
# 而调用方会按判定的输出行动，契约的红就成了纯噪音。规则只留一个来源。
external_need_of() { # $1=文件
  bash "$HERE/field_of.sh" "$1" "六、外部取证" "需要外部资料"
}

# 材料充分性 / 拆解清晰度的取值提取，口径同上。
state_of() { # $1=文件 $2=字段名
  bash "$HERE/field_of.sh" "$1" "六、外部取证" "$2"
}
# 容错加粗/反引号/括号说明；提取不到就返回空串（调用方负责判失败）。
# 注意：$2 传节标题正文（如「结论」「四、测试结论」），`## ` 前缀在函数内加。
#      早先版本要求调用方自己带前缀，重构时漏加导致全部历史报告提取不到结论。
extract_verdict() { # $1=文件 $2=节标题正文
  awk -v pat="^## $2" '$0 ~ pat {f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$1" \
    | sed -E 's/[*`_]//g' \
    | grep -oiE '\b(PASS|FAIL)\b' \
    | head -1 \
    | tr '[:lower:]' '[:upper:]'
}

# ---------- 外部取证（requirement 与 recon 共用）----------
#
# 为什么两个阶段都要查：需求阶段查的是「这件事有没有本地读不出来的前提」，
# 方案阶段查的是「我的方案有没有依赖某个没查过的事实」。前者漏了会凭空出方案，
# 后者漏了会在实现阶段临场编造——两种失败形态不同，但都是同一个病。
#
# 判据核心：**「需要外部资料：否」必须带依据，且写「否」时不得出现外部事实**。
# 没有这一条，方案器只要写一个「否」就能绕过整个门禁，
# 而「否」和「真的不需要」在机器看来完全一样——这正是 v1.4.0 修过的同款漏洞
# （新字段没有强制力，写了等于没写）。
#
# 已知边界（不假装能全查）：
#   - 「候选路线 ≥2 条」只能查到该行有内容，数不出到底几条。
#     要精确计数得解析 Markdown 列表结构，代价与收益不成比例。
#   - 版本号判定依赖「反引号内的不算」这条近似。prose 里裸写的 1.2.3 会命中，
#     而 `1.2.3`（反引号内）不会——版本回填类需求通常都带反引号，实测可用。
external_annotation() { # $1=文件 $2=strict(1=硬拦) $3=阶段名(用于门禁名)
  local f=$1 strict=$2 stage=$3
  local body
  body=$(section_body "$f" "六、外部取证")

  if [ -z "$body" ]; then
    if [ "$strict" -eq 1 ]; then
      fail "缺节：## 六、外部取证（v1.6.0 起必填——凭空出方案是返工主因）"
      gate_log "$stage.external-annotation" FAIL "缺节"
    fi
    return
  fi

  local need
  need=$(external_need_of "$f")
  case "$need" in
    是|否) pass "已声明「需要外部资料：$need」" ;;
    '')
      strict_or_warn "$strict" "「六、外部取证」未声明「需要外部资料：是/否」" "$stage.external-annotation"
      return
      ;;
    *)
      # 写「需要」这类既非是也非否的值，等同没写：脚本读不出该不该停。
      strict_or_warn "$strict" "「需要外部资料」取值非法：「$need」（只允许 是 / 否）" "$stage.external-annotation"
      return
      ;;
  esac

  if [ "$need" = "是" ]; then
    local rows
    rows=$(printf '%s\n' "$body" | table_rows)
    if [ "${rows:-0}" -ge 1 ]; then
      pass "取证表格 $rows 行"
      gate_log "$stage.external-annotation" PASS "$rows 行"
    else
      strict_or_warn "$strict" "声明「需要外部资料：是」但取证表格 0 行——查了什么要写出来" "$stage.external-annotation"
      return
    fi

    # 采信要点列必须有内容：只有链接和问题、不写「它决定了什么」，
    # 等于收集了一堆不影响决定的资料——那是最贵的自我安慰。
    local hollow
    hollow=$(printf '%s\n' "$body" | grep -E '^\|' \
      | grep -vE '^\|[[:space:]]*:?-{2,}' \
      | grep -vE '^\|[[:space:]]*#?[[:space:]]*\|' \
      | awk -F'|' '{c=NF; last=$(c-1); gsub(/[[:space:]]/,"",last); if(last=="") print}' || true)
    if [ -n "$hollow" ]; then
      while IFS= read -r line; do
        fail "取证行「采信要点」为空——不写它决定了什么，这条材料等于没查：$line"
      done <<< "$hollow"
      gate_log "$stage.external-annotation" FAIL "采信要点留空"
    else
      pass "每行取证都有「采信要点」"
    fi
  else
    # 写「否」的三重校验
    if ! printf '%s\n' "$body" | grep -qE '依据'; then
      strict_or_warn "$strict" "写「需要外部资料：否」但没写依据——为什么本地资料已足够，得说出来" "$stage.external-annotation"
    else
      pass "「否」已附依据"
    fi

    # 写「否」却提到外部事实 = 假否。这是本门禁唯一能真正咬住的地方。
    # 先剔掉反引号内的代码片段，避免把代码字面量当成事实主张。
    local ext_fact
    ext_fact=$(strip_code_spans "$f" \
      | grep -vE '^#' \
      | grep -nE '(RFC|ISO|IEC|IEEE|W3C|ECMA|ANSI|GB/T)[[:space:]]*-?[[:space:]]*[0-9]|(Windows|Linux|macOS|Mac OS|Android|iOS|Kylin|Ubuntu|Debian|CentOS|RHEL|Alpine)' \
      || true)
    if [ -n "$ext_fact" ]; then
      while IFS= read -r line; do
        fail "标了「需要外部资料：否」，但需求里出现外部事实——这个「否」不成立：$line"
      done <<< "$ext_fact"
      gate_log "$stage.external-annotation" FAIL "假否：提到平台或标准名"
      return
    fi
    pass "「否」与需求内容自洽（未提及平台/标准名）"
    gate_log "$stage.external-annotation" PASS "标否且有依据"
  fi

  # 材料充分性：自动衔接的停点开关，必须机器可读（同「需用户决策」的道理）
  local suff
  suff=$(state_of "$f" "材料充分性")
  case "$suff" in
    充分)
      pass "材料充分性 = 充分"
      gate_log "$stage.materials" PASS "充分"
      ;;
    不足)
      pass "材料充分性 = 不足（将停下等用户决定后续路线）"
      gate_log "$stage.materials" FAIL "不足，需用户决策"
      local miss=0
      printf '%s\n' "$body" | grep -qE '缺什么[^：:]*[：:][[:space:]]*[^[:space:]>]' || { fail "「不足」缺「缺什么」——不写卡住了哪个判断，用户无从决定"; miss=1; }
      printf '%s\n' "$body" | grep -qE '试过[^：:]*[：:][[:space:]]*[^[:space:]>]' || { fail "「不足」缺「试过哪些途径」——不写就分不清是查不到还是没查"; miss=1; }
      printf '%s\n' "$body" | grep -qE '候选路线[^：:]*[：:][[:space:]]*[^[:space:]>]' || { fail "「不足」缺「候选路线」——只交死局等于把决策成本转嫁给用户"; miss=1; }
      [ "$miss" -eq 0 ] && pass "「不足」三条必填齐备"
      ;;
    '')
      strict_or_warn "$strict" "「六、外部取证」未声明「材料充分性：充分/不足」——自动衔接靠这一行判断要不要停下问你" "$stage.materials"
      ;;
    *)
      strict_or_warn "$strict" "「材料充分性」取值非法：「$suff」（只允许 充分 / 不足）" "$stage.materials"
      ;;
  esac
}

# ---------- requirement ----------
check_requirement() {
  local f; f=$(resolve_requirement)
  CONTRACT_FILE="$f"
  buf_say "== requirement 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空（需求分析是走流程的前置，不许跳过）"
    return
  fi
  check_markers "$f"   # 标记半缺 = 门禁会被静默跳过，必须先报

  # 外部取证自 v1.6.0 起是第六节。旧任务没有它——按格式版本决定硬拦还是提示。
  local fmt strict
  fmt=$(plan_format_of "$f")
  strict=0
  if [ -n "$fmt" ] && [ "$fmt" -ge 3 ] 2>/dev/null; then
    strict=1
  fi

  if [ "$strict" -eq 1 ]; then
    if ! check_sections "$f" "一、目标" "二、范围" "三、验收标准" "四、约束" "五、待确认" "六、外部取证"; then
      section_hint requirement "$f" "一、目标" "二、范围" "三、验收标准" "四、约束" "五、待确认" "六、外部取证"
    fi
  else
    # 旧任务：只查原有五节，第六节若存在则一并校验内容（用户可能手补过）
    if ! check_sections "$f" "一、目标" "二、范围" "三、验收标准" "四、约束" "五、待确认"; then
      section_hint requirement "$f" "一、目标" "二、范围" "三、验收标准" "四、约束" "五、待确认"
    fi
  fi

  # 「明确不做」是范围的下界。缺了等于范围无边界，方案器会自由发挥。
  local sec2
  sec2=$(awk '/^## 二、范围/{f=1;next} f&&/^## /{exit} f' "$f")
  if echo "$sec2" | grep -qE '明确不做|不做|不在范围|排除'; then
    pass "范围含「明确不做」下界"
  else
    fail "范围缺「明确不做」段——范围没有下界等于没有边界"
  fi

  # 验收标准 ≥2 条（表格数据行）
  local sec3 n
  sec3=$(awk '/^## 三、验收标准/{f=1;next} f&&/^## /{exit} f' "$f")
  n=$(printf '%s\n' "$sec3" | table_rows)
  if [ "${n:-0}" -ge 2 ]; then
    pass "验收标准条数 = $n（≥2）"
  else
    fail "验收标准条数 = ${n:-0}，要求 ≥2"
  fi

  external_annotation "$f" "$strict" "requirement"

  # v1.6.0 起从 4096 抬到 5120：第六节的取证记录需要空间。
  # 实测一份合规的历史需求已 4086 字节，不抬必然逼人删内容或写空表。
  check_size "$f" "$LIMIT_REQUIREMENT" "00-requirement.md"
  check_blacklist "$f"
}

# ---------- recon ----------
check_recon() {
  local f; f=$(resolve "00-recon.md")
  # 埋点锚点（2.2.0 修复）：gate_log 以 CONTRACT_FILE 非空为前提，此前只有
  # requirement/plan 两个函数赋了值，这四个环节的埋点自 v1.6.0 起一直空转——
  # 账本里永远只有 plan.* 两道门禁，「观测手段看起来在、其实没生效」。
  CONTRACT_FILE="$f"
  buf_say "== recon 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空（方案器必须留下调研痕迹，不许直接凭猜出方案）"
    return
  fi

  if ! check_sections "$f" "一、涉及文件" "二、现有实现" "三、调用链与影响面" "四、构建与测试" "五、可复用逻辑"; then
    section_hint recon "$f" "一、涉及文件" "二、现有实现" "三、调用链与影响面" "四、构建与测试" "五、可复用逻辑"
  fi

  # 第四节必须声明是否 git 仓库——主控与验收器据此决定要不要提交
  local sec4
  sec4=$(section_body "$f" "四、构建与测试")
  if echo "$sec4" | grep -qE 'git 仓库[[:space:]]*[：:][[:space:]]*(是|否)|是 git 仓库|不是 git 仓库'; then
    pass "已声明任务目录是否 git 仓库"
  else
    fail "「四、构建与测试」未声明「任务目录是 git 仓库：是/否」"
  fi

  # 外部取证 + 拆解清晰度。格式版本判据同 requirement。
  local fmt strict
  fmt=$(plan_format_of "$f")
  strict=0
  if [ -n "$fmt" ] && [ "$fmt" -ge 3 ] 2>/dev/null; then
    strict=1
  fi

  external_annotation "$f" "$strict" "recon"

  # 拆解清晰度：方案器主动报「不知道往哪改」的通道。
  # 为什么要它：需求材料查不到会走「材料充分性：不足」，但还有一种情况——
  # 材料够了，需求也清楚，可现有代码里找不到落点。这时方案器要么硬编一个位置，
  # 要么默默假设。给它一个正当的出口，好过让它猜。
  local sec6 clarity
  sec6=$(section_body "$f" "六、外部取证")
  if [ -n "$sec6" ]; then
    clarity=$(state_of "$f" "拆解清晰度")
    case "$clarity" in
      清晰)
        pass "拆解清晰度 = 清晰"
        ;;
      不清晰)
        if printf '%s\n' "$sec6" | grep -qE '不清在哪[^：:]*[：:][[:space:]]*[^[:space:]]'; then
          pass "拆解清晰度 = 不清晰（已指明不清在哪，将停下等用户）"
        else
          fail "写「拆解清晰度：不清晰」必须紧跟一行「不清在哪：<文件/模块 + 那句话>」，否则用户不知道该补什么"
        fi
        ;;
      '')
        strict_or_warn "$strict" "「六、外部取证」未声明「拆解清晰度：清晰/不清晰」" "recon.clarity"
        ;;
      *)
        strict_or_warn "$strict" "「拆解清晰度」取值非法：「$clarity」（只允许 清晰 / 不清晰）" "recon.clarity"
        ;;
    esac
  fi

  check_blacklist "$f"
}

# ---------- plan ----------
check_plan() {
  local f; f=$(resolve "01-plan.md")
  CONTRACT_FILE="$f"
  buf_say "== plan 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空"
    return
  fi
  check_markers "$f"

  # 严格度按任务格式版本决定（见 plan_format_of）：
  #   v2+（new_run.sh 1.3.0 起新建的任务）→ 子块缺失即 FAIL
  #   v1 / 无标记（历史任务）             → 仅 WARN，保证历史任务能复检
  # 计算提前到节标题检查之前：缺节时的修复提示要用它决定措辞。
  local fmt strict
  fmt=$(plan_format_of "$f")
  strict=0
  if [ -n "$fmt" ] && [ "$fmt" -ge 2 ] 2>/dev/null; then
    strict=1
  fi
  # v4 判据的严格度（2.2.0：接口接缝/退出码列/五轴）。与 strict 分开算：
  # v2/v3 任务不受 v4 门禁约束，硬拦会误伤复检。
  local strict4=0
  if [ -n "$fmt" ] && [ "$fmt" -ge 4 ] 2>/dev/null; then
    strict4=1
  fi
  # 「无标记」与「标记为 v1」分开说（v2.1.0，问题清单 #5）：
  # 无标记可能是真旧任务，也可能是标记丢失——谎称「格式 v1」会让
  # 「新任务丢标记」永远静默降级、门禁失效还不自知。
  local fmt_desc
  if [ -n "$fmt" ]; then
    fmt_desc="格式 v${fmt}"
  else
    fmt_desc="无 .format 标记（可能是 v1.4.0 前的历史任务，也可能是标记丢失——若这是新任务，请检查任务目录 .format 是否存在）"
  fi

  # 第一节标题：新版「依据」，旧版「现状」。历史任务复检时仍是旧标题，必须兼容。
  # 缺节时补修复提示：plan 是七节最长、最容易自拟标题的产物，
  # 只报「缺节」会让主控以为内容不合格，进而重派方案器重写整份。
  if ! check_sections "$f" "一、依据|一、现状" "二、方案" "三、设计图" "四、改动边界" "五、实施步骤" "六、验收项清单" "七、风险与待确认"; then
    section_hint plan "$f" "一、依据" "二、方案" "三、设计图" "四、改动边界" "五、实施步骤" "六、验收项清单" "七、风险与待确认"
  fi

  # 验收项条数：六、到七、之间的表格数据行
  local n
  n=$(awk '/^## 六、/{f=1;next} /^## 七、/{f=0} f && /^\|/' "$f" \
      | grep -vE '^\|[[:space:]]*:?-{2,}' \
      | grep -vE '^\|[[:space:]]*#?[[:space:]]*\|' \
      | grep -cE '\|' )
  if [ "${n:-0}" -ge 3 ]; then
    pass "验收项条数 = $n（≥3）"
  else
    fail "验收项条数 = ${n:-0}，要求 ≥3"
  fi

  # 「需用户决策」是自动衔接的判定开关，必须机器可读。
  # 为什么强制：流程默认不停下等用户，唯一由产物触发的停点就是这一行。
  # 若允许缺席，方案器「觉得有问题但没写」和「确实没问题」在机器看来一样，
  # 于是只能默认不停——真正的分歧点就被静默跳过了。
  local sec7
  sec7=$(awk '/^## 七、/{f=1;next} f&&/^## /{exit} f' "$f")
  if echo "$sec7" | grep -qE '需用户决策[[:space:]]*[：:]'; then
    pass "已声明「需用户决策」"
  else
    fail "「七、风险与待确认」缺「需用户决策：是/无」——自动衔接靠这一行判断要不要停下问你"
  fi

  check_size "$f" "$LIMIT_PLAN" "01-plan.md"
  check_blacklist "$f"

  # 四六节内的加粗子块：全局约束（四节）、隐含风险（六节）。
  # 严格度 fmt/strict 已在函数开头算好（见那里的注释）。
  local sec4
  sec4=$(awk '/^## 四、/{f=1;next} f&&/^## /{exit} f' "$f")
  # 只有 v2 任务才为这道门禁记分母。v1/无标记任务不受此门禁约束，
  # 把它们算进分母会让触发率被一堆「本来就不该被拦」的任务稀释掉。
  local gc_ok=0
  if echo "$sec4" | grep -qE '\*\*全局约束\*\*'; then
    # 子块存在：要求四条占位都给出值（值可写「未声明」，但不许整行缺失）
    local gc
    gc=$(echo "$sec4" | grep -cE '^-[[:space:]]*(语言|构建|目标平台|禁止引入)')
    if [ "${gc:-0}" -ge 4 ]; then
      # 四条齐备还不够：全填「未声明」等于没读项目。
      # 「未声明」是给真查不出来的情况留的合法出口，但它一旦成为通用逃逸，
      # 这道门禁就只剩格式意义（1.8.0 实测：36 次检查 0 次拦截）。
      # 因此要求至少一条是实值——引擎不预设技术栈，但「这项目大概是什么」
      # 是方案器必须能回答的问题；真读不出来，至少能写「无构建脚本」这种观测结果。
      local gc_real
      gc_real=$(echo "$sec4" \
        | grep -E '^-[[:space:]]*(语言|构建|目标平台|禁止引入)' \
        | while IFS= read -r ln; do
            v=$(echo "$ln" | sed 's/^[^：:]*[：:]//')
            # 剥掉所有「未声明」及其后的限定语，剩下的才算实值。
            # 这样「Node 22；未声明包管理器」仍是实值——半实值不该被判空。
            v=$(echo "$v" | sed 's/未声明[^；;，,、。]*//g' | tr -d ' \t；;，,、。()（）[]【】')
            [ -n "$v" ] && echo x
          done | wc -l | tr -d ' ')
      if [ "${gc_real:-0}" -ge 1 ]; then
        pass "全局约束四条齐备（$gc/4），其中实值 $gc_real 条"
        gc_ok=1
      else
        strict_or_warn "$strict" "全局约束四条全是「未声明」——至少一条要写实值（真查不出来也要给出观测结论，如「无构建脚本」「纯静态页面」）" "plan.global-constraints"
      fi
    else
      strict_or_warn "$strict" "全局约束只有 $gc/4 条——四条占位须逐条给出值（不知道就写「未声明」）" "plan.global-constraints"
    fi
  else
    strict_or_warn "$strict" "「四、改动边界」无「全局约束」子块（${fmt_desc}，$([ "$strict" -eq 1 ] && echo "本任务必须填写" || echo '按旧格式仅提示')）" "plan.global-constraints"
  fi
  [ "$strict" -eq 1 ] && [ "$gc_ok" -eq 1 ] && gate_log "plan.global-constraints" PASS "四条齐备"

  local sec6
  sec6=$(awk '/^## 六、/{f=1;next} /^## 七、/{f=0} f' "$f")
  local risk_ok=0
  if echo "$sec6" | grep -qE '\*\*隐含风险\*\*'; then
    # 子块存在时：若表里填了数据行，则「钉住它的验收项」列不得为空
    local risky empty
    risky=$(echo "$sec6" | awk '/\*\*隐含风险\*\*/{f=1;next} f' \
      | grep -E '^\|' \
      | grep -vE '^\|[[:space:]]*:?-{2,}' \
      | grep -vE '^\|[[:space:]]*#?[[:space:]]*\|' \
      | grep -vE '无[[:space:]]*\|' || true)
    if [ -n "$risky" ]; then
      empty=$(echo "$risky" | grep -cE '\|[[:space:]]*\|[[:space:]]*$' || true)
      if [ "${empty:-0}" -gt 0 ]; then
        fail "隐含风险有 $empty 行未填写「钉住它的验收项」——每行必须对应一条验收项"
        # 这一条不分版本都 FAIL（填了行就该填全），所以埋点也不看 strict。
        gate_log "plan.implicit-risk-empty" FAIL "$empty 行留空"
      else
        pass "隐含风险每行都有对应验收项"
        risk_ok=1
      fi
    else
      pass "隐含风险已声明「无」"
      risk_ok=1
    fi
  else
    strict_or_warn "$strict" "「六、验收项清单」无「隐含风险」子块（${fmt_desc}，$([ "$strict" -eq 1 ] && echo "本任务必须填写" || echo '按旧格式仅提示')）" "plan.implicit-risk"
  fi
  [ "$strict" -eq 1 ] && [ "$risk_ok" -eq 1 ] && gate_log "plan.implicit-risk" PASS "子块齐备"

  # 「接口接缝」子块（v4 起硬门禁，2.2.0）：验收项必须钉在公共接口的行为上，
  # 而不是钉在内部实现的偶然细节上——钉内部的测试每次重构都假红，
  # 假红消耗流程可信度。判据分三层：
  #   ① 子块必在（v4 硬拦，旧格式仅提示）；
  #   ② 填了接缝行，则「钉住它的验收项」列不许留空，也不许写「—」「无」「N/A」
  #      这类留空的替身；行列数少于表头同样算缺列（不分版本：填了行就该填全）；
  #   ③ 一行接缝都没有时，必须有一行以「无」开头的声明（「无：纯内部重构」）——
  #      表头加分隔线的空表不算声明（空集通过是最常见的假绿，v4 硬拦）。
  # 「无」只认第一数据列以「无」开头：按整行含「无」过滤会把
  # `| 1 | getUser() | 无 |` 这种末列实质留空的行一起放掉（自查时发现，已用变异测试钉住）。
  local sec4b seam_ok=0 seam_rep seam_rows seam_bad seam_decl seam_detail
  sec4b=$(awk '/^## 四、/{f=1;next} f&&/^## /{exit} f' "$f")
  if echo "$sec4b" | grep -qE '\*\*接口接缝\*\*'; then
    seam_rep=$(echo "$sec4b" | awk '
      function clean(s) { gsub(/[[:space:]*`]/, "", s); return s }
      function disp(s)  { gsub(/[*`]/, "", s); gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); gsub(/[[:space:]]+/, " ", s); return s }
      /\*\*接口接缝\*\*/ { inblk = 1; next }
      inblk && /^\|/ {
        line = $0
        sub(/[[:space:]]*\|[[:space:]]*$/, "", line)
        n = split(line, a, "|")
        if (n < 3) next
        if (!hdr) { hdr = n; next }
        if (clean(a[2]) ~ /^[-:]+$/ || clean(a[3]) ~ /^[-:]+$/) next
        first = clean(a[3]); last = clean(a[n])
        if (first ~ /^无/) { decl++; next }
        rows++
        if (n != hdr) { print "行「" disp(a[3]) "」共 " n " 列、表头 " hdr " 列（末列可能整体缺失）"; bad++ }
        else if (last == "" || last ~ /^(—|－|-|–|无|N\/A|n\/a|不适用)$/) { print "行「" disp(a[3]) "」的验收项列为「" last "」"; bad++ }
      }
      END { print "ROWS=" rows+0; print "BAD=" bad+0; print "DECL=" decl+0 }
    ' || true)
    seam_rows=$(echo "$seam_rep" | sed -n 's/^ROWS=//p')
    seam_bad=$(echo  "$seam_rep" | sed -n 's/^BAD=//p')
    seam_decl=$(echo "$seam_rep" | sed -n 's/^DECL=//p')
    seam_detail=$(echo "$seam_rep" | grep -vE '^(ROWS|BAD|DECL)=' | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')
    seam_rows=${seam_rows:-0}; seam_bad=${seam_bad:-0}; seam_decl=${seam_decl:-0}
    if [ "$seam_bad" -gt 0 ]; then
      fail "接口接缝有 $seam_bad 行未钉住验收项（$seam_detail）——每条接缝必须对应一条验收项；纯内部重构整行写「无：纯内部重构」"
      gate_log "plan.seam-empty" FAIL "$seam_bad 行留空或缺列"
    elif [ "$seam_rows" -gt 0 ]; then
      pass "接口接缝 $seam_rows 行，每行都有对应验收项"
      seam_ok=1
    elif [ "$seam_decl" -gt 0 ]; then
      pass "接口接缝已声明「无」（纯内部重构）"
      seam_ok=1
    else
      strict_or_warn "$strict4" "「接口接缝」表为空——要么逐条填接缝行，要么写一行「无：纯内部重构」（表头加分隔线的空表不算声明）" "plan.seam-empty"
      [ "$strict4" -eq 0 ] && seam_ok=1
    fi
    [ "$strict4" -eq 1 ] && [ "$seam_ok" -eq 1 ] && gate_log "plan.seam" PASS "子块齐备"
  else
    strict_or_warn "$strict4" "「四、改动边界」无「接口接缝」子块（${fmt_desc}，$([ "$strict4" -eq 1 ] && echo "本任务必须填写" || echo "按旧格式仅提示")）" "plan.seam"
  fi
}

# ---------- impl ----------

# 派发凭证校验（v2.11.0，C3）。
#
# 强度来源：**账本由派发侧写，执行器只照抄**。校验两件事：
#   ① 执行器 header 里的 id 必须在派发账本里逐字存在
#      —— 挡自报（随手编一个）、挡编造（d-deadbeef-r2-impl）；
#   ② 返工轮（r2+）：本次 id 的**会话段**必须与上一轮不同
#      —— 挡「同一个执行器续写 r2」，也就是隔离失效。
#
# 为什么 ② 比的是「上一轮 accept 记录的会话段」而不是「本轮所有派发的会话段」：
# D14 定的是「主控会话不强制更换」。同一主控连派 r1→r2 是两条独立记录，
# 用「本轮互不相同」会把正常的同主控连派判红。要比的是**执行器**换了没有。
#
# 严格门槛 plan-format >= 7（与 C1 相反，这是有意的）：
# C3 新增的是**必填字段**，老任务（38 个 plan-format=2）没有它，
# 一律强制会误伤存量。C1 只是多允许一个判定值，属纯放宽，故不挂门槛。
check_dispatch_id() { # $1=02-impl.md 路径
  local f=$1 fmt
  fmt=$(plan_format_of "$f")

  # 门槛未开则跳过（旧任务豁免）。**WARN 而非静默**：静默跳过等于让人以为查过了。
  if [ -z "$fmt" ] || [ "$fmt" -lt 7 ] 2>/dev/null; then
    buf_say "  [WARN] plan-format=${fmt:-无} < 7，跳过 dispatch-id 校验（存量任务豁免；v7 起新建任务必填）"
    return 0
  fi

  local declared
  declared=$(grep -m1 -iE '^[[:space:]]*dispatch-id[[:space:]]*:' "$f" 2>/dev/null \
    | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d ' \r')
  if [ -z "$declared" ]; then
    fail "缺字段：dispatch-id（v7 起必填）——主控派发前须跑 des.sh dispatch，把它输出的 id 照抄到 02-impl.md 头部。**不要自造**"
    gate_log "impl.dispatch-id" FAIL "缺字段"
    return 0
  fi

  local ledger lib
  ledger="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/.dispatch-ledger.tsv"
  if [ ! -s "$ledger" ]; then
    fail "派发账本不存在或为空：$ledger——没有账本就无法证明这次派发真实发生过（先跑 des.sh dispatch）"
    gate_log "impl.dispatch-id" FAIL "账本缺失"
    return 0
  fi

  # ① 账本一致性。用 grep -m1 精确整列比对，与 plan-sha256 的锚点校验同一套写法
  # （守「规则一份实现」：不新造一套比对逻辑）。
  if ! awk -F'\t' -v id="$declared" '$3==id{found=1} END{exit(found?0:1)}' "$ledger"; then
    fail "dispatch-id 未在派发账本登记：「$declared」——要么是自造的，要么派发时没跑 des.sh dispatch"
    gate_log "impl.dispatch-id" FAIL "账本无此id"
    return 0
  fi

  # ② 返工会话段必须与上一轮不同。
  local dir base n prev_acc prev_sess cur_sess
  dir=$(cd "$(dirname "$f")" && pwd)
  base=$(basename "$dir")
  case "$base" in
    r[0-9]*) n=${base#r} ;;
    *) buf_say "  [OK]   dispatch-id 已在账本登记：$declared（非轮次目录，跳过返工比对）"
       gate_log "impl.dispatch-id" PASS "账本一致"
       return 0 ;;
  esac

  # 会话段 = id 的第 2 段（d-<sess>-rN-role）
  cur_sess=$(printf '%s' "$declared" | awk -F'-' '{print $2}')

  if [ "$n" -le 1 ]; then
    buf_say "  [OK]   dispatch-id 已在账本登记：$declared（首轮，无上一轮可比）"
    gate_log "impl.dispatch-id" PASS "首轮"
    return 0
  fi

  prev_acc="$dir/../r$((n - 1))/03-accept.md"
  if [ ! -s "$prev_acc" ]; then
    # 上一轮没有验收报告 → 无从比对。**不判红**：这种情况本身就说明流程没走完，
    # 「有没有验收报告」由 next/status 管，不该由本门禁替它判。
    buf_say "  [WARN] 上一轮无 03-accept.md（$prev_acc），跳过「返工须换会话」比对"
    gate_log "impl.dispatch-id" PASS "无prev可比"
    return 0
  fi
  prev_sess=$(grep -m1 -iE '^[[:space:]]*dispatch-id[[:space:]]*:' "$prev_acc" 2>/dev/null \
    | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d ' \r' | awk -F'-' '{print $2}')
  if [ -z "$prev_sess" ]; then
    buf_say "  [WARN] 上一轮 03-accept.md 未记 dispatch-id，跳过「返工须换会话」比对"
    gate_log "impl.dispatch-id" PASS "prev无id"
    return 0
  fi

  if [ "$cur_sess" = "$prev_sess" ]; then
    fail "强制重新派发：r$n 与本轮 r$((n - 1)) 的 dispatch-id 会话段相同（$cur_sess）——返工必须换一个执行器会话重派，不能沿用上一轮那个继续写"
    gate_log "impl.dispatch-id" FAIL "同会话返工"
    return 0
  fi

  buf_say "  [OK]   dispatch-id 已登记且返工换了会话：$declared（r$((n - 1)) 会话 $prev_sess → r$n 会话 $cur_sess）"
  gate_log "impl.dispatch-id" PASS "账本一致+已换会话"
  return 0
}

check_impl() {
  local f; f=$(resolve "02-impl.md")
  # 埋点锚点（2.2.0 修复）：gate_log 以 CONTRACT_FILE 非空为前提，此前只有
  # requirement/plan 两个函数赋了值，这四个环节的埋点自 v1.6.0 起一直空转——
  # 账本里永远只有 plan.* 两道门禁，「观测手段看起来在、其实没生效」。
  CONTRACT_FILE="$f"
  buf_say "== impl 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空"
    return
  fi
  check_markers "$f"

  # 「三、与需求的偏差」是标准道角色卡的写法（依据是需求不是 plan），
  # 与完整道「三、与方案的偏差」等效，兼容并存。
  check_sections "$f" "一、改动清单" "二、自测记录" "三、与方案的偏差|三、与需求的偏差" "四、已知问题"
  if [ "$(grep -cE '^## (一、改动清单|二、自测记录|三、与(方案|需求)的偏差|四、已知问题)' "$f")" -lt 4 ]; then
    section_hint impl "$f" "一、改动清单" "二、自测记录" "三、与方案的偏差|三、与需求的偏差" "四、已知问题"
  fi

  # 依据锚点校验：完整道钉 plan（plan-sha256，沿链回溯），标准道钉需求文档
  # （requirement-sha256，任务层 00-requirement.md）。
  # 锚点不可缺：没有它，「执行器读的是哪一版依据」无从校验——
  # 依据被改、实现照旧，验收时根本追不回来。标准道砍掉了 plan，
  # 但「钉住依据」这道门禁不能跟着砍，只是锚点换成需求文档。
  local lane; lane=$(lane_of "$f")
  local field="" basisf="" basis_lim=""
  local declared actual
  if [ "$lane" = "standard" ]; then
    field="requirement-sha256"
    basis_lim="$LIMIT_REQUIREMENT"
    local dir
    dir=$(cd "$(dirname "$f")" && pwd)
    case "$(basename "$dir")" in r[0-9]*) dir=$(dirname "$dir") ;; esac
    basisf="$dir/00-requirement.md"
  else
    field="plan-sha256"
    basis_lim="$LIMIT_PLAN"
    basisf=$(find_plan_of "$f")
  fi
  declared=$(grep -m1 -iE "^[[:space:]]*$field[[:space:]]*:" "$f" | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d ' \r')
  if [ -z "$declared" ]; then
    fail "缺字段：$field"
  elif [ -z "$basisf" ]; then
    if [ "$lane" = "standard" ]; then
      fail "找不到可对照的 00-requirement.md（任务层没有需求文档）"
    else
      fail "找不到可对照的 01-plan.md（本轮及 r(N-1)…r1 全链都没有）"
    fi
  elif [ ! -s "$basisf" ]; then
    fail "依据文件不存在或为空：$basisf"
  else
    # 上游产物复查（v2.1.0，问题清单 #3）：sha 匹配只证明「依据没被篡改」，
    # 不证明「依据本身合规」。实测 40KB 超限 plan（上限 6KB）凭自洽的 sha
    # 一路 PASS 到上线——门禁查了篡改，没查前提。
    local bsz
    bsz=$(wc -c < "$basisf" 2>/dev/null | tr -d ' ')
    if [ -n "$bsz" ] && [ "$bsz" -gt "$basis_lim" ]; then
      fail "上游依据超字数上限：$(basename "$basisf") ${bsz} 字节 > ${basis_lim} 字节——先回上游瘦身，再谈下游"
    fi
    actual=$(hash_of "$basisf")
    local hrc=$?
    if [ "$hrc" -eq 127 ]; then
      fail "无法校验 $field：无可用的哈希工具（既无 sha256sum 也无 certutil）"
    elif [ "$hrc" -ne 0 ] || [ -z "$actual" ]; then
      fail "无法校验 $field：哈希计算失败（$basisf），可能是文件不可读或哈希工具异常"
    elif [ "$declared" = "$actual" ]; then
      pass "$field 匹配（$(basename "$(dirname "$basisf")")/$(basename "$basisf") = ${actual:0:12}…）"
    else
      fail "$field 不符：声明 ${declared:0:12}… ≠ 实际 ${actual:0:12}…（依据文件被改动或有误）"
    fi
  fi

  check_size "$f" "$LIMIT_IMPL" "02-impl.md"

  # 派发凭证（v2.11.0，C3）。放在字数校验之后：缺字段、账本不符都要报，
  # 但若产物本身超限，先让它瘦身——这类报告作者回去改的第一件事就是重写，
  # 此时再报三个门禁会让他分不清哪个是主因。
  check_dispatch_id "$f"
}

# ---------- test ----------
check_test() {
  local f; f=$(resolve "03-test.md")
  # 埋点锚点（2.2.0 修复）：gate_log 以 CONTRACT_FILE 非空为前提，此前只有
  # requirement/plan 两个函数赋了值，这四个环节的埋点自 v1.6.0 起一直空转——
  # 账本里永远只有 plan.* 两道门禁，「观测手段看起来在、其实没生效」。
  CONTRACT_FILE="$f"
  buf_say "== test 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空（测试阶段不许跳过）"
    return
  fi
  check_markers "$f"

  # 缺节时补一段「照着改标题就行」的提示。不补的话，主控看到 FAIL 只会
  # 重派执行器重写整份报告，而问题其实四个标题就能解决——实测就是这么兜圈子的。
  local lane; lane=$(lane_of "$f")
  if [ "$lane" = "standard" ]; then
    # 标准道多一节「五、完成前验证」：标准道砍掉了独立验收器，
    # 执行器的全量自查记录就是防假绿的最后防线，从「建议做」升格为「契约必查」。
    if ! check_sections "$f" "一、功能测试" "二、回归测试" "三、性能测试" "四、测试结论" "五、完成前验证"; then
      section_hint test "$f" "一、功能测试" "二、回归测试" "三、性能测试" "四、测试结论" "五、完成前验证"
    fi
  else
    if ! check_sections "$f" "一、功能测试" "二、回归测试" "三、性能测试" "四、测试结论"; then
      section_hint test "$f" "一、功能测试" "二、回归测试" "三、性能测试" "四、测试结论"
    fi
  fi

  # 结论唯一 + 合法。结论 FAIL 本身就是合法的测试结果，此处不判失败；
  # 但主控据此禁止进入验收阶段（门禁在 SKILL.md 步骤 4 前）。
  local cnt verdict
  cnt=$(grep -cE '^## 四、测试结论' "$f")
  if [ "$cnt" -ne 1 ]; then
    fail "「## 四、测试结论」应恰好 1 处，实际 $cnt 处"
  else
    verdict=$(extract_verdict "$f" "四、测试结论")
    case "$verdict" in
      PASS|FAIL) pass "测试结论唯一且合法：$verdict" ;;
      *) fail "测试结论只允许 PASS 或 FAIL（可加粗/加括号），实际未能提取到任一" ;;
    esac
  fi

  # 性能测试：跑了要有数据，跳过要有理由。不许留空——留空无法区分「没跑」和「忘了写」
  local sec3
  sec3=$(awk '/^## 三、性能测试/{f=1;next} f&&/^## /{exit} f' "$f")
  if echo "$sec3" | grep -qE '跳过|不适用|未触发'; then
    pass "性能测试已声明跳过并给出原因"
  elif echo "$sec3" | grep -qE '\|[[:space:]]*[0-9]'; then
    pass "性能测试含数值结果"
  else
    fail "「三、性能测试」既无数据也未写「跳过：<原因>」——必须二选一，不许留空"
  fi

  # 标准道「五、完成前验证」的机器可查最小集：验证命令 / 退出码 / 结论三样在。
  # 机器只能证「留下了记录」，证不了记录的真假——但连记录都没有，就一定没跑。
  # 这三行是 Gate 五步（识别验证命令→全量实跑→读退出码→比对输出→才下结论）
  # 里能被机器钉住的部分；「比对输出」靠角色卡约束，不在此硬查（写法太多样，
  # 硬查只会逼出应付式填写）。
  if [ "$lane" = "standard" ]; then
    local sec5 fv_missing=""
    sec5=$(section_body "$f" "五、完成前验证")
    if [ -z "$sec5" ]; then
      fail "「五、完成前验证」为空——标准道无独立验收，这节是防假绿的最后防线"
      fv_missing="整节"
    else
      echo "$sec5" | grep -qE '验证命令' \
        || { fail "「五、完成前验证」缺「验证命令」——最终确认跑了什么，要写出来"; fv_missing="$fv_missing 验证命令"; }
      echo "$sec5" | grep -qE '退出码' \
        || { fail "「五、完成前验证」缺「退出码」——跑了什么不算数，读到退出码才算"; fv_missing="$fv_missing 退出码"; }
      echo "$sec5" | grep -qiE '\b(PASS|FAIL)\b' \
        || { fail "「五、完成前验证」缺结论（PASS/FAIL）——自查必须落到明确结论"; fv_missing="$fv_missing 结论"; }
    fi
    # 埋点：这是标准道唯一的防假绿门禁，曾拦率/遗留率必须可观测——PASS 与 FAIL 都记。
    if [ -n "$fv_missing" ]; then
      gate_log "test.final-verification" FAIL "缺:$fv_missing"
    else
      gate_log "test.final-verification" PASS "三样齐"
    fi
  fi

  # v5 判定（2.8.0）：「反证探针」——假绿的唯一机器可查证据。
  #
  # 来历：2026-12-03 wudao-three-lines 任务 r1 测试全绿、功能却没生效，
  # 四轮返工才收敛（车道账本原话「r1假绿/r2节流回归/r3 60秒未生效/r4 PASS」）。
  # 更早的 fix-booktabs 已经手工做过变异测试并写进备注（「变异 3/3」），
  # 说明这个动作有效，只是没被钉进契约——靠自觉的事，一半任务会漏。
  #
  # 判据只认三样：**改坏了哪一处 + 哪条测试变红 + 恢复后结果**。
  # 不检查「测试写得对不对」（机器判不了），只检查「有没有做过证伪动作」——
  # 连动作都没有，全绿就只能说明没测到。
  # 仅在结论 PASS 时硬查：FAIL 轮次本就禁止进验收，那时要求证伪是空转。
  local t_fmt t_strict5=0 probe_title="五、反证探针"
  t_fmt=$(plan_format_of "$f")
  if [ -n "$t_fmt" ] && [ "$t_fmt" -ge 5 ] 2>/dev/null; then
    t_strict5=1
  fi
  [ "$lane" = "standard" ] && probe_title="六、反证探针"
  if [ "${verdict:-}" = "PASS" ]; then
    local probe_sec probe_missing=""
    probe_sec=$(awk -v pat="^## (五|六)、反证探针" '$0 ~ pat {f=1;next} f&&/^## /{exit} f' "$f")
    if [ -z "$probe_sec" ]; then
      probe_missing="整节"
      strict_or_warn "$t_strict5" "缺「## $probe_title」整节——测试全绿不等于功能生效，必须留下一次证伪动作（改坏一处→看它变红→恢复）；格式 v5 起必填，v4 及更早仅提示"
    else
      local pk stem pval pline pseg
      for spec in '改坏点|改坏' '变红项|变红' '恢复|恢复'; do
        pk=${spec%%|*}; stem=${spec##*|}
        # 取冒号后的值。两处都不能用「含全角字符的取反括号」：
        # 括号在字节级匹配，全角「：」的某个字节会落进中文区间，
        # 「变红的用例：」这类正常写法会被判成空（实测踩到）。
        # 改成：按词干取行（容忍「改坏点后 / 变红的用例 / 恢复后」）
        # → 全角冒号归一 → 砍掉首个冒号之前的一切。
        pline=$(printf '%s\n' "$probe_sec" | grep -m1 -F "$stem")
        pval=$(printf '%s\n' "$pline" \
          | sed -E 's/^[[:space:]>|*-]+//' \
          | sed 's/：/:/g' \
          | sed -E 's/^[^:]*:[[:space:]]*//' \
          | sed -E 's/[*`_]//g' | sed -E 's/[[:space:]]+$//')
        case "$pval" in
          ''|无|略|同上|N/A|NA|n/a|-|--|待补|待定|TBD|暂无)
            probe_missing="$probe_missing $pk"
            strict_or_warn "$t_strict5" "「反证探针」的「$pk」为空或敷衍（实收「${pval:-空}」）——三样缺一就不算做过证伪" ;;
          *)
            # v6（2.10.0）：再挡「自认未变红」——做了证伪动作、但结论是假绿。
            #
            # 为什么必须在这里加：v5 只挡空值。「变红项：未变红（该变异不成立）」
            # 是非空、非敷衍的一段话，在 v5 下走下面那个 `*)` 分支被 pass 放行——
            # 于是一次「自己承认没证成」的报告被合法记成「已做证伪」。
            # 2026-12-14 实测复现：同一行 pval 同时命中「非空」与「非敷衍」两条分支，
            # v5 输出 [FAIL] 与 [PASS] 各一行，自相矛盾（详见 pitfalls.md）。
            #
            # 为什么判「末段」而不是全文：结论天然在末尾。全文匹配会把
            # 「首次未变红，改强断言后 3 条变红」这种如实记录改进过程的写法打红——
            # 那恰恰是最该鼓励的诚实记录。实测该写法全文匹配会误伤。
            #
            # 为什么先剥括号再按逗号切：括号里的逗号是补充说明，不是结论分句。
            # 「不适用（纯文档，无可证伪行为）」若按逗号切会切出「无可证伪行为）」，
            # 虽然碰巧仍判 PASS，但取值已经不对——留着就是下一个坑。
            pseg=$(printf '%s' "$pval" \
              | sed -E 's/（[^）]*）//g; s/\([^)]*\)//g' \
              | sed -E 's/[，。；,;]/\n/g' | tail -1 \
              | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
            case "$pseg" in
              *未变红*|*没变红*|*行为未变*|*行为不变*|*空变异*|*等价变异*|*不成立*)
                probe_missing="$probe_missing $pk"
                # continue 不可省：省了会继续落到下面那个 `*) pass`，
                # 于是一条判定同时打印 [FAIL] 与 [PASS]（实测算例见上）。
                strict_or_warn "$t_strict5" "「反证探针」的「$pk」结论段自认未变红（实收「$pseg」）——没变红就是假绿证据，先补测试再谈 PASS"
                continue ;;
            esac
            pass "反证探针含「$pk」：$pval" ;;
        esac
      done
    fi
    # 每道门禁只记一行：逐项记账会把同一轮的三处缺失算成三次拦截，稀释分母。
    if [ "$t_strict5" -eq 1 ]; then
      if [ -n "$probe_missing" ]; then
        gate_log "test.negative-probe" FAIL "缺:$probe_missing"
      else
        gate_log "test.negative-probe" PASS "三样齐"
      fi
    fi
  fi

  check_size "$f" "$LIMIT_TEST" "03-test.md"
  check_blacklist "$f"
}

# ---------- accept ----------

# 「一、验收项逐条判定」表格的数据行。输出：退出码<TAB>判定<TAB>整行
#
# 两个坑一起堵，缺任一个规则 (b) 都会拿错东西当退出码：
#   ① 命令列里真的会出现 `|`（`... | head`、`grep -n "A\|B"`），naive 按 |
#      切分会把列挤位，退出码取到命令残片。实测 add-grade6-pep-textbook 的
#      退出码列被切成 `wc -l`；`sha256sum \`——不是数字，也不是它的错。
#      解法：先把**反引号内**的 | 换成 /，保住列数（代码片段里的 | 本就不是列分隔符）。
#   ② 列序不写死「第 4 列」：以表头里「退出码」那一格为锚点，数据行取同下标。
#      早先三处判定各写一份列下标，其中一处把表头算进数据行，条数恒多 1。
accept_table_rows() { # $1=文件
  awk '
  function neutral(s,  out,i,ch,bt){
    out=""; bt=0
    for(i=1;i<=length(s);i++){
      ch=substr(s,i,1)
      if(ch=="`"){ bt=1-bt; out=out ch; continue }
      if(ch=="|" && bt==1){ out=out "/"; continue }
      out=out ch
    }
    return out
  }
  /^## 一、/ { insec=1; next }
  insec && /^## / { exit }
  !insec { next }
  {
    line=neutral($0)
    if(line !~ /^\|/) { if(hdr) exit; next }
    n=split(line, a, "|")
    if(!hdr){
      for(i=2;i<n;i++){ c=a[i]; if(c ~ /退出码/){ rc_i=i; hdr=1 } }
      next
    }
    allsep=1
    for(i=2;i<n;i++){ c=a[i]; gsub(/^[ \t]+|[ \t]+$/,"",c); if(c !~ /^:?-+:?$/) allsep=0 }
    if(allsep) next
    if(rc_i=="" || rc_i>=n) next
    rc=a[rc_i]; gsub(/^[ \t]+|[ \t]+$/,"",rc)
    v=a[n-1];   gsub(/^[ \t]+|[ \t]+$/,"",v)
    if(rc=="" && v=="") next
    print rc "\t" v "\t" line
  }' "$1"
}

# 退出码单元格是否为「非零」。
# 只认基本由数字与分隔符构成的取值——实测历史报告出现过 `0`、`1`、`0；0`
# （多条命令分号分隔）、`rc=0`、`EXIT=1`、`0 / 1`（两条命令）。任一段非零
# 即视为非零。命令行残片不算退出码：那是报告格式缺陷，该由既有门禁管，
# 不该让规则 (b) 拿它判红（判红的方向是误伤合法报告）。
rc_nonzero() { # $1=单元格
  local s
  s=$(printf '%s' "$1" | sed -E 's/^[[:space:]]*(rc|RC|exit|EXIT)[[:space:]]*=[[:space:]]*//')
  printf '%s' "$s" | grep -qE '^[0-9[:space:]/；;、,]*$' || return 1
  printf '%s' "$s" | grep -qE '[1-9]'
}

check_accept() {
  local f; f=$(resolve "03-accept.md")
  # 埋点锚点（2.2.0 修复）：gate_log 以 CONTRACT_FILE 非空为前提，此前只有
  # requirement/plan 两个函数赋了值，这四个环节的埋点自 v1.6.0 起一直空转——
  # 账本里永远只有 plan.* 两道门禁，「观测手段看起来在、其实没生效」。
  CONTRACT_FILE="$f"
  buf_say "== accept 契约：$f"
  if [ ! -s "$f" ]; then
    fail "文件不存在或为空"
    return
  fi
  check_markers "$f"

  # 上游产物复查（v2.1.0，问题清单 #3）：验收是交付前最后一关，
  # 必须确认证据链源头（plan）本身合规——实测超限 6.5 倍的 plan
  # 曾一路 PASS 到上线。找不到 plan 不判失败：「有没有 plan」由
  # 衔接判定（next）负责，这里只复查「在的那份合不合规」。
  # standard 道没有 accept 环节，防御性跳过（真被调用说明流程错了）。
  local ap_lane; ap_lane=$(lane_of "$f")
  if [ "$ap_lane" != "standard" ]; then
    local ap_plan ap_sz
    ap_plan=$(find_plan_of "$f")
    if [ -n "$ap_plan" ]; then
      ap_sz=$(wc -c < "$ap_plan" 2>/dev/null | tr -d ' ')
      if [ -n "$ap_sz" ] && [ "$ap_sz" -gt "$LIMIT_PLAN" ]; then
        fail "上游 plan 超字数上限：$ap_plan ${ap_sz} 字节 > $LIMIT_PLAN 字节——先回方案器瘦身，再谈交付"
      else
        pass "上游 plan 字数合规（${ap_sz}/${LIMIT_PLAN} 字节）"
      fi
    fi
  fi

  # v4 判定（2.2.0）：「一、验收项逐条判定」表格必须含「退出码」列——
  # Gate 五步第 3 步的机器载体，没这列就没地方证明验收器真的读了 $?；
  # 「二、」节必须是五轴结构（正确性/可读性/架构/安全/性能逐轴判定），
  # 把「额外抽查」从自由清单升格为覆盖面可检查的固定结构。
  local ac_fmt ac_strict4=0
  ac_fmt=$(plan_format_of "$f")
  if [ -n "$ac_fmt" ] && [ "$ac_fmt" -ge 4 ] 2>/dev/null; then
    ac_strict4=1
  fi
  local sec1 sec2
  sec1=$(awk '/^## 一、/{f=1;next} f&&/^## /{exit} f' "$f")
  if echo "$sec1" | grep -q '退出码'; then
    pass "验收项判定表含「退出码」列"
    [ "$ac_strict4" -eq 1 ] && gate_log "accept.exit-code" PASS "列在"
  else
    strict_or_warn "$ac_strict4" "「一、验收项逐条判定」表格缺「退出码」列——读到退出码才算跑过（v4 起必填）" "accept.exit-code"
  fi
  sec2=$(awk '/^## 二、/{f=1;next} f&&/^## /{exit} f' "$f")
  local ax miss_ax=""
  for ax in 正确性 可读性 架构 安全 性能; do
    echo "$sec2" | grep -q "$ax" || miss_ax="$miss_ax $ax"
  done
  if [ -z "$miss_ax" ]; then
    pass "五轴抽查齐备（正确性/可读性/架构/安全/性能）"
    [ "$ac_strict4" -eq 1 ] && gate_log "accept.five-axes" PASS "五轴齐"
  else
    strict_or_warn "$ac_strict4" "「二、」节缺五轴：$miss_ax——逐轴判定：正确性/可读性/架构/安全/性能（v4 起必填）" "accept.five-axes"
  fi

  local cnt ac_verdict=""
  cnt=$(grep -cE '^## 结论' "$f")
  if [ "$cnt" -ne 1 ]; then
    fail "「## 结论」应恰好 1 处，实际 $cnt 处"
  else
    # 结论行容错：允许 Markdown 加粗（**PASS**）、行内反引号、以及结论后跟括号说明
    # 例：「**FAIL**（有阻塞项）」「`PASS`」「PASS」都应被正确识别为 PASS / FAIL
    local verdict
    verdict=$(extract_verdict "$f" "结论")
    ac_verdict=$verdict
    case "$verdict" in
      PASS|FAIL) pass "结论唯一且合法：$verdict" ;;
      *) fail "结论只允许 PASS 或 FAIL（可加粗/加括号），实际未能提取到任一" ;;
    esac
  fi

  # ---------- C1 线上判定三态 + 双规则（v2.11.0）----------
  #
  # 治 E2/E3：同一 rc=1，一次判 FAIL（线上版本落后）、一次判 PASS（网络超时，
  # 写成「线上不计通过」）。根因不是验收器不老实，是**引擎的判定列没有
  # 「不可判定」这个合法状态**——它只能二选一，于是「没验成」被迫用 PASS 表达。
  #
  # 三态：PASS / FAIL / BLOCKED。BLOCKED 是「跑了但判不了」，不等于「差不多」。
  # 三条硬约束（缺一条三态就退化回二态）：
  #   ① 不许当 PASS ② 不许当 FAIL（避免网络抖动触发返工）③ 必须显式留痕
  #
  # **一律强制，不挂 plan-format 门槛**（与 C3 有意相反，不是笔误）：
  # C1 不要求任何新字段（只是允许判定列多一个合法值），对旧任务是纯放宽；
  # 若挂上门槛，存量任务遇网络故障时仍会退回「线上不计通过」判 PASS，
  # B 案那类问题在历史任务上照旧复发。且实测：历史 44 份 accept 无一份
  # 因本项新增判定翻红（翻红的都是双规则命中，见下）。
  local ac_rows ac_has_blk=0 ac_sec1 ac_line ac_rc ac_vd ac_typo=""
  ac_rows=$(accept_table_rows "$f")
  ac_sec1=$(section_body "$f" "一、")
  if [ -n "$ac_rows" ]; then
    while IFS=$'\t' read -r ac_rc ac_vd ac_line; do
      [ -n "${ac_vd:-}" ] || continue
      # BLOCKED 识别容错加粗/反引号；只认格子开头，避免句中出现 BLOCKED 被误计
      if printf '%s' "$ac_vd" | grep -qiE '^[*`[:space:]]*BLOCKED\b'; then
        ac_has_blk=1
      # 近似命中：以 BLOCK 开头但不是 BLOCKED（BLOCKEDX / BLOCKED? / BLOCK）
      # 必须报错。理由就是 C1 本身要治的病：拼错的标记会被当成「普通文字」，
      # 于是「不可判定」静默降级成绿——验收器以为写了 BLOCKED，引擎没认出来，
      # 谁都没错，绿的还是绿的。这一条把「拼错」从静默变成显式红。
      elif printf '%s' "$ac_vd" | grep -qiE '^[*`[:space:]]*BLOCK'; then
        ac_typo="$ac_vd"
      fi
    done <<EOF
$ac_rows
EOF
  fi

  if [ -n "$ac_typo" ]; then
    fail "判定列疑似把 BLOCKED 拼错：「$ac_typo」——三态只认 PASS / FAIL / BLOCKED，拼错会让不可判定静默降级为绿"
    gate_log "accept.live-blocked" FAIL "BLOCKED拼错"
  fi

  if [ "$ac_has_blk" -eq 1 ]; then
    # ③ 留痕：用了 BLOCKED 就必须在同一节写明「线上项未验证」。
    # 没有这句，BLOCKED 就成了新的「差不多」——读者无法区分
    # 「网络挂了没验成」和「验了但不看结果」。
    if printf '%s' "$ac_sec1" | grep -q '线上项未验证'; then
      pass "BLOCKED 已配套留痕「线上项未验证」"
      gate_log "accept.live-blocked" PASS "三态留痕齐"
    else
      fail "判定表用了 BLOCKED，但「一、」节没写「线上项未验证」——三态必须留痕，静默降级为绿等于本规则失效"
      gate_log "accept.live-blocked" FAIL "缺线上项未验证"
    fi
    # ②' BLOCKED 与结论 PASS 共存 = 自相矛盾：结论说能交付，表里有项没判。
    if [ "$ac_verdict" = "PASS" ]; then
      fail "判定表含 BLOCKED 但结论行判 PASS——有项不可判定就不能交付，结论须为 FAIL（或补齐验证后去掉 BLOCKED）"
      gate_log "accept.live-blocked" FAIL "BLOCKED与PASS共存"
    fi
  fi

  # (a) 词法：拦 B 案原话「线上不计通过」。
  # 形态经实测定形（44 份历史报告）：措辞 + 结论仍 PASS + 全文没有 BLOCKED 行。
  # 三个条件缺一不可——「线上未发布，本轮不计通过，发布后重跑」这类**诚实留痕**
  # 历史上有 10 份，若只按措辞裸拦会把它们全判红，而它们正是 C1 想要的行为。
  # 真正的病灶是「说了不计通过，结论却仍判 PASS」：等于用 PASS 表达「没验」。
  #
  # **必须扫全文**：实测 mijing-fullmap-1p8/r1 把这句写在「三、问题清单」里，
  # 只扫「一、」「四、」会漏掉它，而那正是要拦的形态（结论 PASS + 不计通过）。
  # 先剔反引号内的片段：`不计通过` 作为代码片段或引用出现时不算陈述。
  local ac_bad
  ac_bad=$(strip_code_spans "$f" \
    | grep -nE '线上不计通过|线上红不计|线上不参与判定|不计通过|不予计入|不作判定' || true)
  if [ -n "$ac_bad" ] && [ "$ac_verdict" = "PASS" ] && [ "$ac_has_blk" -eq 0 ]; then
    while IFS= read -r ac_line; do
      fail "线上项以「不计通过」等措辞带过，结论却仍判 PASS：$ac_line——线上没验成要写 BLOCKED 并在「一、」节写「线上项未验证」，不能判 PASS"
    done <<< "$ac_bad"
    gate_log "accept.live-phrase" FAIL "不计通过+结论PASS"
  else
    [ -n "$ac_bad" ] && pass "「不计通过」措辞与判定自洽（结论非 PASS 或已用 BLOCKED）"
    gate_log "accept.live-phrase" PASS "无静默降级"
  fi

  # (b) 结构：判定表任一行「涉线上 且 退出码非零 且 判 PASS」→ FAIL。
  # 这是治 E2 的主力：不管验收器用什么措辞，只要「数字与判定矛盾」且涉及线上
  # 就红。词法规则 (a) 只能拦原话，换个说法就漏；数字骗不了人。
  #
  # **只对「涉线上」的行生效**（本项落地前实测的收窄，方案原文是全表生效）：
  # 全表生效会翻红 17/40 份当前合格的历史报告，其中 15 行是「变异探针预期变红」
  # （注入 bug → 跑判据 → 判据红 → 证明判据有效 → 判 PASS）。那是正确做法，
  # 不是自报失真。若按原文全表拦，引擎会强迫验收器别再写反证探针——
  # 治好一个病，制造一个更坏的病。
  # 收窄后只翻红 5 份：3 份是 B 案真病，2 份线上+探针混合（人工可辨）。
  #
  # 豁免两条，缺任一条三态就自相矛盾：
  #   - 判 BLOCKED：它的定义就是「没跑成」，rc 非零是正常形态
  #   - 判 FAIL：红行本来就承认失败
  local ac_mismatch=0
  if [ -n "$ac_rows" ]; then
    while IFS=$'\t' read -r ac_rc ac_vd ac_line; do
      [ -n "${ac_rc:-}" ] || continue
      rc_nonzero "$ac_rc" || continue
      printf '%s' "$ac_vd" | grep -qiE '^[*`[:space:]]*BLOCKED\b' && continue
      printf '%s' "$ac_vd" | grep -qiE '^[*`[:space:]]*FAIL\b' && continue
      printf '%s' "$ac_vd" | grep -qiE '^[*`[:space:]]*(PASS|通过)' || continue
      printf '%s' "$ac_line" | grep -qiE '线上|live|发布后|真站' || continue
      fail "退出码非零（$ac_rc）却判 PASS，且该行涉及线上：判定] $ac_vd ｜ $ac_line——线上没验成写 BLOCKED，版本不符写 FAIL，不能判 PASS"
      ac_mismatch=1
    done <<EOF
$ac_rows
EOF
  fi
  if [ "$ac_mismatch" -eq 1 ]; then
    gate_log "accept.verdict-rc-mismatch" FAIL "rc非零判PASS(线上)"
  else
    gate_log "accept.verdict-rc-mismatch" PASS "rc与判定一致"
  fi

  # 按标题名匹配，不按节号——节号会随报告实际章节数变化（r10 的报告有 7 节，
  # 问题清单在第六节），写死「三、」会把合规报告误判成不合格。
  if grep -qE '^## .*问题清单' "$f"; then
    pass "有问题清单节"
    local sec
    sec=$(awk '/^## .*问题清单/{f=1;next} f&&/^## /{exit} f' "$f")
    if echo "$sec" | grep -q '严重度'; then
      pass "问题清单含「严重度」列"
    else
      fail "问题清单缺「严重度」列"
    fi
  else
    fail "缺节：问题清单（标题需含「问题清单」）"
  fi

  # 修法污染：必须扫**全文**，不能只扫问题清单节。
  # 早先只查 sec，于是把修法写进「风险与遗留」「额外抽查」任何别的节都照样
  # PASS——而主报告是唯一会流进返工信道的文件（被摘成 01-fixlist.md），
  # 修法放在哪一节都会污染执行器。
  #
  # 只认「处方形态」，不认「提及」——验收报告自查「本报告不含建议修法」是
  # 合规的自我说明，r11/r12 还有「含『建议修法』的报告能否拦住」这类元讨论，
  # 按关键词裸扫会把它们全判违规（实测 r11 命中 1 行、r12 命中 2 行全是误报）。
  # 处方形态有两种：
  #   a) 标签后紧跟冒号，即真在引出修法内容：`建议修法：把 X 改成 Y`
  #   b) 表格里把「建议修法/修法」当列名：`| # | 严重度 | 建议修法 |`
  #
  # 已知边界：不带任何标签、直接写「把 prune.sh:213 改成 …」的散文式修法，
  # grep 认不出来。这是标签启发式的固有上限，SKILL.md 里写明了这一条，
  # 不假装它能全查。
  local leak
  leak=$(strip_code_spans "$f" \
    | grep -nE '(建议修法|修法建议|修改建议|改法)[[:space:]]*[：:]|\|[[:space:]]*(建议修法|修法)[[:space:]]*\|' || true)
  if [ -n "$leak" ]; then
    while IFS= read -r line; do
      fail "主报告出现修法内容（应在 03-accept.fix.md）：$line"
    done <<< "$leak"
    FAILED=1
  else
    pass "主报告全文不含修法内容（已物理隔离）"
  fi

  check_size "$f" "$LIMIT_ACCEPT" "03-accept.md"
}

case "$MODE" in
  requirement) check_requirement ;;
  recon)       check_recon ;;
  plan)        check_plan ;;
  impl)        check_impl ;;
  test)        check_test ;;
  accept)      check_accept ;;
  *)           usage ;;
esac

if [ "$FAILED" -eq 0 ]; then
  # 通过：静默模式丢掉逐条明细，只留结论。明细只说明规则跑过了，不带结论。
  if [ "$QUIET" -eq 0 ]; then
    echo
    printf '%s\n' "$BUFFER"
  fi
  echo "RESULT: PASS ($MODE)"
  exit 0
else
  # 失败：无论是否静默都吐完整明细——报错只说「FAIL」等于让人猜哪儿错。
  echo
  printf '%s\n' "$BUFFER"
  echo "RESULT: FAIL ($MODE)"
  exit 1
fi
