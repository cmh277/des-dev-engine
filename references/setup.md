# 环境与约定（按需查阅）

这些内容**不是每轮都要用的**：目录结构在第一次建任务时确认一次就够，退出码只在排查故障时才对，清理脚本几周才跑一次。把它们留在 `SKILL.md` 里，等于每次派 agent 都重发一遍从未变过的背景。

**什么时候读本文件**：
- 第一次在某项目跑 DES，要确认产物落在哪
- 校验/脚本报了个非 0 退出码，要查含义
- 要清理历史轮次
- 启动目录报错，怀疑项目名判错

其余情况不必读。

## 目录约定

产物全在用户级目录，**不进代码仓库**。

```
~/.workbuddy/runs/<项目名>/
├── .meta / .origin          类型标记与来源路径
└── <任务slug>/
    ├── 00-requirement.md    需求（全轮次共用）
    └── r1/
        ├── 00-recon.md      调研（方案器）
        ├── 01-plan.md       决策（方案器）
        ├── 02-impl.md       实现（执行器）
        ├── 03-test.md       测试（执行器）
        └── 03-accept.md     验收（验收器）
```

返工轮 `rN/`（N=2..4）：`01-fixlist.md` 是唯一输入（主控从上一轮 `03-accept.md` 摘出）；`00-recon.md` / `01-plan.md` **仅当方案被推翻才重出**；`02-impl.md` / `03-test.md` / `03-accept.md` 每轮都出。

slug 用短横线连英文或拼音，例 `fix-login-timeout`。**绝不覆盖旧轮次**，返工开新目录。

**slug 限制**（超出 `rc=64`，什么都不建）：空串、控制字符、首尾空白（穷举 Unicode 17 个 Zs 码点 + 零宽空格 + BOM）、含反斜杠。**中间空白合法**。300 字符超长 → `rc=2` 并回滚整条目录链。

**项目名**（`project_root.sh`）：git 根 → 向上 8 层找标记 → `basename "$PWD"` → 显式路径。标记：`.git` `.workbuddy` `AGENTS.md` `package.json` `pyproject.toml` `CMakeLists.txt` `Makefile` `go.mod` `Cargo.toml` `pom.xml` `build.gradle` `*.pro` `*.sln`。

**禁区（`exit 64`，不输出）**：`/`、盘根、`$HOME`、`/tmp` `/var/tmp`、系统目录（`/usr` `/etc` `/var` `/opt` `/bin` `/sbin` `/boot` `/dev` `/proc` `/sys`）及子目录、`/c/Windows` `/c/Program Files`。

> **在项目根启动**。非 git 项目若在子目录启动且向上无标记，会落到 `runs/<子目录名>/`，同项目过程文件分裂，返工沿链回溯就断了。要么在根启动，要么加标记（`AGENTS.md` 最省事），要么用显式路径。

**清理**（`prune.sh`，**默认只读，不带 `--confirm` 绝不删除**）：

```bash
bash "$SKILL/scripts/prune.sh" --stats                          # 总量
bash "$SKILL/scripts/prune.sh" --list [--older-than 30]         # 可操作项
bash "$SKILL/scripts/prune.sh" --remove <项目>/<任务> [--confirm] # 预览→真删
```

`--list` 两种标签：`<项目>/<任务>`（可删）、`=unknown-proj:<名>`（不可删，手工处理）。`_archive` 是保留名，三处统一「不碰」。

## 退出码

| 码 | 含义 | 出处 | 调用方动作 |
|---|---|---|---|
| `0` | 成功 / 契约全过 | 全部脚本 | 继续 |
| `1` | 校验不通过 / 门禁拦截 | `check_contract.sh`、`des.sh`、`prune.sh` | 读报错，修产物或换参数 |
| `2` | 用法错误 / 目录已存在 | `des.sh`、`new_run.sh`、`check_contract.sh` | 改参数 |
| `3` | 4 轮上限仍 FAIL | `lane-full.md` 的 `stop-limit` | 停下交用户 |
| `4` | 停滞：产物静默 ≥ 阈值 | `stall.sh`（`des.sh stall`） | 允许 `TaskStop` 后主控自己接手 |
| `5` | 产物缺失或为空 | `require_artifact.sh` | 重派该 agent |
| `64` | 参数非法 / 路径在禁区 / 无法判定 | `ctx.sh`、`project_root.sh`、`new_run.sh`、`des.sh`；`stall.sh` 的 `--warn > --stop` 与「产物存在但 mtime 全读不到」 | 改参数或换启动目录；`stall` 返回 64 是**环境读不了盘，不是停滞**，别 `TaskStop` |
| `65` | 车道手册缺失 | `des.sh route`（`references/lane-*.md` 读不到） | 查手册是否被误删；拆分后三本必须齐全 |
