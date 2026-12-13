#!/usr/bin/env python3
"""OmniParser 视觉解析 sidecar —— wai computer-use 的「无 AX 兜底」传感器。

wai(Rust 内核)在 AX 树为空/过稀的 app(QQ/微信/网易云/Claude 桌面版等自绘/Electron)
上,会把「模型将看到的那张窗口截图」POST 到本服务;本服务用 OmniParser 的 YOLO 图标检测
(+ 可选 OCR)找出一屏「能点的区域」,以**归一化 [0,1]** 框返回;wai 据此在截图上打编号
(Set-of-Marks)并让 element_index 可点。见 wai/core/src/tools/handlers/computer/omniparser.rs。

契约(与 Rust 客户端严格对齐):
  POST /parse   body = 图像字节(PNG/JPEG 均可,PIL 自动识别)
                200 → {"boxes":[{"bbox":[nx1,ny1,nx2,ny2],"label":str,"kind":"icon|text"}]}
  GET  /health  200 → {"ok":true,"ocr":bool}

设计取舍:只做「检测框」,不做 Florence 图标描述(route-1 不需要——模型自己看得见截图,
标签只是锦上添花),因此比完整 OmniParser 轻得多、快得多。任何单请求内部异常 → 返回空 boxes,
绝不 500,保证 wai 侧永远能干净回退。

运行见同目录 README.md。开关:PORT(默认 8791)、OMNIPARSER_OCR=0 关 OCR、
OMNIPARSER_CONF(默认 0.05)、OMNIPARSER_DEVICE(mps|cpu,默认自动)。
"""
import io
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from PIL import Image

PORT = int(os.environ.get("PORT", "8791"))
CONF = float(os.environ.get("OMNIPARSER_CONF", "0.05"))
WANT_OCR = os.environ.get("OMNIPARSER_OCR", "1") not in ("0", "false", "no")  # 关掉=只图标框
# 统一模型目录(默认 ~/.wai/omniparser):YOLO 权重放这里的 model.pt。用 WAI_OMNIPARSER_MODELS 覆盖。
MODELS_DIR = os.path.expanduser(os.environ.get("WAI_OMNIPARSER_MODELS", "~/.wai/omniparser"))

_model = None          # YOLO 图标检测器(懒加载,一次)
_ocr_engine = None     # "vision"(macOS Vision) | None(Vision 不可用则只图标框)
_lock = threading.Lock()


def _device():
    d = os.environ.get("OMNIPARSER_DEVICE")
    if d:
        return d
    try:
        import torch
        if torch.backends.mps.is_available():
            return "mps"
    except Exception:
        pass
    return "cpu"


def _weight_path():
    """图标检测权重路径,按优先级:
      ① 环境变量 OMNIPARSER_WEIGHT 指向的文件;
      ② server.py 同目录下的 model.pt / icon_detect.pt(手动下载的直接丢这里即可);
      ③ 都没有 → hf_hub_download 自动下载(需网络,代理慢时很痛)。
    """
    env = os.environ.get("OMNIPARSER_WEIGHT")
    if env and os.path.exists(env):
        return env
    # 统一目录 MODELS_DIR 优先,其次 server.py 同目录(向后兼容)。
    here = os.path.dirname(os.path.abspath(__file__))
    for d in (MODELS_DIR, here):
        for name in ("model.pt", "icon_detect.pt", "icon_detect_model.pt"):
            p = os.path.join(d, name)
            if os.path.exists(p):
                return p
    from huggingface_hub import hf_hub_download
    return hf_hub_download("microsoft/OmniParser-v2.0", "icon_detect/model.pt")


def _load():
    """加载图标检测器(YOLO)+ 确认文字 OCR(macOS Vision)可用。"""
    global _model, _ocr_engine
    if _model is None:
        from ultralytics import YOLO
        weight = _weight_path()
        _model = YOLO(weight)
        print(f"[omniparser] icon detector loaded ({weight}) device={_device()}", flush=True)
    if not WANT_OCR:
        return
    # 文字 OCR = macOS Vision(神经引擎,快、中文好、系统自带零权重)。不可用则退化为只图标框。
    try:
        import Vision  # noqa: F401  (pyobjc-framework-Vision)
        import Quartz   # noqa: F401  (CGImage 转换)
        _ocr_engine = "vision"
        print("[omniparser] OCR engine = macOS Vision (ANE)", flush=True)
    except Exception as e:
        print(f"[omniparser] Vision 不可用({e}),只做图标检测、无文字框", flush=True)


def _vision_level():
    """Vision 识别档:0=Accurate(准) 1=Fast(快)。**热读** `~/.wai/omniparser/ocr_level`
    (内容 accurate/fast),缺则 env `OMNIPARSER_VISION_LEVEL`,再缺 Accurate。设置页改这个文件
    即可**即时切档,无需重启 sidecar**(每次 parse 读一次,成本忽略不计)。"""
    try:
        p = os.path.join(MODELS_DIR, "ocr_level")
        if os.path.exists(p):
            v = open(p).read().strip().lower()
            return 1 if v in ("fast", "1") else 0
    except Exception:
        pass
    return 1 if os.environ.get("OMNIPARSER_VISION_LEVEL", "").lower() in ("fast", "1") else 0


def _inside(a, b, pad=0.004):
    return a[0] >= b[0] - pad and a[1] >= b[1] - pad and a[2] <= b[2] + pad and a[3] <= b[3] + pad


def _vision_ocr(img):
    """macOS Vision 文字识别 → [(bbox_norm, text)]。bbox 归一化 [0,1] 且已翻 y 到**左上原点**
    (Vision 的 boundingBox 原点在左下)。跑在神经引擎上,一屏通常几百毫秒,中文良好。"""
    import Vision
    import Quartz
    from Foundation import NSData
    buf = io.BytesIO(); img.save(buf, format="PNG")
    raw = buf.getvalue()
    data = NSData.dataWithBytes_length_(raw, len(raw))
    src = Quartz.CGImageSourceCreateWithData(data, None)
    if src is None:
        return []
    cg = Quartz.CGImageSourceCreateImageAtIndex(src, 0, None)
    if cg is None:
        return []
    handler = Vision.VNImageRequestHandler.alloc().initWithCGImage_options_(cg, None)
    req = Vision.VNRecognizeTextRequest.alloc().init()
    req.setRecognitionLevel_(_vision_level())         # 0=Accurate 1=Fast(热读设置文件)
    req.setRecognitionLanguages_(["zh-Hans", "en"])
    req.setUsesLanguageCorrection_(True)
    ok, _err = handler.performRequests_error_([req], None)
    if not ok:
        return []
    res = []
    for obs in (req.results() or []):
        cand = obs.topCandidates_(1)
        if not cand or len(cand) == 0:
            continue
        text = cand[0].string()
        if not text or not text.strip():
            continue
        bb = obs.boundingBox()                        # 归一化,原点左下
        x, y, w, h = bb.origin.x, bb.origin.y, bb.size.width, bb.size.height
        res.append(([x, 1.0 - (y + h), x + w, 1.0 - y], text.strip()))  # → 左上原点
    return res


def _ocr_boxes(img):
    """文字框 [(bbox_norm, text)] —— macOS Vision;异常吞掉返回空,不影响图标框。"""
    if _ocr_engine != "vision":
        return []
    try:
        return _vision_ocr(img)
    except Exception as e:
        print(f"[omniparser] vision ocr error: {e}", flush=True)
        return []


def parse_image(data: bytes):
    """图像字节 → 归一化可点框列表。内部异常一律吞掉,返回已收集到的部分。"""
    img = Image.open(io.BytesIO(data)).convert("RGB")
    W, H = img.size
    icons, out = [], []
    # 1) 图标检测(YOLO)
    try:
        res = _model.predict(img, conf=CONF, iou=0.1, imgsz=1280,
                             device=_device(), verbose=False)[0]
        for b in res.boxes.xyxy.tolist():
            nb = [b[0] / W, b[1] / H, b[2] / W, b[3] / H]
            icons.append(nb)
            out.append({"bbox": [round(v, 4) for v in nb], "label": "", "kind": "icon"})
    except Exception as e:
        print(f"[omniparser] detect error: {e}", flush=True)
    # 2) 文本框(OCR = macOS Vision,见 _ocr_boxes):不在任何图标框内的才补
    # (文字按钮/链接/联系人名)。
    for nb, text in _ocr_boxes(img):
        if any(_inside(nb, ic) for ic in icons):
            continue
        out.append({"bbox": [round(v, 4) for v in nb], "label": text[:60], "kind": "text"})
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"  # 每请求后关连接,匹配 Rust 客户端「读到 EOF 收尾」

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send(200, {"ok": True, "ocr": _ocr_engine is not None, "engine": _ocr_engine})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/parse":
            self._send(404, {"error": "not found"})
            return
        try:
            n = int(self.headers.get("Content-Length", "0"))
            data = self.rfile.read(n) if n > 0 else b""
            with _lock:  # 检测器/OCR 非线程安全,串行化(sidecar 面向单个 wai 内核,够用)
                boxes = parse_image(data)
            self._send(200, {"boxes": boxes})
        except Exception as e:
            # 永不把异常抛给 wai:返回空 boxes,让 wai 干净回退到主模型视觉。
            print(f"[omniparser] request error: {e}", flush=True)
            self._send(200, {"boxes": []})

    def log_message(self, *a):  # 静音默认访问日志
        pass


def _watch_parent():
    """父进程守望:Waisland 传来它的 PID(WAI_PARENT_PID),每 3s 探一次;父进程没了
    (正常退出/强退/崩溃都算)就自杀,保证 sidecar 不成孤儿常驻占端口。normal-quit 时
    Waisland 也会显式 stop 我们,这是覆盖强退/崩溃的兜底(那时 stop 不会被调用)。"""
    ppid = os.environ.get("WAI_PARENT_PID", "")
    if not ppid.isdigit():
        return
    ppid = int(ppid)
    def loop():
        while True:
            try:
                os.kill(ppid, 0)
            except OSError:
                print("[omniparser] parent gone → exiting", flush=True)
                os._exit(0)
            time.sleep(3)
    threading.Thread(target=loop, daemon=True).start()


def main():
    print(f"[omniparser] loading models…", flush=True)
    _watch_parent()
    _load()
    # 预热:对一张空白图跑一遍检测(+OCR),把 YOLO/Vision 的首帧 JIT 开销(实测冷启 ~3s)
    # 摊在启动而非第一个真实请求上——否则内核首次 parse 容易吃满超时。
    try:
        buf = io.BytesIO()
        Image.new("RGB", (768, 512), (128, 128, 128)).save(buf, format="PNG")
        parse_image(buf.getvalue())
        print("[omniparser] warmed up", flush=True)
    except Exception as e:
        print(f"[omniparser] warmup skipped: {e}", flush=True)
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"[omniparser] ready on http://127.0.0.1:{PORT}  (POST /parse, GET /health)", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
