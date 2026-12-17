#!/usr/bin/env bash
# 清理历史轮次产物。默认只列出、不删除，必须显式 --confirm 才动手。
#
# 用法：
#   prune.sh --list                     列出全部任务及占用（只读）
#   prune.sh --list --older-than 30     只列 30 天未改动的
#   prune.sh --stats                    只看总量
#   prune.sh --remove <项目>/<任务> --confirm
#                                       删除指定任务的全部轮次
#   prune.sh --remove-stale --older-than 30 --confirm
#                                       删除所有超过 30 天未改动的任务
#
# 安全约定（硬编码，不可关）：
#   - 不带 --confirm 一律只读，绝不删除
#   - 删除目标是整个 <任务slug> 目录，绝不删项目目录本身
#   - 路径必须落在 $RUNS_ROOT 之内（防 .. 与符号链接逃逸）
#   - 删前逐条打印绝对路径，删后核对确实消失
#   - 有任何一项校验不过 → 整体拒绝执行
set -uo pipefail

# 脚本自己所在的目录，用于定位同目录的 colwidth.awk
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

runs_root="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}"
confirm=0
mode=""
target=""
older=""

while [ $# -gt 0 ]; do
  case "$1" in
    --list)    mode="list" ;;
    --stats)   mode="stats" ;;
    --remove)  mode="remove"; shift; [ $# -gt 0 ] || { echo "ERROR: --remove 需要 <项目>/<任务>" >&2; exit 64; }; target=$1 ;;
    --remove-stale) mode="remove-stale" ;;
    --older-than) shift; [ $# -gt 0 ] || { echo "ERROR: --older-than 需要天数" >&2; exit 64; }; older=$1 ;;
    --confirm) confirm=1 ;;
    # 帮助取「第 2 行到 set 行之前」——不写死行号：原 '2,25p' 已越界，
    # 把 SCRIPT_DIR / runs_root / confirm 当帮助打印了出来。
    -h|--help) sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "ERROR: 未知参数 $1" >&2; exit 64 ;;
  esac
  shift
done

[ -n "$mode" ] || { echo "ERROR: 需要 --list / --stats / --remove / --remove-stale 之一" >&2; exit 64; }
[ -d "$runs_root" ] || { echo "runs 目录不存在：$runs_root" >&2; exit 1; }
runs_root=$(cd "$runs_root" && pwd -P)

case "$older" in
  "") ;;
  *[!0-9]*) echo "ERROR: --older-than 必须是纯数字天数" >&2; exit 64 ;;
esac

# 字面规范化路径（不依赖文件系统，. 和 .. 都按字面折叠）
# 必须不依赖存在性，否则「不存在的逃逸路径」会先撞上「不存在」分支，
# 把真正的越界意图掩盖成一句无害的「不存在」。
normpath() {
  local p=$1 out=() seg
  local IFS=/
  # 必须 set -f 关掉路径名展开。`for seg in $p` 里未加引号的 $p 除了按 IFS
  # 分词，**还会做 glob 展开**：runs_root 含 `[1]` 时，`runs[1]` 是字符类
  # 通配符，会匹配到兄弟目录 runs1 —— 于是 `--remove P/t1` 把 runs1 里的
  # 同名任务删了，而 runs[1] 里那个安然无恙。删错了还不报警。
  # 关掉后恢复原状（set +f），避免影响调用方。
  local _glob_was_off=0
  case "$-" in *f*) _glob_was_off=1 ;; esac
  set -f
  for seg in $p; do
    case "$seg" in
      ''|.) continue ;;
      '..')
        if [ ${#out[@]} -gt 0 ]; then
          unset 'out[${#out[@]}-1]'
        fi
        ;;
      *) out+=("$seg") ;;
    esac
  done
  [ "$_glob_was_off" -eq 1 ] || set +f
  local r=""
  for seg in "${out[@]}"; do r="$r/$seg"; done
  printf '%s\n' "${r:-/}"
}

# 判定一个目录的类型。
#
# **设计原则：显式元数据优先，禁止靠启发式猜。**
# 早先版本按「文件数 ≤ 1」「有没有 rN 孙目录」去猜，结果把「项目下挂着 3 个
# 还没落 plan 的空任务」这种正常中间态判成空壳，`--remove <项目名>` 就能把
# 整个项目 rm -rf 掉。删除场景下猜类型不可接受——猜错的代价是数据丢失。
#
# 类型集合（只有这五个）：
#   runs/<X>/        project         .meta 记 kind=project，永不整体删
#                    legacy-project  无 .meta 但 <任务>/rN 三层齐全，同样不整体删
#                    unknown-project 无 .meta 且结构不像项目，拒绝删
#   runs/<X>/<Y>/    task            父目录是 project/legacy-project，可删
#                    unknown         父目录类型不明，拒绝删
#   runs 根本身 / 其它  other          拒绝删
classify() {
  local d=$1
  [ -d "$d" ] || { echo "other"; return; }

  # 用参数展开取 dirname/basename，不要调外部命令。
  # 实测（Git Bash on Windows）：basename × 100 = 2688ms，
  # 而 ${d##*/} × 100 = 49ms —— 55 倍差距。classify 在 --list / --stats 里
  # 每个候选都要跑一次，全用外部命令时 10 个任务就要 6 秒。
  local parent norm_parent norm_root
  case "$d" in
    */*) parent=${d%/*}; [ -n "$parent" ] || parent="/" ;;
    *)   parent="." ;;
  esac
  norm_parent=$(normpath "$parent")
  norm_root=$(normpath "$runs_root")

  # ---- 任务层：runs/<项目>/<任务> ----
  # 再往上一级 = parent 的 dirname
  local gp
  case "$norm_parent" in
    */*) gp=${norm_parent%/*}; [ -n "$gp" ] || gp="/" ;;
    *)   gp="." ;;
  esac
  if [ "$(normpath "$gp")" = "$norm_root" ]; then
    local pkind
    pkind=$(project_kind "$parent")
    case "$pkind" in
      project|legacy-project) echo "task"; return ;;
      *) echo "unknown"; return ;;
    esac
  fi

  # ---- 项目层：runs/<X> ----
  if [ "$norm_parent" = "$norm_root" ]; then
    project_kind "$d"
    return
  fi

  echo "other"
}

# 判别项目目录。只认 .meta，绝不猜。
project_kind() {
  local d=$1 meta="$1/.meta" k
  if [ -f "$meta" ]; then
    # 取第一行 kind；多行或脏值都归到 unknown-project
    k=$(sed -n 's/^kind[[:space:]]*=[[:space:]]*//p' "$meta" 2>/dev/null | head -1 | tr -d ' \r')
    case "$k" in
      project) echo "project"; return ;;
      *) echo "unknown-project"; return ;;
    esac
  fi
  # 无 .meta（升级前建的历史目录）：只有「<任务>/rN」三层结构齐全才认作历史项目，
  # 其余一律保守拒绝——宁可不删，不可错删。
  #
  # 必须用 find 而不是 `for t in "$d"/*/`：normpath 会**忠实保留**调用方的
  # set -f 状态（见 normpath 里的 _glob_was_off）。若调用方本来就关了 glob
  # （比如在 `bash -f` 下跑），`"$d"/*/` 不展开，`[ -d "$t" ]` 拿到字面量
  # `.../t1/*/` 恒假 → 三层结构检测全部失效 → 正常的 legacy 项目被误判成
  # unknown-project，在列表里标成「需手工 rm -rf」。实测过这个回归。
  # find 不依赖 glob 状态，与 list_tasks 的写法也保持一致。
  local t g base tdirs
  tdirs=$(find "$d" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    [ -d "$t" ] || continue
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      [ -d "$g" ] || continue
      base=$(basename "$g")
      if printf '%s' "$base" | grep -qE '^r[0-9]+$'; then
        echo "legacy-project"
        return
      fi
    done <<< "$(find "$t" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)"
  done <<< "$tdirs"
  echo "unknown-project"
}

# 给历史项目补写 .meta，把「靠结构推断」变成「靠元数据确认」。
#
# 为什么必须补：legacy-project 的类型是靠「当前还有没有 <任务>/rN」推出来的，
# 一旦删光任务，同一个目录会从 legacy-project 漂移成 unknown-project ——
# 用户看到它突然变成「类型无法确认、需手工 rm -rf」，而它本来是个正常项目。
# 补上 .meta 后类型永久稳定。
#
# **只在真正要删的时候补**（confirm=1）。--list / --stats 是只读模式，
# 查看动作不应产生任何写操作，否则「只读」这两个字就是假的。
backfill_meta() {
  local d=$1 meta="$1/.meta"
  [ -d "$d" ] || return 0
  [ -f "$meta" ] && return 0
  [ "${BACKFILL_ALLOWED:-0}" -eq 1 ] || return 0
  # origin 写 unknown 而不是 $d：历史项目没留下原始路径，写 runs 下的路径
  # 会让人误以为那就是项目源码位置，进而去那里找代码。
  #
  # 写失败必须**返回非 0**，由调用方中止删除。早先这里 `|| return 0` 吞掉了
  # 错误：`.meta` 位置被同名目录占住时，脚本照样删了任务、rc=0，然后
  # classify 判成 unknown-project —— 正是这次要消灭的漂移，白改一场。
  printf 'kind = project\norigin = unknown (legacy, backfilled %s)\ncreated = %s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$meta" 2>/dev/null || {
    echo "ERROR: 无法为历史项目补写元数据：$meta" >&2
    echo "       若继续删除，该项目会漂移成「类型无法确认」，故中止。" >&2
    return 1
  }
  echo "  补写元数据：$meta（历史项目，类型从此固定为 project；原来源路径未知）"
  return 0
}

# 列出所有可操作项。**类型判定统一走 classify()**，避免列表与删除两套逻辑漂移。
#
# 标签前缀：
#   =unknown-proj:<名> 无 .meta 且不构成三层结构，类型未知（只展示，不可删）
#   标签 =unknown-proj:<名>  无 .meta 且结构不像项目，类型不明（只展示，不可删）
#   无前缀                 正常的 <项目>/<任务>
list_tasks() {
  local cand name files size newest days kind

  emit() { # $1=显示名 $2=目录
    local d=$2 label=$1
    # 一次 find 同时拿到「文件数」和「最新 mtime」。
    # 早先拆成两次 find + sort + tail + du + stat，每个任务要起 8 个进程。
    # Windows 上单次进程创建约 50-85ms，200 个任务就变成 127 秒——
    # 慢到没法用（这跟列宽无关，列宽只占其中一小部分）。
    # 现在只起 1 次 find，输出 "mtime\tpath"，用 awk 一次算出条数与最大 mtime。
    # .meta / .origin 是项目层元数据，.format 是任务层格式标记，都不算任务产物。
    # .format 必须排在这里：它是 new_run.sh 建的，每个新任务都有一个，
    # 算进产物数会让所有新建任务凭空多 1 个文件、mtime 永远是最新。
    # .attempts 同理由排除：它是 des.sh 写的执行器失败计数，不是交接产物，
    # 且每次校验失败都会被重写，mtime 会一直是最新——不排除的话所有失败过的
    # 任务在 prune 眼里都是「刚动过」，永远不会被判定为可清理。
    local stats
    # mtime 必须用 %.0f 输出整数：awk 的 %s 会把 1792330107.69 转成
    # 科学计数法 "1.79233e+09"，shell 拿这个做算术就得到垃圾天数
    # （实测显示成「20784天前」）。find 的 %T@ 带小数，这里截成整秒。
    # .lane 同 .format：任务层车道标记（v2.0.0 起 new_run.sh 建），不算产物。
    # .verified 是校验结果缓存（v2.3.0），跑一次 verify 就生成，同样不算产物。
    # .hygiene 是会话卫生判定落盘（v2.4.0），三行文本，不是交接产物。
    stats=$(find "$d" -type f ! -name '.origin' ! -name '.meta' ! -name '.format' ! -name '.lane' ! -name '.attempts' ! -name '.verified' ! -name '.hygiene' -printf '%T@\n' 2>/dev/null \
      | LC_ALL=C awk 'BEGIN{m="";n=0} {n++; v=$1+0; if (m=="" || v>m) m=v} END{if(n>0) printf "%d %.0f", n, m; else print "0"}')
    # stats 有两种形态："<n> <mtime>" 或 "0"
    if [ "$stats" = "0" ]; then
      files=0; newest=""
    else
      files=${stats%% *}
      newest=${stats#* }
    fi
    # 年龄取「最新产物的 mtime」；没有任何产物就退回目录自身的 mtime
    # （`r1/` 这种空轮次目录同样算改动过）。
    # 早先这里在 files=0 时直接 `return 0`，于是 --older-than 把空壳任务
    # 整条吃掉，而空壳任务恰恰是最该被清理的一类 —— 筛选器把目标筛没了。
    if [ -z "$newest" ]; then
      newest=$(stat -c '%Y' "$d" 2>/dev/null || echo "")
    fi
    local agestr="-"
    if [ -n "$newest" ]; then
      days=$(( ($(date +%s) - ${newest%.*}) / 86400 ))
      [ "$days" -lt 0 ] && days=0
      [ -n "$older" ] && [ "$days" -lt "$older" ] && return 0
      agestr="${days}天前"
    else
      # 连 mtime 都取不到，无法判断年龄，保守起见只在不过滤时展示
      [ -n "$older" ] && return 0
    fi
    if [ "${files:-0}" -eq 0 ]; then
      printf '%s\t%s\t%s\t%s\n' "$label" "0个文件" "0KB" "$agestr"
      return 0
    fi
    # 占用：0 个文件时上面已返回，这里必有内容才 du
    size=$(du -sk "$d" 2>/dev/null | cut -f1)
    printf '%s\t%s\t%s\t%s\n' "$label" "${files}个文件" "${size:-0}KB" "$agestr"
  }

  # 用 find 而非 glob：`"$runs_root"/*/` 不匹配点开头目录，会让
  # runs/.hidden/ 这类目录在列表和统计里凭空消失（用户看不到≠不存在）。
  local cands
  cands=$(find "$runs_root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)

  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    [ -d "$cand" ] || continue
    name=$(basename "$cand")
    [ "$name" = "_archive" ] && continue
    kind=$(classify "$cand")
    case "$kind" in
      unknown-project) emit "=unknown-proj:$name" "$cand" ;;
      project|legacy-project)
        # 项目层本身不列，列它的任务
        local tdir tcands
        tcands=$(find "$cand" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
        while IFS= read -r tdir; do
          [ -n "$tdir" ] || continue
          [ -d "$tdir" ] || continue
          [ "$(classify "$tdir")" = "task" ] || continue
          emit "$name/$(basename "$tdir")" "$tdir"
        done <<< "$tcands"
        ;;
      *) ;;
    esac
  done <<< "$cands"
}



do_remove() {
  local rel=$1 abs name=""
  case "$rel" in
    "=unknown-proj:"*)
      name=${rel#=unknown-proj:}
      # 名字为空 / 是 . 或 .. / 含路径成分 → 全拒
      # `=unknown-proj:.` 规范化后等于 runs 根，直接把 `rm -rf <runs根>` 递给用户
      # 复制，这比不删更危险。
      case "$name" in
        ""|"."|"..")
          echo "ERROR: 标签后面必须是具体项目名，不能为空或 . / ..（收到：'$name'）" >&2
          return 1
          ;;
        */*|*\\*)
          echo "ERROR: 该标签只接受项目名，不接受路径：$name" >&2
          return 1
          ;;
        *[[:space:]]*)
          # 空格/制表符/换行开头或结尾的名字不是合法目录名，规范化后既不是
          # runs 根也不对应任何真目录，只会产出一条无意义且危险的 rm 命令。
          echo "ERROR: 项目名不能含空白字符（收到：'$name'）" >&2
          return 1
          ;;
        _archive)
          echo "ERROR: 「_archive」是保留名，prune 不碰它（归档请自行管理）" >&2
          return 1
          ;;
      esac
      local safe srnorm
      safe=$(normpath "$runs_root/$name")
      srnorm=$(normpath "$runs_root")
      # **必须先验真身再给建议**。这个标签由 --list 产出，前提是 classify 判
      # unknown-project；但用户完全可以手输 `=unknown-proj:proj1` 指向一个健康
      # 项目——早先这里只信前缀不验对象，于是对一个 .meta 合法、kind=project 的
      # 正常项目也打印「类型无法确认」并附上 `rm -rf <该项目>`，用户照抄就删掉
      # 一个完好的项目目录。现在类型不对就只说类型不对，一个字都不提怎么删。
      case "$safe" in
        "$srnorm"/?*) ;;
        *)
          echo "ERROR: 该标签指向的路径不在 runs 目录下，拒绝：$safe" >&2
          return 1
          ;;
      esac
      local skind
      skind=$(classify "$safe")
      if [ "$skind" != "unknown-project" ]; then
        printf 'ERROR: 「%s」的类型不是「无法确认」，而是 %s，该标签不适用。\n' "$name" "$skind" >&2
        printf '       用 --list 看它的真实标签，别套 =unknown-proj: 前缀。\n' >&2
        return 1
      fi
      # 文案要准确：走到这里 classify 确实返回 unknown-project，
      # 原因可能是「没有 .meta」也可能是「.meta 内容非法」或「结构不像项目」
      printf 'ERROR: 「%s」的类型无法确认（无 .meta / .meta 内容非法 / 结构不像项目）。\n' "$name" >&2
      printf '       安全优先，脚本不删。若确认该删，请手工执行：rm -rf %q\n' "$safe" >&2
      return 1
      ;;
    "="*)
      # 其它 = 开头的标签一律不认（历史上的 =orphan-task / =dirty-proj 已废弃）
      echo "ERROR: 不认识的标签：$rel （只支持 <项目>/<任务> 或 =unknown-proj:<名>）" >&2
      return 1
      ;;
    *) abs="$runs_root/$rel" ;;
  esac

  # 1. 字面规范化，之后**一切判定与删除都用规范化后的路径**
  # 早先用未规范化的 "$abs" 做 basename/rm，导致 `--remove 'proj/.'` 里
  # basename 得到 "."、dirname 得到 proj，classify 把 proj 判成 task 层的
  # 父目录、depth 又按字面斜杠数通过校验 —— 项目整根被交给 rm -rf。
  # 这次只是恰好 `rm` 自己拒绝删 "." 才没出事，靠运气不算修好。
  local norm rnorm
  norm=$(normpath "$abs")
  rnorm=$(normpath "$runs_root")
  # 必须是 runs 的**真子路径**，且不等于 runs 本身
  # 注意：不能写成两个独立判断——`case "$norm" in "$rnorm"/*)` 只排除了
  # 「完全相等」以外的情况，而后面再判 `[ "$norm" = "$rnorm" ]` 恒假（相等时
  # 早被 case 的 `*` 分支拦掉了），是死代码。这里一次说清。
  if [ "$norm" = "$rnorm" ]; then
    echo "ERROR: 拒绝删除 runs 根目录：$abs" >&2
    return 1
  fi
  case "$norm" in
    "$rnorm"/*) ;;
    *)
      echo "ERROR: 路径逃逸，拒绝删除：$abs" >&2
      return 1
      ;;
  esac

  # 1.5 `_archive` 是保留名，**不许删它的任务**。
  # 早先 --list 跳过它、--stats 计入它、--remove 却能删它，三处口径互相矛盾：
  # 用户按 --stats 数出 3 个任务，--list 只看到 2 个，剩下那个既看不见也删不掉
  # （如果真禁了）或者能删（如果没禁）—— 现在统一为「三处都当它不存在」。
  case "${norm#"$rnorm"/}" in
    _archive|_archive/*)
      echo "ERROR: 「_archive」是保留名，prune 不碰它（归档请自行管理）：$norm" >&2
      return 1
      ;;
  esac

  # 2. 拒绝含冗余成分的输入（. / .. / 重复斜杠 / 尾随斜杠）
  # **必须检查原始字符串**，不能拿 normpath 的输出跟自己比——那恒等，是死代码。
  # 早先写成 `normpath "${abs%/}" != normpath "$abs"` 恒为假，于是
  # `--remove 'proj1/t1/../../proj2/t2'` 会被规范化成 proj2/t2 并真的删掉，
  # 与文档「含 . 或 .. 的输入在校验阶段就被拒」的承诺相反。
  case "$abs" in
    *//*)
      echo "ERROR: 路径含重复斜杠，拒绝删除：$abs" >&2; return 1 ;;
  esac
  case "/$abs/" in
    */./*|*/../*)
      echo "ERROR: 路径含 . 或 .. 成分，拒绝删除：$abs" >&2; return 1 ;;
  esac
  case "$abs" in
    */)
      echo "ERROR: 路径含尾随斜杠，拒绝删除：$abs" >&2; return 1 ;;
  esac

  # 3. 存在性（用规范化路径）
  [ -e "$norm" ] || { echo "ERROR: 不存在：$abs" >&2; return 1; }

  # 3. 物理路径二次校验（防符号链接逃逸）
  local parent_real real
  parent_real=$(cd "$(dirname "$norm")" 2>/dev/null && pwd -P) || {
    echo "ERROR: 无法解析父目录：$(dirname "$norm")" >&2
    return 1
  }
  real="$parent_real/$(basename "$norm")"

  # runs 根的**物理**路径。real 是 pwd -P 出来的物理路径，而 rnorm 只是字面
  # 折叠（normpath 不看文件系统）。若 $HOME 或 runs 路径上有一级符号链接，
  # real 与 rnorm 永远不相等，后面所有 "$rnorm"/* 判断都会误判成「逃逸」，
  # 而「拒绝删除 runs 根」那条比较则恒假 —— 又是一条永不命中的死代码。
  # 现状：runs_root 在脚本开头已 pwd -P 过，故 rreal 通常等于 rnorm，
  # 这层是防御性冗余（若将来去掉开头那次 pwd -P，或在 /tmp -> /private/tmp
  # 这类系统级链接下运行，它就变成真正生效的那一道）。
  local rreal
  rreal=$(cd "$rnorm" 2>/dev/null && pwd -P) || rreal="$rnorm"

  # 先判相等再判前缀：顺序反了（先 case "$real" in "$rreal"/*) 再判相等），
  # 相等的情况早被 case 的 * 分支拦掉，后面的相等判断就永远进不去。
  if [ "$real" = "$rreal" ]; then
    echo "ERROR: 拒绝删除 runs 根目录：$real" >&2
    return 1
  fi
  case "$real" in
    "$rreal"/*) ;;
    *) echo "ERROR: 路径逃逸（物理路径），拒绝删除：$real" >&2; return 1 ;;
  esac

  # 4. 类型以 .meta 为准，不信任何外部标注
  local actual
  actual=$(classify "$real")
  local rel2=${real#"$rreal"/}
  local depth
  depth=$(printf '%s' "$rel2" | tr -cd '/' | wc -c | tr -d ' ')
  depth=$((depth + 1))

  case "$actual" in
    task)
      # 任务必须恰好两层，且父目录是已确认的项目
      [ "$depth" -eq 2 ] || { echo "ERROR: 任务目录层级异常（深度 $depth），拒绝删除：$real" >&2; return 1; }
      ;;
    project|legacy-project)
      echo "ERROR: 目标是项目目录而非任务目录，拒绝删除：$real" >&2
      echo "       请删它下面的具体任务。项目目录本身只能手工 rm -rf。" >&2
      return 1
      ;;
    unknown-project)
      echo "ERROR: 该目录没有项目元数据（.meta），无法确认类型：$real" >&2
      echo "       安全优先，拒绝删除。确认它确实该删后请手工 rm -rf。" >&2
      return 1
      ;;
    *)
      echo "ERROR: 不是可删除的目标（既非任务目录也非异常项）：$real" >&2
      return 1
      ;;
  esac

  if [ "$confirm" -ne 1 ]; then
    echo "  [只读] 将要删除：$real（$actual）"
    return 0
  fi
  # 真删之前，给这个任务所属的历史项目补写 .meta。
  # 顺序很重要：先补再删。若删完再补，中途失败就会留下一个「任务没了、
  # 类型也漂移成 unknown-project」的目录，比不做更糟。
  # BACKFILL_ALLOWED 只在 confirm=1 时置 1，保证 --list 仍然是纯只读。
  # 这一步放在「删除：」打印之前——否则补写失败时已经喊了「删除」，
  # 用户会以为删了，实际没删。
  local owner; owner=$(dirname "$real")
  if [ "$(project_kind "$owner")" = "legacy-project" ]; then
    if ! BACKFILL_ALLOWED=1 backfill_meta "$owner"; then
      echo "ERROR: 元数据补写失败，拒绝删除：$real" >&2
      return 1
    fi
  fi
  # 所有校验都过了，这时才敢说「删除」
  echo "  删除：$real（$actual）"
  # 删除用规范化后的 real，不用原始输入
  rm -rf -- "$real" || { echo "ERROR: 删除失败：$real" >&2; return 1; }
  if [ -e "$real" ]; then
    echo "ERROR: 删除后仍存在：$abs" >&2
    return 1
  fi
  return 0
}

case "$mode" in
  stats)
    # 用 classify 统计，保证与 --list / --remove 口径一致
    # 用 find 而非 glob，否则点开头的隐藏项目目录不计入（列表看得见、统计看不见）
    pcount=0; tcount=0; ucor=0
    scands=$(find "$runs_root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
    while IFS= read -r cand; do
      [ -n "$cand" ] || continue
      [ -d "$cand" ] || continue
      # `_archive` 是保留名：--list 跳过、--remove 拒绝，这里也必须跳过。
      # 早先只在 --list 跳过，于是 --stats 报「项目数 2 / 任务数 3」而 --list
      # 只显示 1 个项目 2 个任务 —— 差的那个既不在列表里也没法解释，用户
      # 对不上账。
      case "${cand##*/}" in
        _archive) continue ;;
      esac
      kind=$(classify "$cand")
      case "$kind" in
        project|legacy-project)
          pcount=$((pcount + 1))
          scands2=$(find "$cand" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
          while IFS= read -r tdir; do
            [ -n "$tdir" ] || continue
            [ -d "$tdir" ] || continue
            [ "$(classify "$tdir")" = "task" ] && tcount=$((tcount + 1))
          done <<< "$scands2"
          ;;
        unknown-project) ucor=$((ucor + 1)) ;;
      esac
    done <<< "$scands"
    # 排除元数据，与 emit() 口径一致：.meta/.origin 是脚本自己写的项目标记，
    # .format 是任务层格式标记，.gate-ledger.tsv 是门禁埋点账本，
    # .attempts 是执行器失败计数，.hygiene* 是会话卫生判定与账本（v2.4.0），都不算产物。
    # 含它们会让「文件数」凭空多出项目数那么多条。
    fcount=$(find "$runs_root" -type f ! -name '.origin' ! -name '.meta' ! -name '.format' ! -name '.lane' ! -name '.gate-ledger.tsv' ! -name '.lane-ledger.tsv' ! -name '.attempts' ! -name '.usage-ledger.tsv' ! -name '.verified' ! -name '.hygiene' ! -name '.hygiene-ledger.tsv' 2>/dev/null | wc -l | tr -d ' ')
    total=$(du -sh "$runs_root" 2>/dev/null | cut -f1)
    echo "根目录：$runs_root"
    echo "项目数：$pcount"
    echo "任务数：$tcount"
    [ "$ucor" -gt 0 ] && echo "未知项：$ucor（无 .meta，无法判断类型，需手工处理）"
    # 口径说明：项目数/任务数不含 _archive；文件数与占用是**物理实测**，
    # 含 _archive 与未知项 —— 前两项是「prune 能管到的」，后两项是「磁盘上真有
    # 多少」。混着看会以为对不上账，这里说清。
    if [ -d "$runs_root/_archive" ]; then
      echo "（_archive 为保留名，不计入项目数/任务数，也不可删；但仍计入文件数与占用）"
    fi
    echo "文件数：$fcount"
    echo "总占用：$total"
    ;;

  list)
    echo "根目录：$runs_root"
    [ -n "$older" ] && echo "筛选：超过 $older 天未改动"
    echo ""
    out=$(list_tasks)
    if [ -z "$out" ]; then
      echo "  （无匹配任务）"
    else
      # 对齐按**显示宽度**算，不能直接 printf %-42s。
      # printf 按字节补空格：一个汉字 3 字节但只占 2 列，中文任务名那列会短
      # 一截、整张表跟着右移错位。
      # 宽度计算交给 scripts/colwidth.awk（Unicode East Asian Width 语义，
      # 5.5 万码点与官方数据零差异）。
      # 为什么不用「字符数 + 非ASCII数」：
      #   ① 组合序列（家庭 emoji 由 ZWJ 连 5 个码点、国旗由 2 个区域指示符合成）会多算
      #   ② BMP 宽 emoji（对勾/叉/星/表）在 U+231A-U+2B55，会被当 1 列而少算
      #   ③ 带重音的拉丁字母（e-acute 等）是非 ASCII 但只占 1 列，会多算
      #
      # **整张表一次 awk 处理完，不要每格 fork 一次**。
      # 早先写成 `cwpad 42 "$a"`，每格两次 awk 调用，200 个任务 × 4 列 = 800 次
      # fork，Windows 上实测 151 秒（100 任务 77 秒）—— 慢到没法用。
      # 现在表头两行 + 数据行一起喂给 awk，只 fork 一次。
      if [ -f "$SCRIPT_DIR/colwidth.awk" ]; then
        {
          printf '%s\t%s\t%s\t%s\n' "任务" "文件" "占用" "最近改动"
          printf '%s\t%s\t%s\t%s\n' "----" "----" "----" "--------"
          printf '%s\n' "$out"
        } | LC_ALL=C awk -F'\t' -v PADW="42,10,8" -v TSV=1 -f "$SCRIPT_DIR/colwidth.awk" \
          | while IFS= read -r line; do printf '  %s\n' "$line"; done
      else
        # 找不到 colwidth.awk（技能被拷贝时漏了脚本）→ 退回按字节对齐，
        # 中文会错位但不会崩，也不影响删哪个。
        printf '  %-42s %-10s %-8s %s\n' "任务" "文件" "占用" "最近改动"
        printf '  %-42s %-10s %-8s %s\n' "----" "----" "----" "--------"
        echo "$out" | while IFS=$'\t' read -r a b c d; do
          printf '  %-42s %-10s %-8s %s\n' "$a" "$b" "$c" "$d"
        done
      fi
      echo ""
      echo "  带 =unknown-proj: 前缀的目录没有 .meta、类型不明，脚本只展示不删，需手工处理。"
      echo "  项目层（只写项目名、不带任务）永不整体删除，只能逐个删它下面的任务。"
    fi
    echo ""
    echo "（只读模式。确认要删的目标后加 --remove <项目>/<任务> --confirm）"
    ;;

  remove)
    # 只读预演也必须把校验结果传上去。曾经这里写成
    #   [ "$confirm" -eq 1 ] || { echo "即将删除：$target"; do_remove "$target"; ...; exit 0; }
    # do_remove 的返回值被丢掉，于是 --remove 'proj/..' 会先打出
    # 「拒绝删除 runs 根目录」，紧接着又打印「即将删除：proj/..」
    # 和「确认无误后重跑并加 --confirm」，并以 rc=0 退出 ——
    # 退出码骗人，文案还在引导用户对已判非法的目标加 --confirm。
    # do_remove 自己在只读模式已经打印「[只读] 将要删除：<绝对路径>（类型）」，
    # 这里不需要再补一句「即将删除」。
    if [ "$confirm" -ne 1 ]; then
      do_remove "$target"
      rc=$?
      echo ""
      if [ "$rc" -eq 0 ]; then
        echo "未加 --confirm，未删除任何东西。确认无误后重跑并加 --confirm。"
      else
        echo "校验未通过，什么都没删。" >&2
      fi
      exit "$rc"
    fi
    do_remove "$target" || exit 1
    echo "已删除：$target"
    ;;

  remove-stale)
    [ -n "$older" ] || { echo "ERROR: --remove-stale 必须配 --older-than <天数>" >&2; exit 64; }
    echo "根目录：$runs_root"
    echo "目标：超过 $older 天未修改的任务"
    echo ""
    mapfile -t names < <(list_tasks | cut -f1)
    if [ ${#names[@]} -eq 0 ]; then
      echo "  （无匹配任务，无需处理）"
      exit 0
    fi
    rc=0
    for n in "${names[@]}"; do
      do_remove "$n" || rc=1
    done
    echo ""
    if [ "$confirm" -eq 1 ]; then
      echo "完成。"
    else
      echo "未加 --confirm，未删除任何东西。确认无误后重跑并加 --confirm。"
    fi
    exit "$rc"
    ;;
esac
