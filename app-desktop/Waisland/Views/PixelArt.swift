import AppKit
import SwiftUI

/// 岛的语义色（Pantone 取色）。
/// 岛上所有状态指示只用这四色，不引第五种。
enum WaiInk {
    static let running = Color(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255)  // 279 C
    static let waiting = Color(red: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255)  // 137 C
    static let done    = Color(red: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255)  // 7479 C
    /// 静默待命绿：岛没在干活时的常驻色（精灵专用，压到 0.34 档，不会和 `done` 的亮绿撞）。
    static let standby = Color(red: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255)
    /// 会话点列里的空闲会话。点只靠色相区分，这里不能也是绿。
    static let mute    = Color(red: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255)  // Cool Gray 7 C

    static func of(_ state: SessionDotState) -> Color {
        switch state {
        case .running:    return running
        case .waiting:    return waiting
        case .unreadDone: return done
        case .idle:       return standby
        case .dormant:    return standby
        }
    }
}

// MARK: - 像素画基元

/// 一帧像素画：`#` 机体、`@` 高亮（眼/触角尖）、`.` 空。
/// 字符串只在静态初始化时解析一次，绘制时走点列。
private struct PixelFrame {
    let cols: Int
    let rows: Int
    private let body: [(Int, Int)]
    private let glow: [(Int, Int)]

    init(_ art: [String]) {
        rows = art.count
        cols = art.map(\.count).max() ?? 0
        var body: [(Int, Int)] = [], glow: [(Int, Int)] = []
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() {
                if ch == "#" { body.append((c, r)) } else if ch == "@" { glow.append((c, r)) }
            }
        }
        self.body = body
        self.glow = glow
    }

    /// 方格边长取两轴较小者并居中，画布比例变化时精灵不拉伸；每格内缩 0.15 防相邻格接缝。
    func draw(_ ctx: inout GraphicsContext, _ size: CGSize, body bodyColor: Color, glow glowColor: Color) {
        let cell = min(size.width / CGFloat(cols), size.height / CGFloat(rows))
        let ox = (size.width - cell * CGFloat(cols)) / 2
        let oy = (size.height - cell * CGFloat(rows)) / 2
        func fill(_ points: [(Int, Int)], _ color: Color) {
            for (c, r) in points {
                let rect = CGRect(x: ox + CGFloat(c) * cell + 0.15, y: oy + CGFloat(r) * cell + 0.15,
                                  width: cell - 0.3, height: cell - 0.3)
                ctx.fill(Path(rect), with: .color(color))
            }
        }
        fill(body, bodyColor)
        fill(glow, glowColor)
    }
}

/// 站姿帧点阵（8×8）：PixelLogo 第二帧与表格右上角装饰精灵共用同一张图。
enum WaiSpriteStand {
    static let art = [".@....@.",
                      "...##...",
                      ".######.",
                      "#.@##@.#",
                      "########",
                      ".######.",
                      ".##..##.",
                      "..#..#.."]

    /// 供 AppKit 自绘（表格装饰层）用的点列：(列, 行)，body 机体 / glow 眼与触角尖。
    static let cells: (body: [(Int, Int)], glow: [(Int, Int)]) = {
        var body: [(Int, Int)] = [], glow: [(Int, Int)] = []
        for (r, row) in art.enumerated() {
            for (c, ch) in row.enumerated() {
                if ch == "#" { body.append((c, r)) } else if ch == "@" { glow.append((c, r)) }
            }
        }
        return (body, glow)
    }()
}

/// 静置精灵（单帧、无计时器）：表格右上角等装饰位专用，长会话多表并存零后台功耗。
struct PixelSpriteStatic: View {
    var tint: Color = WaiInk.standby
    var size: CGFloat = 16
    @ObservedObject private var themeStore = ThemeStore.shared

    init(tint: Color = WaiInk.standby, size: CGFloat = 16) {
        self.tint = tint
        self.size = size
    }

    var body: some View {
        let themeSprite: ResolvedThemeSprite? = {
            guard themeStore.isOrnamentActive(for: .subtle),
                  let sprite = themeStore.active.sprites,
                  size >= sprite.minDisplaySize else { return nil }
            return sprite
        }()
        Canvas { ctx, canvas in
            let totalCols = CGFloat(max(8, themeSprite?.cols ?? 8))
            let totalRows = CGFloat(8 + (themeSprite?.offsetRowsAboveBody ?? 0))
            let bodyColOffset = CGFloat(max(0, (themeSprite?.cols ?? 8) - 8)) * 0.5
            let bodyRowOffset = CGFloat(themeSprite?.offsetRowsAboveBody ?? 0)
            let cell = min(canvas.width / totalCols, canvas.height / totalRows)
            let ox = (canvas.width - cell * totalCols) / 2
            let oy = (canvas.height - cell * totalRows) / 2

            func fill(_ pts: [(Int, Int)], _ color: Color) {
                for (c, r) in pts {
                    ctx.fill(Path(CGRect(
                        x: ox + (CGFloat(c) + bodyColOffset) * cell + 0.15,
                        y: oy + (CGFloat(r) + bodyRowOffset) * cell + 0.15,
                        width: cell - 0.3, height: cell - 0.3
                    )), with: .color(color))
                }
            }
            fill(WaiSpriteStand.cells.body, tint.opacity(0.5))
            fill(WaiSpriteStand.cells.glow, tint)

            if let sprite = themeSprite {
                for item in sprite.standCells {
                    ctx.fill(Path(CGRect(
                        x: ox + CGFloat(item.col) * cell + 0.15,
                        y: oy + CGFloat(item.row) * cell + 0.15,
                        width: cell - 0.3, height: cell - 0.3
                    )), with: .color(item.color.swiftUIColor))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 左翼：WAI 小机

/// 品牌精灵：圆顶壳 + 面罩双眼 + 两根触角，取自 `wai-icon.svg` 里的 agent 造型。
/// 忙时两帧踏步，其余状态站定；机体用状态色的暗档、眼与触角尖用亮档。
struct PixelLogo: View {
    var state: SessionDotState
    var size: CGFloat = 20
    /// 不跟状态色时指定一个颜色(如品牌绿)
    var tint: Color?
    @ObservedObject private var themeStore = ThemeStore.shared

    init(state: SessionDotState, size: CGFloat = 20, tint: Color? = nil) {
        self.state = state
        self.size = size
        self.tint = tint
    }

    private static let gait = [
        PixelFrame(["..@..@..",
                    "...##...",
                    ".######.",
                    "#.@##@.#",
                    "########",
                    ".######.",
                    ".#.##.#.",
                    "#......#"]),
        PixelFrame(WaiSpriteStand.art),
    ]

    var body: some View {
        // running 踏步、waiting 慢闪、idle 偶发眨眼，都只在翻转时出帧；unreadDone 静止不出帧。
        let live = state == .running
        let themeSprite: ResolvedThemeSprite? = {
            guard themeStore.isOrnamentActive(for: .subtle),
                  let sprite = themeStore.active.sprites,
                  size >= sprite.minDisplaySize else { return nil }
            return sprite
        }()
        TimelineView(PixelBeatSchedule.of(state, blinkPeriod: 3.2, blinkLength: 0.13, gait: live ? 0.22 : nil)) { tl in
            Canvas { ctx, canvas in
                let t = tl.date.timeIntervalSinceReferenceDate
                let tint = self.tint ?? WaiInk.of(state)
                // waiting 站定（收足帧）避免和「等你确认」的慢闪抢注意力。
                let stepping = live && Int(t / 0.22) % 2 == 0
                let frame = Self.gait[stepping ? 0 : 1]
                let blink = state != .unreadDone && t.truncatingRemainder(dividingBy: 3.2) < 0.13
                // 慢闪压的是整体亮度：单压高亮档会让眼比机体还暗，读成两个空洞。
                let lull = state == .waiting && t.truncatingRemainder(dividingBy: 1.1) > 0.55 ? 0.5 : 1
                let bodyAlpha = state == .idle ? 0.34 : 0.5
                if let sprite = themeSprite {
                    let totalCols = CGFloat(max(8, sprite.cols))
                    let totalRows = CGFloat(8 + sprite.offsetRowsAboveBody)
                    let cell = min(canvas.width / totalCols, canvas.height / totalRows)
                    let ox = (canvas.width - cell * totalCols) / 2
                    let oy = (canvas.height - cell * totalRows) / 2
                    let bodyRect = CGRect(
                        x: ox + CGFloat(max(0, sprite.cols - 8)) * 0.5 * cell,
                        y: oy + CGFloat(sprite.offsetRowsAboveBody) * cell,
                        width: cell * 8,
                        height: cell * 8
                    )
                    ctx.drawLayer { layerCtx in
                        layerCtx.translateBy(x: bodyRect.minX, y: bodyRect.minY)
                        frame.draw(&layerCtx, bodyRect.size,
                                   body: tint.opacity(bodyAlpha * lull),
                                   glow: tint.opacity((blink ? bodyAlpha : 1) * lull))
                    }
                    let overlay = stepping ? sprite.stepCells : sprite.standCells
                    for item in overlay {
                        ctx.fill(Path(CGRect(
                            x: ox + CGFloat(item.col) * cell + 0.15,
                            y: oy + CGFloat(item.row) * cell + 0.15,
                            width: cell - 0.3, height: cell - 0.3
                        )), with: .color(item.color.withAlpha(item.color.a * lull).swiftUIColor))
                    }
                } else {
                    frame.draw(&ctx, canvas,
                               body: tint.opacity(bodyAlpha * lull),
                               glow: tint.opacity((blink ? bodyAlpha : 1) * lull))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 精灵节拍

/// 精灵只在画面真会变的时刻出帧（眨眼起止、等待慢闪翻转、踏步换脚），其余时间不重绘。
/// 每一帧都会让整个岛窗口走一遍布局与渲染，按固定帧率空转会挤占同一主线程上的滚动。
struct PixelBeatSchedule: TimelineSchedule {
    /// (周期, 周期内的翻转时刻)
    let beats: [(period: Double, marks: [Double])]

    static func of(_ state: SessionDotState, blinkPeriod: Double, blinkLength: Double,
                   gait: Double?) -> PixelBeatSchedule {
        guard state != .unreadDone else { return PixelBeatSchedule(beats: []) }
        var beats: [(period: Double, marks: [Double])] = [(blinkPeriod, [0, blinkLength])]
        if state == .waiting { beats.append((1.1, [0, 0.55])) }
        if let gait { beats.append((gait, [0])) }
        return PixelBeatSchedule(beats: beats)
    }

    func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        // 翻转点后挪 2ms 再出帧，避免取余落在边界另一侧而错过这一下
        let nudge = 0.002
        var t = start.timeIntervalSinceReferenceDate
        var first = true
        return AnyIterator {
            if first { first = false; return Date(timeIntervalSinceReferenceDate: t) }
            var next = Double.infinity
            for beat in beats {
                let base = (t / beat.period).rounded(.down) * beat.period
                for mark in beat.marks {
                    var candidate = base + mark + nudge
                    if candidate <= t { candidate += beat.period }
                    next = min(next, candidate)
                }
            }
            guard next.isFinite else { return nil }
            t = next
            return Date(timeIntervalSinceReferenceDate: t)
        }
    }
}

// MARK: - 右翼：W 眼

// MARK: - 像素窗基元（决策卡与 Markdown 表格共用）

/// 阶梯像素角矩形(8-bit 窗)：stairs 阶、步长 step。表格与卡片气泡用默认两阶，
/// 按钮/选项行/收起条用单阶(step 3)。stairs=2 时路径与旧实现逐点一致。
struct PixelWindowShape: Shape {
    var step: CGFloat = 4
    var stairs: Int = 2

    func path(in r: CGRect) -> Path {
        let s = step, n = max(1, stairs)
        let cut = CGFloat(n) * s
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY + cut))
        for k in 0..<n {                                   // 左上：向顶缘逐阶收进
            let x = r.minX + CGFloat(k) * s, y = r.minY + cut - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x + s, y: y))
            p.addLine(to: CGPoint(x: x + s, y: y - s))
        }
        p.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        for k in 0..<n {                                   // 右上
            let x = r.maxX - cut + CGFloat(k) * s, y = r.minY + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y + s))
            p.addLine(to: CGPoint(x: x + s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cut))
        for k in 0..<n {                                   // 右下
            let x = r.maxX - CGFloat(k) * s, y = r.maxY - cut + CGFloat(k) * s
            p.addLine(to: CGPoint(x: x - s, y: y))
            p.addLine(to: CGPoint(x: x - s, y: y + s))
        }
        p.addLine(to: CGPoint(x: r.minX + cut, y: r.maxY))
        for k in 0..<n {                                   // 左下
            let x = r.minX + cut - CGFloat(k) * s, y = r.maxY - CGFloat(k) * s
            p.addLine(to: CGPoint(x: x, y: y - s))
            p.addLine(to: CGPoint(x: x - s, y: y - s))
        }
        p.closeSubpath()
        return p
    }
}

/// 像素虚线(横)：block 宽方块段 + gap 空隙，静态 Canvas。
struct PixelDashLine: View {
    var block: CGFloat
    var gap: CGFloat
    var height: CGFloat
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            var x: CGFloat = 0
            while x < size.width {
                ctx.fill(Path(CGRect(x: x, y: 0, width: min(block, size.width - x), height: height)),
                         with: .color(color))
                x += block + gap
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }
}

/// 像素虚线(纵)：命令块左缘的琥珀轨等装饰位用，吃满所在行高。
struct PixelDashRail: View {
    var block: CGFloat = 4
    var gap: CGFloat = 2
    var width: CGFloat = 3
    var color: Color

    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height {
                ctx.fill(Path(CGRect(x: 0, y: y, width: width, height: min(block, size.height - y))),
                         with: .color(color))
                y += block + gap
            }
        }
        .frame(width: width)
    }
}

/// 像素单选(7×7)：环 = 机体档，选中中心 3×3 = 高亮档；替代 SF 圆形单选。
struct PixelRadio: View {
    var on: Bool
    var tint: Color
    var size: CGFloat = 14

    private static let ring = PixelFrame([".#####.", "#.....#", "#.....#", "#.....#",
                                          "#.....#", "#.....#", ".#####."])
    private static let dot = PixelFrame([".#####.", "#.....#", "#.@@@.#", "#.@@@.#",
                                         "#.@@@.#", "#.....#", ".#####."])

    var body: some View {
        let frame = on ? Self.dot : Self.ring
        let ring = tint.opacity(on ? 0.85 : 0.6)
        return Canvas { ctx, canvas in
            frame.draw(&ctx, canvas, body: ring, glow: tint)
        }
        .frame(width: size, height: size)
    }
}

/// 像素箭头(7×4)：卡片收起/展开指示。
struct PixelChevron: View {
    var up: Bool
    var tint: Color = .white

    private static let down = PixelFrame(["#.....#", ".#...#.", "..#.#..", "...#..."])
    private static let upFrame = PixelFrame(["...#...", "..#.#..", ".#...#.", "#.....#"])

    var body: some View {
        Canvas { ctx, canvas in
            (up ? Self.upFrame : Self.down).draw(&ctx, canvas, body: tint, glow: tint)
        }
        .frame(width: 14, height: 8)
    }
}

/// speech 气泡的像素尾巴：边线色台阶包窗底色内芯，底行盖住气泡上边线(整格实心不留缝)。
struct PixelSpeechTail: View {
    var border: Color
    var fill: Color
    var cell: CGFloat = 3

    private static let art = ["...##...", "..#@@#..", ".#@@@@#.", "#@@@@@@#", "@@@@@@@@"]

    var body: some View {
        Canvas { ctx, _ in
            for (r, row) in Self.art.enumerated() {
                for (c, ch) in row.enumerated() where ch != "." {
                    ctx.fill(Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell,
                                         width: cell, height: cell)),
                             with: .color(ch == "#" ? border : fill))
                }
            }
        }
        .frame(width: 8 * cell, height: 5 * cell)
    }
}

// MARK: - 右翼：W 眼

/// 品牌字母 W：两条外臂的中段各加粗一格并点亮成眼。
/// 眨眼不换帧——高亮档降到机体色即可，13×8 只需要这一张图。
struct PixelEye: View {
    var state: SessionDotState
    @ObservedObject private var themeStore = ThemeStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(state: SessionDotState) {
        self.state = state
    }

    /// 13 列 8 行，中峰在 col6，左右严格镜像；外臂斜率 3/7（每 7 行内收 3 格）。
    private static let mark = PixelFrame(["#.....#.....#",
                                          "#.....#.....#",
                                          ".@@..#.#..@@.",
                                          ".@@..#.#..@@.",
                                          "..#.#...#.#..",
                                          "..#.#...#.#..",
                                          "...#.....#...",
                                          "...#.....#..."])

    var body: some View {
        let themeSprite: ResolvedThemeSprite? = {
            guard !themeStore.active.isDefault,
                  themeStore.isOrnamentActive(for: .subtle),
                  let sprite = themeStore.active.sprites,
                  sprite.eyeBlinkAccent != nil,
                  !sprite.eyeSparkleCells.isEmpty else { return nil }
            return sprite
        }()
        TimelineView(PixelBeatSchedule.of(state, blinkPeriod: 3.4, blinkLength: 0.12, gait: nil)) { tl in
            Canvas { ctx, canvas in
                let t = tl.date.timeIntervalSinceReferenceDate
                let tint = WaiInk.of(state)
                let blink = !reduceMotion && state != .unreadDone && t.truncatingRemainder(dividingBy: 3.4) < 0.12
                let lull = (!reduceMotion && state == .waiting && t.truncatingRemainder(dividingBy: 1.1) > 0.55) ? 0.5 : 1
                let bodyAlpha = state == .idle ? 0.34 : 0.5
                let eyeAlpha = state == .idle ? 0.7 : 1
                Self.mark.draw(&ctx, canvas,
                               body: tint.opacity(bodyAlpha * lull),
                               glow: tint.opacity((blink ? bodyAlpha : eyeAlpha) * lull))
                // 仅在非默认主题眨眼帧叠加星芒点阵，不干扰状态主语义色。
                if blink, let sprite = themeSprite, let accent = sprite.eyeBlinkAccent {
                    let cell = min(canvas.width / 13, canvas.height / 8)
                    let ox = (canvas.width - cell * 13) / 2
                    let oy = (canvas.height - cell * 8) / 2
                    let sparkleAlpha = (state == .idle ? 0.58 : 0.96) * lull
                    let color = accent.swiftUIColor.opacity(sparkleAlpha)
                    for pt in sprite.eyeSparkleCells {
                        let rect = CGRect(x: ox + CGFloat(pt.col) * cell + 0.15,
                                          y: oy + CGFloat(pt.row) * cell + 0.15,
                                          width: cell - 0.3, height: cell - 0.3)
                        ctx.fill(Path(rect), with: .color(color))
                    }
                }
            }
        }
        .frame(width: 26, height: 16)
    }
}

/// 原生 AppKit W 眼（与 `PixelEye` 点阵与节拍一致，隐藏或窗口遮挡时自动停表）。
@MainActor
final class PixelEyeNSView: WaiAnimatedNSView {
    private static let markArt = [
        "#.....#.....#",
        "#.....#.....#",
        ".@@..#.#..@@.",
        ".@@..#.#..@@.",
        "..#.#...#.#..",
        "..#.#...#.#..",
        "...#.....#...",
        "...#.....#...",
    ]

    private static let markCells: (body: [(Int, Int)], glow: [(Int, Int)]) = {
        var body: [(Int, Int)] = [], glow: [(Int, Int)] = []
        for (r, row) in markArt.enumerated() {
            for (c, ch) in row.enumerated() {
                if ch == "#" { body.append((c, r)) } else if ch == "@" { glow.append((c, r)) }
            }
        }
        return (body, glow)
    }()

    var state: SessionDotState {
        didSet {
            guard state != oldValue else { return }
            needsDisplay = true
            rescheduleBeat()
        }
    }

    private nonisolated(unsafe) var beatTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var wasVisible = false

    init(state: SessionDotState) {
        self.state = state
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 16))
        clipsToBounds = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        beatTimer?.invalidate()
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 16) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func visibilityDidChange() {
        let visible = isEffectivelyVisible
        guard visible != wasVisible else { return }
        wasVisible = visible
        if visible {
            needsDisplay = true
            rescheduleBeat()
        } else {
            beatTimer?.invalidate()
            beatTimer = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let t = Date().timeIntervalSinceReferenceDate
        let tint = WaiNSInk.of(state)
        let blink = !reduced && state != .unreadDone && t.truncatingRemainder(dividingBy: 3.4) < 0.12
        let lull: CGFloat = (!reduced && state == .waiting && t.truncatingRemainder(dividingBy: 1.1) > 0.55) ? 0.5 : 1
        let bodyAlpha: CGFloat = state == .idle ? 0.34 : 0.5
        let eyeAlpha: CGFloat = state == .idle ? 0.7 : 1

        let cell = min(bounds.width / 13, bounds.height / 8)
        let ox = (bounds.width - cell * 13) / 2
        let oy = (bounds.height - cell * 8) / 2

        func fill(_ pts: [(Int, Int)], _ color: NSColor) {
            ctx.setFillColor(color.cgColor)
            for (c, r) in pts {
                let rect = CGRect(x: ox + CGFloat(c) * cell + 0.15, y: oy + CGFloat(r) * cell + 0.15,
                                  width: cell - 0.3, height: cell - 0.3)
                ctx.fill(rect)
            }
        }
        fill(Self.markCells.body, tint.withAlphaComponent(bodyAlpha * lull))
        fill(Self.markCells.glow, tint.withAlphaComponent((blink ? bodyAlpha : eyeAlpha) * lull))
        // 仅在非默认主题眨眼帧叠加暖金星芒，保持右翼宽度与四语义色不变。
        let store = ThemeStore.shared
        if blink, !store.active.isDefault, store.isOrnamentActive(for: .subtle),
           let sprite = store.active.sprites,
           let accent = sprite.eyeBlinkAccent,
           !sprite.eyeSparkleCells.isEmpty {
            let sparkleAlpha: CGFloat = (state == .idle ? 0.58 : 0.96) * lull
            fill(sprite.eyeSparkleCells.map { ($0.col, $0.row) },
                 accent.nsColor.withAlphaComponent(sparkleAlpha))
        }
    }

    private func rescheduleBeat() {
        beatTimer?.invalidate()
        beatTimer = nil
        guard isEffectivelyVisible, state != .unreadDone,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = Date().timeIntervalSinceReferenceDate
        var beats: [(period: Double, marks: [Double])] = [(3.4, [0, 0.12])]
        if state == .waiting { beats.append((1.1, [0, 0.55])) }
        var next = Double.infinity
        for beat in beats {
            let base = (now / beat.period).rounded(.down) * beat.period
            for mark in beat.marks {
                var candidate = base + mark + 0.002
                if candidate <= now { candidate += beat.period }
                next = min(next, candidate)
            }
        }
        guard next.isFinite else { return }
        let delay = max(0.02, next - now)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isEffectivelyVisible else { return }
                self.needsDisplay = true
                self.rescheduleBeat()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        beatTimer = timer
    }
}
