import AppKit
import SwiftUI

enum ThemeSlotPhase: String, Codable, Equatable, Sendable {
    case phase1
    case phase2
}

/// 全端 A–D 可扩展主题槽位注册表；未识别的外部 slotId 由清单保留并静默忽略。
enum ThemeSlotID: String, CaseIterable, Codable, Hashable, Sendable {
    // A. 全局品牌精灵与身份
    case brandSpriteAccessory = "brand.spriteAccessory"
    case brandAboutIcon = "brand.aboutIcon"
    case brandEyeAccent = "brand.eyeAccent"
    case brandSounds = "brand.sounds"

    // B. 会话区与输入区
    case chatHeaderGarland = "chat.headerGarland"
    case chatSideMargins = "chat.sideMargins"
    case chatEmptyHero = "chat.emptyHero"
    case composerShell = "composer.shell"
    case composerCornerCharm = "composer.cornerCharm"
    case composerSendFeedback = "composer.sendFeedback"
    case userBubbleSurface = "userBubble.surface"
    case userBubbleCornerAccent = "userBubble.cornerAccent"
    case chatDockSheen = "chat.dockSheen"
    case chatBackdropPattern = "chat.backdropPattern"
    case chatTimeDivider = "chat.timeDivider"
    case chatFenceRail = "chat.fenceRail"
    case chatMarkdownChrome = "chat.markdownChrome"
    case chatSlashAndSkeleton = "chat.slashAndSkeleton"

    // C. 主窗口壳层、侧边栏、Home、知识库/空间、右侧面板与设置
    case windowHeaderHairline = "window.headerHairline"
    case settingsAboutDroplist = "settings.aboutDroplist"
    case windowAmbientOverlay = "window.ambientOverlay"
    case sidebarCardChrome = "sidebar.cardChrome"
    case sidebarSelectionAndFooter = "sidebar.selectionAndFooter"
    case homeHeaderBadge = "home.headerBadge"
    case homeMarginsAndTimeline = "home.marginsAndTimeline"
    case homeDispatchAndScanBar = "home.dispatchAndScanBar"
    case rightPanelEmptyAndTabs = "rightPanel.emptyAndTabs"
    case wikiAndSpacesEmptyAndCss = "wikiAndSpaces.emptyAndCss"

    // D. 灵动岛与独立查看器浮窗
    case islandInnerRim = "island.innerRim"
    case islandNotchGarland = "island.notchGarland"
    case islandExpandedAmbient = "island.expandedAmbient"
    case islandIdleGreeting = "island.idleGreeting"
    case islandPillWhisper = "island.pillWhisper"
    case islandDividerAndStrip = "island.dividerAndStrip"
    case islandTransitionShell = "island.transitionShell"
    case viewerHeaderAndMargins = "viewer.headerAndMargins"

    var phase: ThemeSlotPhase {
        switch self {
        case .brandSpriteAccessory, .brandAboutIcon,
             .chatHeaderGarland, .chatSideMargins, .chatEmptyHero,
             .composerShell, .composerCornerCharm, .composerSendFeedback,
             .userBubbleSurface, .userBubbleCornerAccent, .chatDockSheen,
             .windowHeaderHairline, .settingsAboutDroplist,
             .islandInnerRim, .islandNotchGarland, .islandExpandedAmbient, .islandIdleGreeting:
            return .phase1
        default:
            return .phase2
        }
    }
}

enum ThemeOrnamentLevel: String, CaseIterable, Codable, Equatable, Sendable {
    case off
    case subtle
    case full

    var rank: Int {
        switch self {
        case .off: return 0
        case .subtle: return 1
        case .full: return 2
        }
    }

    var label: String {
        switch self {
        case .off: return "静默"
        case .subtle: return "点缀"
        case .full: return "完整"
        }
    }

    func allows(_ required: ThemeOrnamentLevel) -> Bool {
        self != .off && rank >= required.rank
    }

    static func parse(_ raw: String?) -> ThemeOrnamentLevel {
        raw.flatMap(ThemeOrnamentLevel.init(rawValue:)) ?? .full
    }
}

/// 跨 AppKit / SwiftUI 统一 sRGB 色值，支持 #RRGGBB 与 #RRGGBBAA。
struct ThemeColor: Equatable, Hashable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = min(max(r, 0), 1)
        self.g = min(max(g, 0), 1)
        self.b = min(max(b, 0), 1)
        self.a = min(max(a, 0), 1)
    }

    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let raw = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            self.init(
                r: Double((raw >> 16) & 0xFF) / 255,
                g: Double((raw >> 8) & 0xFF) / 255,
                b: Double(raw & 0xFF) / 255,
                a: 1
            )
        } else {
            self.init(
                r: Double((raw >> 24) & 0xFF) / 255,
                g: Double((raw >> 16) & 0xFF) / 255,
                b: Double((raw >> 8) & 0xFF) / 255,
                a: Double(raw & 0xFF) / 255
            )
        }
    }

    var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    func withAlpha(_ alpha: Double) -> ThemeColor {
        ThemeColor(r: r, g: g, b: b, a: alpha)
    }

    var cssValue: String {
        let ri = Int((r * 255).rounded())
        let gi = Int((g * 255).rounded())
        let bi = Int((b * 255).rounded())
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", ri, gi, bi)
        }
        return String(format: "rgba(%d,%d,%d,%.3f)", ri, gi, bi, a)
    }
}

// MARK: - theme.json v1 声明模型

struct ThemeAboutIconSpec: Codable, Equatable, Sendable {
    var path: String
    var pantoneNote: String?
}

/// 主题色令牌声明；严禁包含 WaiInk 四状态语义色以防止状态误读。
struct ThemeTokensSpec: Codable, Equatable, Sendable {
    var accent: String?
    var accentSecondary: String?
    var hairlineAccent: String?
    var composerFill: String?
    var composerBorder: String?
    var composerGlow: String?
    var sendFill: String?
    var sendForeground: String?
    var userBubbleFill: String?
    var userBubbleBorder: String?
    var islandRimStart: String?
    var islandRimEnd: String?
    var islandAmbientGlow: String?
    var dockSheen: String?
    var sidebarBorder: String?
    var sidebarSelection: String?
    var homeNowLine: String?
    var rightPanelTabAccent: String?
}

struct ThemeSpriteSpec: Codable, Equatable, Sendable {
    var minDisplaySize: Double?
    var palette: [String: String]?
    var standOverlay: [String]?
    var stepOverlay: [String]?
    var offsetRowsAboveBody: Int?
    var eyeBlinkAccent: String?
    var eyeSparkleArt: [String]?
}

struct ThemeCopySpec: Codable, Equatable, Sendable {
    var islandIdleGreeting: String?
    var composerPlaceholder: String?
    var emptyHeroGreeting: String?
    var homeHeaderBadge: String?
    var homeDispatchPlaceholder: String?

    static let empty = ThemeCopySpec()
}

enum ThemeSlotKind: String, Codable, Equatable, Sendable {
    case image
    case svg
    case pixelArt
    case pattern
    case borderGlow
    case gradientLine
    case particles
    case composite
    case unsupported

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ThemeSlotKind(rawValue: raw) ?? .unsupported
    }
}

enum ThemeSlotAnchor: String, Codable, Equatable, Sendable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing
    case topStretch
    case bottomStretch
    case leftEdge
    case rightEdge
    case center
    case fill
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ThemeSlotAnchor(rawValue: raw) ?? .unknown
    }
}

enum ThemeBlendMode: String, Codable, Equatable, Sendable {
    case normal
    case lighten
    case screen
    case plusLighter

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ThemeBlendMode(rawValue: raw) ?? .normal
    }
}

struct ThemeAccumulationSpec: Codable, Equatable, Sendable {
    struct BottomFloor: Codable, Equatable, Sendable {
        var enabled: Bool
        var maxHeight: Double?
        var backMaxHeight: Double?
        var crestColor: String?
        var baseColor: String?
        var backColor: String?
    }

    /// 粒子下落堆积运行期硬上限，防止遮挡输入区与底栏交互。
    static let maxBottomHeight: CGFloat = 28
    static let maxLedgeHeight: CGFloat = 14
    static let maxLedgeLip: CGFloat = 6

    var bottomFloor: BottomFloor?
    var surfaceLedges: [String]?
    var ledgeMaxHeight: Double?
    var ledgeMaxLip: Double?

    var clampedBottomHeight: CGFloat {
        min(Self.maxBottomHeight, max(0, CGFloat(bottomFloor?.maxHeight ?? 22)))
    }

    var clampedBackHeight: CGFloat {
        min(Self.maxBottomHeight, max(0, CGFloat(bottomFloor?.backMaxHeight ?? 28)))
    }

    var clampedLedgeHeight: CGFloat {
        min(Self.maxLedgeHeight, max(0, CGFloat(ledgeMaxHeight ?? 14)))
    }

    var clampedLedgeLip: CGFloat {
        min(Self.maxLedgeLip, max(0, CGFloat(ledgeMaxLip ?? 5.4)))
    }
}

/// 单槽位组合原语声明；未知 kind 与未知字段静默忽略以保持前后向兼容。
struct ThemeSlotSpec: Codable, Equatable, Sendable {
    static let maxParticleCount = 64
    static let maxCompositeDepth = 2

    var kind: ThemeSlotKind
    var level: ThemeOrnamentLevel?
    var asset: String?
    var svgPath: String?
    var svgViewBox: [Double]?
    var pixelArt: [String]?
    var pixelPalette: [String: String]?
    var anchor: ThemeSlotAnchor?
    var size: [Double]?
    var height: Double?
    var offset: [Double]?
    var inset: [Double]?
    var opacity: Double?
    var lineWidth: Double?
    var idleOpacity: Double?
    var hoverOpacity: Double?
    var expandedOpacity: Double?
    var busyOpacity: Double?
    var minWidth: Double?
    var minGutter: Double?
    var fadeStartGutter: Double?
    var blendMode: ThemeBlendMode?
    var activeOnly: Bool?
    var hideWhenDockVisible: Bool?
    var shape: String?
    var count: Int?
    var sizeRange: [Double]?
    var speedRange: [Double]?
    var colors: [String]?
    var accumulation: ThemeAccumulationSpec?
    var layers: [ThemeSlotSpec]?

    var requiredLevel: ThemeOrnamentLevel {
        level ?? .subtle
    }

    var clampedParticleCount: Int {
        min(Self.maxParticleCount, max(0, count ?? 16))
    }
}

/// 允许单个槽位解码失败时不拖垮整份清单。
private struct LossySlotMap: Decodable {
    let values: [String: ThemeSlotSpec]

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        var parsed: [String: ThemeSlotSpec] = [:]
        for key in container.allKeys {
            if let spec = try? container.decode(ThemeSlotSpec.self, forKey: key),
               spec.kind != .unsupported {
                parsed[key.stringValue] = spec
            }
        }
        values = parsed
    }
}

struct ThemeManifest: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var id: String
    var name: String
    var subtitle: String?
    var order: Int?
    var swatches: [String]?
    var aboutIcon: ThemeAboutIconSpec?
    var tokens: ThemeTokensSpec?
    var sprites: ThemeSpriteSpec?
    var slots: [String: ThemeSlotSpec]?
    var copy: ThemeCopySpec?
    var sounds: [String: String]?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, subtitle, order, swatches
        case aboutIcon, tokens, sprites, slots, copy, sounds
    }

    init(
        schemaVersion: Int = 1,
        id: String,
        name: String,
        subtitle: String? = nil,
        order: Int? = nil,
        swatches: [String]? = nil,
        aboutIcon: ThemeAboutIconSpec? = nil,
        tokens: ThemeTokensSpec? = nil,
        sprites: ThemeSpriteSpec? = nil,
        slots: [String: ThemeSlotSpec]? = nil,
        copy: ThemeCopySpec? = nil,
        sounds: [String: String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.order = order
        self.swatches = swatches
        self.aboutIcon = aboutIcon
        self.tokens = tokens
        self.sprites = sprites
        self.slots = slots
        self.copy = copy
        self.sounds = sounds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        subtitle = try? c.decode(String.self, forKey: .subtitle)
        order = try? c.decode(Int.self, forKey: .order)
        swatches = try? c.decode([String].self, forKey: .swatches)
        aboutIcon = try? c.decode(ThemeAboutIconSpec.self, forKey: .aboutIcon)
        tokens = try? c.decode(ThemeTokensSpec.self, forKey: .tokens)
        sprites = try? c.decode(ThemeSpriteSpec.self, forKey: .sprites)
        slots = (try? c.decode(LossySlotMap.self, forKey: .slots))?.values
        copy = try? c.decode(ThemeCopySpec.self, forKey: .copy)
        sounds = try? c.decode([String: String].self, forKey: .sounds)
    }
}

// MARK: - 解析后的运行期主题

struct ResolvedThemeTokens: Equatable, Sendable {
    let accent: ThemeColor
    let accentSecondary: ThemeColor
    let hairlineAccent: ThemeColor
    let composerFill: ThemeColor
    let composerBorder: ThemeColor
    let composerGlow: ThemeColor
    let sendFill: ThemeColor
    let sendForeground: ThemeColor
    let userBubbleFill: ThemeColor
    let userBubbleBorder: ThemeColor
    let islandRimStart: ThemeColor
    let islandRimEnd: ThemeColor
    let islandAmbientGlow: ThemeColor
    let dockSheen: ThemeColor
    let sidebarBorder: ThemeColor
    let sidebarSelection: ThemeColor
    let homeNowLine: ThemeColor
    let rightPanelTabAccent: ThemeColor

    /// 默认暗黑底座，与现有 DeskInk / WaiNSInk 像素一致。
    static let `default` = ResolvedThemeTokens(
        accent: ThemeColor(hex: "#418FDE")!,
        accentSecondary: ThemeColor(hex: "#26D07C")!,
        hairlineAccent: ThemeColor(r: 1, g: 1, b: 1, a: 0.08),
        composerFill: ThemeColor(r: 1, g: 1, b: 1, a: 0.05),
        composerBorder: ThemeColor(r: 1, g: 1, b: 1, a: 0.12),
        composerGlow: ThemeColor(r: 0, g: 0, b: 0, a: 0),
        sendFill: ThemeColor(r: 1, g: 1, b: 1, a: 0.92),
        sendForeground: ThemeColor(hex: "#191919")!,
        userBubbleFill: ThemeColor(r: 1, g: 1, b: 1, a: 0.12),
        userBubbleBorder: ThemeColor(r: 1, g: 1, b: 1, a: 0.0),
        islandRimStart: ThemeColor(r: 1, g: 1, b: 1, a: 0.0),
        islandRimEnd: ThemeColor(r: 1, g: 1, b: 1, a: 0.0),
        islandAmbientGlow: ThemeColor(r: 0, g: 0, b: 0, a: 0),
        dockSheen: ThemeColor(hex: "#418FDE")!,
        sidebarBorder: ThemeColor(r: 1, g: 1, b: 1, a: 0.08),
        sidebarSelection: ThemeColor(r: 1, g: 1, b: 1, a: 0.10),
        homeNowLine: ThemeColor(hex: "#418FDE")!.withAlpha(0.45),
        rightPanelTabAccent: ThemeColor(r: 1, g: 1, b: 1, a: 0.18)
    )

    static func resolve(from spec: ThemeTokensSpec?) -> ResolvedThemeTokens {
        let base = Self.default
        guard let spec else { return base }
        func pick(_ hex: String?, fallback: ThemeColor) -> ThemeColor {
            hex.flatMap(ThemeColor.init(hex:)) ?? fallback
        }
        return ResolvedThemeTokens(
            accent: pick(spec.accent, fallback: base.accent),
            accentSecondary: pick(spec.accentSecondary, fallback: base.accentSecondary),
            hairlineAccent: pick(spec.hairlineAccent, fallback: base.hairlineAccent),
            composerFill: pick(spec.composerFill, fallback: base.composerFill),
            composerBorder: pick(spec.composerBorder, fallback: base.composerBorder),
            composerGlow: pick(spec.composerGlow, fallback: base.composerGlow),
            sendFill: pick(spec.sendFill, fallback: base.sendFill),
            sendForeground: pick(spec.sendForeground, fallback: base.sendForeground),
            userBubbleFill: pick(spec.userBubbleFill, fallback: base.userBubbleFill),
            userBubbleBorder: pick(spec.userBubbleBorder, fallback: base.userBubbleBorder),
            islandRimStart: pick(spec.islandRimStart, fallback: base.islandRimStart),
            islandRimEnd: pick(spec.islandRimEnd, fallback: base.islandRimEnd),
            islandAmbientGlow: pick(spec.islandAmbientGlow, fallback: base.islandAmbientGlow),
            dockSheen: pick(spec.dockSheen, fallback: base.dockSheen),
            sidebarBorder: pick(spec.sidebarBorder, fallback: base.sidebarBorder),
            sidebarSelection: pick(spec.sidebarSelection, fallback: base.sidebarSelection),
            homeNowLine: pick(spec.homeNowLine, fallback: base.homeNowLine),
            rightPanelTabAccent: pick(spec.rightPanelTabAccent, fallback: base.rightPanelTabAccent)
        )
    }
}

struct ThemePixelCell: Equatable, Sendable {
    let col: Int
    let row: Int
    let color: ThemeColor
}

struct ThemePixelPoint: Equatable, Sendable {
    let col: Int
    let row: Int
}

struct ResolvedThemeSprite: Equatable, Sendable {
    let minDisplaySize: CGFloat
    let cols: Int
    let rows: Int
    let offsetRowsAboveBody: Int
    let standCells: [ThemePixelCell]
    let stepCells: [ThemePixelCell]
    let eyeBlinkAccent: ThemeColor?
    let eyeSparkleCells: [ThemePixelPoint]

    static func resolve(from spec: ThemeSpriteSpec?) -> ResolvedThemeSprite? {
        guard let spec,
              let stand = spec.standOverlay, !stand.isEmpty,
              let palette = spec.palette, !palette.isEmpty else { return nil }
        let colorMap = palette.compactMapValues(ThemeColor.init(hex:))
        guard !colorMap.isEmpty else { return nil }

        func parse(_ art: [String]) -> [ThemePixelCell] {
            var cells: [ThemePixelCell] = []
            for (r, row) in art.enumerated() {
                for (c, ch) in row.enumerated() where ch != "." {
                    if let color = colorMap[String(ch)] {
                        cells.append(ThemePixelCell(col: c, row: r, color: color))
                    }
                }
            }
            return cells
        }

        var sparkleCells: [ThemePixelPoint] = []
        if let eyeArt = spec.eyeSparkleArt {
            for (r, row) in eyeArt.enumerated() {
                for (c, ch) in row.enumerated() where ch == "*" {
                    sparkleCells.append(ThemePixelPoint(col: c, row: r))
                }
            }
        }

        let standCells = parse(stand)
        guard !standCells.isEmpty else { return nil }
        let stepArt = spec.stepOverlay ?? stand
        let stepCells = parse(stepArt)
        let cols = max(stand.map(\.count).max() ?? 8, stepArt.map(\.count).max() ?? 8)
        let rows = max(stand.count, stepArt.count)
        return ResolvedThemeSprite(
            minDisplaySize: CGFloat(spec.minDisplaySize ?? 17),
            cols: cols,
            rows: rows,
            offsetRowsAboveBody: max(0, spec.offsetRowsAboveBody ?? 2),
            standCells: standCells,
            stepCells: stepCells.isEmpty ? standCells : stepCells,
            eyeBlinkAccent: spec.eyeBlinkAccent.flatMap(ThemeColor.init(hex:)),
            eyeSparkleCells: sparkleCells
        )
    }
}

struct ResolvedTheme: Equatable, Sendable {
    static let defaultID = "default"

    let id: String
    let name: String
    let subtitle: String?
    let order: Int
    let isDefault: Bool
    let isBuiltIn: Bool
    let packDirectory: URL?
    let swatches: [ThemeColor]
    let aboutIconURL: URL?
    let tokens: ResolvedThemeTokens
    let sprites: ResolvedThemeSprite?
    let copy: ThemeCopySpec
    let slots: [String: ThemeSlotSpec]
    let sounds: [String: URL]

    static let `default` = ResolvedTheme(
        id: defaultID,
        name: "默认暗黑",
        subtitle: "WAI 原生暗色底座",
        order: 0,
        isDefault: true,
        isBuiltIn: true,
        packDirectory: nil,
        swatches: [ThemeColor(hex: "#191919")!, ThemeColor(hex: "#418FDE")!, ThemeColor(hex: "#21C45E")!],
        aboutIconURL: nil,
        tokens: .default,
        sprites: nil,
        copy: .empty,
        slots: [:],
        sounds: [:]
    )

    static func resolve(manifest: ThemeManifest, packDirectory: URL, isBuiltIn: Bool) -> ResolvedTheme {
        let aboutIconURL = manifest.aboutIcon.flatMap { Self.safeAssetURL(relativePath: $0.path, in: packDirectory) }
        var soundMap: [String: URL] = [:]
        if let rawSounds = manifest.sounds {
            for (effect, relPath) in rawSounds {
                if let url = Self.safeAssetURL(relativePath: relPath, in: packDirectory) {
                    soundMap[effect] = url
                }
            }
        }
        return ResolvedTheme(
            id: manifest.id,
            name: manifest.name,
            subtitle: manifest.subtitle,
            order: manifest.order ?? 100,
            isDefault: manifest.id == defaultID,
            isBuiltIn: isBuiltIn,
            packDirectory: packDirectory.standardizedFileURL,
            swatches: (manifest.swatches ?? []).compactMap(ThemeColor.init(hex:)),
            aboutIconURL: aboutIconURL,
            tokens: ResolvedThemeTokens.resolve(from: manifest.tokens),
            sprites: ResolvedThemeSprite.resolve(from: manifest.sprites),
            copy: manifest.copy ?? .empty,
            slots: manifest.slots ?? [:],
            sounds: soundMap
        )
    }

    func slot(_ id: ThemeSlotID) -> ThemeSlotSpec? {
        slots[id.rawValue]
    }

    func assetURL(relativePath: String) -> URL? {
        guard let packDirectory else { return nil }
        return Self.safeAssetURL(relativePath: relativePath, in: packDirectory)
    }

    /// 校验相对路径解析结果不逃逸主题包目录，防止符号链接或 ../ 路径穿越。
    static func safeAssetURL(relativePath: String, in packDirectory: URL) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let root = packDirectory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = root.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// 供 WKWebView 空间页实时同步的主题 CSS 变量字典。
    var webCSSVariables: [String: String] {
        [
            "--wai-theme-id": id,
            "--wai-accent": isDefault ? "#FFA300" : tokens.accent.cssValue,
            "--wai-accent-secondary": tokens.accentSecondary.cssValue,
        ]
    }

    /// 左翼闲置短问候（硬截断至 12 字符以适配收起态药丸左翼宽度）。
    var clampedIdleGreeting: String? {
        guard let raw = copy.islandIdleGreeting?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return String(raw.prefix(12))
    }
}
