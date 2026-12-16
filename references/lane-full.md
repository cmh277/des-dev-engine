# 完整道（full）

> 本文件由 `SKILL.md` 拆出（v2.6.0）。**只读这一本 + `SKILL.md` 入口**，不要读其它车道文件。
> 加载方式：`bash "$SKILL/scripts/des.sh" route ...` 输出的 `READ=` 指向本文件时读它。

## 完整道流程（full）

所有环节的校验统一走 `des.sh` 聚合入口，它内部仍调 `require_artifact.sh` 与 `check_contract.sh`，**只是把多次往返合成一次**：

| 子命令 | 作用 | 替代原来的 |
|---|---|---|
| `des.sh verify [--quiet] <环节> <轮次目录>` | 产物存在 + 契约校验（静默模式复用上次 PASS） | `require_artifact` + `check_contract` 两次调用 |
| `des.sh precheck <环节> <轮次目录>` | **角色交付前只读自检**，不计数不写缓存 | 等主控 `verify` 打回后整轮重派 |
| `des.sh gate <轮次目录>` | 测试结论门禁 | 内联 awk 提取 + 判断 |
| `des.sh verdict <轮次目录>` | 提取验收结论 | 内联 awk 提取 |
| `des.sh status <任务目录>` | 各环节完成到哪（产物存在 + 契约结果两维，v2.1.0 起复跑契约） | 手工 `ls` |
| `des.sh next <任务目录>` | **下一步派谁**（自动衔接的判定器） | 主控自己推理 |
| `des.sh usage estimate\|record\|measure\|bind\|set\|show\|ledger` | **用量统计**：`estimate`/`record` 折算 token，`bind`+`measure` 取 `workbuddy.db` 真实积分 | 无（新增） |

`verify` 的环节名：`requirement` `recon` `plan` `impl` `test` `accept`。传 `requirement` 时可给轮次目录，脚本自动上跳到任务层。

**流程里一律加 `--quiet`**：通过时只输出一行 `RESULT: PASS (plan)`（约 20 字节），失败时仍输出完整逐条明细。实测一轮 6 个环节的输出从 2327 字节降到 136 字节。

不加 `--quiet` 会打印十几行 `[OK]`，那些行只说明「哪条规则跑过了」，不携带结论——**人工排查时才需要，流程里跑就是纯噪音**。

> **目录结构、项目名判定、禁区、`prune.sh` 清理、退出码表** 都不在本文里，首次建任务或排查故障时再看 `references/setup.md`。它们一轮都不会变，压在这里等于每次派 agent 重发一遍背景。

**初始化**（一次，之后各步直接复用）：

```bash
export SKILL="$HOME/.workbuddy/skills/des"
```

`$SKILL` 漏赋值 → `No such file or directory`；`$RUN` 漏赋值 → `mkdir` 变成建 `/r1`。**下文代码块默认 `$SKILL` 已在当前 shell 中**；若因新 shell 丢失，重跑上面一行即可。

### 步骤 1：需求分析（主控 + 用户，不派 agent）

**这一阶段唯一有价值的是「问对问题」**。agent 无法向用户提问，派它只能退化成照原话猜边界——那正是返工主因。

按 `references/requirement.md` 的六类信息把模糊需求逼成可判定边界：**目标、范围（含明确不做）、验收标准、约束、待确认、外部取证**。**只问只有用户知道的**；能从代码读出来的自己看。

**写需求文档时先落下会话卫生判定**（第 0.5 步）：在「四、约束」里先写一行 `- 会话卫生：新开|继续（理由：…）`，再填其余各节。理由：边界判错返工一轮，会话放错则后面每一轮都在重付前面全部历史，后者更贵。

**必须联网查资料，不许在没有任何材料的情况下进入下一阶段。** 需求边界定完后、写文档之前，先回答：这件事有没有**本地读不出来的前提**？

| 该查 | 不该查 |
|---|---|
| 版本行为（某版本默认值、废弃时间） | 现有实现长什么样（自己读代码） |
| 标准取值（协议字段、编码规则） | 构建测试命令（跑一次就知道） |
| 第三方库语义（边界条件、错误码、线程安全） | 命名偏好、目录层级（按项目惯例） |
| 平台差异（同名 API 语义） | |

用 `WebSearch` / `WebFetch`，**一次问一个具体事实**，不要用「XX 怎么做」这种能搜出十万篇博客的问法。找到能定论的就停。

**够了的判据（硬）**：这条材料**改变了某个决定**。删掉它方案一个字都不用改，那它不算材料，别记。写进第六节表格时，「采信要点」列必须填——它决定了什么，一句话。

**材料不足时停下问你**，写「材料充分性：不足」并交代三条（缺什么 / 试过哪些途径 / 候选路线 ≥2 条）。**判据是「关键项」**：缺了它方案核心走不通、或验收标准无法判定。细节缺失写进「未验证」继续走，交付时说明哪几条没验证——**把细节缺失也变成决策点，等于把自动衔接废掉**。

```bash
export RUN=$(bash "$SKILL/scripts/new_run.sh" "fix-login-timeout") || {
  echo "目录已存在，换 slug 或确认后清理" >&2; exit 2
}
echo "任务目录：$RUN"
```

`new_run.sh` 目标已存在即非 0 拒绝；成功回显绝对路径。**转述路径即可，不必等确认再往下写需求。**

slug 用短横线连英文或拼音（`fix-login-timeout`），首尾不能有空白、不能含反斜杠，超 300 字符会被拒并回滚。建目录报错的详细规则见 `references/setup.md`。

写完校验，然后**问脚本下一步**（材料不足时它会直接让你停）：

```bash
bash "$SKILL/scripts/des.sh" verify --quiet requirement "$RUN" || exit 1
ACTION=$(bash "$SKILL/scripts/des.sh" next "$RUN")
```

- 输出 `recon` → 派方案器，继续
- 输出 `await-materials` → **停下**，把第六节的「缺什么 / 试过哪些途径 / 候选路线」原样摘给用户。不要自己替他选路线，也不要为了往下走把「不足」改写成「充分」

> 旧版此处要求「把目标与范围复述给用户确认」，v1.0.0 起取消。理由：需求文档本身就是给用户看的，复述一遍不多传递任何信息，只多一次往返。缺边界时按「自动衔接总则」第 1 类例外主动问，比走完流程再回头问便宜得多。

**估算 token 用量**（一行，任务开始时记一次）：

```bash
bash "$SKILL/scripts/des.sh" usage estimate "$RUN"
```

此刻 plan 还没有，改动文件数记为 0、验收项数从需求文档的「三、验收标准」取——有依据的粗估，不是空值。**只需把区间转述给用户，不停下等确认。**

**取真实积分**（任务结束时，`record` 之后跑一次）：

```bash
bash "$SKILL/scripts/des.sh" usage bind    "$RUN" <session_id>   # 只绑一次
bash "$SKILL/scripts/des.sh" usage measure "$RUN"
```

数据源是 `~/.workbuddy/workbuddy.db` 的 `session_usage.credit_json`——**一个 key 一次请求，value 是该次扣的积分**，合计即真实成本，可直接和账单对账。只读（`mode=ro`）打开，绝不写库。

`session_id` 从 `sessions` 表按标题查：`select id from sessions where title like '%关键词%'`。**不要按标题模糊匹配就当成结论**——实测 `add-rank` 的会话标题是 `GH-ES-DEV-1201`，标题与任务名经常不一致。

> **两个口径必须分开说**：`record` 出的是**折算 token**（估算，用于趋势）；`measure` 出的是**实测积分**（账单口径，才是成本）。实测样本：名义 token 是真实成本的 **51.6 倍**（缓存命中率 98.4%），只报名义值会严重高估。

**查不到就报 NO-DATA，不要填 0**——把「没有数据」写成「几乎不花钱」是最危险的假绿。

### 步骤 2：派方案器

用 Agent 工具，`subagent_type: general-purpose`，prompt 内嵌 **`references/planner.md` 全文 + 需求文档全文 + `$RUN_R` + 下面这条自检指令**：

```bash
bash <把 $SKILL 展开成实际绝对路径>/scripts/des.sh precheck plan "$RUN_R"
```

`$SKILL` 必须在派发时**展开成写死的绝对路径**——方案器拿不到主控的环境变量，留着变量它会猜，猜错就白跑。不把这条塞进 prompt，方案器不知道有自检工具，照旧写完就交、等主控打回，那正是「一轮 plan 被校验 22 次」的来源。

**自检不替代 `verify`**：前者是角色自查、无流程后果；后者仍是主控手里的最终门禁，判定与计数都以它为准。

方案器有联网工具，**必须先做「第零步」外部取证**再读代码：核对需求第六节给的链接是否仍成立、补查方案层面的新问题、自查「我的方案有没有依赖某个没查过的事实」。它把取证结果连同「材料充分性」「拆解清晰度」写进 `00-recon.md` 第六节，标「不清晰」时须写明 `不清在哪`。

**方案器自己写 `00-recon.md` 和 `01-plan.md`**，主控**不代笔、不摘要、不改写、不截断**。

```bash
eval "$(bash "$SKILL/scripts/ctx.sh" "$RUN")" || exit   # 不加 --need-plan：此刻 plan 还没产出
mkdir -p "$RUN_R"
echo "第 $N 轮目录：$RUN_R"
```

`ctx.sh` 一次解决四件事：校验 `$RUN` 非占位符、取磁盘最大轮次、校验轮次是纯数字、沿链回溯定位 plan，输出 `N` / `RUN_R` / `PLAN` 供 `eval`。退出码：`64` 参数错、`2` 目录不存在、`1` 加了 `--need-plan` 却找不到 plan。

**这一步不加 `--need-plan`** —— plan 正由方案器准备写入。需要 plan 的步骤（4 / 5 / 6）显式加该参数。

派完校验：

```bash
bash "$SKILL/scripts/des.sh" verify --quiet recon "$RUN_R" || { echo "调研不合格，退回重出" >&2; exit 1; }
bash "$SKILL/scripts/des.sh" verify --quiet plan  "$RUN_R" || { echo "方案不合格，退回重出" >&2; exit 1; }
```

### 步骤 3：衔接判定（脚本判定，不是人工卡点）

**不再等用户确认方案。** 派完校验通过，立刻问脚本下一步是什么：

```bash
bash "$SKILL/scripts/des.sh" next "$RUN"
```

- 输出 `impl` / `accept` / `done` / `rework` → 按「自动衔接总则」直接执行，**不问「方案可以吗」**
- 输出 `await-materials` → 材料不足，摘「缺什么 / 试过哪些途径 / 候选路线」给用户并停
- 输出 `await-recon` → 方案器找不到落点，摘「不清在哪」给用户并停，请他指认改动范围
- 输出 `await-user` → plan 写了「需用户决策：是」，把第七节的待拍板点摘给用户并停
- 输出 `stop-limit` → 四轮上限，停下汇总
- 用户主动提修改意见 → 回步骤 2 重出（**同轮覆盖，不计轮次**），改完继续

**三个 `await-*` 的截取位置各不相同**，别混：`await-materials` 摘 `00-requirement.md` 或 `00-recon.md` 的第六节；`await-recon` 摘 `00-recon.md` 的「不清在哪」那一行；`await-user` 摘 `01-plan.md` 第七节。

判定细节在 `des.sh` 的 `cmd_next` 里，**以脚本为准**，本文不重复抄一遍——抄了就会和实现对不上。

### 步骤 4：派执行器（实现 + 测试一次完成）

**一次派发做两件事**：写代码产出 `02-impl.md`，跑测试产出 `03-test.md`。

`03-test.md` 的「五、反证探针」（改坏点 / 变红项 / 恢复）v5 起必填，结论 PASS 时被契约硬查——**它是这一轮唯一能证明「全绿不是假绿」的东西**。执行器若只写「全部通过」而不做一次证伪，`des.sh verify test` 会直接打回。

prompt 内嵌 **`references/executor.md` 全文 + `references/tester.md` 全文 + `$PLAN` 全文 + `$RUN_R`**。

> `tester.md` 必须进 prompt。旧版只在步骤 5 提「按 tester.md 跑测试」却没把它传给执行器，执行器在不知道规范的情况下写测试报告——这是旧版真实缺陷，合并派发顺带修掉。

```bash
eval "$(bash "$SKILL/scripts/ctx.sh" --need-plan "$RUN")" || exit
echo "本轮依据 plan：$PLAN"
```

**先领派发凭证（v2.11.0 起，派发前必做）**：

```bash
DID=$(bash "$SKILL/scripts/des.sh" dispatch "$RUN_R" --role impl --session "<主控会话id>") || exit 64
echo "dispatch-id：$DID"
```

把这个 `$DID` **嵌进 agent prompt**，并写明「照抄到 `02-impl.md` 头部的 `dispatch-id:` 字段，不要自造」。
引擎会拿它去 `runs/.dispatch-ledger.tsv`（任务目录之外、派发侧写）逐字比对；对不上就是「未在派发账本登记」。

**返工轮强制换会话**：r2+ 的 `dispatch` 必须用一个**与上一轮不同的执行器会话**。
`dispatch` 记的是派发事实，校验端比的是「上一轮 `03-accept.md` 的会话段」——
同一会话连派 r1→r2 会被判「强制重新派发：换会话重派」。
（**主控**会话不需要换：同一主控连派是两条独立记录，这正是 D14 的默认决策。）

执行器读 plan 作为**唯一依据**。**返工轮（N≥2）额外规则**：唯一输入是 `$RUN_R/01-fixlist.md`；**显式禁止**读任何 `03-accept.md` / `03-accept.fix.md`（含历史轮次）。
这条禁令原来只是提示词约定，实测 `esa-vocab-crossbook-daily` 的 r2/r3 impl 里已出现「验收器 / 03-accept」措辞——**v2.11.0 起由 `dispatch-id` 的会话比对提供机器证据**，不再只靠自觉。

派完校验：

```bash
bash "$SKILL/scripts/des.sh" verify --quiet impl "$RUN_R" || { echo "实现产物不合格，退回重做" >&2; exit 1; }
bash "$SKILL/scripts/des.sh" verify --quiet test "$RUN_R" || { echo "测试报告不合格，退回重做" >&2; exit 1; }
bash "$SKILL/scripts/des.sh" gate   "$RUN_R" || { echo "测试未通过，回执行器修，不许进验收" >&2; exit 1; }
```

**门禁：测试结论 FAIL 时不许进验收**，直接回本步骤重派。这是硬卡点。

**校验 FAIL 先分清是「格式」还是「内容」。** 契约不过有两种，处置成本差一个量级：

| 失败表现 | 性质 | 正确处置 |
|---|---|---|
| 缺节，且 `verify` 打出「修复提示」 | **格式**：内容齐备，只是标题自拟 | 按提示改标题（保留正文），**不要重派执行器重写整份报告** |
| 结论提取不到 / 判据实跑失败 | **内容** | 回本步骤重派，或按门禁打断 |

判据很简单：输出里有 `---- 修复提示（test）----` 就是格式问题。实测最常见的就是这种——`03-test.md` 写成「一、通过项 / 二、未通过 / 三、结论」，内容一条不缺，四个标题不对就让整轮作废。**这种失败改标题即可，不是质量问题。**

**同一轮的执行器派发有上限（3 次）。** `next` 的 `impl` 分支会看本轮累计失败次数，到上限返回 `stop-impl-limit` 而不是继续派。查当前次数：

```bash
bash "$SKILL/scripts/des.sh" attempts "$RUN_R"      # 例如：3 / 上限 3
```

**为什么必须有这个上限**：`next` 只看「产物在不在、结论 PASS 不 PASS」，不看「已经试过几次」。执行器若每次都写出同样不合格的产物，就是「派发 → 校验 FAIL → next 说还要派 → 再派」的无界循环，每循环一次烧掉一整轮上下文，而主控每一轮看到的都是「返回 impl，照做」，**看不出自己在兜圈子**。

拿到 `stop-impl-limit` 时**停下交用户**，并说清三件事：卡在哪一节、失败了几次、是格式还是内容。若已确认是格式问题且用户要求继续，用 `reset-attempts` 清零后重派：

```bash
bash "$SKILL/scripts/des.sh" reset-attempts "$RUN_R"
```

> 计数挂在 `verify` / `gate` 的**失败处**，不挂在派发前——只有校验才知道产物合不合格，它是流程里绕不过去的一步。通过就清零，记的是「连续失败次数」而非「累计重试次数」，否则跑久了会攒够上限，后面正常重试也被误拦。

**任务中途断了先查是不是网络。** DES 一轮要发 3 次 12–17 KB 的流式请求，请求越长越容易撞上断流；`session/resume` 也可能因参数不合法（`-32600`）而续不上：

```bash
bash "$SKILL/scripts/des.sh" netcheck --log-only --minutes 30
```

它读 `network-failover.jsonl` 判「DNS/路由层故障」还是「长请求中途断流」，并说明该等网络还是该查别的原因。**这是诊断工具，不是派发前的关卡**——做成前置探活会每步多 6 秒、且 TLS 探测在本机会误报。

**性能测试条件触发**（三选一，否则跳过并写明原因）：① 需求或用户明确要求；② 改动触及 I/O、网络、数据库查询、循环内分配、算法复杂度、锁粒度；③ 存在可量化指标（启动时间、内存峰值、QPS、单次耗时上限）。

### 步骤 5：派验收器

prompt 内嵌 **`references/acceptor.md` 全文 + `$PLAN` + `02-impl.md` + `03-test.md` + `$RUN_R`**。

验收器独立跑测试、逐条判定，写 `03-accept.md`（修法另写 `03-accept.fix.md`）。

**关键**：验收器不看执行器的推理过程，只对比「plan 验收项」与「代码及测试实际结果」。**不采信 `03-test.md` 的自述**，必须自己复跑。

**线上判定用三态（v2.11.0）**：线上探针跑不成（超时/DNS/5xx/未发布）写 `BLOCKED`，并在「一、」节写「线上项未验证」，结论随之判 FAIL。**不许写「线上不计通过」再判 PASS**——那是用 PASS 表达「没验」，引擎会直接判红。连不上自动重试 1 次（间隔 15s），仍不通才记 `BLOCKED`。

```bash
eval "$(bash "$SKILL/scripts/ctx.sh" --need-plan "$RUN")" || exit
bash "$SKILL/scripts/des.sh" verify --quiet accept "$RUN_R" || {
  echo "验收报告不合格（结论非 PASS/FAIL、含修法污染，或线上项用 PASS 带过未验证）" >&2; exit 1
}
```

### 步骤 6：分支（自动返工，不问）

```bash
ACTION=$(bash "$SKILL/scripts/des.sh" next "$RUN") || exit 1
case "$ACTION" in
  done)       echo "✅ 交付" ;;
  stop-limit) echo "❌ 已到 4 轮上限仍 FAIL，停下交用户决策" >&2; exit 3 ;;
  rework)
    N=$((N + 1)); export N; export RUN_R="$RUN/r$N"
    mkdir -p "$RUN_R"          # 递增后必须建目录，否则写 fixlist 失败
    echo "→ 进入第 $N 轮返工，目录：$RUN_R"   # 直接摘 fixlist，不问
    ;;
esac
```

- `done` → 交付、present_files、按「运行前提」条件提交（`commit` 自动，`push` 问一次）
- `rework` → 摘 fixlist，**立刻回步骤 4，不问「要不要继续改」**
- `stop-limit` → 停下，四轮问题清单汇总交用户决策

**任务结束记账**（`done` 与 `stop-limit` 两种收尾都记，否则账本只统计成功任务，系数会系统性偏乐观）：

```bash
bash "$SKILL/scripts/des.sh" lane-log full <任务名> <PASS|FAIL|ABORT>
bash "$SKILL/scripts/des.sh" usage record "$RUN"
```

输出名义 token 与等效全价两个口径。**转述数字时必须带口径说明**，不能只说一个数——名义值动辄百万，等效值只有几万，混着说会让人对成本产生错误印象。

**`01-fixlist.md` 摘录规范**（上限见 `scripts/limits.sh`，四个字段缺一不可）：

| 字段 | 要求 |
|---|---|
| 编号 | 与上一轮问题清单一一对应 |
| 问题 | 客观描述「哪里不对」，不含修法倾向 |
| 位置 | 文件路径 + 行号或函数名 |
| 严重度 | 阻塞 / 重要 / 次要 |

**明令禁止**含「建议修法」列或任何修法文字（「应该改成」「建议使用」「可以这样修」）。修法是验收器意见，一旦流入本文件，执行器就变成执行验收器的方案，方案器被架空——这正是本流程要消灭的污染路径。

**是否回退方案器**：仅当 fixlist 出现「验收项不可判定 / 判定命令跑不通 / 通过标准模糊」「改动边界划错」，或执行器报「plan 与代码现状矛盾」时，才回步骤 2 重出 plan（含 `00-recon.md`）。纯实现缺陷不重跑方案器。

