#!/usr/bin/env bash
# 任务级 token 用量统计：开始时估算区间，结束时折算记账，实测值可回填覆盖。
#
# 口径分两层，不要混着说：
#
#   ① 折算 token（estimate / record）
#      本机拿不到每请求的 token 明细，所以按「调用次数 × 平均上下文」公式折算。
#      口径明确标注为「折算，非实测」。用途是**趋势可比**，不是精确成本。
#
#   ② 实测积分（measure，v2.5.0 起）
#      账单口径在 workbuddy.db 的 session_usage.credit_json 里**是现成的**：
#      一个 key = 一次请求，value = 那一次扣的积分。合计即该会话真实成本。
#      旧注释曾说「只有 used 与 credit_json，无 token」——观察对，结论错：
#      不需要 token，积分本身就是成本，而且能直接和账单对账。
#
#      为什么之前没接：以为要 token 才能算钱。实际积分是更上游、更准的口径。
#      实测样本 44 个 trace 缓存命中率 98.4%、输入:输出 = 252:1，
#      名义 token 是真实成本的 51.6 倍——只报名义值会严重高估。
#
# 用法：
#   usage.sh estimate <任务目录>        # 任务开始时：按 plan 改动面估算区间，写 04-usage.md
#   usage.sh record   <任务目录>        # 任务结束时：按实际轮次与产物折算，追加全局账本
#   usage.sh measure  <任务目录> [sid]  # 读 workbuddy.db 取真实积分（无 sid 时用 .session 绑定）
#   usage.sh bind     <任务目录> <sid>  # 把任务绑到会话 id，写入任务层 .session
#   usage.sh set      <任务目录> <数字> # 回填实测 token（覆盖折算值作为准数）
#   usage.sh show     <任务目录>        # 打印 04-usage.md
#   usage.sh ledger                     # 打印全局账本
#
# 退出码：0 成功；1 无实测数据（NO-DATA）；2 用法错误；64 参数非法；65 缺少前置产物
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SKILL=$(cd "$HERE/.." && pwd -P)

runs_root="${WORKBUDDY_RUNS_ROOT:-$HOME/.workbuddy/runs}"
LEDGER="$runs_root/.usage-ledger.tsv"

# ============================================================
# 模型系数 —— 唯一来源，改这里，不要散落到别处
# ============================================================
#
# 口径说明（很重要，不然数字没法解读）：
#   agent 循环里每一轮工具调用都要把「当前上下文」重发一遍，计费按累计求和。
#   所以一个任务的 token 量级是「调用次数 × 平均上下文」，落在百万级很正常，
#   这不是内容有多少，而是重发次数带来的。下面的系数就按这个口径定。
#
# 1 token ≈ 3 字节（中文 UTF-8 3 字节/字，约 1 字/token；混代码块后偏保守）
BYTES_PER_TOKEN=3

# 单轮（rN）调用次数：主控 + 方案器 + 执行器 + 验收器 四处之和。
#   主控 12–20（建目录、6 次校验、next、读产物）
#   方案器 8–15  执行器 15–30（写码 + 跑测试）  验收器 10–15（复跑 + 逐条判定）
# 校准参考点：traces 里一次 198 次调用 / 33.8M 输入 token 的会话，
# 平均每次 171k——那含极长对话，属上限侧；普通 DES 任务平均在 35–70k。
BASE_CALLS_LOW=40
BASE_CALLS_HIGH=80

# 每个改动文件约多 3 次调用（读 / 改 / 自测）
CALLS_PER_FILE=3

# 每条验收项约多 2 次调用（跑命令 + 记录输出）
CALLS_PER_ITEM=2

# 平均上下文规模（token）：低估值取「刚开始干活」，高估值取「上下文攒满」
#
# 校准依据（本机 traces 里 51 个含真实 modelInfo 的会话，非估算）：
#   平均每次调用的输入 token 落在 87k–125k（17 次调用 / 1.48M；35 次 / 4.4M）
#   子 agent 从固定开销 ≈13k 起步，读代码库后涨到 60–100k，均值约 40k
#   主控跨整个任务累积更久，均值更高——所以区间给得宽，不假装精确
CTX_LOW=35000
CTX_HIGH=70000

# 缓存命中率（百分比）：本机 51 个真实会话实测均值 98.7%，最低 87.8%。
# 这个数字决定「名义 token」与「真实计费」差一个量级——DES 每轮重发同样的
# 固定开销，几乎全部命中缓存。只看名义 token 会严重高估成本。
CACHE_HIT_PCT=98

# 返工轮成本系数（百分比）：不重跑方案器，且 fixlist 短、上下文起点低，
# 约为首轮的 60%。直接把单轮 × 轮次会把上限抬得虚高（4 轮线性算是 4 倍，
# 实际通常 2.8 倍左右）。
REWORK_PCT=60

# 轮次上限（与 SKILL.md「最多 4 轮」一致）
MAX_ROUNDS=4

# ============================================================

die_usage() { echo "用法: usage.sh <estimate|record|set|show|ledger> ..." >&2; exit 2; }
die() { echo "ERROR: $*" >&2; exit 64; }

usage() {
  cat >&2 <<'EOF'
用法:
  usage.sh estimate <任务目录>         # 任务开始：估算 token 区间
  usage.sh record   <任务目录>         # 任务结束：折算并记账
  usage.sh measure  <任务目录> [sid]   # 读 workbuddy.db 取真实积分
  usage.sh bind     <任务目录> <sid>   # 绑定任务到会话 id（写 .session）
  usage.sh set      <任务目录> <数字>  # 回填实测 token
  usage.sh show     <任务目录>         # 打印 04-usage.md
  usage.sh ledger                      # 打印全局账本
EOF
  exit 2
}

# 从 04-usage.md 读已回填的实测值；没有则回空串。
#
# **不能用 `awk -F': *'`**：文件里写的是全角冒号「：」，ASCII 分隔符切不开，
# 于是永远读到空值，表现为「set 之后 record 又把实测值冲成未回填」。
# 用 sub() 显式按全角冒号截断才可靠。
read_measured() { # $1=文件
  local f=${1:-}
  [ -s "$f" ] || { echo ""; return; }
  awk '
    /^- 实测值：/ {
      v = $0
      sub(/^- 实测值：/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      print v; exit
    }
  ' "$f"
}
group() {
  echo "$1" | awk '{s=""; while (length($0)>3) { s=","substr($0,length($0)-2) s; $0=substr($0,1,length($0)-3) } print $0 s}'
}

# 固定开销：主控常驻上下文，与任务内容无关，每轮必付。
# requirement.md 计入是因为步骤 1 由主控读它组织提问。
fixed_bytes() {
  local t=0 f
  for f in SKILL.md references/requirement.md references/planner.md \
           references/executor.md references/tester.md references/acceptor.md; do
    [ -f "$SKILL/$f" ] && t=$((t + $(wc -c < "$SKILL/$f")))
  done
  echo "$t"
}

# 从 plan 的「四、改动边界」数需要动的文件：第二列含「必改」或「可能改」。
#
# 必须排除表头行：表头第二列写的是「必改/可能改/不改」这个**枚举说明**，
# 它同样命中 /必改|可能改/，会把文件数多数 1（实测多算 3 次调用 = 7.5 万 tk）。
# 判据：表头含 `/`（枚举值用斜杠连写），真实取值是单个词。
count_files() { # $1=plan 路径；无则回 0
  local p=${1:-}
  [ -n "$p" ] && [ -s "$p" ] || { echo 0; return; }
  awk -F'|' '
    /^## / { insec = ($0 ~ /^## 四、/) ; next }
    insec && NF >= 3 {
      col = $3
      gsub(/[[:space:]]/, "", col)
      if (col ~ /\//) next
      if (col ~ /必改|可能改/) n++
    }
    END { print n+0 }
  ' "$p"
}

# 从 plan 的「六、验收项清单」数行数：第一列是纯数字的表格行。
# plan 还没产出时（任务刚开始，步骤 1 之后），退回需求文档的「三、验收标准」——
# 那是方案器后续会展开的原始依据，条数通常一致，比直接给 0 有依据得多。
count_items() { # $1=plan 路径（可空） $2=任务目录（兜底用）
  local p=${1:-} dir=${2:-}
  local src="" sec=""
  if [ -n "$p" ] && [ -s "$p" ]; then
    src=$p; sec="六、"
  elif [ -n "$dir" ] && [ -s "$dir/00-requirement.md" ]; then
    src="$dir/00-requirement.md"; sec="三、"
  else
    echo 0; return
  fi
  awk -F'|' -v sec="$sec" '
    /^## / { insec = (index($0, "## " sec) == 1) ; next }
    insec && NF >= 2 {
      c = $2
      gsub(/[[:space:]]/, "", c)
      if (c ~ /^[0-9]+$/) n++
    }
    END { print n+0 }
  ' "$src"
}

# 实际轮次数：数 rN 目录，1..MAX_ROUNDS
count_rounds() { # $1=任务目录
  local d=$1 n=0 k
  for k in $(seq 1 "$MAX_ROUNDS"); do
    [ -d "$d/r$k" ] && n=$k || break
  done
  [ "$n" -gt 0 ] || n=1        # 还没建轮次目录也算 1 轮（正在跑第 1 轮）
  echo "$n"
}

# 产物字节总和：任务层 + 各轮次目录的 md
#
# 必须排除 04-usage.md 自身——它是本脚本写的，把它算进产物会让「产物越大、
# 折算越高」这条关系自我强化：记录一次涨一点，再记录又涨一点，数字越跑越偏。
artifact_bytes() { # $1=任务目录
  local d=$1 t=0
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    case "$(basename "$f")" in 04-usage.md) continue ;; esac
    t=$((t + $(wc -c < "$f")))
  done < <(find "$d" -maxdepth 2 -name '*.md' -type f 2>/dev/null)
  echo "$t"
}

# 找 plan：本轮没有就沿链回溯（与 ctx.sh 同一条不变式）
find_plan() { # $1=任务目录
  local d=$1 n k
  n=$(count_rounds "$d")
  [ -s "$d/r$n/01-plan.md" ] && { echo "$d/r$n/01-plan.md"; return; }
  for ((k = n - 1; k >= 1; k--)); do
    [ -s "$d/r$k/01-plan.md" ] && { echo "$d/r$k/01-plan.md"; return; }
  done
  echo ""
}

# 核心公式。所有子命令共用，保证「估算」与「折算」可比——
# 两者若用不同公式，账本里的偏差列就没有意义。
#
#   单轮调用数 = 基础 + 文件数 × 3 + 验收项数 × 2
#   单轮 token = 调用数 × 平均上下文
#   多轮 token = 首轮 + 后续轮 × 60%
#   总 token   = 多轮 + 固定开销 / 字节每 token × 轮次
#
# 固定开销按轮次累加是对的：`SKILL.md` + 角色卡每轮都要重发给 agent，
# 不是只付一次。
calc() { # 入参用全局：FILES ITEMS ROUNDS；输出 "low high"
  local calls_low=$((BASE_CALLS_LOW + FILES * CALLS_PER_FILE + ITEMS * CALLS_PER_ITEM))
  local calls_high=$((BASE_CALLS_HIGH + FILES * CALLS_PER_FILE + ITEMS * CALLS_PER_ITEM))
  local fixed_tk=$((FIXED_BYTES / BYTES_PER_TOKEN))

  # 首轮全额，后续轮按系数打折
  local low high
  local first_low=$((calls_low * CTX_LOW))
  local first_high=$((calls_high * CTX_HIGH))
  local rest=$((ROUNDS - 1))
  low=$(awk -v a="$first_low" -v r="$rest" -v p="$REWORK_PCT" 'BEGIN{printf "%d", a*(1 + r*p/100)}')
  high=$(awk -v a="$first_high" -v r="$rest" -v p="$REWORK_PCT" 'BEGIN{printf "%d", a*(1 + r*p/100)}')

  low=$((low + fixed_tk * ROUNDS))
  high=$((high + fixed_tk * ROUNDS))
  echo "$low $high"
}

# 名义 token → 实际计费当量。
#
# 为什么要分开：DES 每轮把同样的 SKILL + 角色卡重发一遍，这部分几乎 100% 命中
# 缓存（实测 98.7%）。把名义值当成本去优化会得出错误结论——「压 3KB 文档」在
# 名义口径下看似省了很多，在计费口径下省的只是那 1.3% 的未缓存部分。
#
# 输出两个数：名义总量、等效全价 token（未缓存部分 + 输出）。
billable() { # $1=名义 token
  awk -v n="$1" -v c="$CACHE_HIT_PCT" 'BEGIN{printf "%d", n * (100-c) / 100}'
}

# ---------- 子命令 ----------

cmd_estimate() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  [ -d "$dir" ] || die "任务目录不存在：$dir"
  dir=$(cd "$dir" && pwd -P)

  local plan; plan=$(find_plan "$dir")
  local FILES ITEMS FIXED_BYTES
  FILES=$(count_files "$plan")
  ITEMS=$(count_items "$plan" "$dir")
  FIXED_BYTES=$(fixed_bytes)

  # 估算给两条线：乐观（1 轮跑完）与上限（4 轮），不假装能预知返工
  local ROUNDS=1 out_low out_high
  out_low=$(calc | cut -d' ' -f1)
  out_high=$(calc | cut -d' ' -f2)
  ROUNDS=$MAX_ROUNDS
  local cap_low cap_high
  cap_low=$(calc | cut -d' ' -f1)
  cap_high=$(calc | cut -d' ' -f2)

  local f="$dir/04-usage.md"
  # 已有估算就保留原文件里的实测段（record 可能先于 estimate 被调用过一次）
  local measured
  measured=$(read_measured "$f")
  [ -n "$measured" ] || measured="未回填"

  cat > "$f" <<EOF
# Token 用量：$(basename "$dir")

> **口径**：本文件为**折算值**，非实测。两项要分开看——
> - **名义 token**：每轮工具调用重发上下文的累计量，量级百万很正常
> - **等效全价 token**：其中未命中缓存的部分（实测命中率 ${CACHE_HIT_PCT}%），这才是成本主体
>
> 准确数字请从 UI 读取后回填：\`bash $SKILL/scripts/usage.sh set "$dir" <数字>\`

## 一、估算（任务开始）

| 项 | 值 |
|---|---|
| 固定开销 | $(group "$FIXED_BYTES") B ≈ $(group $((FIXED_BYTES / BYTES_PER_TOKEN))) tk |
| 改动文件数 | $FILES |
| 验收项数 | $ITEMS |
| 预估轮次 | 1（乐观）/ $MAX_ROUNDS（上限） |

| 情形 | 名义 token | 等效全价 |
|---|---|---|
| 单轮跑完 | $(group "$out_low") – $(group "$out_high") | $(group "$(billable "$out_low")") – $(group "$(billable "$out_high")") |
| 返工至 $MAX_ROUNDS 轮 | $(group "$cap_low") – $(group "$cap_high") | $(group "$(billable "$cap_low")") – $(group "$(billable "$cap_high")") |

## 二、折算（任务结束）

_尚未记录，任务完成后由 \`usage.sh record\` 填写。_

## 三、实测（人工回填）

- 实测值：$measured
- 偏差：_待实测值回填后计算_
EOF

  echo "估算已写入：$f"
  echo "  单轮：名义 $(group "$out_low") – $(group "$out_high") / 等效全价 $(group "$(billable "$out_low")") – $(group "$(billable "$out_high")")"
  echo "  $MAX_ROUNDS 轮上限：名义 $(group "$cap_low") – $(group "$cap_high") / 等效全价 $(group "$(billable "$cap_low")") – $(group "$(billable "$cap_high")")"
  echo "  （口径：折算，非实测；缓存命中率 ${CACHE_HIT_PCT}%）"
}

cmd_record() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  [ -d "$dir" ] || die "任务目录不存在：$dir"
  dir=$(cd "$dir" && pwd -P)

  local plan; plan=$(find_plan "$dir")
  local FILES ITEMS FIXED_BYTES ROUNDS
  FILES=$(count_files "$plan")
  ITEMS=$(count_items "$plan" "$dir")
  FIXED_BYTES=$(fixed_bytes)
  ROUNDS=$(count_rounds "$dir")

  local low high
  low=$(calc | cut -d' ' -f1)
  high=$(calc | cut -d' ' -f2)
  local mid=$(( (low + high) / 2 ))
  local art; art=$(artifact_bytes "$dir")

  local f="$dir/04-usage.md"
  # 保留已有的实测值：record 重跑不许把用户回填的数字冲掉
  local measured
  measured=$(read_measured "$f")
  [ -n "$measured" ] || measured="未回填"

  local dev="待回填后计算"
  case "$measured" in
    ''|'未回填') : ;;
    *[!0-9]*) : ;;
    *) [ "$mid" -gt 0 ] && dev="$(awk -v m="$measured" -v e="$mid" \
         'BEGIN{printf "%+.1f%%", 100*(m-e)/e}')（相对折算中位）" ;;
  esac

  # 估算段从旧文件里摘出来保留，不能整个覆盖——否则「开始时估多少」这个信息丢了，
  # 而估算与实际的偏差正是校准系数的唯一依据。
  local est_block=""
  if [ -s "$f" ]; then
    est_block=$(awk '/^## 一、估算/{f=1} /^## 二、折算/{f=0} f' "$f")
  fi
  [ -n "$est_block" ] || est_block="## 一、估算（任务开始）

_未记录（record 早于 estimate 调用）。_"

  cat > "$f" <<EOF
# Token 用量：$(basename "$dir")

> **口径**：本文件为**折算值**，非实测。两项要分开看——
> - **名义 token**：每轮工具调用重发上下文的累计量，量级百万很正常
> - **等效全价 token**：其中未命中缓存的部分（实测命中率 ${CACHE_HIT_PCT}%），这才是成本主体
>
> 准确数字请从 UI 读取后回填：\`bash $SKILL/scripts/usage.sh set "$dir" <数字>\`

$est_block

## 二、折算（任务结束）

| 项 | 值 |
|---|---|
| 实际轮次 | $ROUNDS |
| 改动文件数 | $FILES |
| 验收项数 | $ITEMS |
| 固定开销 | $(group "$FIXED_BYTES") B ≈ $(group $((FIXED_BYTES / BYTES_PER_TOKEN))) tk |
| 产物总字节 | $(group "$art") B |

| 口径 | 下限 | 中位 | 上限 |
|---|---|---|---|
| 名义 token | $(group "$low") | $(group "$mid") | $(group "$high") |
| 等效全价 | $(group "$(billable "$low")") | $(group "$(billable "$mid")") | $(group "$(billable "$high")") |

## 三、实测（人工回填）

- 实测值：$measured
- 偏差：$dev
EOF

  # 全局账本：一行一任务，便于跨任务看趋势与校准系数。
  #
  # 表头必须按**列数**校验，不能只看文件是否存在。字段升级过（v1.2.0 加了
  # 三列等效全价），老账本若原样沿用，新数据 12 列、老数据 9 列混在一张表里，
  # 列对齐全乱，而且看起来像「数值算错了」而不是「表结构变了」。
  # v2.5.0 起 13 列：末尾加「实测积分」（账单口径，由 measure 写入）。
  # 与「实测值」（token 口径）是两个东西，不能合并——差 50 倍。
  mkdir -p "$runs_root"
  local hdr='时间	项目	任务	轮次	名义下限	名义中位	名义上限	等效下限	等效中位	等效上限	实测值	偏差	实测积分'
  if [ ! -f "$LEDGER" ]; then
    printf '%s\n' "$hdr" > "$LEDGER"
  else
    local cur; cur=$(head -1 "$LEDGER" 2>/dev/null)
    if [ "$cur" != "$hdr" ]; then
      # 老格式迁移：9 列补等效三列，12 列补实测积分列，不丢已有历史
      local bak="$LEDGER.bak.$(date +%Y%m%d%H%M%S)"
      cp "$LEDGER" "$bak" 2>/dev/null || true
      local tmp; tmp=$(mktemp)
      # 每个分支必须 next，否则补完会继续落到末行 print，输出两遍。
      # 这种重复在肉眼看来只是「多一行」，很容易当成历史数据本来就有。
      awk -F'\t' -v OFS='\t' '
        NR==1 { next }
        NF == 9  { print $1,$2,$3,$4,$5,$6,$7,"","","",$8,$9,""; next }
        NF == 12 { print $0,""; next }
        NF == 13 { print; next }
        { print }
      ' "$LEDGER" > "$tmp"
      { printf '%s\n' "$hdr"; cat "$tmp"; } > "$LEDGER"
      rm -f "$tmp"
      echo "[提示] 账本表结构已升级（旧文件备份为 $(basename "$bak")）" >&2
    fi
  fi
  local proj; proj=$(basename "$(dirname "$dir")")
  local task; task=$(basename "$dir")

  # **必须先捞回实测积分，再删旧行**。
  # 顺序反了就会「record 重跑把积分冲成空」——旧行已删，ledger_credit_of
  # 再也找不到那个数，新行只能写空。这和 v1.2.0「set 之后 record 又把实测值
  # 冲掉」是同一类错误：写入路径与读取路径的时序没对齐。
  local keep_credit; keep_credit=$(ledger_credit_of "$proj" "$task")

  # **幂等**：同一任务重记时替换旧行，不追加。
  # 主控重试、或 record 在 done 与 stop-limit 两处都可能被调到时，追加会
  # 把同一任务记成好几行，账本一乱「跨任务看趋势」这个用途就废了。
  # 实测连跑 4 次 record 曾留下 4 行相同数据。
  if awk -F'\t' -v p="$proj" -v t="$task" '$2==p && $3==t{f=1} END{exit !f}' "$LEDGER"; then
    local tmp; tmp=$(mktemp)
    awk -F'\t' -v p="$proj" -v t="$task" '!($2==p && $3==t)' "$LEDGER" > "$tmp" && mv "$tmp" "$LEDGER"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date '+%Y-%m-%d %H:%M')" "$proj" "$task" "$ROUNDS" \
    "$low" "$mid" "$high" \
    "$(billable "$low")" "$(billable "$mid")" "$(billable "$high")" \
    "$measured" "$dev" "$keep_credit" >> "$LEDGER"

  echo "折算已记录：$f"
  echo "  $ROUNDS 轮  名义 $(group "$low") – $(group "$high")（中位 $(group "$mid")）"
  echo "           等效全价 $(group "$(billable "$low")") – $(group "$(billable "$high")")（中位 $(group "$(billable "$mid")")）"
  echo "  账本：$LEDGER"
}

cmd_set() {
  local dir=${1:-} val=${2:-}
  [ -n "$dir" ] && [ -n "$val" ] || die_usage
  [ -d "$dir" ] || die "任务目录不存在：$dir"
  case "$val" in
    ''|*[!0-9]*) die "实测值必须是纯数字（token 数），实际为「$val」" ;;
  esac
  dir=$(cd "$dir" && pwd -P)

  local f="$dir/04-usage.md"
  if [ -s "$f" ]; then
    # 从折算表取「名义 token」行的中位（第 3 列）。输出格式是表格后，
    # 原来按「- 取中位：」这种列表行解析的老写法会失效，改为按表定位。
    local mid
    mid=$(awk -F'|' '/^\| 名义 token/ {gsub(/[^0-9]/, "", $4); print $4; exit}' "$f")
    local dev="待折算后计算"
    if [ -n "$mid" ] && [ "$mid" -gt 0 ] 2>/dev/null; then
      dev=$(awk -v m="$val" -v e="$mid" 'BEGIN{printf "%+.1f%%", 100*(m-e)/e}')
    fi

    # 只替换实测值、偏差两行，估算与折算段原样保留——
    # 回填实测是为了校准系数，把估算段冲掉就失去了校准依据。
    local tmp; tmp=$(mktemp)
    awk -v v="$val" -v d="$dev" '
      /^- 实测值：/ { print "- 实测值：" v; next }
      /^- 偏差：/   { print "- 偏差：" d "（相对折算中位）"; next }
      { print }
    ' "$f" > "$tmp" && mv "$tmp" "$f"
  else
    printf '# Token 用量：%s\n\n## 三、实测（人工回填）\n\n- 实测值：%s\n- 偏差：待折算后计算\n' \
      "$(basename "$dir")" "$val" > "$f"
  fi

  # 账本同步：找到该任务的行，更新实测列（第 11）与偏差列（第 12）。
  # 列号改动时必须同步这里——record 与 set 用不同的列号写同一张表，
  # 一旦错位会出现「偏差算出来了却写在轮次列」这种既看不出来又致命的脏数据。
  local proj; proj=$(basename "$(dirname "$dir")")
  local task; task=$(basename "$dir")
  if [ -f "$LEDGER" ] && awk -F'\t' -v p="$proj" -v t="$task" '$2==p && $3==t{f=1} END{exit !f}' "$LEDGER"; then
    local tmp; tmp=$(mktemp)
    awk -F'\t' -v OFS='\t' -v p="$proj" -v t="$task" -v v="$val" '
      $2==p && $3==t && $6+0 > 0 { d=sprintf("%+.1f%%", 100*(v-$6)/$6); $11=v; $12=d }
      $2==p && $3==t && !($6+0 > 0) { $11=v }
      { print }
    ' "$LEDGER" > "$tmp" && mv "$tmp" "$LEDGER"
  fi

  echo "实测值已回填：$val tk"
  echo "  文件：$f"
}

cmd_show() {
  local dir=${1:-}
  [ -n "$dir" ] || die_usage
  local f="$dir/04-usage.md"
  [ -s "$f" ] || die "用量记录不存在：$f"
  cat "$f"
}

# ============================================================
# v2.5.0：真实积分。数据源 workbuddy.db 的 session_usage.credit_json
# ============================================================
#
# 为什么按 session_id 精确匹配、不按会话标题：
#   实测标题对不上——`add-rank` 那次任务的会话标题是 `GH-ES-DEV-1201`，
#   按标题模糊匹配会匹配不到、或匹配到别的会话。标题是人写的，会改，
#   且同一任务可能被拆分到多个会话；id 不会。
#
# 为什么绑定关系要落 .session 文件：
#   每次 measure 都让用户报 session_id 是不可接受的。绑一次、长期有效，
#   而且文件在任务目录里，prune/归档时跟着走，不依赖任何外部映射表。
#
# 为什么必须带 mode=ro：
#   workbuddy.db 是应用自己的库，并发写。以读写模式打开可能触发锁、
#   甚至污染数据。只读 URI 打开是唯一安全的姿势，且跑前跑后 sha256 必须一致。

DB_FILE="${WORKBUDDY_DB:-$HOME/.workbuddy/workbuddy.db}"

session_file() { echo "${1%/}/.session"; }

# record 重跑时保留已测到的积分：record 会先删旧行再写新行，
# 若不捞回第 13 列，一次无心的 record 重跑就把实测积分冲成空——
# 和 v1.2.0 那次「set 之后 record 又把实测值冲掉」是同一个坑。
ledger_credit_of() { # $1=项目 $2=任务
  [ -s "$LEDGER" ] || { echo ""; return; }
  awk -F'\t' -v p="$1" -v t="$2" '$2==p && $3==t && NF>=13 { print $13; exit }' "$LEDGER"
}

# 只读地取一个会话的真实积分，输出「积分<TAB>请求数<TAB>最后更新时间(epoch ms)」。
# 查不到输出空串。绝不创建文件、绝不写库。
db_credits() { # $1=session_id
  local sid=${1:-}
  [ -n "$sid" ] || return 0
  [ -f "$DB_FILE" ] || return 0
  command -v python >/dev/null 2>&1 || return 0
  python - "$DB_FILE" "$sid" <<'PY' 2>/dev/null
import json, sqlite3, sys
db, sid = sys.argv[1], sys.argv[2]
try:
    c = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    row = c.execute(
        "select credit_json, updated_at from session_usage where session_id=?", (sid,)
    ).fetchone()
    c.close()
except Exception:
    sys.exit(0)
if not row or not row[0]:
    sys.exit(0)
try:
    d = json.loads(row[0]) or {}
except Exception:
    sys.exit(0)
vals = []
for v in d.values():
    try:
        vals.append(float(v))
    except (TypeError, ValueError):
        pass
if not vals:
    sys.exit(0)
print(f"{sum(vals):.2f}\t{len(vals)}\t{row[1] or 0}")
PY
}

cmd_bind() {
  local dir=${1:-} sid=${2:-}
  [ -n "$dir" ] && [ -n "$sid" ] || die_usage
  [ -d "$dir" ] || die "任务目录不存在：$dir"
  # session_id 必须是标准 UUID。非 UUID 一律拒，避免把标题、路径之类
  # 误当 id 写进 .session，之后 measure 永远 NO-DATA 却看不出原因。
  case "$sid" in
    [0-9a-fA-F]*-[0-9a-fA-F]*-[0-9a-fA-F]*-[0-9a-fA-F]*-[0-9a-fA-F]*) : ;;
    *) die "session_id 必须是 UUID 形式，实际为「$sid」" ;;
  esac
  dir=$(cd "$dir" && pwd -P)

  # 先验证这个 id 在库里真有数据，再落盘。绑一个不存在的 id 等于把
  # 任务永久标成「有会话但没数据」，比不绑更难排查。
  local got; got=$(db_credits "$sid")
  if [ -z "$got" ]; then
    printf 'ERROR: 库里查不到该会话的计费数据：%s\n' "$sid" >&2
    printf '       可能原因：会话太新尚未落库 / id 写错 / 该会话没有请求\n' >&2
    exit 1
  fi

  printf '%s\n' "$sid" > "$(session_file "$dir")"
  echo "已绑定：$(basename "$dir") → $sid"
  echo "  当前累计 $(echo "$got" | cut -f1) 积分 / $(echo "$got" | cut -f2) 次请求"
}

cmd_measure() {
  local dir=${1:-} sid=${2:-}
  [ -n "$dir" ] || die_usage
  [ -d "$dir" ] || die "任务目录不存在：$dir"
  dir=$(cd "$dir" && pwd -P)

  if [ -z "$sid" ]; then
    local sf; sf=$(session_file "$dir")
    [ -s "$sf" ] || {
      printf 'ERROR: 该任务未绑定会话，也没有给 session_id。\n' >&2
      printf '  先绑定：usage.sh bind %s <session_id>\n' "$dir" >&2
      exit 1
    }
    sid=$(head -1 "$sf" | tr -d '\r\n ')
  fi

  local got; got=$(db_credits "$sid")
  if [ -z "$got" ]; then
    # NO-DATA 必须退出码非 0 且**不写任何文件**——静默当成 0 积分会被
    # 读成「这个任务几乎不花钱」，是最危险的一种假绿。
    printf 'NO-DATA: 会话 %s 在 %s 里没有计费记录\n' "$sid" "$DB_FILE" >&2
    exit 1
  fi

  local credit calls updated
  credit=$(echo "$got" | cut -f1)
  calls=$(echo "$got" | cut -f2)
  updated=$(echo "$got" | cut -f3)

  local when="-"
  case "$updated" in
    ''|*[!0-9]*) : ;;
    *) when=$(date -d "@$((updated / 1000))" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "-") ;;
  esac

  local f="$dir/04-usage.md"
  if [ -s "$f" ]; then
    local tmp; tmp=$(mktemp)
    awk -v c="$credit" -v n="$calls" -v s="$sid" -v w="$when" '
      /^- 实测积分：/      { print "- 实测积分：" c "（" n " 次请求，会话 " s "，更新于 " w "）"; next }
      /^- 偏差（积分）：/  { print "- 偏差（积分）：见账本"; next }
      { print }
    ' "$f" > "$tmp" && mv "$tmp" "$f"
    # 没有「实测积分」行（老账）就补在「三、实测」段末尾
    if ! grep -q '^- 实测积分：' "$f" 2>/dev/null; then
      printf '\n- 实测积分：%s（%s 次请求，会话 %s，更新于 %s）\n' \
        "$credit" "$calls" "$sid" "$when" >> "$f"
    fi
  else
    printf '# Token 用量：%s\n\n## 三、实测\n\n- 实测积分：%s（%s 次请求，会话 %s，更新于 %s）\n' \
      "$(basename "$dir")" "$credit" "$calls" "$sid" "$when" > "$f"
  fi

  # 账本第 13 列「实测积分」。账本行不存在时不新建行——measure 只补充
  # 已由 record 建立的记录，否则会出现只有积分没有折算的残缺行。
  local proj; proj=$(basename "$(dirname "$dir")")
  local task; task=$(basename "$dir")
  local wrote="否"
  if [ -f "$LEDGER" ] && awk -F'\t' -v p="$proj" -v t="$task" '$2==p && $3==t{f=1} END{exit !f}' "$LEDGER"; then
    local tmp; tmp=$(mktemp)
    awk -F'\t' -v OFS='\t' -v p="$proj" -v t="$task" -v c="$credit" '
      $2==p && $3==t { $13=c }
      { print }
    ' "$LEDGER" > "$tmp" && mv "$tmp" "$LEDGER"
    wrote="是"
  fi

  echo "实测积分：$credit（$calls 次请求）"
  echo "  会话：$sid"
  echo "  文件：$f"
  echo "  账本已更新：$wrote"
}

cmd_ledger() {
  [ -s "$LEDGER" ] || die "账本不存在或为空：$LEDGER"
  # 12 列原样输出太挤，只挑 6 个关键列。列号与 record 的写入顺序严格对应，
  # 改列时必须同步这里。
  awk -F'\t' '
    BEGIN {
      printf "%-17s %-14s %-20s %-4s %12s %11s %9s\n",
             "时间", "项目", "任务", "轮次", "名义中位", "等效中位", "偏差"
    }
    NR > 1 {
      printf "%-17s %-14s %-20s %-4s %12s %11s %9s\n", $1, $2, $3, $4, $6, $9, $12
    }
  ' "$LEDGER"
}

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in
  estimate) cmd_estimate "$@" ;;
  record)   cmd_record   "$@" ;;
  measure)  cmd_measure  "$@" ;;
  bind)     cmd_bind     "$@" ;;
  set)      cmd_set      "$@" ;;
  show)     cmd_show     "$@" ;;
  ledger)   cmd_ledger   "$@" ;;
  -h|--help|help) usage ;;
  *) echo "ERROR: 未知子命令「$CMD」" >&2; usage ;;
esac
