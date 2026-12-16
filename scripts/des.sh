#!/usr/bin/env bash
# DES 聚合入口：把「产物存在 + 契约校验 + 门禁判定」合成一次调用。
#
# 为什么要有它：旧流程每完成一个环节要调 2–5 次脚本，
# 每次调用都是一次工具往返，输出全部落进上下文。合并后每环节 1 次。
# 本脚本只是包装，**不重写任何校验逻辑**——内部仍调 require_artifact.sh
# 与 check_contract.sh，旧脚本全部保留，单独调用行为不变。
#
# 用法：
#   des.sh verify [--quiet] <环节> <轮次目录>    # 产物存在 + 契约校验，一次到底
#   des.sh gate   <轮次目录>           # 测试结论门禁（FAIL 则不放行）
#   des.sh verdict <轮次目录>          # 提取验收结论，输出 PASS / FAIL
#   des.sh status <任务目录>           # 一次看清各环节完成到哪
#   des.sh next   <任务目录>           # 下一步派谁（自动衔接判定器）
#   des.sh usage  <estimate|record|set|show|ledger> ...   # token 用量统计
#   des.sh stall  <轮次目录> [--warn N --stop N]          # 停滞诊断（只读）
#
# 退出码：
#   0  通过
#   1  校验不通过（契约违规 / 产物缺失 / 门禁拦截）
#   2  用法错误
#   3  已到 4 轮上限仍 FAIL / 本轮派发执行器超限
#   64 参数非法
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REQUIRE="$HERE/require_artifact.sh"
CONTRACT="$HERE/check_contract.sh"
USAGE="$HERE/usage.sh"

# 取选项值前的护栏：参数不足时立即报错退出。
#
# 为什么必须有（2026-12-10 实测）：`--files` 后面漏写值时，`shift 2` 在只剩一个
# 参数的情况下**失败且不移动参数**；本脚本是 `set -uo pipefail` 没有 `-e`，
# 于是 while 循环反复取到同一个 `--files`，形成**永不退出的死循环**——
# `timeout 8 des.sh route --files` 实测 exit 124、零输出。无人值守流程里
# 这一步会一直挂着，后面的步骤全部等不到它。
#
# 为什么不用 `shift 2 || exit 64` 一行了事：那样报错说不出是哪个选项缺值，
# 而这里恰恰是用户手滑的高发点，必须点名。
# 用法：need_val <选项名> <当前参数个数>
need_val() {
  if [ "$2" -lt 2 ]; then
    echo "错误：$1 缺少值（例：$1 2）" >&2
    exit 64
  fi
}

# 同一轮次内，执行器可以失败几次。
#
# 为什么必须有上限：next 的 impl 分支只看「产物在不在、结论 PASS 不 PASS」，
# 不看「已经重试了几次」。执行器若每次都写出同样不合格的产物（实测就是这种：
# 03-test.md 内容齐备但节标题自拟，契约判 FAIL），就会形成
#   派发 → 校验 FAIL → next 说还要派 → 再派
# 的无界循环。每循环一次烧掉一整轮上下文，而且没有任何东西会自己停下来——
# 主控每一轮看到的都是「返回 impl，照做」，看不出自己在兜圈子。
MAX_IMPL_ATTEMPTS=${MAX_IMPL_ATTEMPTS:-3}

attempt_file() { echo "${1%/}/.attempts"; }

# 读某键的计数值。文件/键不存在、内容非数字一律当 0——
# 计数器是护栏不是数据，读坏了最多少拦一次，不该让流程报错。
attempt_get() { # $1=轮次目录 $2=键
  local f v
  f=$(attempt_file "$1")
  [ -s "$f" ] || { echo 0; return; }
  v=$(awk -F'\t' -v k="$2" '$1==k {n=$2} END{print (n==""?0:n)}' "$f" 2>/dev/null)
  case "$v" in ''|*[!0-9]*) echo 0 ;; *) echo "$v" ;; esac
}

# 计数 +1 并回显新值，同时提示是否已达上限。
# 用 awk 重写整个文件而不是 sed 就地改：键名来自环节名，虽不含特殊字符，
# 但 awk 按字段比较不涉及正则转义，不容易在键名上踩坑。
attempt_bump() { # $1=轮次目录 $2=键
  local d=${1%/} f v
  f=$(attempt_file "$d")
  v=$(attempt_get "$d" "$2"); v=$((v + 1))
  if [ -d "$d" ]; then
    if [ -s "$f" ]; then
      awk -F'\t' -v k="$2" -v n="$v" 'BEGIN{OFS="\t"} $1==k{next} {print} END{print k, n}' \
        "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" 2>/dev/null
      rm -f "$f.tmp" 2>/dev/null
    else
      printf '%s\t%s\n' "$2" "$v" > "$f" 2>/dev/null
    fi
  fi
  echo "$v"
}

attempt_reset() { # $1=轮次目录 $2=键
  local d=${1%/} f
  f=$(attempt_file "$d")
  [ -s "$f" ] || return 0
  awk -F'\t' -v k="$2" 'BEGIN{OFS="\t"} $1==k{next} {print}' "$f" > "$f.tmp" 2>/dev/null \
    && mv "$f.tmp" "$f" 2>/dev/null
  rm -f "$f.tmp" 2>/dev/null
  return 0
}

# ---- 校验结果幂等缓存（v2.3.0）----------------------------------------
#
# 场景：主控不确定该不该往下走时，会对同一份产物反复跑 verify。实测一个
# 任务一轮里 plan 被校验 22 次、4 小时没进实现阶段。校验本身只要 1–2 秒，
# 但它是「门禁」——每次 FAIL 都可能触发重派，那才是分钟级开销。
#
# 只缓存 PASS，FAIL 不缓存：失败的完整明细是诊断依据，缓存它等于把报错藏起来。
# 只在 --quiet 下读缓存：人工排查时不带 --quiet，每次都真跑、都留埋点，
# 「省开销」不能省到让排查时看不到逐条结果。

verified_file() { echo "${1%/}/.verified"; }

# 轮次快照指纹。不能只 hash 单个产物：impl 契约要交叉校验 plan-sha256，
# plan 判定要看 recon 与 .lane（车道分流会换契约）。任一依赖变了，
# 旧结论都不能复用，所以把轮次内所有产物 + 任务层标记一起算。
verify_fingerprint() { # $1=轮次目录
  # 必须拆两行：同一条 local 里 `task=$d` 会在 d 完成赋值前展开，
  # set -u 下直接报 unbound variable 并让函数空返回——实测缓存因此
  # 变成「空指纹对空指纹」的假命中，改了文件也不会失效。
  local d=${1%/} task f
  task=$d
  case "$(basename "$d")" in r[0-9]*) task=$(dirname "$d") ;; esac
  {
    for f in "$d"/*.md; do [ -f "$f" ] && sha256sum "$f"; done
    for f in "$task/00-requirement.md" "$task/.lane" "$task/.format"; do
      [ -f "$f" ] && sha256sum "$f"
    done
  } 2>/dev/null | sha256sum | cut -d' ' -f1
}

verify_cache_hit() { # $1=轮次目录 $2=环节 $3=指纹
  local f; f=$(verified_file "$1")
  [ -s "$f" ] || return 1
  awk -F'\t' -v s="$2" -v h="$3" '$1==s && $2==h {found=1} END{exit(found?0:1)}' "$f"
}

verify_cache_put() { # $1=轮次目录 $2=环节 $3=指纹
  local d=${1%/} f
  f=$(verified_file "$d")
  [ -d "$d" ] || return 0
  # 同环节只留最新一行，不累积历史指纹——文件一改旧指纹就永久无用。
  if [ -s "$f" ]; then
    awk -F'\t' -v s="$2" 'BEGIN{OFS="\t"} $1==s{next} {print}' "$f" > "$f.tmp" 2>/dev/null \
      && mv "$f.tmp" "$f" 2>/dev/null
    rm -f "$f.tmp" 2>/dev/null
  fi
  printf '%s\t%s\t%s\n' "$2" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$f" 2>/dev/null
}

# 记录一次「执行器派发失败」。只对实现/测试两个环节计数：
# requirement 不是派发，accept 的返工已由 4 轮上限管住，都不该混进这个计数。
record_impl_failure() { # $1=轮次目录 $2=环节
  case "$2" in
    impl|test) : ;;
    *) return 0 ;;
  esac
  local n
  n=$(attempt_bump "$1" "impl")
  if [ "$n" -ge "$MAX_IMPL_ATTEMPTS" ]; then
    echo "  ⚠ 本轮已派发执行器 $n 次仍未通过（上限 $MAX_IMPL_ATTEMPTS）" >&2
  fi
}

die_usage() { echo "用法: des.sh <verify|precheck|gate|verdict|status|next|route|dispatch|lane-log|lane-stats|hygiene|hygiene-stats|attempts|reset-attempts|netcheck|stall|usage|gate-ledger> ..." >&2; exit 2; }

# $1=退出码，默认 2（用法错误）。帮助主动请求时传 0，且输出走 stdout——
# 否则 `des.sh --help | head` 会把正常输出当错误丢掉。
usage() {
  local code=${1:-2}
  cat <<'EOF'
用法:
  des.sh verify [--quiet] <环节> <轮次目录>   # 环节 = requirement|recon|plan|impl|test|accept
  des.sh precheck <环节> <轮次目录>  # 交付前只读自检（不计数、不写缓存）
  des.sh gate <轮次目录>            # 测试结论必须 PASS
  des.sh verdict <轮次目录>         # 输出 PASS / FAIL
  des.sh status <任务目录>          # 各环节完成情况一览
  des.sh next <任务目录>            # 下一步派谁（自动衔接）
  des.sh route --files N --config yes|no --irreversible yes|no --hygiene new|keep --why "理由"
                                    # 三车道路由判定：输出 fast / standard / full
                                    # 第二行 READ=该读的车道手册，第三行 HYGIENE=卫生判定
                                    # --lane 为用户显式指定；不可逆操作一律 full，不可覆盖
                                    # --hygiene/--why 必填：第 0.5 步判定不许跳过
  des.sh dispatch <轮次目录> --role <impl|test|accept|plan> --session <主控会话id>
                                    # 派发凭证：生成 d-<会话8位>-r<轮次>-<角色> 并记账
                                    # **主控派发前跑它**，把输出嵌进 agent prompt；
                                    # 幂等：同一轮同角色重复调用返回同一 id
  des.sh lane-log <lane> <任务名> <PASS|FAIL|ABORT> [备注]   # 车道账本记一行
  des.sh lane-stats                 # 车道账本分布统计
  des.sh hygiene <keep|new> <任务目录|-> "<理由>"            # 会话卫生判定（第 0.5 步）
  des.sh hygiene-stats              # 会话卫生账本分布（该新开却没新开的有多少次）
  des.sh attempts <轮次目录>        # 本轮执行器已失败几次（上限 3）
  des.sh reset-attempts <轮次目录>  # 手动清零（确认要再给机会时用）
  des.sh netcheck [--log-only]      # 网络故障诊断（任务中断后查是不是网络问题）
  des.sh stall <轮次目录> [--warn 10] [--stop 25] [--json] [--record]
                                    # 停滞诊断：产物静默多久（0=SILENT/WARN，3=STALL）
  des.sh usage <estimate|record|set|show|ledger> ...   # token 用量统计
EOF
  exit "$code"
}

# 环节 → 交接文件名。requirement 在任务层，其余在轮次目录。
file_of() {
  case "$1" in
    requirement) echo "00-requirement.md" ;;
    recon)       echo "00-recon.md" ;;
    plan)        echo "01-plan.md" ;;
    impl)        echo "02-impl.md" ;;
    test)        echo "03-test.md" ;;
    accept)      echo "03-accept.md" ;;
    fixlist)     echo "01-fixlist.md" ;;
    *) return 1 ;;
  esac
}

# requirement 存在任务层（rN/ 之外），传入轮次目录时自动上跳一层。
# 这是唯一的位置差异，把它封装在这里，调用方不用记。
resolve_path() { # $1=环节 $2=目录
  local name; name=$(file_of "$1") || return 1
  local d=$2
  if [ "$1" = "requirement" ]; then
    # 若传的是 rN 目录，上跳到任务层
    case "$(basename "$d")" in
      r[0-9]*) d=$(dirname "$d") ;;
    esac
  fi
  echo "${d%/}/$name"
}

cmd_verify() {
  local quiet=0 stage="" dir=""
  # 参数顺序宽松：--quiet 可前可后，环节名与目录保持原有位置。
  local a
  for a in "$@"; do
    case "$a" in
      --quiet|-q) quiet=1 ;;
      *)
        if [ -z "$stage" ]; then stage=$a
        elif [ -z "$dir" ]; then dir=$a
        fi
        ;;
    esac
  done
  [ -n "$stage" ] && [ -n "$dir" ] || die_usage
  file_of "$stage" >/dev/null || {
    echo "错误：未知环节「$stage」" >&2
    echo "可用：requirement recon plan impl test accept" >&2
    exit 64
  }
  [ -d "$dir" ] || { echo "错误：目录不存在 $dir" >&2; exit 64; }

  # 幂等：同一份产物重复校验直接复用上次 PASS。只在静默模式读，
  # 人工排查（不带 --quiet）永远真跑。指纹含全部依赖，改一处即失效。
  local fp
  fp=$(verify_fingerprint "$dir")
  if [ "$quiet" -eq 1 ] && verify_cache_hit "$dir" "$stage" "$fp"; then
    echo "RESULT: PASS ($stage) [cached]"
    return 0
  fi

  local f; f=$(resolve_path "$stage" "$dir")

  # 先验存在，再验内容。顺序不能反：文件不存在时跑契约校验，
  # 报的会是「缺 xx 节」而不是「文件不存在」，误导排查方向。
  if [ "$quiet" -eq 1 ]; then
    bash "$REQUIRE" --quiet "$stage" "$f" || { record_impl_failure "$dir" "$stage"; exit 1; }
  else
    bash "$REQUIRE" "$stage" "$f" || { record_impl_failure "$dir" "$stage"; exit 1; }
  fi

  # requirement 的契约校验目标是任务目录（它内部自己定位文件）
  local target=$dir
  if [ "$stage" = "requirement" ]; then
    local d=$dir
    case "$(basename "$d")" in r[0-9]*) d=$(dirname "$d") ;; esac
    target=$d
  fi

  # check_contract.sh 自己会输出 RESULT 行，此处不重复打印，
  # 只把退出码翻译成统一结果。包装层不该产生第二个结论来源——
  # 两个来源一旦不一致，调用方就不知道该信哪个。
  if [ "$quiet" -eq 1 ]; then
    bash "$CONTRACT" --quiet "$stage" "$target"
  else
    bash "$CONTRACT" "$stage" "$target"
  fi
  local rc=$?
  if [ $rc -ne 0 ]; then
    # 契约不过就算一次派发失败。计数挂在这里而不是「派发前」，是因为
    # 只有校验才知道产物合不合格——它是流程里绕不过去的一步。
    record_impl_failure "$dir" "$stage"
    exit 1
  fi

  # 通过就清零：计数记的是「连续失败次数」，不是「累计重试次数」。
  # 不清零的话一个任务跑久了会攒够上限，后面完全正常的重试也会被误拦。
  attempt_reset "$dir" "impl"
  verify_cache_put "$dir" "$stage" "$fp"

  return 0
}

# 只读自检：给角色在交付前自己照镜子，不产生任何流程后果。
#
# 与 verify 的区别不是「宽松一点」，是身份不同：
#   verify   = 门禁，FAIL 记一次派发失败，PASS 清零计数并写缓存
#   precheck = 镜子，只照出哪里不合格，不写计数、不写缓存、不改产物
# 方案器自检失败两轮不该消耗执行器的 3 次重试额度，所以必须独立路径，
# 不能是「verify 加个 flag」——那条路上挂满了计数与缓存的副作用。
cmd_precheck() { # $1=环节 $2=轮次目录
  local stage="" dir="" a
  for a in "$@"; do
    case "$a" in
      --quiet|-q) ;;   # 自检永远给足明细，忽略静默参数
      *)
        if [ -z "$stage" ]; then stage=$a
        elif [ -z "$dir" ]; then dir=$a
        fi ;;
    esac
  done
  [ -n "$stage" ] && [ -n "$dir" ] || die_usage
  file_of "$stage" >/dev/null || {
    echo "错误：未知环节「$stage」" >&2
    echo "可用：requirement recon plan impl test accept" >&2
    exit 64
  }
  [ -d "$dir" ] || { echo "错误：目录不存在 $dir" >&2; exit 64; }

  local f; f=$(resolve_path "$stage" "$dir")
  echo "PRECHECK: 自检 $stage（只读，不计入派发次数）"

  if [ ! -s "$f" ]; then
    echo "  [FAIL] 产物不存在或为空：$f"
    echo "PRECHECK: FAIL —— 先写出该文件再重跑"
    return 1
  fi

  local target=$dir
  if [ "$stage" = "requirement" ]; then
    local d=$dir
    case "$(basename "$d")" in r[0-9]*) d=$(dirname "$d") ;; esac
    target=$d
  fi

  # --quiet 在契约脚本里的语义正是需要的：PASS 只一行，FAIL 仍吐完整
  # 逐条明细 + 修复提示。自检要看的是「哪里不合格」，不是「哪条规则跑过了」。
  bash "$CONTRACT" --quiet "$stage" "$target"
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "PRECHECK: FAIL —— 按上面提示改 $f 后重跑（最多 2 轮）"
    return 1
  fi
  echo "PRECHECK: PASS —— 可以交付，主控会用 verify 再判一次"
  return 0
}

cmd_gate() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  local f="${dir%/}/03-test.md"
  [ -s "$f" ] || { echo "错误：测试报告不存在或为空 $f" >&2; record_impl_failure "$dir" "test"; exit 1; }

  local v
  v=$(awk '/^## 四、测试结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$f" \
      | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')

  case "$v" in
    PASS) echo "GATE: PASS —— 放行进入验收" ; attempt_reset "$dir" "impl" ; return 0 ;;
    FAIL) echo "GATE: FAIL —— 回执行器修，不许进验收" >&2 ; record_impl_failure "$dir" "test" ; return 1 ;;
    *)    echo "GATE: 无法判定 —— 测试报告缺结论或结论不合法" >&2 ; record_impl_failure "$dir" "test" ; return 1 ;;
  esac
}

cmd_verdict() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  local f="${dir%/}/03-accept.md"
  [ -s "$f" ] || { echo "错误：验收报告不存在或为空 $f" >&2; exit 1; }

  # 三个维度分开判（v2.1.0，问题清单 #1）：产物在（上面已查）、契约过不过、
  # 结论词是什么。旧版只认结论词——「契约 FAIL 但结论写 PASS」的任务会被
  # 判成交付（实测：plan 超限 6.5 倍的任务 verdict 输出 PASS）。
  # 复用契约而不是另写判据；CONTRACT_NO_LEDGER=1 让这次调用只判不埋点。
  local c_rc=0
  CONTRACT_NO_LEDGER=1 bash "$CONTRACT" --quiet accept "${dir%/}" >/dev/null 2>&1 || c_rc=$?

  local v
  v=$(awk '/^## 结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$f" \
      | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')

  # stdout 仍是单行终局判词（机器可捕），维度明细走 stderr。
  if [ "$c_rc" -ne 0 ]; then
    echo "FAIL"
    echo "verdict: FAIL —— 验收契约未通过（结论词：${v:-提取不到}）。明细：des.sh verify accept ${dir%/}" >&2
    return 0
  fi
  case "$v" in
    PASS|FAIL) echo "$v" ; return 0 ;;
    *) echo "错误：无法从 $f 提取结论" >&2 ; return 1 ;;
  esac
}

# 轮次静默分钟：与 stall.sh 同口径（*.md + .verified/.attempts 的最大 mtime）。
# 不直接调 stall.sh：status 是高频只读命令，为一行数字多起一个进程不值；
# 但口径必须一致，所以两处注释互相指认——**改一处就要改两处**。
round_silence() { # $1=轮次目录；输出分钟数，无产物输出 "-"
  local d=${1%/} f t max=0 now
  now=$(date +%s)
  for f in "$d"/*.md "$d/.verified" "$d/.attempts"; do
    [ -f "$f" ] || continue
    case "$f" in */04-usage.md) continue ;; esac
    t=$(stat -c %Y "$f" 2>/dev/null) || continue
    case "$t" in ''|*[!0-9]*) continue ;; esac
    [ "$t" -gt "$max" ] && max=$t
  done
  [ "$max" -eq 0 ] && { echo "-"; return; }
  echo $(( (now - max) / 60 ))
}

# 静默超过这个分钟数才在 status 里显示：默认不打扰，一旦出现就是
# 「该跑 des.sh stall 了」的信号。取值与 stall.sh 的 --warn 默认值保持一致。
STATUS_SILENCE_WARN=10

cmd_status() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  [ -d "$dir" ] || { echo "错误：目录不存在 $dir" >&2; exit 64; }

  echo "任务目录：$dir （车道：$(lane_of_task "$dir")）"

  # 产物状态探针（v2.1.0，问题清单 #1）：对每个存在的产物复跑契约（quiet +
  # 不埋点），输出分「存在 / 契约」两个维度。旧版只判存在性，但
  # 「r1 plan impl accept → PASS」的排版读起来就是「全通过」——语义与外观
  # 错位，比少一个检查更危险（实测：plan 契约 FAIL 的任务 status 显示全绿）。
  probe() { # $1=环节 $2=校验目标目录；输出 ":PASS" / ":FAIL" / ""（产物不存在）
    local stage=$1 target=$2 f
    f=$(resolve_path "$stage" "$target")
    [ -s "$f" ] || { printf ''; return; }
    if CONTRACT_NO_LEDGER=1 bash "$CONTRACT" --quiet "$stage" "$target" >/dev/null 2>&1; then
      printf '%s:PASS' "$stage"
    else
      printf '%s:FAIL' "$stage"
    fi
  }

  local req="${dir%/}/00-requirement.md"
  if [ -s "$req" ]; then
    local pr; pr=$(probe requirement "$dir")
    printf '  %-16s ✓ %s 字节，契约 %s\n' "00-requirement" "$(wc -c < "$req")" "${pr##*:}"
  else
    printf '  %-16s %s\n' "00-requirement" "— 缺失"
  fi

  local rounds=0 k
  for k in 1 2 3 4 5 6 7 8 9; do
    [ -d "${dir%/}/r$k" ] && rounds=$k || break
  done
  [ "$rounds" -eq 0 ] && { echo "  （尚无轮次目录）"; return 0; }

  echo "  轮次：共 $rounds 轮（格式：环节:契约结果；fixlist 无契约只示存在性）"
  for ((k = 1; k <= rounds; k++)); do
    local r="${dir%/}/r$k" line=""
    local label
    for label in recon plan impl test accept; do
      local p; p=$(probe "$label" "$r")
      [ -n "$p" ] && line="$line $p"
    done
    [ -s "$r/01-fixlist.md" ] && line="$line fixlist"
    local vd=""
    if [ -s "$r/03-accept.md" ]; then
      vd=$(awk '/^## 结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$r/03-accept.md" \
           | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')
      # 提取不到与提取到非法值都要显式标出：留空会让人误以为「这轮还没验」
      vd=" → 结论${vd:-不合法}"
    fi
    # 静默列只给**最后一轮**：历史轮次天然都很久没动，显示出来全是噪音，
    # 而「当前这轮是不是卡住了」才是这一列要回答的问题。
    # 已交付的轮次（结论 PASS）也不显示：一个做完的任务静默 599 分钟不是问题，
    # 把它打出来只会训练人忽略这一列。
    local sl=""
    if [ "$k" -eq "$rounds" ]; then
      case "$vd" in
        *结论PASS*) : ;;
        *)
          local sm; sm=$(round_silence "$r")
          if [ "$sm" != "-" ] && [ "$sm" -ge "$STATUS_SILENCE_WARN" ]; then
            sl="  ｜静默 ${sm} 分钟，跑 des.sh stall $r"
          fi
          ;;
      esac
    fi
    printf '  r%-3s %s%s%s\n' "$k" "${line:- （空）}" "$vd" "$sl"
  done
}

# 从某文件「六、外部取证」节里取字段值，委托 field_of.sh。
# 与 check_contract.sh 共用同一个提取实现——两处口径不一致的话，
# 会出现「契约说充分、衔接判定说不足」这种自相矛盾的状态，
# 而主控会按后者的输出行动，契约的红就成了纯噪音。
materials_of() { # $1=文件 $2=字段名
  bash "$HERE/field_of.sh" "$1" "六、外部取证" "$2" 2>/dev/null
}

# 读任务层 .lane（v2.0.0 三车道）。与 check_contract.sh 的 lane_of 同口径：
# 缺失/取值损坏一律按 full——历史任务没有本文件，行为必须与引入车道前一致。
# 这里没有走 field_of.sh：那个脚本解析的是「节内字段」（多写法兼容），
# .lane 是单文件单字段的字面取值，5 行可读，引跨脚本依赖反而重。
lane_of_task() { # $1=任务目录
  local f="${1%/}/.lane" v=""
  [ -f "$f" ] || { echo "full"; return; }
  v=$(grep -m1 -iE '^[[:space:]]*lane[[:space:]]*=' "$f" 2>/dev/null \
    | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r"\047')
  case "$v" in standard|full) echo "$v" ;; *) echo "full" ;; esac
}

# ---------- 三车道路由（v2.0.0）----------
#
# 输入是主控能判的四个事实，判定逻辑只在脚本里一份——阈值写进对话就会被
# 每轮重新理解一次，「这个任务算大算小」凭感觉定，迟早滑向「图省事全走快速道」。
# 只输出车道名（stdout，供 $(...) 捕获）与一句理由（stderr），不建目录、不写文件。
cmd_route() {
  local files="" config="" irrev="" req_lane="" hygiene="" why=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --files)        need_val --files "$#";        files=${2:-};  shift 2 ;;
      --config)       need_val --config "$#";       config=${2:-}; shift 2 ;;
      --irreversible) need_val --irreversible "$#"; irrev=${2:-};  shift 2 ;;
      --lane)         need_val --lane "$#";         req_lane=${2:-}; shift 2 ;;
      --hygiene)      need_val --hygiene "$#";      hygiene=${2:-}; shift 2 ;;
      --why)          need_val --why "$#";          why=${2:-};    shift 2 ;;
      *) echo "错误：未知参数 $1（可用 --files/--config/--irreversible/--lane/--hygiene/--why）" >&2; exit 64 ;;
    esac
  done
  # 四项必填：缺了任何一项，都是主控还没想清楚任务性质——
  # 机器判据不许缺省猜测，猜了等于把判定权悄悄还给感觉。
  # 拿不准就停下问用户，不许按「往严偏」的默认值猜（v2.7.0）。
  # --hygiene/--why（v2.8.0）：会话卫生判定塞进入口。理由见下面的长注释。
  local miss=""
  [ -n "$files" ] || miss="$miss --files"
  [ -n "$config" ] || miss="$miss --config"
  [ -n "$irrev" ] || miss="$miss --irreversible"
  [ -n "$hygiene" ] || miss="$miss --hygiene"
  [ -n "$why" ] || miss="$miss --why"
  [ -z "$miss" ] || { echo "错误：缺参数$miss（五项必填；拿不准就问用户，不许猜）" >&2; exit 64; }
  case "$files" in ''|*[!0-9]*)
    echo "错误：--files 必须是非负整数，实收「$files」" >&2; exit 64 ;;
  esac
  local v
  for v in "$config" "$irrev"; do
    case "$v" in yes|no) ;; *)
      echo "错误：开关参数只接受 yes/no，实收「$v」" >&2; exit 64 ;;
    esac
  done
  # --lane 是用户显式指定，可选；取值只接受三条车道名。
  if [ -n "$req_lane" ]; then
    case "$req_lane" in
      fast|standard|full) ;;
      *) echo "错误：--lane 只接受 fast/standard/full，实收「$req_lane」" >&2; exit 64 ;;
    esac
  fi
  # 会话卫生（v2.8.0）：把第 0.5 步的判定从「文档里写着」变成「不填开不了工」。
  # 来历：账本 3 条记录全是 keep、new 恒为 0——和 v2.7.0 之前标准道恒为 0 同一种病，
  # 判定写在文档里，第一步就没人用。理由必填：没有判据的「继续」和「新开」
  # 跟没判一样，只是给偷懒盖了个章。
  case "$hygiene" in
    new|keep) ;;
    *) echo "错误：--hygiene 只接受 new/keep，实收「$hygiene」（new=该新开会话，keep=沿用当前会话）" >&2; exit 64 ;;
  esac
  case "$why" in
    ''|无|略|同上|N/A|NA|-|--|待补|待定|TBD|暂无)
      echo "错误：--why 要写具体判据（实收「${why:-空}」）——例：「与上任务无共同文件；本会话已压缩 2 次」" >&2; exit 64 ;;
  esac

  # 判定顺序 = 优先级（v2.7.0 改动，来历见 pitfalls.md）：
  #   ① 不可逆 → full，这是安全底线，--lane 也不能覆盖；
  #   ② 用户显式 --lane → 直接用（喊 DES 等触发词已不再等于点名，不占这一档）；
  #   ③ 脚本按客观事实自判：config / files。
  # 阈值 [2,5] 为标准道甜点位（2026-12-01 用户拍板）。
  #
  # v2.6.0 起第二行输出 READ=<该车道要读的文档>。原因：SKILL.md 拆成
  # 入口 + 三条道之后，「该读哪本」全靠自觉就是软约束——主控可以不读
  # 车道文件照样开工，拆了等于没拆。把它挂在这里，读哪个文件由脚本判定，
  # 与「车道不由主控凭感觉定」是同一条原则：**凡是机器能判的，不交给自觉。**
  # 首行仍然是纯车道名，保持向后兼容（旧调用取 $(...) 仍拿到 fast/standard/full）。
  local lane reffile
  if [ "$irrev" = "yes" ]; then
    lane="full";      echo "route: 不可逆操作（删数据/改历史/发布/迁移）一律完整道，--lane 不可覆盖" >&2
  elif [ -n "$req_lane" ]; then
    lane="$req_lane"; echo "route: 用户显式指定 --lane $req_lane → 按指定车道" >&2
  elif [ "$config" = "yes" ]; then
    lane="full";      echo "route: 触及测试/构建/发布配置 → 完整道" >&2
  elif [ "$files" -ge 6 ]; then
    lane="full";      echo "route: 改动 $files 个文件 ≥ 6 → 完整道" >&2
  elif [ "$files" -ge 2 ]; then
    lane="standard";  echo "route: 改动 $files 个文件 ∈ [2,5]，可逆且不触配置 → 标准道" >&2
  else
    lane="fast";      echo "route: 改动 $files 个文件 ≤ 1，可逆且不触配置 → 快速道（直接改，完事 lane-log 记一行）" >&2
  fi
  case "$lane" in
    fast)     reffile="references/lane-fast.md" ;;
    standard) reffile="references/lane-standard.md" ;;
    *)        reffile="references/lane-full.md" ;;
  esac
  echo "$lane"
  echo "READ=$reffile"
  # 第三行回显卫生判定（v2.8.0）：route 阶段还没有任务目录，无法直接记账，
  # 但判定必须在这里落一次——第 0.5 步和第 0 步同时判，才不会「判完就忘」。
  # 记进账本要等 RUN 建好：des.sh hygiene <keep|new> <RUN|-> "<理由>"。
  echo "HYGIENE=$hygiene"
  printf 'route: 会话卫生 %s（理由：%s）→ 建好任务目录后执行 hygiene 记账\n' "$hygiene" "$why" >&2
  # 手册不存在就别让主控白跑一趟：它会照路径去读，读不到时无法区分
  # 「文件没了」和「自己读错了路径」，两种情况的处置完全不同。
  # 这里直接把话说清，退出码非 0，让问题停在路由阶段。
  local skillroot; skillroot=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
  if [ ! -s "$skillroot/$reffile" ]; then
    printf 'ERROR: 车道手册缺失：%s\n' "$skillroot/$reffile" >&2
    printf '       拆分后三个手册必须齐全（lane-fast/lane-standard/lane-full）\n' >&2
    exit 65
  fi
}

# ---------- 车道账本（v2.0.0）----------
# 一行一任务，三条车道都记（fast 完事记、standard/full 收尾记）。
# 它回答「三条车道的真实分布与结论是什么」——阈值该收紧还是放宽，
# 一个月后看这张表校准，不靠感觉。
lane_ledger_path() { echo "${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/.lane-ledger.tsv"; }

# ---------- 派发凭证（v2.11.0）----------
#
# 治的病：`02-impl.md` 里没有任何派发身份，「返工是另一个人做的」只靠
# `lane-full.md` 的提示词约定。实测 esa-vocab-crossbook-daily 的 r2/r3 impl
# 里已出现「验收器 / 03-accept」措辞——执行器读过上一轮验收报告，隔离事实上失效。
#
# **记账权在派发侧，不在执行器**。这是本项的关键，也是 v4.1 设计被推翻的原因：
# 若让执行器在 header 自填 dispatch-id，那就是与病因同型的「自报字段、无人核对」
# ——它随手写个不同前缀就绕过了「强制重新派发」，还会产出「已重新派发」的假绿。
# 事实的提供方不能是被检验的那一方。
#
# 账本位置：`runs/` 根下（**任务目录之外**）。执行器想改它，得越界到引擎自有区，
# 那是另一个性质的违规，且账本带时间戳、只追加。
#
# 格式：`d-<会话id8位>-r<轮次>-<角色>`，例 `d-19b169d2-r2-impl`。
# 比随机串好：能直接追到「哪个会话的第几轮派了谁」，出问题时不用另查表。
dispatch_ledger_path() { echo "${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/.dispatch-ledger.tsv"; }

cmd_dispatch() { # $1=轮次目录 [--role impl|test] [--session <id>]
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  shift
  [ -d "$dir" ] || { echo "错误：轮次目录不存在 $dir" >&2; exit 64; }
  local role="" session=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --role) need_val "$1" $#; role=${2:-}; shift 2 ;;
      --session) need_val "$1" $#; session=${2:-}; shift 2 ;;
      *) echo "错误：未知参数「$1」" >&2; exit 64 ;;
    esac
  done
  case "$role" in impl|test|accept|plan) ;; *)
    echo "错误：--role 只接受 impl/test/accept/plan，实收「$role」" >&2; exit 64 ;;
  esac
  # 会话 id 必填：没有它就退化成随机串，「哪一轮是谁派的」这条线索就断了。
  [ -n "$session" ] || {
    echo "错误：--session 必填（主控会话 id，用于生成可追溯的 dispatch-id）" >&2; exit 64; }

  # 轮次号：目录名必须是 r<数字>。取不到就拒绝——用「当前时间」凑一个轮次号
  # 会让账本与任务结构脱钩，跨轮比对（返工是否换会话）就无从下手。
  local base round
  base=$(basename "${dir%/}")
  case "$base" in
    r[0-9]*) round=${base#r} ;;
    *) echo "错误：--轮次目录名必须是 r<数字>，实收「$base」" >&2; exit 64 ;;
  esac

  # 会话段：只取前 8 位有效字符，去掉非字母数字（UUID 里的 -），并统一小写，
  # 避免「同一会话因大小写/分隔符差异被当成两个会话」。
  local sess8
  sess8=$(printf '%s' "$session" | tr -cd 'A-Za-z0-9' | cut -c1-8 | tr 'A-Z' 'a-z')
  [ -n "$sess8" ] || { echo "错误：无法从 --session 提取有效字符「$session」" >&2; exit 64; }

  local id="d-${sess8}-r${round}-${role}"
  local f; f=$(dispatch_ledger_path)
  mkdir -p "$(dirname "$f")" 2>/dev/null

  # 幂等：同一轮同一角色重复调用返回同一 id、不重复记账。
  # 为什么必须幂等：主控可能因重试/重派调用两次，若每次都记一行，
  # 「返工会话是否不同」的比对会被同一条派发的重复行污染。
  # 轮次目录按相对 runs/ 的路径记（绝对路径含用户名，换机器后不可比）。
  local rel; rel=$(printf '%s' "${dir%/}" | sed "s|^${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/||")
  if [ -s "$f" ]; then
    local exist
    exist=$(awk -F'\t' -v r="$rel" -v ro="$role" '$2==r && $4==ro {print $3; exit}' "$f" 2>/dev/null)
    if [ -n "$exist" ]; then
      echo "$exist"
      return 0
    fi
  else
    printf '时间\t轮次目录\tdispatch-id\t角色\n' > "$f" 2>/dev/null \
      || { echo "错误：无法创建派发账本 $f" >&2; exit 1; }
  fi

  rel=$(printf '%s' "$rel" | tr '\t\n' '  ')
  printf '%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rel" "$id" "$role" >> "$f" \
    || { echo "错误：无法写入派发账本 $f" >&2; exit 1; }
  echo "$id"
}

cmd_lane_log() {
  local lane=${1:-} task=${2:-} concl=${3:-} note=${4:-} rundir=${5:-}
  case "$lane" in fast|standard|full) ;; *)
    echo "错误：lane 只接受 fast/standard/full，实收「$lane」" >&2; exit 64 ;;
  esac
  [ -n "$task" ] || { echo "错误：任务名不能为空" >&2; exit 64; }
  case "$concl" in PASS|FAIL|ABORT) ;; *)
    echo "错误：结论只接受 PASS/FAIL/ABORT，实收「$concl」" >&2; exit 64 ;;
  esac
  local proj="-" root=""
  root=$(bash "$HERE/project_root.sh" 2>/dev/null) && proj=$(basename "$root")
  local f; f=$(lane_ledger_path)
  mkdir -p "$(dirname "$f")" 2>/dev/null
  # 第 7 列 run_dir（v2.11.0，C4）：账本记的是任务**显示名**，产物目录记的是 slug，
  # 实测 41 条账本 vs 41 个产物目录的**任务名交集为 0**
  # （`GH-ES-DEV-1202` vs `GH-ES-DEV-1202-vocab-rank-header`），
  # 两者无法交叉审计。补一列相对 runs/ 的路径，就能从账本直接跳到产物。
  # 旧行（本列出现前写入的）留空不追改：只追加不改旧行，是账本能当证据的前提。
  local hdr='时间\t项目\t任务\t车道\t结论\t备注\trun_dir'
  [ -s "$f" ] || printf "$hdr\n" > "$f" \
    || { echo "错误：无法创建账本 $f" >&2; exit 1; }
  # tab 与换行会毁掉 TSV 的列结构，记账前一律压平（与 gate_ledger.sh 同款处理）
  task=$(printf '%s' "$task" | tr '\t\n' '  ')
  note=$(printf '%s' "$note" | tr '\t\n' '  ')
  # run_dir 归一化成相对 runs/ 的路径：绝对路径含用户名，换机器后不可比。
  local rruns="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}"
  if [ -n "$rundir" ]; then
    rundir=$(printf '%s' "${rundir%/}" | sed "s|^${rruns}/||" | tr '\t\n' '  ')
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$proj" "$task" "$lane" "$concl" "$note" "${rundir:--}" >> "$f" \
    || { echo "错误：无法写入账本 $f" >&2; exit 1; }
  echo "已记账：$lane / $task / $concl${rundir:+ / $rundir}"
}

cmd_lane_stats() {
  local f; f=$(lane_ledger_path)
  [ -s "$f" ] || { echo "（车道账本尚无记录）"; return 0; }
  echo "车道账本：$f"
  awk -F'\t' 'NR>1 { n[$4]++; c[$4 SUBSEP $5]++ }
    END {
      printf "  %-10s %6s %6s %6s %6s\n", "车道", "总数", "PASS", "FAIL", "ABORT"
      for (g in n)
        printf "  %-10s %6d %6d %6d %6d\n", g, n[g], \
          c[g SUBSEP "PASS"]+0, c[g SUBSEP "FAIL"]+0, c[g SUBSEP "ABORT"]+0
    }' "$f"
}

# ---------- 会话卫生（v2.4.0）----------
# 回答「这件事该在当前会话里做，还是本该新开一个」。
# 判据写在 SKILL.md 第 0.5 步，这里只负责落盘：判定要读语义，脚本判不了；
# 但「判过没有」「判成什么」必须可统计，否则会重演车道账本长期只有 1 条 fast 的病历
# ——机制有了，没人第一步用它，等于没有。
hygiene_ledger_path() { echo "${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}/.hygiene-ledger.tsv"; }

cmd_hygiene() {
  local verdict=${1:-} rundir=${2:-} reason=${3:-}
  case "$verdict" in keep|new) ;; *)
    echo "错误：判定只接受 keep/new，实收「$verdict」" >&2; exit 64 ;;
  esac
  # 理由必填：没有判据的「继续」和「新开」跟没判一样，只是给偷懒盖了个章。
  [ -n "$reason" ] || {
    echo "错误：理由不能为空——写清哪条信号触发的（话题不相干 / 已压缩次数 / 同批文件）" >&2
    exit 64; }
  [ ${#reason} -le 200 ] || reason="${reason:0:200}…"
  local proj="-" root=""
  root=$(bash "$HERE/project_root.sh" 2>/dev/null) && proj=$(basename "$root")
  local task="-"
  if [ -n "$rundir" ] && [ "$rundir" != "-" ]; then
    [ -d "$rundir" ] || {
      echo "错误：任务目录不存在：$rundir（fast 道没有目录时传 -）" >&2; exit 64; }
    task=$(basename "${rundir%/}")
    printf '判定：%s\n理由：%s\n时间：%s\n' \
      "$verdict" "$reason" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$rundir/.hygiene" \
      || { echo "错误：无法写入 $rundir/.hygiene" >&2; exit 1; }
  fi
  local f; f=$(hygiene_ledger_path)
  mkdir -p "$(dirname "$f")" 2>/dev/null
  [ -s "$f" ] || printf '时间\t项目\t任务\t判定\t理由\n' > "$f" \
    || { echo "错误：无法创建账本 $f" >&2; exit 1; }
  # tab 与换行会毁掉 TSV 的列结构，记账前一律压平（与 lane-log 同款处理）
  task=$(printf '%s' "$task" | tr '\t\n' '  ')
  reason=$(printf '%s' "$reason" | tr '\t\n' '  ')
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$proj" "$task" "$verdict" "$reason" >> "$f" \
    || { echo "错误：无法写入账本 $f" >&2; exit 1; }
  case "$verdict" in
    keep) echo "会话卫生：继续（$task）" ;;
    new)  echo "会话卫生：建议新开（$task）——本任务仍在当前会话做完，不因此停下请示" ;;
  esac
}

cmd_hygiene_stats() {
  local f; f=$(hygiene_ledger_path)
  [ -s "$f" ] || { echo "（会话卫生账本尚无记录）"; return 0; }
  echo "会话卫生账本：$f"
  awk -F'\t' 'NR>1 { n[$4]++; t++ }
    END {
      printf "  %-8s %6s %8s\n", "判定", "次数", "占比"
      for (g in n) printf "  %-8s %6d %7.1f%%\n", g, n[g], n[g]*100/t
      printf "  %-8s %6d\n", "合计", t
    }' "$f"
}

# 自动衔接判定器：输出下一步该派谁，主控照做即可，不必自己推理规则。
#
# 输出取值（v1.7.0 起，v2.1.0 增 broken）：
#   requirement    需求文档还没有
#   recon          派方案器（需求材料已确认充分）
#   plan           方案还没出
#   await-materials 材料不足，停下等用户决定补什么 / 换哪条路线
#   await-recon    方案器报「拆解不清」，停下等用户指认改动范围
#   await-user     方案自身声明需要用户拍板
#   impl           派执行器（首次实现、同轮重做都走它）
#   stop-impl-limit 同一轮执行器已连续失败到上限，停下交用户
#   broken         任务已有轮次产物但需求文档缺失，证据链断源，停下交用户
#   accept / rework / done / stop-limit   同旧版
#
# 三个 await-* 必须分开：处置方式不同，合并会让主控不知道该摘哪一段给用户。
# stop-impl-limit 与 stop-limit 也要分开：前者是「这一轮执行器反复写不对」，
# 后者是「验了 4 轮还是 FAIL」，前者修产物或修契约就能继续，后者要重新看需求。
#
# 为什么放进脚本：同一套「该进下一环了吗」的规则，如果写在对话里，
# 每轮都会被重新理解一次，且理解偏差没有任何东西能拦住。放进脚本后
# 判定只有一份实现，改写也只改一处。
#
# 只输出结论、不改任何文件——判定与执行严格分离。
# 标准道的衔接判定（v2.0.0）。与完整道的差别：
#   - 没有 recon/plan 环节：需求材料充分后直接派执行器（需求文档是唯一依据）
#   - 没有独立验收器：测试 PASS 即 done（格式与结论由 verify/gate 把住，
#     「五、完成前验证」由契约把住——防假绿的责任在契约层，不在另一个 agent）
#   - 没有返工轮：测试 FAIL 同轮重派执行器，attempts 上限与完整道一致（3 次）
cmd_next_standard() {
  local dir=$1
  if [ ! -s "$dir/00-requirement.md" ]; then
    echo "requirement"
    return 0
  fi
  # 材料停点与完整道同口径：材料不够时任何实现都是猜。
  if [ "$(materials_of "$dir/00-requirement.md" "材料充分性")" = "不足" ]; then
    echo "await-materials"
    return 0
  fi
  local r="$dir/r1" need_impl=0
  if [ ! -d "$r" ] || [ ! -s "$r/02-impl.md" ] || [ ! -s "$r/03-test.md" ]; then
    need_impl=1
  else
    local tv
    tv=$(awk '/^## 四、测试结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$r/03-test.md" \
        | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')
    [ "$tv" != "PASS" ] && need_impl=1
  fi
  if [ "$need_impl" -eq 1 ]; then
    if [ "$(attempt_get "$r" impl)" -ge "$MAX_IMPL_ATTEMPTS" ]; then
      echo "stop-impl-limit"
      return 0
    fi
    echo "impl"
    return 0
  fi
  echo "done"
}

cmd_next() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  [ -d "$dir" ] || { echo "错误：目录不存在 $dir" >&2; exit 64; }

  dir=$(cd "$dir" && pwd -P)

  # 车道分流（v2.0.0）：标准道走简化链，完整道与历史任务（无 .lane）走原链。
  if [ "$(lane_of_task "$dir")" = "standard" ]; then
    cmd_next_standard "$dir"
    return $?
  fi

  # ---------- 完整道：从后往前判（v2.1.0，问题清单 #2）----------
  # 旧版从前往后短路：需求文件一缺就输出 requirement——已上线的任务会被判回
  # 起点，主控照做就会重跑需求分析、搅乱历史证据。新版先判「是否已完成」，
  # 再沿链从后往前找断点，最后才回落到需求。
  local n=0 k
  for k in 1 2 3 4 5 6 7 8 9; do
    [ -d "$dir/r$k" ] && n=$k || break
  done

  # 需求缺失但轮次已有产物 → 显式异常，绝不静默回退。
  if [ "$n" -gt 0 ] && [ ! -s "$dir/00-requirement.md" ]; then
    echo "broken"
    echo "next: 异常 —— 任务已有 $n 轮产物但 00-requirement.md 缺失，证据链断在源头。" >&2
    echo "      请人工确认：恢复需求文档，或确认任务已结束后归档。" >&2
    return 0
  fi

  if [ "$n" -eq 0 ]; then
    # 无轮次：需求在 → 派方案器（材料不足先停）；需求缺 → 从需求做起
    if [ ! -s "$dir/00-requirement.md" ]; then
      echo "requirement"
      return 0
    fi
    if [ "$(materials_of "$dir/00-requirement.md" "材料充分性")" = "不足" ]; then
      echo "await-materials"
      return 0
    fi
    echo "recon"
    return 0
  fi

  # 需求材料停点（与 v1.6.0 同语义）：材料不足时任何下游动作都没意义。
  if [ "$(materials_of "$dir/00-requirement.md" "材料充分性")" = "不足" ]; then
    echo "await-materials"
    return 0
  fi

  local r="$dir/r$n"

  # 1) 验收报告在 → 按结论分支（最先判：已完成任务的出口）
  if [ -s "$r/03-accept.md" ]; then
    local av
    av=$(awk '/^## 结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$r/03-accept.md" \
        | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')
    case "$av" in
      PASS)
        # done 前复用契约（问题清单 #1）：结论词 PASS 但契约 FAIL 不算完成。
        # 只判不埋点（诊断复用）。
        if CONTRACT_NO_LEDGER=1 bash "$CONTRACT" --quiet accept "$r" >/dev/null 2>&1; then
          # 跨轮检查（P1-1，2026-12-17）：末轮绿不代表整个任务绿。
          #
          # 实测复现：造 r1/r2 契约红（线上 rc=1 判 PASS，即 B 案形态）+ r3 干净绿，
          # 旧版 `next` 直接回 `done` —— 前两轮「用 PASS 掩盖没验」被彻底遗忘。
          # 根因：只读 $r（末轮），而 status 是逐轮复跑契约的，同一个问题两份实现两个结论。
          #
          # 边界（这个边界是被真实数据定出来的，不是拍脑袋）：
          #   · 历史轮**结论 FAIL** → 正常返工，不拦。8 个多轮任务里历史轮共 10 个 FAIL，
          #     全拦会把正常返工流程判成未完成。
          #   · 历史轮**结论 PASS 且契约绿** → 正常，不拦。
          #   · 历史轮**结论 PASS 但契约红** → **拦**。这是「当时报了绿、其实没过」，
          #     正是 C1 要消灭的静默降级；它的绿是假的，不能作为已完成的依据。
          # 实测影响面：当前 41 个任务里命中 3 个，全部由 C1 新规则翻出（改前它们是真绿）。
          local bad_hist="" kk
          for kk in $(seq 1 $((n - 1))); do
            local rr_dir="$dir/r$kk"
            [ -s "$rr_dir/03-accept.md" ] || continue
            local hv
            hv=$(awk '/^## 结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$rr_dir/03-accept.md" \
                | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')
            [ "$hv" = "PASS" ] || continue     # FAIL 是正常返工，放行
            if ! CONTRACT_NO_LEDGER=1 bash "$CONTRACT" --quiet accept "$rr_dir" >/dev/null 2>&1; then
              bad_hist="$bad_hist r$kk"
            fi
          done
          if [ -n "$bad_hist" ]; then
            # 打回验收器：历史轮的绿是假的，要么补齐判定，要么改写结论。
            # 不判 rework：返工是修代码，这里要修的是**报告**，不是代码。
            echo "accept"
            echo "next: 注意 —— 历史轮次$bad_hist 结论写 PASS 但契约不过（绿是假的）。" >&2
            echo "      末轮 r$n 虽已通过，但前几轮的「PASS」没有任何证据支撑。" >&2
            echo "      处理：补齐这些轮的判定证据，或把结论改成如实的 FAIL/BLOCKED；" >&2
            echo "      只改末轮不改历史 = 用最后一轮的好成绩掩盖前面的空转。" >&2
            return 0
          fi
          echo "done"
        else
          echo "accept"   # 契约不过 → 打回验收器重写，不猜
        fi
        return 0
        ;;
      FAIL)
        [ "$n" -ge 4 ] && echo "stop-limit" || echo "rework"
        return 0
        ;;
      *)
        echo "accept"     # 结论非法 → 打回验收器重写，不猜
        return 0
        ;;
    esac
  fi

  # 2) 测试报告在 → PASS 派验收器；FAIL/提取不到 → 同轮重派执行器（带上限）
  if [ -s "$r/03-test.md" ]; then
    local tv
    tv=$(awk '/^## 四、测试结论/{f=1;next} f&&/^## /{exit} f&&NF{print;exit}' "$r/03-test.md" \
        | sed -E 's/[*`_]//g' | grep -oiE '\b(PASS|FAIL)\b' | head -1 | tr 'a-z' 'A-Z')
    if [ "$tv" = "PASS" ]; then
      echo "accept"
      return 0
    fi
    if [ "$(attempt_get "$r" impl)" -ge "$MAX_IMPL_ATTEMPTS" ]; then
      echo "stop-impl-limit"
      return 0
    fi
    echo "impl"
    return 0
  fi

  # 3) impl 在、test 缺 → 派执行器补测试（带上限）
  if [ -s "$r/02-impl.md" ]; then
    if [ "$(attempt_get "$r" impl)" -ge "$MAX_IMPL_ATTEMPTS" ]; then
      echo "stop-impl-limit"
      return 0
    fi
    echo "impl"
    return 0
  fi

  # 4) plan 沿链在（本轮或历史轮）→ 派执行器。
  #    「需用户决策」停点保持 v1.6.0 语义：方案自己声明要拍板就停下。
  local plan="" j
  if [ -s "$r/01-plan.md" ]; then
    plan="$r/01-plan.md"
  else
    for ((j = n - 1; j >= 1; j--)); do
      [ -s "$dir/r$j/01-plan.md" ] && { plan="$dir/r$j/01-plan.md"; break; }
    done
  fi
  if [ -n "$plan" ]; then
    if awk '/^## 七、/{f=1;next} f&&/^## /{exit} f' "$plan" \
       | grep -qE '需用户决策[[:space:]]*[：:][[:space:]]*(是|需要|需要拍板)'; then
      echo "await-user"
      return 0
    fi
    if [ "$(attempt_get "$r" impl)" -ge "$MAX_IMPL_ATTEMPTS" ]; then
      echo "stop-impl-limit"
      return 0
    fi
    echo "impl"
    return 0
  fi

  # 5) recon 沿链在、plan 全链缺 → 派方案器补 plan。
  #    拆解不清/材料不足两个停点保持 v1.6.0 语义，且**排在输出 plan 之前**——
  #    实测过的错误顺序：先判 plan 缺失会输出 plan，而方案器正是因为没有材料
  #    才没写 plan，于是主控继续催，门禁形同虚设（红线：新增判定必须排在其
  #    产物存在性判定之前）。
  #    注意 recon 也沿链：返工轮（r2+）通常不带 recon，只在方案被推翻时重出。
  local recon=""
  if [ -s "$r/00-recon.md" ]; then
    recon="$r/00-recon.md"
  else
    for ((j = n - 1; j >= 1; j--)); do
      [ -s "$dir/r$j/00-recon.md" ] && { recon="$dir/r$j/00-recon.md"; break; }
    done
  fi
  if [ -n "$recon" ]; then
    if [ "$(materials_of "$recon" "拆解清晰度")" = "不清晰" ]; then
      echo "await-recon"
      return 0
    fi
    if [ "$(materials_of "$recon" "材料充分性")" = "不足" ]; then
      echo "await-materials"
      return 0
    fi
    echo "plan"
    return 0
  fi

  # 6) 需求在、recon 全链缺 → 派方案器做调研
  echo "recon"
}

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in
  verify)  cmd_verify  "$@" ;;
  precheck) cmd_precheck "$@" ;;
  gate)    cmd_gate    "$@" ;;
  verdict) cmd_verdict "$@" ;;
  status)  cmd_status  "$@" ;;
  next)    cmd_next    "$@" ;;
  route)      cmd_route      "$@" ;;
  lane-log)   cmd_lane_log   "$@" ;;
  dispatch)   cmd_dispatch   "$@" ;;
  lane-stats) cmd_lane_stats "$@" ;;
  hygiene)       cmd_hygiene       "$@" ;;
  hygiene-stats) cmd_hygiene_stats "$@" ;;
  attempts)
    d=${1:-}; [ -n "$d" ] || die_usage
    [ -d "$d" ] || { echo "错误：目录不存在 $d" >&2; exit 64; }
    n=$(attempt_get "$d" impl)
    echo "本轮执行器失败次数：$n / 上限 $MAX_IMPL_ATTEMPTS"
    [ "$n" -ge "$MAX_IMPL_ATTEMPTS" ] && echo "已达上限：next 会返回 stop-impl-limit，不再自动派发"
    exit 0
    ;;
  reset-attempts)
    d=${1:-}; [ -n "$d" ] || die_usage
    [ -d "$d" ] || { echo "错误：目录不存在 $d" >&2; exit 64; }
    attempt_reset "$d" impl
    echo "已清零：$d/.attempts"
    exit 0
    ;;
  # usage 全部转发给 usage.sh，本层不加任何逻辑——
  # 统计公式只应有一份实现，包装层一旦自己也算，就会出现两个不一致的数字。
  usage)   exec bash "$USAGE" "$@" ;;
  # netcheck 是故障诊断，不是前置门禁：只在任务中断后查「刚才是不是网络问题」。
  # 不做成派发前探活的原因见 netcheck.sh 头部（慢 6 秒 + TLS 误判）。
  netcheck) exec bash "$HERE/netcheck.sh" "$@" ;;
  # stall 同样转发：它是只读诊断，判定逻辑只在 stall.sh 一份实现。
  # 包装层不自己算静默分钟——status 里那列是「同一个口径的轻量复刻」，
  # 两边算出的分钟数必须一致，改动时两处一起改（注释已互相指认）。
  stall) exec bash "$HERE/stall.sh" "$@" ;;
  # gate-ledger 同理，转发给 gate_ledger.sh。
  # 这个名字容易和上面的 gate 混：gate 是「测试结论门禁」，本命令是「门禁埋点账本」。
  gate-ledger) exec bash "$HERE/gate_ledger.sh" "$@" ;;
  -h|--help|help) usage 0 ;;
  *) echo "错误：未知子命令「$CMD」" >&2; usage ;;
esac
