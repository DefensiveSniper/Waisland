#!/usr/bin/env python3
"""Synthesize WAI 的状态音效 —— 复刻 Vibe Island 的 `builtin8bit` 芯片音(chiptune)。

逆向依据(全部来自 Vibe Island 自己的运行时日志 ~/Library/Logs/VibeIsland,
`synth.play.started` 事件):它的内建事件音 source=**builtin8bit**(方波/脉冲波芯片音,
不是开场那段 onboarding-ceremony.wav 的氛围 pad),synth.v2=false,buffer.format=
48000Hz/1ch。每个事件的**时长与峰值是实测精确值**,见下表。音符序列在其二进制里由代码
按 MIDI 计算、无常量音表可提取,故这里按经典芯片音语汇、贴合每个事件的实测时长/峰值/语义
重新谱写(不搬运 wav)。产物仍是可被 SoundPlayer 的 AVAudioUnitTimePitch 图整体 ±12
半音变调的裸 PCM。纯标准库,无第三方依赖。

Vibe Island 实测事件规格(48kHz 单声道):
  task.acknowledge → 10560f/0.220s peak0.360   （→ submit）
  task.complete    → 52800f/1.100s peak0.480   （→ done）
  task.error       → 24000f/0.500s peak0.570   （→ error,最响=强调）
  input.required   → 28800f/0.600s peak0.405（standard）/ 19200f/0.400s peak0.389（question）（→ approval）
  session.start    → 24000f/0.500s peak0.465   （→ summon 借「启动/唤醒」意象）
  vibe.idle.reminder→16800f/0.350s peak0.186   （最轻）
  user.spam/resource.limit/app.launch … 略

Run:  python3 tools/gen-sounds.py
输出:48kHz、16-bit、单声道 WAV 到 app-desktop/Resources/Sounds/。
"""
import math
import struct
import wave
from pathlib import Path

SR = 48000  # 与 Vibe Island 合成缓冲的 buffer.format(48000Hz/1ch)一致

# 音高(Hz),经典 C 大调芯片音音域
N = {
    "C3": 130.81, "E3": 164.81, "F3": 174.61, "G3": 196.00, "A3": 220.00,
    "C4": 261.63, "D4": 293.66, "E4": 329.63, "F4": 349.23, "G4": 392.00, "A4": 440.00, "B4": 493.88,
    "C5": 523.25, "D5": 587.33, "E5": 659.25, "F5": 698.46, "G5": 783.99, "A5": 880.00, "B5": 987.77,
    "C6": 1046.50, "D6": 1174.66, "E6": 1318.51,
}


def pulse(freq, dur, *, duty=0.5, peak=0.5, attack=0.002, hold=None, dtau=None,
          release=0.010, vibrato=0.0, bend=0.0):
    """一个 NES 脉冲声道式的方波音符。

    duty=占空比(0.5 方波,芯片音音色核心;0.25/0.125 更亮/更尖鼻音)。
    包络=极快起音 attack → 恒幅保持 hold 秒(None=整段保持到 release)→ 指数衰减 dtau
    (None=不衰减)→ 尾端 release 淡出(去咔哒)。逆向自 Vibe Island 实录:它的完成音尾
    高音正是「保持一段再指数衰减」,而 error 是纯恒幅方波(hold=None)。
    vibrato=颤音深度(半音),bend=整段线性变调(半音,正上负下)。"""
    n = int(SR * dur)
    out = [0.0] * n
    for i in range(n):
        t = i / SR
        f = freq * (2 ** ((bend * (t / dur) + vibrato * math.sin(2 * math.pi * 6.0 * t)) / 12.0))
        phase = (f * t) % 1.0
        s = 1.0 if phase < duty else -1.0
        if t < attack:
            env = t / attack
        else:
            te = t - attack
            if hold is None or te <= hold:
                env = 1.0
            elif dtau:
                env = math.exp(-(te - hold) / dtau)   # 保持后指数衰减
            else:
                env = 1.0
        rem = dur - t
        if rem < release:
            env *= rem / release
        out[i] = s * peak * env
    return out


def seq(notes):
    """把若干 (samples) 首尾相接成单声部序列。"""
    buf = []
    for s in notes:
        buf.extend(s)
    return buf


def fit(samples, frames, target_peak):
    """忠实收口:①按 Vibe Island 实测峰值归一 ②补/裁到实测精确帧数(时长对齐)。"""
    peak = max((abs(s) for s in samples), default=0.0)
    if peak > 0:
        k = target_peak / peak
        samples = [s * k for s in samples]
    if len(samples) < frames:
        samples = samples + [0.0] * (frames - len(samples))
    else:
        samples = samples[:frames]
        # 硬裁后补一小段淡出防咔哒
        fn = min(len(samples), int(SR * 0.008))
        for i in range(len(samples) - fn, len(samples)):
            samples[i] *= (len(samples) - i) / fn
    return samples


def write_wav(path, samples):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "w") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        frames = bytearray()
        for s in samples:
            v = max(-1.0, min(1.0, s))
            frames += struct.pack("<h", int(v * 32767))
        w.writeframes(bytes(frames))


def build():
    """5 个事件音:经典芯片音语汇,贴合 Vibe Island 每个事件的实测时长/峰值/语义。"""
    E = {}

    # submit ← task.acknowledge(0.220s, peak0.360)—— 极短「已收到」上行 blip:C5→G5
    E["submit"] = fit(seq([
        pulse(N["C5"], 0.095, duty=0.5, peak=0.5),
        pulse(N["G5"], 0.120, duty=0.5, peak=0.5),
    ]), 10560, 0.360)

    # done ← task.complete —— **逐音对齐 Vibe Island 实录**(process-tap 捕获):E5(45ms)→
    # G5(90ms)→C6 长持;纯 50% 方波(实测谐波 100/0/33/0/20)、**无低音层**、无颤音。C6 满幅
    # 保持约 0.28s 再指数衰减(τ≈0.10s)到近无声——这条长尾高音正是它「完成」的招牌。
    # 「完成回复」与「后台会话提示音」两设置项共用这一个 done 音。
    E["done"] = fit(seq([
        pulse(N["E5"], 0.045, duty=0.5, peak=0.5, attack=0.003, release=0.008),
        pulse(N["G5"], 0.090, duty=0.5, peak=0.5, attack=0.003, release=0.008),
        pulse(N["C6"], 0.720, duty=0.5, peak=0.5, attack=0.005, hold=0.28, dtau=0.13, release=0.05),
    ]), 52800, 0.480)   # 帧数对齐 VI task.complete(52800f/1.1s;可闻~0.9s,余为静音尾)

    # error ← task.error —— 逆向自 Vibe Island 实录(Core Audio process-tap 捕获它的真实输出):
    # 下行 F 大调琶音 C4→A3→F3(三级下行、落在根音,柔而非刺),**纯 50% 方波**(实测谐波仅
    # 奇次 h3≈37%/h5≈17%=方波指纹),无颤音/无滑音/无低音层。原先猜的 B4→F4「waah」下滑是
    # 错的,已按实录改写。峰值/时长对齐日志(24000f/0.5s,peak0.570)。
    E["error"] = fit(seq([
        pulse(N["C4"], 0.105, duty=0.5, peak=0.5, attack=0.003, release=0.010),
        pulse(N["A3"], 0.130, duty=0.5, peak=0.5, attack=0.003, release=0.010),
        pulse(N["F3"], 0.165, duty=0.5, peak=0.5, attack=0.003, release=0.030),
    ]), 24000, 0.570)

    # approval ← input.required(0.600s, peak0.405)—— 礼貌「问句」:上行两音后停顿再上行收在
    # C6(悬而未决=等你),duty 0.5 干净
    E["approval"] = fit(seq([
        pulse(N["E5"], 0.130, duty=0.5, peak=0.5),
        pulse(N["A5"], 0.140, duty=0.5, peak=0.5),
        [0.0] * int(SR * 0.070),                     # 停顿
        pulse(N["A5"], 0.110, duty=0.5, peak=0.5),
        pulse(N["C6"], 0.150, duty=0.5, peak=0.5, release=0.04),
    ]), 28800, 0.405)

    # summon ← session.start(0.500s, peak0.465)—— 启动/唤醒式上行琶音 C5-E5-G5→C6 长持
    E["summon"] = fit(seq([
        pulse(N["C5"], 0.095, duty=0.5, peak=0.5),
        pulse(N["E5"], 0.095, duty=0.5, peak=0.5),
        pulse(N["G5"], 0.095, duty=0.5, peak=0.5),
        pulse(N["C6"], 0.210, duty=0.5, peak=0.5, hold=0.05, dtau=0.20, release=0.05),
    ]), 24000, 0.465)

    return E


def main():
    root = Path(__file__).resolve().parent.parent
    out_dir = root / "app-desktop" / "Resources" / "Sounds"  # SoundPlayer/build-app.sh 实际读取处
    for name, samples in build().items():
        path = out_dir / f"{name}.wav"
        write_wav(path, samples)
        print(f"  ✓ {path.relative_to(root)}  ({len(samples)/SR*1000:.0f}ms)")
    print(f"✅ wrote effects to {out_dir.relative_to(root)}")


if __name__ == "__main__":
    main()
