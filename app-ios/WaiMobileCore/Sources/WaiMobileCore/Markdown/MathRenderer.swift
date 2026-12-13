import Foundation
#if canImport(AppKit)
import AppKit
public typealias WaiPlatformFont = NSFont
public typealias WaiPlatformColor = NSColor
#elseif canImport(UIKit)
import UIKit
public typealias WaiPlatformFont = UIFont
public typealias WaiPlatformColor = UIColor
#endif

/// LaTeX 子集 → 跨平台 NSAttributedString（保持在同一文本流里，支持选区复制）。
public enum MathRenderer {
    public static func attributed(
        _ latex: String,
        font: WaiPlatformFont,
        color: WaiPlatformColor,
        display: Bool = false
    ) -> NSAttributedString {
        var scanner = Scanner(latex)
        let out = NSMutableAttributedString()
        let base = Style(size: font.pointSize * (display ? 1.06 : 1), offset: 0, italic: false, bold: false)
        render(&scanner, into: out, style: base, font: font, color: color)
        trimEdges(out)
        return out
    }

    private static func trimEdges(_ s: NSMutableAttributedString) {
        let thin = CharacterSet(charactersIn: "\u{2009} ")
        while s.length > 0, let f = s.string.unicodeScalars.first, thin.contains(f) {
            s.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        while s.length > 0, let l = s.string.unicodeScalars.last, thin.contains(l) {
            s.deleteCharacters(in: NSRange(location: s.length - 1, length: 1))
        }
    }

    private static let spaced: Set<String> = [
        "≈", "∼", "≃", "≅", "≡", "≠", "≤", "≥", "≪", "≫", "∝", "≍", "≐",
        "→", "⇒", "←", "⇐", "↔", "⇔", "↦", "⇌", "⟶", "⟵", "⟹", "⟺",
        "∈", "∉", "⊂", "⊆", "⊃", "⊇", "±", "∓", "×", "÷", "=", "<", ">", "⋯",
    ]

    private struct Style {
        var size: CGFloat
        var offset: CGFloat
        var italic: Bool
        var bold: Bool
        var textMode = false

        func script(up: Bool) -> Style {
            Style(
                size: max(7, size * 0.72),
                offset: offset + (up ? size * 0.36 : -size * 0.16),
                italic: italic,
                bold: bold,
                textMode: textMode
            )
        }
    }

    private static func resolvedFont(_ style: Style, forceUpright: Bool) -> WaiPlatformFont {
        #if canImport(AppKit)
        var f = NSFont.systemFont(ofSize: style.size, weight: style.bold ? .semibold : .regular)
        if style.italic && !forceUpright {
            f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
        }
        return f
        #elseif canImport(UIKit)
        let base = UIFont.systemFont(ofSize: style.size, weight: style.bold ? .semibold : .regular)
        guard style.italic && !forceUpright else { return base }
        if let desc = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            return UIFont(descriptor: desc, size: style.size)
        }
        return UIFont.italicSystemFont(ofSize: style.size)
        #endif
    }

    private static func emit(
        _ text: String,
        _ style: Style,
        upright: Bool,
        into out: NSMutableAttributedString,
        color: WaiPlatformColor
    ) {
        guard !text.isEmpty else { return }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: resolvedFont(style, forceUpright: upright),
            .foregroundColor: color,
        ]
        if style.offset != 0 { attrs[.baselineOffset] = style.offset }
        out.append(NSAttributedString(string: text, attributes: attrs))
    }

    private static func emitSpaced(
        _ sym: String,
        _ style: Style,
        into out: NSMutableAttributedString,
        color: WaiPlatformColor
    ) {
        guard spaced.contains(sym) else {
            emit(sym, style, upright: true, into: out, color: color)
            return
        }
        let last = out.string.unicodeScalars.last
        if out.length > 0, last != " ", last != "\u{2009}" {
            emit("\u{2009}", style, upright: true, into: out, color: color)
        }
        emit(sym, style, upright: true, into: out, color: color)
        emit("\u{2009}", style, upright: true, into: out, color: color)
    }

    private struct Scanner {
        let chars: [Character]
        var i = 0
        init(_ s: String) { chars = Array(s) }
        var atEnd: Bool { i >= chars.count }
        func peek(_ k: Int = 0) -> Character? { i + k < chars.count ? chars[i + k] : nil }
        mutating func next() -> Character? { atEnd ? nil : { defer { i += 1 }; return chars[i] }() }

        mutating func group() -> String {
            skipSpaces()
            guard let c = peek() else { return "" }
            if c == "{" {
                i += 1
                var depth = 1, out = ""
                while let ch = next() {
                    if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1; if depth == 0 { break } }
                    out.append(ch)
                }
                return out
            }
            if c == "\\" {
                var out = String(next()!)
                while let ch = peek(), ch.isLetter { out.append(next()!) }
                return out
            }
            return String(next()!)
        }

        mutating func command() -> String {
            var name = ""
            while let ch = peek(), ch.isLetter { name.append(next()!) }
            if name.isEmpty, let ch = next() { name = String(ch) }
            return name
        }

        mutating func skipSpaces() { while let c = peek(), c == " " { i += 1 } }
    }

    private static func render(
        _ sc: inout Scanner,
        into out: NSMutableAttributedString,
        style: Style,
        font base: WaiPlatformFont,
        color: WaiPlatformColor
    ) {
        while let c = sc.next() {
            switch c {
            case "\\":
                let name = sc.command()
                if name.count > 1 || name.first?.isLetter == true { sc.skipSpaces() }
                renderCommand(name, &sc, into: out, style: style, font: base, color: color)
            case "^", "_":
                let body = sc.group()
                var sub = Scanner(body)
                render(&sub, into: out, style: style.script(up: c == "^"), font: base, color: color)
            case "{", "}":
                continue
            case " ":
                emit(" ", style, upright: true, into: out, color: color)
            case "*":
                emit("∗", style, upright: true, into: out, color: color)
            case "-":
                emit(style.textMode ? "-" : "−", style, upright: true, into: out, color: color)
            case "=", "<", ">":
                emitSpaced(String(c), style, into: out, color: color)
            default:
                var v = style
                let isVar = c.isLetter && c.isASCII && !style.textMode
                v.italic = isVar
                emit(String(c), v, upright: !isVar, into: out, color: color)
            }
        }
    }

    private static func renderCommand(
        _ name: String,
        _ sc: inout Scanner,
        into out: NSMutableAttributedString,
        style: Style,
        font base: WaiPlatformFont,
        color: WaiPlatformColor
    ) {
        if ["text", "mathrm", "operatorname", "mathsf", "textnormal"].contains(name) {
            var s = style; s.textMode = true
            var sub = Scanner(sc.group())
            render(&sub, into: out, style: s, font: base, color: color)
            return
        }
        if ["mathbf", "textbf", "boldsymbol"].contains(name) {
            var s = style; s.bold = true
            emit(sc.group(), s, upright: true, into: out, color: color)
            return
        }
        if ["mathit", "textit"].contains(name) {
            var s = style; s.italic = true
            emit(sc.group(), s, upright: false, into: out, color: color)
            return
        }
        if name == "frac" || name == "dfrac" || name == "tfrac" {
            let num = sc.group(), den = sc.group()
            func part(_ t: String) {
                let needsParens = t.contains(where: { "+-*/±".contains($0) }) || t.contains(" ")
                let wrap = needsParens && !(t.hasPrefix("(") && t.hasSuffix(")"))
                if wrap { emit("(", style, upright: true, into: out, color: color) }
                var s = Scanner(t)
                render(&s, into: out, style: style, font: base, color: color)
                if wrap { emit(")", style, upright: true, into: out, color: color) }
            }
            part(num)
            emit("/", style, upright: true, into: out, color: color)
            part(den)
            return
        }
        if name == "sqrt" {
            emit("√", style, upright: true, into: out, color: color)
            let body = sc.group()
            let wrap = body.count > 1
            if wrap { emit("(", style, upright: true, into: out, color: color) }
            var s = Scanner(body)
            render(&s, into: out, style: style, font: base, color: color)
            if wrap { emit(")", style, upright: true, into: out, color: color) }
            return
        }
        if ["left", "right", "big", "Big", "bigg", "Bigg"].contains(name) { return }
        if let space = spacing[name] {
            emit(space, style, upright: true, into: out, color: color)
            return
        }
        if let sym = symbols[name] {
            emitSpaced(sym, style, into: out, color: color)
            return
        }
        emit(name, style, upright: true, into: out, color: color)
    }

    private static let spacing: [String: String] = [
        ",": "\u{2009}", ";": " ", ":": "\u{2009}", "!": "", " ": " ",
        "quad": "\u{2003}", "qquad": "\u{2003}\u{2003}",
    ]

    private static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε",
        "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ",
        "tau": "τ", "upsilon": "υ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
        "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "approx": "≈", "sim": "∼", "simeq": "≃", "cong": "≅", "equiv": "≡", "neq": "≠", "ne": "≠",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "ll": "≪", "gg": "≫",
        "propto": "∝", "doteq": "≐", "asymp": "≍",
        "times": "×", "cdot": "·", "cdots": "⋯", "ldots": "…", "dots": "…", "div": "÷", "pm": "±",
        "mp": "∓", "ast": "∗", "star": "⋆", "circ": "∘", "bullet": "•", "oplus": "⊕", "otimes": "⊗",
        "to": "→", "rightarrow": "→", "Rightarrow": "⇒", "leftarrow": "←", "Leftarrow": "⇐",
        "leftrightarrow": "↔", "Leftrightarrow": "⇔", "mapsto": "↦",
        "rightleftharpoons": "⇌", "uparrow": "↑", "downarrow": "↓",
        "in": "∈", "notin": "∉", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "cup": "∪", "cap": "∩", "emptyset": "∅", "forall": "∀", "exists": "∃", "neg": "¬",
        "land": "∧", "lor": "∨", "therefore": "∴", "because": "∵",
        "sum": "∑", "prod": "∏", "int": "∫", "iint": "∬", "oint": "∮", "partial": "∂",
        "nabla": "∇", "infty": "∞", "sqrtsign": "√",
        "log": "log", "ln": "ln", "exp": "exp", "sin": "sin", "cos": "cos", "tan": "tan",
        "max": "max", "min": "min", "lim": "lim", "det": "det",
        "degree": "°", "circle": "○", "prime": "′", "angle": "∠", "perp": "⊥", "parallel": "∥",
        "hbar": "ℏ", "ell": "ℓ", "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ",
        "dagger": "†", "ddagger": "‡", "AA": "Å", "angstrom": "Å", "mathring": "",
        "unit": "", "si": "", "num": "", "mp1": "∓",
        "leftrightharpoons": "⇋", "longrightarrow": "⟶", "longleftarrow": "⟵",
        "Longrightarrow": "⟹", "implies": "⟹", "iff": "⟺", "colon": ":",
        "lbrace": "{", "rbrace": "}", "langle": "⟨", "rangle": "⟩", "vert": "|", "Vert": "‖",
        "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋",
        "overline": "", "widehat": "", "hat": "", "bar": "", "vec": "",
        "sf": "", "rm": "", "displaystyle": "", "textstyle": "", "limits": "", "nolimits": "",
        "%": "%", "&": "&", "#": "#", "_": "_", "{": "{", "}": "}", "$": "$",
    ]
}
