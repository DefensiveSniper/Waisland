#!/usr/bin/env python3
"""Waisland 应用图标生成器——C-1G「硅影 + 岛上 WAI」的单一来源。

设计定义（像素图/几何/配色）都在本文件；改图标 = 改这里 + 重跑。产出：
  1. app-desktop/Resources/wai-icon.svg          1024 母版（含烘焙投影）
  2. app-desktop/Resources/AppIcon.icns          macOS 图标（build-app.sh 拷入 bundle）
  3. app-ios/WaiMobile/.../AppIcon.png           1024 满幅不透明方图（iOS 系统裁圆角）
  4. app-ios/WaiWatch/Resources/AppIcon.icon     watchOS 26+ 原生 Icon Composer 分层图标（1088 圆形裁切居中）

Chrome 无头是本机唯一能完整渲染 feGaussianBlur 的引擎；缩放走系统 sips，打包走 iconutil。
"""
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
RES_MAC = ROOT / "app-desktop/Resources"
IOS_ICON = ROOT / "app-ios/WaiMobile/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
WATCH_ICON_BUNDLE = ROOT / "app-ios/WaiWatch/Resources/AppIcon.icon"

# ---- 设计常量（与岛上 PixelArt.swift 同源） ----

# 精灵 idle 站定帧 = gait[1]（非 running 一律用它）。'#' 机体 '@' 高亮。
IDLE = [
    ".@....@.",
    "...##...",
    ".######.",
    "#.@##@.#",
    "########",
    ".######.",
    ".##..##.",
    "..#..#..",
]
EYE_ROW = 3  # 该行的 '@' 是眼，其余 '@' 是触角尖

# 岛内像素字标 W(5)+A(4)+I(3)，5 行 14 列，字沟 1 格。
WAI_MAP = [
    "#...#..##..###",
    "#...#.#..#..#.",
    "#.#.#.####..#.",
    "#.#.#.#..#..#.",
    ".#.#..#..#.###",
]

BODY, EYE, TIP, LETTER = "#33363B", "#FFFFFF", "#DFE2E6", "#D9DCE0"
SPRITE_X, SPRITE_Y, SPRITE_CELL = 288, 264, 56
WAI_X, WAI_Y, WAI_CELL = 421, 211, 13
CAPSULE = (282, 196, 460, 96)  # x y w h，rx = h/2
INSET = 0.045                  # 每格内缩比例，保像素画留缝质感

ICONSET = {  # iconutil 命名 → 边长
    "icon_16x16": 16, "icon_16x16@2x": 32, "icon_32x32": 32, "icon_32x32@2x": 64,
    "icon_128x128": 128, "icon_128x128@2x": 256, "icon_256x256": 256,
    "icon_256x256@2x": 512, "icon_512x512": 512, "icon_512x512@2x": 1024,
}


def pix(art, x0, y0, cell, fill, skip=None):
    ins = cell * INSET
    out = []
    for r, row in enumerate(art):
        for c, ch in enumerate(row):
            if ch == "." or (skip and skip(c, r, ch)):
                continue
            out.append(
                f'<rect x="{x0 + c * cell + ins:.1f}" y="{y0 + r * cell + ins:.1f}" '
                f'width="{cell - 2 * ins:.1f}" height="{cell - 2 * ins:.1f}" fill="{fill}"/>'
            )
    return "".join(out)


def sprite():
    body = pix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, BODY, skip=lambda c, r, ch: ch != "#")
    eyes = pix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, EYE,
               skip=lambda c, r, ch: not (ch == "@" and r == EYE_ROW))
    tips = pix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, TIP,
               skip=lambda c, r, ch: not (ch == "@" and r != EYE_ROW))
    return body + eyes + tips


def eye_centers():
    return [(SPRITE_X + (c + 0.5) * SPRITE_CELL, SPRITE_Y + (EYE_ROW + 0.5) * SPRITE_CELL)
            for c, ch in enumerate(IDLE[EYE_ROW]) if ch == "@"]


DEFS = (
    '<radialGradient id="bg" cx="0.5" cy="0.42" r="0.75">'
    '<stop offset="0" stop-color="#383C42"/><stop offset="0.55" stop-color="#1B1D20"/>'
    '<stop offset="1" stop-color="#0B0C0E"/></radialGradient>'
    '<filter id="glowEye" x="-80%" y="-80%" width="260%" height="260%">'
    '<feGaussianBlur stdDeviation="34"/></filter>'
    '<filter id="glowTxt" x="-60%" y="-60%" width="220%" height="220%">'
    '<feGaussianBlur stdDeviation="16"/></filter>'
    '<filter id="drop" x="-20%" y="-20%" width="140%" height="140%">'
    '<feDropShadow dx="0" dy="12" stdDeviation="12" flood-color="#000000" flood-opacity="0.3"/></filter>'
    '<clipPath id="sq"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath>'
)


def content():
    """岛胶囊 + WAI 字标 + 精灵（含辉光）。"""
    x, y, w, h = CAPSULE
    caps = (f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{h // 2}" fill="#000000" '
            f'stroke="rgba(255,255,255,0.20)" stroke-width="3.5"/>')
    wai_glow = ('<g filter="url(#glowTxt)" opacity="0.22">'
                + pix(WAI_MAP, WAI_X, WAI_Y, WAI_CELL, "#FFFFFF") + "</g>")
    wai = pix(WAI_MAP, WAI_X, WAI_Y, WAI_CELL, LETTER)
    glow = "".join(f'<circle cx="{cx:.0f}" cy="{cy:.0f}" r="{SPRITE_CELL * 1.1:.0f}" fill="#FFFFFF"/>'
                   for cx, cy in eye_centers())
    eye_glow = f'<g filter="url(#glowEye)" opacity="0.6">{glow}</g>'
    return caps + wai_glow + wai + eye_glow + sprite()


def master_svg():
    return (
        '<svg width="1024" height="1024" viewBox="0 0 1024 1024" xmlns="http://www.w3.org/2000/svg">\n'
        f"<defs>{DEFS}</defs>\n"
        '<rect x="100" y="100" width="824" height="824" rx="185" fill="#0B0C0E" filter="url(#drop)"/>\n'
        f'<g clip-path="url(#sq)"><rect x="100" y="100" width="824" height="824" fill="url(#bg)"/>'
        f"{content()}</g>\n</svg>\n"
    )


def mobile_svg(scale=1.0, dy=0.0):
    """iOS 满幅 1024×1024 不透明方图：无透明留白与投影，由系统负责圆角裁切。"""
    inner = content()
    if scale != 1.0 or dy != 0.0:
        inner = f'<g transform="translate(512 512) scale({scale:.3f}) translate(-512 {dy - 512:.1f})">{inner}</g>'
    return (
        '<svg width="1024" height="1024" viewBox="100 100 824 824" xmlns="http://www.w3.org/2000/svg">\n'
        f"<defs>{DEFS}</defs>\n"
        '<rect x="100" y="100" width="824" height="824" fill="url(#bg)"/>\n'
        f"{inner}\n</svg>\n"
    )


def watch_foreground_svg(scale=1.08, dy=34.0):
    """watchOS 1088×1088 透明前景层：提高像素机体对比度并收敛眼部光晕，保证小表盘下边缘锐利。"""
    def wpix(art, x0, y0, cell, fill, inset, skip=None):
        ins = cell * inset
        out = []
        for r, row in enumerate(art):
            for c, ch in enumerate(row):
                if ch == "." or (skip and skip(c, r, ch)):
                    continue
                out.append(
                    f'<rect x="{x0 + c * cell + ins:.1f}" y="{y0 + r * cell + ins:.1f}" '
                    f'width="{cell - 2 * ins:.1f}" height="{cell - 2 * ins:.1f}" fill="{fill}"/>'
                )
        return "".join(out)

    x, y, w, h = CAPSULE
    caps = (f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{h // 2}" fill="#000000" '
            f'stroke="rgba(255,255,255,0.34)" stroke-width="4.5"/>')
    wai_glow = ('<g filter="url(#wGlowTxt)" opacity="0.14">'
                + wpix(WAI_MAP, WAI_X, WAI_Y, WAI_CELL, "#FFFFFF", 0.04) + "</g>")
    wai = wpix(WAI_MAP, WAI_X, WAI_Y, WAI_CELL, "#EEF1F5", 0.04)
    glow = "".join(f'<circle cx="{cx:.0f}" cy="{cy:.0f}" r="28" fill="#FFFFFF"/>'
                   for cx, cy in eye_centers())
    eye_glow = f'<g filter="url(#wGlowEye)" opacity="0.26">{glow}</g>'
    body = wpix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, "#666C77", 0.058, skip=lambda c, r, ch: ch != "#")
    eyes = wpix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, "#FFFFFF", 0.058,
                skip=lambda c, r, ch: not (ch == "@" and r == EYE_ROW))
    tips = wpix(IDLE, SPRITE_X, SPRITE_Y, SPRITE_CELL, "#EFF2F7", 0.058,
                skip=lambda c, r, ch: not (ch == "@" and r != EYE_ROW))
    fg = caps + wai_glow + wai + eye_glow + body + eyes + tips
    inner = f'<g transform="translate(512 512) scale({scale:.3f}) translate(-512 {dy - 512:.1f})">{fg}</g>'
    defs = (
        '<filter id="wGlowEye" x="-80%" y="-80%" width="260%" height="260%">'
        '<feGaussianBlur stdDeviation="11"/></filter>'
        '<filter id="wGlowTxt" x="-60%" y="-60%" width="220%" height="220%">'
        '<feGaussianBlur stdDeviation="5"/></filter>'
    )
    return (
        '<svg width="1088" height="1088" viewBox="100 100 824 824" xmlns="http://www.w3.org/2000/svg">\n'
        f"<defs>{defs}</defs>\n"
        f"{inner}\n</svg>\n"
    )


WATCH_ICON_JSON = """{
  "fill" : {
    "automatic-gradient" : "extended-srgb:0.10588,0.11373,0.12941,1.00000"
  },
  "groups" : [
    {
      "layers" : [
        {
          "image-name" : "WaiWatchForeground.png",
          "name" : "WaiWatchForeground"
        }
      ]
    }
  ],
  "supported-platforms" : {
    "circles" : [
      "watchOS"
    ]
  }
}
"""


def render(svg_text, out, size, bg_hex="00000000"):
    with tempfile.NamedTemporaryFile("w", suffix=".svg", delete=False) as f:
        f.write(svg_text)
        tmp = Path(f.name)
    subprocess.run(
        [CHROME, "--headless", "--disable-gpu", "--no-sandbox", "--hide-scrollbars",
         "--force-device-scale-factor=1",
         f"--default-background-color={bg_hex}", f"--window-size={size},{size}",
         f"--screenshot={out}", tmp.as_uri()],
        check=True, capture_output=True)
    tmp.unlink()


def strip_alpha_opaque(src, dst):
    """转为不含 Alpha 通道的 24-bit 不透明 PNG，符合 iOS / watchOS AppIcon 规范。"""
    with tempfile.NamedTemporaryFile(suffix=".bmp", delete=False) as f:
        bmp = Path(f.name)
    try:
        subprocess.run(["sips", "-s", "format", "bmp", str(src), "--out", str(bmp)],
                       check=True, capture_output=True)
        subprocess.run(["sips", "-s", "format", "png", str(bmp), "--out", str(dst)],
                       check=True, capture_output=True)
    finally:
        bmp.unlink(missing_ok=True)


def resize(src, dst, size):
    subprocess.run(["sips", "-z", str(size), str(size), str(src), "--out", str(dst)],
                   check=True, capture_output=True)


def main():
    if not Path(CHROME).exists():
        sys.exit("需要 Google Chrome 来栅格化 SVG")

    (RES_MAC / "wai-icon.svg").write_text(master_svg())

    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        master = td / "master.png"
        render(master_svg(), master, 1024)

        iconset = td / "AppIcon.iconset"
        iconset.mkdir()
        for name, size in ICONSET.items():
            if size == 1024:
                subprocess.run(["cp", str(master), str(iconset / f"{name}.png")], check=True)
            else:
                resize(master, iconset / f"{name}.png", size)
        subprocess.run(["iconutil", "-c", "icns", str(iconset),
                        "-o", str(RES_MAC / "AppIcon.icns")], check=True)

        if IOS_ICON.parent.exists():
            ios_raw = td / "ios_raw.png"
            render(mobile_svg(scale=1.0, dy=0.0), ios_raw, 1024, bg_hex="0b0c0eff")
            strip_alpha_opaque(ios_raw, IOS_ICON)

        if WATCH_ICON_BUNDLE.parent.exists():
            assets_dir = WATCH_ICON_BUNDLE / "Assets"
            assets_dir.mkdir(parents=True, exist_ok=True)
            (WATCH_ICON_BUNDLE / "icon.json").write_text(WATCH_ICON_JSON)
            render(watch_foreground_svg(), assets_dir / "WaiWatchForeground.png", 1088, bg_hex="00000000")

    print("✅ wai-icon.svg + AppIcon.icns + iOS AppIcon.png + watchOS AppIcon.icon 已生成")


if __name__ == "__main__":
    main()
