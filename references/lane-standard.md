# 标准道（standard）

> 本文件由 `SKILL.md` 拆出（v2.6.0）。**只读这一本 + `SKILL.md` 入口**，不要读其它车道文件。
> 加载方式：`bash "$SKILL/scripts/des.sh" route ...` 输出的 `READ=` 指向本文件时读它。

## 标准道流程（standard）

标准道 = 需求 → 执行（实现+测试+自查）→ 交付。**没有方案器和独立验收器**，防线由三层机器校验承担：需求契约（同完整道）+ 产物契约（按 `.lane` 自动分流）+ 完成前验证（Gate 五步，契约必查）。

### 步骤 S1：需求分析（主控 + 用户，不派 agent）

与完整道步骤 1 完全同款：按 `references/requirement.md` 六类信息逼出边界、外部取证、六节格式、同一份契约。**标准道省的是方案与独立验收，需求不能省**——它是执行器的唯一依据，需求错了后面全错。

会话卫生（第 0.5 步）一并判，结论写进「四、约束」并 `des.sh hygiene` 记账，判 `new` 也只写明、不停下。

建目录带车道参数（写进 `.lane`，契约与衔接判定都读它）：

```bash
export RUN=$(bash "$SKILL/scripts/new_run.sh" "<slug>" standard) || exit 2
export RUN_R="$RUN/r1"; mkdir -p "$RUN_R"
bash "$SKILL/scripts/des.sh" usage estimate "$RUN"
```

校验 + 衔接判定：

```bash
bash "$SKILL/scripts/des.sh" verify --quiet requirement "$RUN" || exit 1
bash "$SKILL/scripts/des.sh" next "$RUN"
```

- 输出 `impl` → 派标准道执行器
- 输出 `await-materials` → **停下**，把「缺什么 / 试过哪些途径 / 候选路线」摘给用户

### 步骤 S2：派标准道执行器（一次）

prompt 内嵌 **`references/standard-executor.md` 全文 + `00-requirement.md` 全文 + `$RUN_R`**。执行器直接对需求负责，产出 `02-impl.md` + `03-test.md`（含「五、完成前验证」与「六、反证探针」——没有验收器，这两节就是防假绿的全部防线；v5 起「六」在结论 PASS 时被契约硬查）。

**派发前先领派发凭证（v2.11.0）**：

```bash
DID=$(bash "$SKILL/scripts/des.sh" dispatch "$RUN_R" --role impl --session "<主控会话id>") || exit 64
```

把 `$DID` 嵌进 prompt，要求执行器照抄到 `02-impl.md` 头部 `dispatch-id:` 字段（不要自造）。重派时同理，且 r2+ 须换执行器会话。

**线上项用三态（v2.11.0）**：标准道没有独立验收器，线上探针的结果由执行器自己写在「五、完成前验证」里。跑不成（超时/DNS/5xx/未发布）就写 `BLOCKED` + 「线上项未验证」，并把「四、测试结论」判为 FAIL。**不许写「线上不计通过」当成通过**——静默降级为绿是标准道最容易出的假绿。

派完校验（与完整道同一套契约脚本，按 `.lane` 自动分流：锚点查 `requirement-sha256`、测试报告查第五节）：

```bash
bash "$SKILL/scripts/des.sh" verify --quiet impl "$RUN_R" || { echo "实现产物不合格，退回重做" >&2; exit 1; }
bash "$SKILL/scripts/des.sh" verify --quiet test "$RUN_R" || { echo "测试报告不合格，退回重做" >&2; exit 1; }
bash "$SKILL/scripts/des.sh" gate   "$RUN_R" || { echo "测试未通过，回执行器修" >&2; exit 1; }
```

测试 FAIL → **同轮重派**执行器（不重写需求）。派发上限与完整道同款（3 次到限 `des.sh next` 返回 `stop-impl-limit`，停下交用户；格式问题按完整道步骤 4 的「格式 vs 内容」表处置）。

### 步骤 S3：交付与记账

```bash
bash "$SKILL/scripts/des.sh" next "$RUN"     # 输出 done 才可交付
bash "$SKILL/scripts/des.sh" lane-log standard <任务名> PASS
bash "$SKILL/scripts/des.sh" usage record "$RUN"
```

`done` → 交付、present_files、按「运行前提」条件提交（commit 自动，push 问一次）。

