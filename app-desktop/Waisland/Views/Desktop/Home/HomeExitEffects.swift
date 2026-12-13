import AppKit
import Combine
import SwiftUI

/// 首页「等你处理」条目离场的特效:
/// - 先放着:条目碎成粒子,从左往右一片片剥落、往右上飘散;
/// - 收录:条目被抽出来,加速冲向侧边栏的主会话,途中右缘往左收,到达时主会话那一行闪一下,像被吸进去;
/// - 全部处理完:整张卡碎成粒子消散。
/// 时间线上报错卡点重试也走收录这一套:卡片飞进主会话,任务交给它重跑。
///
/// 条目一点,原位先隐身(位置还占着),离场画面由主窗口最上层的 `HomeExitEffectsLayer` 接着画、不接点击;
/// 粒子开始剥落(或条子飞起)后才从列表里拿掉、真正执行,下面的弹性上移补位 —— 补位早了会和还没飘走的粒子叠影。坐标统一用命名坐标系 `space`(挂在主窗口根视图上):首页里的条目与侧边栏里的主会话行
/// 在同一套坐标里,才知道往哪飞。
@MainActor
final class HomeExitEffects: ObservableObject {
    static let shared = HomeExitEffects()
    nonisolated static let space = "desktopRoot"

    struct Particle {
        let origin: CGPoint
        let velocity: CGVector
        let delay: Double
        let color: Color
        let size: CGFloat
    }

    enum Kind {
        case dissolve([Particle])
        case absorb(NSImage, from: CGRect, to: CGRect)
    }

    struct Effect: Identifiable {
        let id = UUID()
        let kind: Kind
        let start: Date
        let duration: Double
    }

    /// 粒子从开始剥落到消失的时长
    nonisolated static let particleLife = 0.75
    /// 从左到右剥落一遍的时长
    nonisolated static let sweep = 0.28
    static let absorbDuration = 0.62
    /// 隐身到让位的间隔:先放着等大半粒子起飞,收录等条子离开原位
    static let dissolveHold = 0.28
    static let absorbHold = 0.1
    /// 条目让位后,前后的条目补位用的弹性(先快后慢,略带回弹)
    static let settle = Animation.spring(response: 0.46, dampingFraction: 0.74)

    @Published private(set) var effects: [Effect] = []
    /// 点过、正在离场或等结果的条目:条目 id → 投稿 id。首页立刻把它从列表里拿掉
    @Published private(set) var hidden: [String: String] = [:]
    /// 已经点了、原位隐身但还占着位置的条目
    @Published private(set) var vanishing: Set<String> = []
    /// 每被吸收一次加一,主会话那一行据此闪一下
    @Published private(set) var absorbCount = 0
    /// 主会话在侧边栏里的位置(收录的终点),由那一行自己报
    var mainSessionFrame: CGRect = .zero
    /// 「等你处理」整张卡的位置,由卡自己报
    var panelFrame: CGRect = .zero
    /// 最后一条是点先放着 / 收录走的,整张卡已经碎过,列表变空时不用再碎一次
    var panelTaken = false
    /// 发起了收录、还没出结果的投稿
    private var approving: Set<String> = []
    /// 按投稿 id 让首页的「等你处理」替某一条点先放着 / 收录(离屏自检用,与真点一样走离场)
    let requests = PassthroughSubject<(heldID: String, absorb: Bool), Never>()
    /// 按报错卡的键替它点重试(离屏自检用)
    let retryRequests = PassthroughSubject<String, Never>()

    // MARK: 列表

    /// 原位隐身,`hold` 秒后从列表里拿掉并执行 `perform`(先放着 / 收录)
    func vanish(_ itemID: String, heldID: String, approve: Bool, hold: Double, perform: @escaping () -> Void) {
        vanishing.insert(itemID)
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            guard let self else { return }
            self.vanishing.remove(itemID)
            self.hidden[itemID] = heldID
            if approve { self.approving.insert(heldID) }
            perform()
        }
    }

    /// 报错卡点了重试:原位隐身,`hold` 秒后执行 `perform`(记下重试、交给主会话);
    /// 时间线随之把报错卡换成灰色记录,这时报错卡已不在,隐身标记跟着撤
    func handOff(_ key: String, hold: Double, perform: @escaping () -> Void) {
        vanishing.insert(key)
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            perform()
            self?.vanishing.remove(key)
        }
    }

    /// 列表或收录状态一变就对一次账:已经从数据里消失的不用再藏;收录失败(结果出来了、条目还在)的放回来。
    func reconcile(currentIDs: Set<String>, approvingNow: Set<String>) {
        for (itemID, heldID) in hidden {
            if !currentIDs.contains(itemID) {
                hidden[itemID] = nil
                approving.remove(heldID)
            } else if approving.contains(heldID), !approvingNow.contains(heldID) {
                hidden[itemID] = nil
                approving.remove(heldID)
            }
        }
    }

    // MARK: 特效

    /// 把一张截图碎成粒子消散。`cell` 是粒子边长(点)。
    func dissolve(_ image: CGImage, scale: CGFloat, frame: CGRect, cell: CGFloat = 3) {
        Task { @MainActor [weak self] in
            let particles = await Task.detached(priority: .userInitiated) {
                Self.particles(from: image, scale: scale, frame: frame, cell: cell)
            }.value
            guard let self, !particles.isEmpty else { return }
            self.add(Effect(kind: .dissolve(particles), start: Date(),
                            duration: Self.sweep + 0.1 + Self.particleLife))
        }
    }

    /// 条目冲向主会话并被吸收;主会话不在窗口里(侧边栏收起或移出了窗口)就退回粒子消散。
    func absorb(_ image: CGImage, scale: CGFloat, frame: CGRect) {
        guard mainSessionFrame.width > 1, mainSessionFrame.maxX > 1, mainSessionFrame.minY >= 0 else {
            return dissolve(image, scale: scale, frame: frame)
        }
        let nsImage = NSImage(cgImage: image, size: frame.size)
        add(Effect(kind: .absorb(nsImage, from: frame, to: mainSessionFrame), start: Date(),
                   duration: Self.absorbDuration))
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.absorbDuration * 0.92) { [weak self] in
            self?.absorbCount += 1
        }
    }

    private func add(_ effect: Effect) {
        effects.append(effect)
        DispatchQueue.main.asyncAfter(deadline: .now() + effect.duration + 0.05) { [weak self] in
            self?.effects.removeAll { $0.id == effect.id }
        }
    }

    /// 按格取样:每格取最不透明的那个像素(细边框、细笔画也取得到),几乎透明的格跳过。
    /// 剥落延迟随横向位置递增(从左往右),再加一点随机。
    nonisolated static func particles(from image: CGImage, scale: CGFloat, frame: CGRect, cell: CGFloat) -> [Particle] {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = data.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return [] }
        // 按实际像素与逻辑尺寸换算缩放比，兼容 1x 截图与调用方传入的屏幕缩放比
        let scaleX = frame.width > 1 ? CGFloat(w) / frame.width : scale
        let scaleY = frame.height > 1 ? CGFloat(h) / frame.height : scale
        let step = max(1, Int((cell * max(scaleX, scaleY)).rounded()))
        var out: [Particle] = []
        out.reserveCapacity((w / step) * (h / step))
        data.withUnsafeBufferPointer { pixels in
            for cy in stride(from: 0, to: h, by: step) {
                for cx in stride(from: 0, to: w, by: step) {
                    var i = 0
                    var a: UInt8 = 0
                    for y in cy..<min(cy + step, h) {
                        for x in cx..<min(cx + step, w) {
                            let k = (y * w + x) * 4
                            if pixels[k + 3] > a { a = pixels[k + 3]; i = k }
                        }
                    }
                    guard a > 24 else { continue }
                    let px = cx + step / 2, py = cy + step / 2
                    let alpha = Double(a) / 255
                    let color = Color(.sRGB, red: Double(pixels[i]) / 255 / alpha, green: Double(pixels[i + 1]) / 255 / alpha,
                                      blue: Double(pixels[i + 2]) / 255 / alpha, opacity: alpha)
                    let origin = CGPoint(x: frame.minX + CGFloat(px) / scaleX, y: frame.minY + CGFloat(py) / scaleY)
                    let across = Double((origin.x - frame.minX) / max(frame.width, 1))
                    out.append(Particle(origin: origin,
                                        velocity: CGVector(dx: .random(in: 18...86), dy: .random(in: -78 ... -14)),
                                        delay: sweep * across + .random(in: 0...0.1),
                                        color: color,
                                        size: cell * .random(in: 0.75...1.1)))
                }
            }
        }
        return out
    }

    /// 粒子网格为 3–4pt，统一按 1x 渲染可减少 4 倍像素扫描开销
    static func snapshot<V: View>(_ view: V, size: CGSize, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            .environment(\.waiTooltipsEnabled, false))
        renderer.scale = 1
        return renderer.cgImage
    }
}

/// 主窗口最上层:画离场中的粒子与飞行的条目。不接点击。
struct HomeExitEffectsLayer: View {
    @ObservedObject var effects = HomeExitEffects.shared

    var body: some View {
        TimelineView(.animation(paused: effects.effects.isEmpty)) { timeline in
            Canvas { context, _ in
                for effect in effects.effects {
                    let t = timeline.date.timeIntervalSince(effect.start)
                    switch effect.kind {
                    case .dissolve(let particles):
                        Self.drawDissolve(particles, at: t, in: &context)
                    case .absorb(let image, let from, let to):
                        Self.drawAbsorb(image, from: from, to: to, progress: min(max(t / effect.duration, 0), 1),
                                        in: &context)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// 没轮到的粒子原地不动(截图看上去还完整);轮到的往右上飘,越飘越淡越小,速度先快后慢。
    private static func drawDissolve(_ particles: [HomeExitEffects.Particle], at t: Double,
                                     in context: inout GraphicsContext) {
        let life = HomeExitEffects.particleLife
        for p in particles {
            let local = (t - p.delay) / life
            guard local < 1 else { continue }
            if local <= 0 {
                context.fill(Path(CGRect(x: p.origin.x - p.size / 2, y: p.origin.y - p.size / 2,
                                         width: p.size, height: p.size)), with: .color(p.color))
                continue
            }
            let travel = 1 - pow(1 - local, 2.2)              // 先快后慢
            let x = p.origin.x + p.velocity.dx * travel * life
            let y = p.origin.y + p.velocity.dy * travel * life
            let size = p.size * (1 - 0.55 * local)
            context.opacity = pow(1 - local, 1.4)
            context.fill(Path(CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size)),
                         with: .color(p.color))
            context.opacity = 1
        }
    }

    /// 位置加速冲向主会话(越来越快,像撞过去);宽度从右往左收(收得先快后慢);末段缩小淡出。
    private static func drawAbsorb(_ image: NSImage, from: CGRect, to: CGRect, progress t: Double,
                                   in context: inout GraphicsContext) {
        let move = pow(t, 2.3)
        let shrink = 1 - pow(1 - t, 2)
        let endWidth: CGFloat = 34
        let scale = 1 - 0.3 * move
        let height = from.height * scale
        let width = (from.width + (endWidth - from.width) * shrink) * scale
        let startX = from.minX, endX = to.minX + 10
        let startY = from.midY, endY = to.midY
        // 略向上拱一点再落进去
        let arc = -18 * sin(.pi * t)
        let x = startX + (endX - startX) * move
        let y = startY + (endY - startY) * move + arc
        let visible = CGRect(x: x, y: y - height / 2, width: max(width, 1), height: height)
        let opacity = t < 0.8 ? 1 : max(0, 1 - (t - 0.8) / 0.2)
        // 被抽出来:底下一层投影,浮在列表之上
        var shadow = context
        shadow.opacity = opacity * 0.9
        shadow.addFilter(.shadow(color: .black.opacity(0.55), radius: 10, x: 0, y: 5))
        shadow.fill(Path(roundedRect: visible, cornerRadius: 9 * scale), with: .color(.black))
        var layer = context
        layer.opacity = opacity
        layer.clip(to: Path(roundedRect: visible, cornerRadius: 9 * scale))
        layer.draw(Image(nsImage: image),
                   in: CGRect(x: x, y: y - height / 2, width: from.width * scale, height: height))
    }
}

/// 主会话那一行被吸收时闪一下:浅底亮起再退去,行内容轻轻放大回弹。
struct AbsorbPulse: ViewModifier {
    @ObservedObject var effects = HomeExitEffects.shared

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: PulseState(), trigger: effects.absorbCount) { view, state in
                view
                    .scaleEffect(state.scale)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(WaiInk.waiting.opacity(state.glow)))
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    SpringKeyframe(1.06, duration: 0.16, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.38, spring: .bouncy)
                }
                KeyframeTrack(\.glow) {
                    LinearKeyframe(0.32, duration: 0.12)
                    CubicKeyframe(0, duration: 0.6)
                }
            }
    }

    struct PulseState {
        var scale: CGFloat = 1
        var glow: Double = 0
    }
}
