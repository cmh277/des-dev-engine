#!/usr/bin/env bash
# 建本轮运行目录。存在即拒绝，绝不静默覆盖历史。
#
# 用法：
#   new_run.sh <任务slug> [standard|full]   # 落 $RUNS_ROOT/<项目名>/<任务slug>
#   new_run.sh <已有/绝对路径> [standard|full]  # 显式指定目标目录（含 / 时），不解析项目名
#
# 第二参数是车道（v2.0.0 起）：standard = 标准道（需求+执行+自查，无方案器/验收器），
# full = 完整道（六阶段，缺省）。fast 车道不建任务目录，传 fast 会被拒。
# 车道写进任务层 .lane，与 .format 同机制——判据在任务诞生处落一次，校验端只读。
#
# <项目名> 由 scripts/project_root.sh 决定（git 根 / 向上找标记 / PWD 兜底）。
# 同名的不同项目（如两个 backend）自动消歧为 <父目录名>-<项目名>。
#
# 成功：stdout 打印目标目录绝对路径，退出码 0
# 目标已存在：stderr 报错，退出码 2
# 用法错误：退出码 64
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)

# 当前 plan 格式版本。契约脚本按这个值决定「全局约束 / 隐含风险」两个子块
# 是硬门禁还是仅提示。改这里 = 全体新任务换格式，历史任务不受影响。
#
# 为什么不写在 check_contract.sh 里：判据源头必须在「任务诞生」处落一次，
# 校验端只是读它。两边各留一份常量，迟早会出现「建任务时写 v2、校验时认 v1」。
#
# 版本史：
#   v1  基本表
#   v2  plan 加「全局约束」「隐含风险」两个必填子块（1.4.0）
#   v3  requirement / recon 加「六、外部取证」节 + 材料充分性 / 拆解清晰度（1.6.0）
#   v4  plan 加「接口接缝」子块；accept 加「退出码」列与「五轴抽查」（2.2.0）
#   v5  03-test 加「反证探针」节（改坏点/变红项/恢复），仅结论 PASS 时硬查（2.8.0）
#   v6  反证探针的「变红项」不许自认未变红（判末段），仅结论 PASS 时硬查（2.10.0）
#   v7  02-impl 加 dispatch-id 必填字段（派发侧记账，返工强制换会话）（2.11.0）
#
# ⚠ v7 的门槛必须与 check_contract.sh 的 check_dispatch_id 门槛（-ge 7）同步。
# 只改一边就是「门槛写了但没开」：新任务拿到 v6 → 不满足 >= 7 → 门禁走非严格
# 分支 → 只打 [WARN]、退出码 0 → dispatch-id 想漏就漏，而账本记满 PASS。
# 这条与 pitfalls 反复记的「空集通过是最常见的假绿」是同一类错误。
PLAN_FORMAT=7

die() { echo "ERROR: $*" >&2; exit 2; }
# 用法错误的退出码是 64，与「目录已存在」(2) 严格区分。
# 早先空 slug 走 die（exit 2），与「目录已存在」混同，调用方无法分辨该重试
# 还是该换参数；SKILL.md 早就写明 64 = 用法错误，代码没跟上。
die_usage() { echo "ERROR: $*" >&2; exit 64; }

usage() {
  echo "用法: new_run.sh <任务slug | 目标目录路径> [standard|full]" >&2
  exit 64
}

[ $# -ge 1 ] && [ $# -le 2 ] || usage
arg=$1
[ -n "$arg" ] || die_usage "任务 slug 不能为空"

# 车道参数（v2.0.0 起）。缺省 full：历史调用方式（只传 slug）行为完全不变。
# fast 在此拒绝而不是静默建目录——fast 的设计就是「不建目录、直接改、事后记账」，
# 建了目录反而让主控以为有契约可校验，两种车道形态混在一个任务上。
lane=${2:-full}
case "$lane" in
  standard|full) ;;
  fast)
    die_usage "fast 车道不建任务目录：主控直接改完后用 des.sh lane-log 记一行即可" ;;
  *)
    die_usage "车道取值非法：「$lane」（只允许 standard / full，缺省 full）" ;;
esac

# 控制字符一律拒绝：换行 / 制表符 / 回车进目录名会让 prune 的 tab 分列解读错位
# （早先 `tk\nx` 能建成真含换行的目录，--list 整行不显示、--stats 算 0 个任务，
# 于是这个任务永远清不掉也永远看不见）。这类名字在任何终端里都没法正常引用。
case "$arg" in
  *[[:cntrl:]]*)
    echo "ERROR: 参数含控制字符（换行 / 制表符等），拒绝处理" >&2
    printf '       实际内容（已转义）：%q\n' "$arg" >&2
    exit 64
    ;;
esac

# 首尾空白一律拒绝。**中间空白保留**（`my task`、`a　b` 是合法任务名，能列能删），
# 但首尾空白必须拒：纯空格 slug 会建出名字看不见的目录，--list 显示成
# 目录名像空名，用户复制删除时尾随空白几乎必然丢失，于是「看得见名字、
# 删不掉东西」。
#
# **穷举而不是靠 [[:space:]]**。`[[:space:]]` 的范围由 locale 决定：同一条
# `LC_ALL=C` 下，U+2007 FIGURE SPACE 与 U+202F NARROW NO-BREAK SPACE 实测
# 漏检（`rc=0`，能建出目录），换台机器 locale 不同又会漏别的。所以下面把
# Unicode 全部 17 个 Zs（空格分隔符）码点 + 零宽空格 + BOM 逐个列成字节字面量，
# 一个不落、与 locale 无关。
#
# 码点清单（用 Python `unicodedata.category(chr(cp))=='Zs'` 全量扫出来的）：
#   U+0020 0020/00A0/1680/2000-200A/202F/205F/3000，另加 U+200B ZERO WIDTH SPACE、
#   U+FEFF BOM（后两者 category 不是 Zs，但显示上同样是「看不见的空白」）。
reject_edge_space() { # $1=字符串；含首尾空白返回 0
  local v=$1
  case "$v" in
    $'\x20'*|*$'\x20') return 0 ;;            # U+0020 SPACE
    $'\xc2\xa0'*|*$'\xc2\xa0') return 0 ;;    # U+00A0 NO-BREAK SPACE
    $'\xe1\x9a\x80'*|*$'\xe1\x9a\x80') return 0 ;;  # U+1680 OGHAM SPACE MARK
    $'\xe2\x80\x80'*|*$'\xe2\x80\x80') return 0 ;;  # U+2000 EN QUAD
    $'\xe2\x80\x81'*|*$'\xe2\x80\x81') return 0 ;;  # U+2001 EM QUAD
    $'\xe2\x80\x82'*|*$'\xe2\x80\x82') return 0 ;;  # U+2002 EN SPACE
    $'\xe2\x80\x83'*|*$'\xe2\x80\x83') return 0 ;;  # U+2003 EM SPACE
    $'\xe2\x80\x84'*|*$'\xe2\x80\x84') return 0 ;;  # U+2004 THREE-PER-EM SPACE
    $'\xe2\x80\x85'*|*$'\xe2\x80\x85') return 0 ;;  # U+2005 FOUR-PER-EM SPACE
    $'\xe2\x80\x86'*|*$'\xe2\x80\x86') return 0 ;;  # U+2006 SIX-PER-EM SPACE
    $'\xe2\x80\x87'*|*$'\xe2\x80\x87') return 0 ;;  # U+2007 FIGURE SPACE
    $'\xe2\x80\x88'*|*$'\xe2\x80\x88') return 0 ;;  # U+2008 PUNCTUATION SPACE
    $'\xe2\x80\x89'*|*$'\xe2\x80\x89') return 0 ;;  # U+2009 THIN SPACE
    $'\xe2\x80\x8a'*|*$'\xe2\x80\x8a') return 0 ;;  # U+200A HAIR SPACE
    $'\xe2\x80\x8b'*|*$'\xe2\x80\x8b') return 0 ;;  # U+200B ZERO WIDTH SPACE
    $'\xe2\x80\xaf'*|*$'\xe2\x80\xaf') return 0 ;;  # U+202F NARROW NO-BREAK SPACE
    $'\xe2\x81\x9f'*|*$'\xe2\x81\x9f') return 0 ;;  # U+205F MEDIUM MATH SPACE
    $'\xe3\x80\x80'*|*$'\xe3\x80\x80') return 0 ;;  # U+3000 IDEOGRAPHIC SPACE
    $'\xef\xbb\xbf'*|*$'\xef\xbb\xbf') return 0 ;;  # U+FEFF BOM
  esac
  # 制表符 / 换行 / 回车 / 垂直制表 / 换页：ASCII 控制字符，字面量写不直观，用字符类。
  # 注意这里不限首尾：控制字符出现在**任何位置**都必须拒（`tk\tx` 建出来
  # --list 按 tab 分列会整行错位），而 Zs 类空白只有首尾才拒（中间允许）。
  case "$v" in
    [[:cntrl:]]*) return 0 ;;
  esac
  return 1
}

if reject_edge_space "$arg"; then
  echo "ERROR: 任务 slug 不能以空白开头或结尾（中间可以有空格）" >&2
  printf '       实际内容（已转义）：%q\n' "$arg" >&2
  echo "       已覆盖 Unicode 全部 17 个 Zs 空格类码点 + 零宽空格 + BOM + ASCII 控制字符" >&2
  exit 64
fi

# 路径分隔符统一：反斜杠当分隔符会让产物落到 runs 树外，一律拒绝并提示
case "$arg" in
  *\\*)
    echo "ERROR: 参数含反斜杠（Windows 路径分隔符），拒绝处理：$arg" >&2
    echo "       请改用 / 分隔，或只传任务 slug 让脚本自己拼路径。" >&2
    exit 64
    ;;
esac

# 读 .origin：**只去行尾换行与 \r**，绝不动任何空格。
#
# 这里踩过两次坑，方向相反，教训是同一条：读写必须严格对称。
#   1. 早先用 `tr -d ' \r\n'` 连空格一起删 → 含空格的项目路径与记录永不相等，
#      同一项目每次都被判成新项目，目录名逐次变长（my proj → xxx-my proj → -2）。
#   2. 改成 `sed 's/[[:space:]]*$//; s/^[[:space:]]*//'` 仍然不对：写入侧
#      `printf '%s\n' "$origin"` 原样保留首尾空格，读取侧却把它们削掉，于是
#      项目根名叫 `my proj `（尾空格）时，`.origin` 里存的是带空格的原样值，
#      读回来少了尾空格，跟 `$origin` 比不上 → 每次都判新项目 → 目录名
#      一代代加 `-2` `-3`。实测连跑三次得到三个项目目录。
# 现在读取侧只剥 `\r` 和一个行尾 `\n`（sed 的 `$` 本来就只作用于行尾），
# 与写入侧 `printf '%s\n'` 完全对齐。
read_origin() {
  local f=$1
  [ -f "$f" ] || return 1
  sed -e 's/\r$//' "$f" | head -1
}

# 判断目录是否呈现「<项目>/<任务>/rN」的完整三层结构（升级前建的历史目录）
# 只有满足这个结构才允许补记来源共用；否则一律消歧，避免误认领别人的目录。
is_legacy_project() {
  local d=$1 t g base
  for t in "$d"/*/; do
    [ -d "$t" ] || continue
    for g in "$t"*/; do
      [ -d "$g" ] || continue
      base=$(basename "$g")
      printf '%s' "$base" | grep -qE '^r[0-9]+$' && return 0
    done
  done
  return 1
}

runs_root="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}"

case "$arg" in
  */*)
    # 显式路径模式：上面那个首尾空白检查只覆盖**整个参数**的首尾，
    # 挡不住 `pj/tailx /` 这种「尾空格在中间某一段」的写法——实测能建出
    # 名叫 `tailx ` 的目录，--list 显示时尾空格被列宽吃掉，照抄去删会
    # 报「不存在」。所以这里按 `/` 拆段逐段查。
    #
    # 用 `IFS=/ read -ra` 拆，比手写 ${x%%/*} 循环稳：绝对路径 `/tmp/x` 得到
    # ("", "tmp", "x")，首段为空是根、合法；`pj//x` 得到 ("pj","","x") 中间
    # 空段；`pj/x/` 得到 ("pj","x","") 末段为空。三种形态一眼可分。
    confirm_bad=0
    # 尾随斜杠要单独查：`IFS=/ read -ra` 会把 `a/b/` 拆成 ("a","b")，末尾那个
    # 空段被 read 自己吞掉，下标检查看不见它。
    case "$arg" in
      */)
        echo "ERROR: 显式路径不能以斜杠结尾：$arg" >&2
        confirm_bad=1
        ;;
    esac
    _segs=()
    IFS=/ read -r -a _segs <<< "$arg"
    _n=${#_segs[@]}
    for ((_i = 0; _i < _n; _i++)); do
      _seg=${_segs[_i]}
      if [ -z "$_seg" ]; then
        if [ "$_i" -eq 0 ]; then
          continue                                  # 绝对路径的根
        fi
        echo "ERROR: 显式路径不能含重复斜杠或尾随斜杠（第 $((_i + 1)) 段为空）：$arg" >&2
        confirm_bad=1; break
      fi
      case "$_seg" in
        .|..)
          echo "ERROR: 显式路径不能含 . 或 .. 段：$arg" >&2
          confirm_bad=1; break ;;
      esac
      if reject_edge_space "$_seg"; then
        printf 'ERROR: 路径段不能以空白开头或结尾：%q（完整参数：%q）\n' "$_seg" "$arg" >&2
        echo "       尾随空格会建出名字看不见的目录，--list 显示时被列宽吃掉，照抄删除会报「不存在」。" >&2
        confirm_bad=1; break
      fi
    done
    [ "$confirm_bad" -eq 0 ] || exit 64
    target=$arg
    origin=""
    cand=""
    pdir=""
    explicit_mode=1
    ;;
  *)
    root=$(bash "$here/project_root.sh")
    rc=$?
    if [ $rc -ne 0 ] || [ -z "$root" ]; then
      echo "ERROR: 无法确定项目根（当前目录是系统目录 / 家目录 / 临时目录，不适合承载项目）" >&2
      echo "       请在项目目录下运行，或用显式路径：new_run.sh /abs/path/to/run-dir" >&2
      exit 64
    fi
    origin=$(cd "$root" && pwd -P) || die "无法解析项目根的真实路径"
    project=$(basename "$root")
    [ -n "$project" ] || die "无法解析项目名（PWD 异常）"

    # 第二道防线：项目名必须是**单个合法目录名**。
    # project_root.sh 已经拦了禁区，但这里再验一次——早期版本没有边界检查时，
    # 在 / 下运行会得到 project="/"、cand="/"，于是 `.origin` 被写到
    # $runs_root// = runs 根层（实测真实数据里留下过一个内容为 "/" 的
    # runs/.origin）。它不影响正常项目，但会让「runs 根看起来有来源记录」，
    # 任何把 runs 根当项目目录的逻辑都会被它骗到。
    case "$project" in
      ""|"."|".."|*/*|*\\*)
        echo "ERROR: 项目名不合法：「$project」（不能为空 / . / .. / 含路径分隔符）" >&2
        echo "       请在具体项目目录下运行，或用显式路径：new_run.sh /abs/path/to/run-dir" >&2
        exit 64
        ;;
    esac
    # runs 根本身绝不能当项目目录
    case "$origin" in
      "$(cd "$runs_root" 2>/dev/null && pwd -P)") 
        echo "ERROR: 项目根就是 runs 根目录本身：$origin" >&2
        echo "       这会把 .origin/.meta 写到 runs 根层，拒绝执行。" >&2
        exit 64
        ;;
    esac

    # 同名消歧：依 .origin 记录的真实路径判断是否同一个项目
    cand="$project"
    n=1
    while :; do
      pdir="$runs_root/$cand"
      if [ ! -d "$pdir" ]; then
        break                                    # 空位，用它
      fi
      prev=$(read_origin "$pdir/.origin" 2>/dev/null || true)
      if [ -n "$prev" ] && [ "$prev" = "$origin" ]; then
        break                                    # 同一个项目，复用
      fi
      # 目录存在但来源不符或来源未知 → 消歧，绝不认领
      # （无 .origin 的历史目录若直接收养，会把别人的历史任务和本项目混在一起）
      #
      # 例外：历史目录已呈现完整三层结构（<项目>/<任务>/rN）时，补记来源即可
      # 共用。这类目录是升级前建的，没人抢就不会有归属争议；若已有 .origin
      # 且指向别处，则上面的 prev 比较已经拦住，不会走到这里。
      if [ -z "$prev" ] && is_legacy_project "$pdir"; then
        if printf '%s\n' "$origin" > "$pdir/.origin" 2>/dev/null \
           && printf 'kind = project\norigin = %s\ncreated = %s\nadopted = 1\n' \
                "$origin" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$pdir/.meta" 2>/dev/null; then
          echo "[提示] 历史项目目录 $cand 无来源记录，已补记为 $origin" >&2
          break
        fi
      fi
      parent=$(basename "$(dirname "$origin")")
      if [ "$n" -eq 1 ]; then
        cand="$parent-$project"
      else
        cand="$parent-$project-$n"
      fi
      n=$((n + 1))
      [ "$n" -le 50 ] || die "同名项目消歧失败（已试 50 次），请用显式路径指定目标目录"
    done

    target="$runs_root/$cand/$arg"
    # 自动模式的项目目录就是 runs_root/<cand>。这里显式赋值 pdir，
    # 与显式路径模式统一——后面写元数据只用 pdir，不再从 cand 反推。
    pdir="$runs_root/$cand"
    ;;
esac

# 存在即拒绝：不 mkdir -p 静默通过
if [ -e "$target" ]; then
  die "目录已存在，拒绝覆盖：$target （换一个 slug，或手工确认后删除旧目录）"
fi

parent=$(dirname "$target")
# 记下「本次新建的最上层目录」——不是只记父目录。
# `mkdir -p` 可能一次创建好几层（显式路径 `/a/b/c/task` 时 a、b、c 全是新建的），
# 失败后只 rmdir 最底那一层会留下 a/b 这种半截空壳：prune 判成 unknown-project
# 又拒绝删，名字永久占位。实测 `new_run.sh /a/b/c/<300字符>` 失败后残留
# `/a` 和 `/a/b` 两层，就是这个原因。
# 做法：从 parent 一路往上，找到第一个已经存在的祖先，它下面那层就是本次的
# 最上层新建目录，回滚时从它开始往下逐层 rmdir（只能删空的，正好适合）。
rollback_root=""
p="$parent"
while [ -n "$p" ] && [ "$p" != "/" ] && [ "$p" != "." ]; do
  if [ -d "$p" ]; then break; fi
  rollback_root="$p"
  p=$(dirname "$p")
done

mkdir -p "$parent" 2>/dev/null || die "无法创建父目录：$parent"

# 显式路径模式在这里补项目元数据的落点。
# **必须在 mkdir -p 之后求值**：父目录此前可能还不存在，`cd` 会失败，于是
# pdir 为空、元数据悄悄不写。之前把这句放在 mkdir 之前，实测 `--list` 里
# 显式建出来的项目仍显示 `=unknown-proj:`，就是这个顺序问题。
# origin 记父层的物理绝对路径，与自动模式 `origin=$(cd "$root" && pwd -P)`
# 语义一致——记的是项目根，不是任务目录。
if [ "${explicit_mode:-0}" -eq 1 ]; then
  _tp=$(cd "$parent" 2>/dev/null && pwd -P) || _tp=""
  if [ -n "$_tp" ]; then
    # runs 根本身绝不能当项目目录——这条自动模式在 `case "$origin" in
    # "$(pwd -P of runs_root)")` 里拒绝了，但显式路径模式绕过去了：
    # `new_run.sh <runs根>/t1` 会把 `.meta`/`.origin` 直接写到 runs 根层，
    # 于是 prune 把所有任务都判成 unknown-project（runs 根不被认作项目，
    # 它的子目录自然也不是 task）。实测就是这样把整棵树搞成「全部无法确认」。
    # 而且根层的 .origin 正是历史上那个「内容为 /」脏文件的同型产物。
    if [ "$_tp" = "$(cd "$runs_root" 2>/dev/null && pwd -P)" ]; then
      echo "ERROR: 显式路径的目标父目录就是 runs 根目录本身：$_tp" >&2
      echo "       这会把 .meta/.origin 写到 runs 根层，让所有任务都被判成类型不明。" >&2
      echo "       请把任务建在 <runs根>/<项目名>/ 下面，或用不带路径的 slug 让脚本自己拼。" >&2
      exit 64
    fi
    pdir="$_tp"
    origin="$_tp"
    # 元数据写入前的最后一道闸：**git 工作树里不写**。
    # `.meta` / `.origin` 是隐藏文件，`git add -A` 会把它们静默收进提交——
    # 用户完全不会注意到自己的仓库里多了两个跑批产物。隐性副作用比报错更坏。
    # 判断方式取「向上找 .git」而不是 `git rev-parse`：后者在裸仓库 / 子模块 /
    # 无 git 命令的环境下行为不一致，而这里只需要一个是否在树内的答案。
    _gd="$_tp"
    while [ -n "$_gd" ] && [ "$_gd" != "/" ] && [ "$_gd" != "." ]; do
      if [ -e "$_gd/.git" ]; then
        pdir=""
        origin=""
        echo "[提示] $_tp 在 git 工作树内，跳过写入 .meta/.origin（避免被 git add -A 收进提交）" >&2
        echo "       若确实需要项目元数据，请把任务目录建在 runs 根下。" >&2
        # .format 与上面两个不同：它是 plan 门禁的判据，跳过就等于静默降级成
        # 「旧格式」、v2 硬门禁失效。所以照写，但必须明说它会进 git——
        # 「隐性副作用比报错更坏」这条对门禁文件同样成立，甚至还更糟：
        # 用户哪天在仓库里看到这个文件，根本不知道它是哪来的。
        echo "       注意：任务目录仍会写入 .format（plan 格式门禁判据，不能省），" >&2
        echo "             它可能被 git add -A 收进提交。介意的话加进 .gitignore。" >&2
        break
      fi
      _gd=$(dirname "$_gd")
    done
  fi
  explicit_mode=0
fi

# 先建任务目录，成功后才写 .origin
# 反过来的话，mkdir 失败（超长名 / 权限 / 保留名）会留下一个只有 .origin 的脏项目
# 目录，名字被永久占位，同名项目全被挤到 <父>-<名>。
_mkerr=$(mkdir "$target" 2>&1 >/dev/null)
_mkrc=$?
if [ "$_mkrc" -ne 0 ]; then
  # 回滚本次新建的整条目录链：从最底层往上逐层 rmdir，只删空的。
  # 碰到非空就停——说明别的东西已经落进去了，那不是本次失败该负责清理的范围。
  if [ -n "$rollback_root" ]; then
    _rb="$parent"
    while [ -n "$_rb" ]; do
      rmdir "$_rb" 2>/dev/null || break
      [ "$_rb" = "$rollback_root" ] && break
      _rb=$(dirname "$_rb")
    done
    # 回滚后如果 rollback_root 还在，说明链上有非空层，如实提示而不是假装干净
    if [ -d "$rollback_root" ]; then
      echo "[提示] 部分父目录非空，未完全回滚：$rollback_root" >&2
    fi
  fi
  # 透传 mkdir 的原始报错（如 File name too long），别让用户猜为什么失败
  [ -n "$_mkerr" ] && printf '%s\n' "$_mkerr" >&2
  die "无法创建目录：$target"
fi

# 项目目录落元数据。**两个文件，职责不同**：
#   .origin  只有绝对路径 → 用于同名项目消歧（比对来源）
#   .meta    kind=project / origin=<路径> → 用于类型判定（prune 靠它决定能不能删）
#
# 分成两个文件是刻意的：prune 只看 .meta 判类型，绝不靠「文件数」「有没有 rN
# 孙目录」这种启发式猜。早先靠猜，把「项目下挂 3 个还没落 plan 的空任务」判成
# 空壳，`--remove <项目名>` 直接把整个项目 rm -rf 了。
# pdir 由 `pdir` 变量显式指定，不在这里从 cand 反推：
# 显式路径模式的项目目录根本不在 runs_root 下，用 `$runs_root/$cand` 拼会写错地方。
if [ -n "${pdir:-}" ]; then
  if [ ! -f "$pdir/.origin" ]; then
    if ! printf '%s\n' "$origin" > "$pdir/.origin" 2>/dev/null; then
      rmdir "$target" 2>/dev/null
      die "无法写入来源标记：$pdir/.origin （已回滚任务目录）"
    fi
  fi
  if [ ! -f "$pdir/.meta" ]; then
    if ! printf 'kind = project\norigin = %s\ncreated = %s\n' \
         "$origin" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$pdir/.meta" 2>/dev/null; then
      rmdir "$target" 2>/dev/null
      die "无法写入项目元数据：$pdir/.meta （已回滚任务目录）"
    fi
  fi
fi

# 任务层格式标记。**这是「新 plan 必须齐备子块」的唯一判据。**
#
# 为什么不用文件 mtime 判新旧：touch / cp -a / git checkout / 云同步都会改 mtime，
# 一次误触就把新任务降级成旧格式、把旧任务升级成新格式，两种错都静默发生。
# 为什么不由 AI 写：SKILL.md 里没有任何一步会记得写它，漏写就等于门禁永久失效。
# 写在 new_run.sh 里是因为这是唯一一处「任务诞生」的地方，无法绕过。
#
# 为什么不跟 DES 版本号绑：plan 格式可能独立演进（v1 基本表 / v2 加约束与风险子块），
# 与技能版本的发布节奏无关。分开记，升技能版本时不必回头改这里。
if ! printf 'plan-format = %s\ncreated = %s\n' \
     "$PLAN_FORMAT" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$target/.format" 2>/dev/null; then
  rmdir "$target" 2>/dev/null
  die "无法写入格式标记：$target/.format （已回滚任务目录）"
fi

# 车道标记（v2.0.0 起）。check_contract.sh / des.sh 据此决定契约严格度与
# 衔接链形态（standard 无 recon/plan/accept，锚点是需求文档而非 plan）。
# 缺省 full 意味着历史任务目录没有本文件——校验端读不到时一律按 full 处理，
# 与 .format 的「无标记按旧格式」是同一个保守取向。
# 回滚要带文件删：此刻 .format 已落盘，裸 rmdir 会因目录非空而失败。
if ! printf 'lane = %s\n' "$lane" > "$target/.lane" 2>/dev/null; then
  rm -f "$target/.format" 2>/dev/null
  rmdir "$target" 2>/dev/null
  die "无法写入车道标记：$target/.lane （已回滚任务目录）"
fi

abs=$(cd "$target" && pwd) || {
  echo "ERROR: 已建目录但无法解析绝对路径：$target" >&2
  exit 2
}
echo "$abs"
