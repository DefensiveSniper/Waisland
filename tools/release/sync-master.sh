#!/usr/bin/env bash
# 把 main 已提交的快照发成公开分支 master 上的一个版本提交；先扫敏感信息，命中就停。
# 用法: tools/release/sync-master.sh <版本号> [说明]；只在本地生成提交，不推送。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
VERSION="${1:?用法: sync-master.sh <版本号> [说明]}"
NOTE="${2:-}"
SOURCE="${WAI_RELEASE_SOURCE:-main}"
# 个人信息的匹配规则放在仓库外，一行一条固定字符串，避免规则本身进公开仓库
PATTERNS="${WAI_RELEASE_PATTERNS:-$HOME/.config/waisland/release-patterns.txt}"
LAST_REF=refs/wai-release/last-source
ALLOW="$ROOT/tools/release/allowlist.txt"

TREE="$(git rev-parse "$SOURCE^{tree}")"
SOURCE_COMMIT="$(git rev-parse "$SOURCE")"
fail=0

report() { echo "✗ $1" >&2; sed 's/^/    /' >&2; fail=1; }

# 允许清单里的文件是测试用的假密钥与证书(兼容系统自带的 bash 3.2)
EXCLUDES=(.)
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] || EXCLUDES+=(":(exclude)$line")
done < "$ALLOW"

# 1. 不该入库的文件
bad_files="$(git ls-tree -r --name-only "$TREE" | grep -E \
  '(^|/)LocalSigning\.xcconfig$|(^|/)\.env$|\.p12$|\.mobileprovision$|\.keychain(-db)?$|(^|/)id_(rsa|ed25519)$' || true)"
[[ -z "$bad_files" ]] || report "不该入库的文件" <<<"$bad_files"

# 2. 常见密钥格式
keys="$(git grep -I -n -E \
  'sk-[A-Za-z0-9_-]{32,}|sk-ant-api[0-9A-Za-z_-]{10,}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[abposr]-[A-Za-z0-9-]{10,}|hf_[A-Za-z0-9]{30,}|glpat-[A-Za-z0-9_-]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----' \
  "$TREE" -- "${EXCLUDES[@]}" 2>/dev/null | cut -c1-200 || true)"
[[ -z "$keys" ]] || report "疑似密钥" <<<"$keys"

# 3. 本机用户名出现在路径里
home_hits="$(git grep -I -n -F "/Users/$USER/" "$TREE" -- . 2>/dev/null | cut -c1-200 || true)"
[[ -z "$home_hits" ]] || report "本机家目录路径" <<<"$home_hits"

# 4. 仓库外规则文件里的个人信息(用户名、邮箱、Team ID 等)
if [[ -s "$PATTERNS" ]]; then
  personal="$(git grep -I -n -i -F -f "$PATTERNS" "$TREE" -- . 2>/dev/null | cut -c1-200 || true)"
  [[ -z "$personal" ]] || report "个人信息" <<<"$personal"
else
  echo "! 没有个人信息规则文件，跳过这一项" >&2
fi

if (( fail )); then
  echo "敏感信息检查没通过，master 没有改动。" >&2
  exit 1
fi
echo "✓ 敏感信息检查通过"

if git show-ref --verify --quiet refs/heads/master; then
  PARENT="$(git rev-parse master)"
  if [[ "$(git rev-parse "master^{tree}")" == "$TREE" ]]; then
    echo "master 已经是 $SOURCE 的最新内容，不用发版。"
    exit 0
  fi
else
  PARENT=""
fi

# 说明里列出上次发版之后 main 的提交标题，同样过一遍个人信息规则
MESSAGE="release: $VERSION"
[[ -z "$NOTE" ]] || MESSAGE+=$'\n\n'"$NOTE"
if git show-ref --verify --quiet "$LAST_REF"; then
  subjects="$(git log --no-merges --format='- %s' "$LAST_REF..$SOURCE_COMMIT")"
  if [[ -n "$subjects" && -s "$PATTERNS" ]] && grep -i -F -q -f "$PATTERNS" <<<"$subjects"; then
    echo "✗ 提交标题里有个人信息，改用只写版本号的说明" >&2
    subjects=""
  fi
  [[ -z "$subjects" ]] || MESSAGE+=$'\n\n'"$subjects"
fi

if [[ -n "$PARENT" ]]; then
  NEW="$(git commit-tree "$TREE" -p "$PARENT" -m "$MESSAGE")"
else
  NEW="$(git commit-tree "$TREE" -m "$MESSAGE")"
fi
git update-ref refs/heads/master "$NEW" ${PARENT:+"$PARENT"}
git update-ref "$LAST_REF" "$SOURCE_COMMIT"
echo "✓ master → $(git rev-parse --short "$NEW")  ($VERSION，取自 $SOURCE $(git rev-parse --short "$SOURCE_COMMIT"))"
echo "确认无误后推送: git push <公开仓库远端> master"
