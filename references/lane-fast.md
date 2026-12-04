# 快速道（fast）

> 本文件由 `SKILL.md` 拆出（v2.6.0）。**只读这一本 + `SKILL.md` 入口**，不要读其它车道文件。
> 加载方式：`bash "$SKILL/scripts/des.sh" route ...` 输出的 `READ=` 指向本文件时读它。

## 做法

**不建目录、不派 agent，主控直接改。**

1. 改完自验：跑命令 + 看退出码，不看退出码的「应该没问题」不算验证
2. 记一行账本：

```bash
bash "$SKILL/scripts/des.sh" lane-log fast <任务名> PASS [备注]
```

3. 有 git 仓库时按「运行前提」自动 commit（`push` 要问一次）

**快速道的边界**：单文件、可逆、不触配置。任一条不满足，回 `SKILL.md` 第 0 步重判车道——**别在快速道里做该走完整道的事**。
