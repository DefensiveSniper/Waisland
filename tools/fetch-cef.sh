#!/usr/bin/env bash
# 取内置浏览器用的 CEF(Chromium Embedded Framework)并编好 C++ 封装库 libcef_dll_wrapper.a。
# 官方包不带 H.264/AAC 解码(X 等网站的视频放不了),这里用的是 DefensiveSniper/wai-cef
# 在 GitHub Actions 上从源码编的带编码版(proprietary_codecs=true ffmpeg_branding=Chrome),
# 取自那次运行的产物;产物 30 天后过期,所以下载后在缓存里留一份原包,过期后靠它或重编。
# 版本钉死在下面,按 SHA-256 校验;放在仓库外的共享缓存,各 worktree 与会话共用一份:
#   ~/Library/Caches/Waisland/cef/<目录名>/          解压的发行包(include、Release/框架、libcef_dll)
#   ~/Library/Caches/Waisland/cef/<目录名>/build/    封装库的 cmake 构建目录
#   ~/Library/Caches/Waisland/cef/archives/          下载的原包
#   ~/Library/Caches/Waisland/cef/current            → 当前版本
# Package.swift 与 build-app.sh 都从 current 找;没取过时 Package.swift 编一个不带内核的桩。
# 用法:tools/fetch-cef.sh            已有就跳过(下载要登录 gh)
#       CEF_ARCHIVE=<本地 tar.bz2> tools/fetch-cef.sh   用手头已下载的包(同样校验)
set -euo pipefail

VERSION="156.0.30+g6028375+chromium-156.0.8078.96"
FILE="cef_binary_${VERSION}_macosarm64_minimal.tar.bz2"
SHA256="add3d50f1bc6bbb589939b2c0e574cbfc8cbcb8e81a9b260b912fb6b8a4a06d2"
REPO="DefensiveSniper/wai-cef"
RUN_ID="47293415421"
ARTIFACT="cef-distrib-macosarm64"

CACHE="${WAI_CEF_CACHE:-$HOME/Library/Caches/Waisland/cef}"
NAME="$VERSION-codecs"
DEST="$CACHE/$NAME"
KEPT="$CACHE/archives/$FILE"
WRAPPER="$DEST/build/libcef_dll_wrapper/libcef_dll_wrapper.a"

if [ -f "$WRAPPER" ] && [ -f "$DEST/include/cef_app.h" ]; then
  ln -sfn "$NAME" "$CACHE/current"
  echo "✓ CEF $VERSION 已就绪:$DEST"
  exit 0
fi

mkdir -p "$CACHE"
WORK="$(mktemp -d "$CACHE/.fetch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

ARCHIVE="${CEF_ARCHIVE:-}"
if [ -z "$ARCHIVE" ] && [ -f "$KEPT" ]; then ARCHIVE="$KEPT"; fi
if [ -z "$ARCHIVE" ]; then
  echo "▶ 下载 $FILE(约 135MB,$REPO 运行 $RUN_ID)…"
  gh run download "$RUN_ID" -R "$REPO" -n "$ARTIFACT" -D "$WORK/dl" ||
    { echo "✗ 下载失败:产物可能已过期,到 $REPO 重跑 Build CEF 后改 RUN_ID"; exit 1; }
  ARCHIVE="$WORK/dl/$FILE"
fi
echo "▶ 校验 SHA-256…"
GOT="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"
[ "$GOT" = "$SHA256" ] || { echo "✗ SHA-256 不符:$GOT(应为 $SHA256)"; exit 1; }
if [ "$ARCHIVE" != "$KEPT" ]; then mkdir -p "$CACHE/archives" && cp "$ARCHIVE" "$KEPT"; fi

echo "▶ 解压…"
mkdir -p "$WORK/x"
tar -xjf "$ARCHIVE" -C "$WORK/x"
rm -rf "$DEST"
mv "$WORK/x/cef_binary_${VERSION}_macosarm64_minimal" "$DEST"

echo "▶ 编封装库 libcef_dll_wrapper…"
cmake -S "$DEST" -B "$DEST/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DPROJECT_ARCH=arm64 >/dev/null
ninja -C "$DEST/build" libcef_dll_wrapper >/dev/null
[ -f "$WRAPPER" ] || { echo "✗ 封装库没编出来"; exit 1; }

ln -sfn "$NAME" "$CACHE/current"
echo "✓ CEF $VERSION(带 H.264/AAC)已就绪:$DEST"
