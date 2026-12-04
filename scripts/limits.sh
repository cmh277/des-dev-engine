#!/usr/bin/env bash
# 交接文件字数上限的**唯一来源**（v2.1.0，问题清单 #7）。
#
# 为什么必须有它：同一组上限值曾经硬编码在 check_contract.sh 5 处、
# 重述在 SKILL.md 与角色卡 11 处——1.6.0 把需求上限 4096→5120 时要同步改
# 三处，漏一处就是文档与实现不符。「规则一份实现」是本项目红线，字数上限
# 这条规则曾经散在 16 处，是一份规则的最差实践。
#
# 用法：
#   脚本：source "$HERE/limits.sh" 后用变量（check_contract.sh）
#   文档：写「上限见 scripts/limits.sh」，**不要**重述具体数字
#   报错：check_size 的 FAIL 消息自带实际字节数与上限，执行者以此为准
#
# 「KB」一律按 KiB（1024 字节）换算，与历史值一致：6144 = 6 KiB。
LIMIT_REQUIREMENT=5120   # 00-requirement.md（v1.6.0 起：第六节取证记录需要空间）
LIMIT_PLAN=6144          # 01-plan.md
LIMIT_FIXLIST=2048       # 01-fixlist.md（SKILL.md 摘录规范 ≤2KB）
LIMIT_IMPL=4096          # 02-impl.md
LIMIT_TEST=4096
LIMIT_ACCEPT=6144        # 03-accept.md
# 00-recon.md 不设上限：调研是过程记录，截断它会丢证据。
