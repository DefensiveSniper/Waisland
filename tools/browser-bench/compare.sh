#!/bin/bash
# A 用指定提交中的两份模型文案，B 用工作区版本。两份内核共享相同的其他源码。
set -euo pipefail
cd "$(dirname "$0")/../.."
baseline=${1:?pass a baseline commit}
out=${2:?pass an output directory}
shift 2
git rev-parse --verify "$baseline^{commit}" >/dev/null
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/old/wai/target"
(cd wai && cargo build --profile release-fast -p wai-app-server)
# 只复制工作区编译输入，避免将会话数据、网关配置或构建目录打进归档。
git ls-files -z wai app-desktop/tools | tar --null -T - -cf - | tar -xf - -C "$work/old"
for path in wai/models-manager/prompt.md app-desktop/tools/runtime/island_specs/browser.json; do
  git show "$baseline:$path" > "$work/old/$path"
done
if cmp -s "$work/old/wai/models-manager/prompt.md" wai/models-manager/prompt.md &&
   cmp -s "$work/old/app-desktop/tools/runtime/island_specs/browser.json" app-desktop/tools/runtime/island_specs/browser.json; then
  echo "The baseline and current browser instructions are identical." >&2
  exit 1
fi
cp -cR wai/target/release-fast "$work/old/wai/target/"
touch "$work/old/wai/models-manager/prompt.md" "$work/old/app-desktop/tools/runtime/island_specs/browser.json"
(cd "$work/old/wai" && cargo build --profile release-fast -p wai-app-server)
bash tools/browser-bench/build-host.sh "$work"
python3 -B tools/browser-bench/bench.py --before "$work/old/wai/target/release-fast/wai-app-server" \
    --host "$work/BrowserBench.app" --out "$out" "$@"
