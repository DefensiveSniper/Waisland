# OmniParser 视觉兜底 sidecar

wai computer-use 在**有 AX 树**的 app 上靠 Set-of-Marks「点几号」很准(Chrome/Apple Music 实测 0% 坐标回退);但在**无 AX**的自绘/Electron app(QQ、微信、网易云、Claude 桌面版…)上没有可标号的元素,只能退回让主模型从截图瞪像素坐标——通用模型不擅长,于是乱点。

本 sidecar 把「瞪像素」换成一个本地视觉解析器:wai 把截图发来,它用 **OmniParser 的 YOLO 图标检测(+ 可选 OCR)** 找出一屏可点区域,以归一化框返回;wai 据此在截图上打编号、让 `element_index` 可点——把「点几号」在无 AX 的 app 上也跑起来。

**这是纯增强 + 有回退**:sidecar 没起 / 连不上 / 超时 / 出错时,wai 行为与从前完全一致(主模型看截图)。所以你可以随时开关它,不影响其它路径。

> 视觉 grounding 的原理(设计 A 直接吐坐标 vs 设计 B 检测器供框、模型只选号)见
> `docs/codex-computer-use-reverse-engineering.md` 与内核注释
> `wai/core/src/tools/handlers/computer/omniparser.rs`。

## 安装

```bash
cd app-desktop/tools/omniparser
python3.11 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt      # 首次会从 HuggingFace 拉 icon_detect 权重(~几十 MB)
```

## 模型放哪(统一在 ~/.wai/omniparser,可手动放免自动下载)

**只需一个模型**(文字 OCR 用 macOS 原生 Vision,系统自带、无权重),统一放 **`~/.wai/omniparser/`**(用 `WAI_OMNIPARSER_MODELS` 改路径):

```
~/.wai/omniparser/
  model.pt                 # YOLO 图标检测器(HF microsoft/OmniParser-v2.0 的 icon_detect/model.pt,重命名)
  ocr_level                # 一行文本:accurate|fast(Vision 识别档,设置页热切,sidecar 每次 parse 读)
  .venv/                   # Python 依赖(torch/ultralytics/pyobjc-Vision;不含 easyocr)
```

代理慢时手动下载后丢进去即可,server 按此优先级找 YOLO 权重:`OMNIPARSER_WEIGHT` env →
`~/.wai/omniparser/model.pt` → server.py 同目录(向后兼容) → 才回退 `hf_hub_download`。

**文字识别 = macOS Vision**(`VNRecognizeTextRequest`,神经引擎,中文 zh-Hans + en)。档位由
`ocr_level` 文件热切:`accurate`(准,~0.6s)/ `fast`(更快,小字略降);env `OMNIPARSER_VISION_LEVEL`
或环境不支持 Vision 时退化为「只图标框」。**不再依赖 easyocr。**

## 运行

```bash
python server.py            # 默认 127.0.0.1:8791;或 bash start.sh
# 就绪后:curl -s http://127.0.0.1:8791/health  →  {"ok":true,"ocr":true}
```

模型常驻内存,一次加载多次服务。让它跟 wai(岛)一起开着即可。

## wai 侧怎么用(默认自动)

wai 每次 `get_app_state` 时,**只在 AX 可标号元素过少**(默认 < 8,或该 app 完全无 AX 窗口)时才连这个 sidecar;有 AX 的 app 完全不受影响、也不付任何成本。开关(都在 wai 进程的环境变量 / `~/.wai/computer-flags.toml`):

| 变量 / flag | 默认 | 作用 |
|---|---|---|
| `WAI_OMNIPARSER=0` | (开) | 完全关闭视觉兜底 |
| `WAI_OMNIPARSER_URL=host:port` | `127.0.0.1:8791` | sidecar 地址 |
| `WAI_OMNIPARSER_TIMEOUT_MS` | `4000` | 读超时(首帧推理容忍) |
| flags `omniparser_min_marks` | `8` | 低于这么多 AX 标号才求助视觉 |

连接超时固定 150ms:sidecar 没起时 localhost connect 立即被拒,wai 立刻回退,几乎零开销。

## 调参 / 环境变量(本服务侧)

| 变量 | 默认 | 作用 |
|---|---|---|
| `PORT` | `8791` | 监听端口 |
| `OMNIPARSER_OCR=0` | (开) | 关掉 OCR 文本框(只留图标检测,更快) |
| `OMNIPARSER_CONF` | `0.05` | YOLO 置信度阈(调低=多框=多召回但多噪声) |
| `OMNIPARSER_DEVICE` | 自动 | `mps` / `cpu` |
| `WAI_OMNIPARSER_MODELS` | `~/.wai/omniparser` | 统一模型目录(model.pt + easyocr/) |
| `OMNIPARSER_WEIGHT` | (空) | 直接指定 YOLO 权重文件路径,优先级最高 |

**召回不够**(某个能点的东西没被框住)→ 调低 `OMNIPARSER_CONF`、确认 OCR 开着;
**框太多太碎** → 调高 `OMNIPARSER_CONF`。

## 契约

```
POST /parse   body = 图像字节(PNG/JPEG,PIL 自动识别)
              200 → {"boxes":[{"bbox":[nx1,ny1,nx2,ny2],"label":str,"kind":"icon|text"}]}
                    bbox 为归一化 [0,1](左上→右下)
GET  /health  200 → {"ok":true,"ocr":bool}
```
