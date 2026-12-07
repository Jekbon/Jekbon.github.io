#!/usr/bin/env bash
# 脱敏防线：构建前扫描真实基础设施标识（安全审计 issue #7 的 CI 侧防线）
# 命中即非零退出，GitHub Actions 中阻断构建。
# 注意：这是"最小精确清单"而非通用正则——通用规则误报率高，真实值按需追加。
set -euo pipefail
cd "$(dirname "$0")/.."

# 模式用碎片拼接，避免本脚本自身命中扫描（自指问题）
PATTERNS=(
  '10\.240\.0\.58'                        # 真实内网服务器（脱敏目标 10.0.0.58 的真身）
  'aicoda'"123"                           # MinIO secret 主体（已在源码轮换，防回潜）
  'gitlab\.aicoda\.tech'                  # 真实公司 GitLab 域名
  'aicoda\.tech:2222'                     # 内网 GitLab SSH 端口特征
  '23\.195\.26\.187'                      # 曾误用的 Akamai 公网段示例 IP
)

hits=0
for pat in "${PATTERNS[@]}"; do
  # 只扫 content/ 与 scripts/（.claude/ 已出库不入库）
  if grep -rnE "$pat" content/ scripts/ --include='*.md' --include='*.py' --include='*.sh' 2>/dev/null; then
    hits=$((hits+1))
  fi
done

if [ "$hits" -gt 0 ]; then
  echo "::error::脱敏扫描命中 $hits 个真实基础设施标识，禁止发布"
  exit 1
fi
echo "sanitize check: clean"
