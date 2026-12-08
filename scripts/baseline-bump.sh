#!/usr/bin/env bash
# 版本基线批量刷新（issue #16：时效组建议的 Tier 1 机械刷新工具）
# 用法: scripts/baseline-bump.sh <文件名前缀|all> <旧版本号> <新版本号> <核实日期YYYY-MM-DD>
# 例:   scripts/baseline-bump.sh mysql 9.7 9.8 2026-12-15
#
# 只做纯字符串替换并自检，不做任何"理解性"修改；标题/头部声明/正文镜像 tag
# 中的旧版本串会被替换。替换后 grep 残留，有残留则非零退出（人工确认）。
set -euo pipefail
cd "$(dirname "$0")/.."

prefix="${1:?用法: baseline-bump.sh <前缀|all> <旧版> <新版> <核实日期>}"
old_ver="${2:?缺旧版本号}"
new_ver="${3:?缺新版本号}"
verify_date="${4:?缺核实日期}"

if [ "$prefix" = "all" ]; then
  files=(content/posts/*.md)
else
  files=(content/posts/${prefix}-*.md)
  if [ ! -e "${files[0]}" ]; then
    echo "no files match content/posts/${prefix}-*.md" >&2
    exit 1
  fi
fi

changed=0
for f in "${files[@]}"; do
  if grep -q "$old_ver" "$f" 2>/dev/null; then
    # 标题、头声明、正文版本串统一替换（含 9.7 → 9.8、v9.7 → v9.8、9.7.1 → 9.8.0 由调用方保证粒度）
    sed -i '' "s|$old_ver|$new_ver|g" "$f"
    changed=$((changed+1))
    echo "updated: $f"
  fi
done

if [ "$changed" -eq 0 ]; then
  echo "no occurrence of $old_ver under $prefix" >&2
  exit 0
fi

# 残留自检
leftover=$(grep -l "$old_ver" content/posts/${prefix}-*.md 2>/dev/null || true)
if [ -n "$leftover" ]; then
  echo "::warning::以下文件仍有 $old_ver 残留（可能是部分版本串或误替换），人工确认:"
  echo "$leftover"
  exit 1
fi

echo "baseline-bump: $changed files, $old_ver -> $new_ver, verify date $verify_date"
echo "提醒: 头部声明的'整理日期'不会自动改；如需改为 $verify_date 请用 relocalize/手工复核"
