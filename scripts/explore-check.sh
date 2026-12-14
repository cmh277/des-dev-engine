#!/usr/bin/env bash
# explore-check.sh —— DES 第 −1 步：可判定性预检（保守版）
#
# 判据不是「需求模糊不模糊」，而是「能不能判定完成」：
#   有可量化数值 / 有可指认文件或选择器 / 有明确结构动词  → direct
#   三者都没有                                          → explore
#
# 保守版的取舍：默认往 explore 偏。误判成 explore 的代价是多问一句，
# 误判成 direct 的代价是验收标准写不出来、方案器只能猜边界。
#
# 用法：
#   bash explore-check.sh "<用户原话>"
# 输出（两行）：
#   direct|explore
#   REASON=<命中理由>
# 退出码恒为 0——它只表达判定，不表达成败。

set -u

input="${1-}"

if [ -z "${input//[[:space:]]/}" ]; then
  printf 'explore\nREASON=空输入\n'
  exit 0
fi

# 1) 可量化数值：10px / 1.5s / 26度 / 3颗 / 2行 / 5次
if printf '%s' "$input" | grep -Eq '([0-9]+(\.[0-9]+)?[[:space:]]*(px|ms|s|%|deg|em|rem|vh|vw|fps)|[0-9]+[[:space:]]*(个|行|字|次|颗|秒|毫秒|像素|度))'; then
  printf 'direct\nREASON=含可量化数值\n'
  exit 0
fi

# 2) 可指认对象：文件扩展名 / 相对路径 / #id 选择器
#    刻意不收 .class：中文需求里极少出现，而句点后接英文会大量误命中。
if printf '%s' "$input" | grep -Eq '(\.(html|js|mjs|css|py|md|json|sh|txt|png)\b|[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+|#[A-Za-z][A-Za-z0-9_-]*)'; then
  printf 'direct\nREASON=含可指认的文件或选择器\n'
  exit 0
fi

# 3) 明确结构动词：隐藏 / 删除 / 移除 / 新增 / 换成 / 移到 / 设为 ……
#    注意这里刻意不收裸「改」「调」「弄」——「改得更好看」正是要拦的那类。
if printf '%s' "$input" | grep -Eq '(隐藏|删掉|删除|移除|去掉|新增|加上|添加|换成|改为|改成|移到|挪到|调到|设为|对齐|固定|锁定|重命名|排序|置灰|禁用|启用)'; then
  printf 'direct\nREASON=含明确结构动词\n'
  exit 0
fi

printf 'explore\nREASON=无数值、无文件或选择器、无明确结构动词\n'
exit 0
