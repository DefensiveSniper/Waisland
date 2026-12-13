import CoreGraphics
import Foundation

/// 极简 SVG 路径解析:只认绝对坐标的 M L H V C Z(随包的几枚 logo 只用到这些),遇到别的命令返回 nil。
enum SVGPath {
    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private static let tokenPattern = try! NSRegularExpression(
        pattern: "[A-Za-z]|[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?")

    static func parse(_ d: String) -> CGPath? {
        let tokens = tokenize(d)
        let path = CGMutablePath()
        var index = 0
        var command: Character = "M"
        var current = CGPoint.zero

        func next() -> CGFloat? {
            guard index < tokens.count, case .number(let value) = tokens[index] else { return nil }
            index += 1
            return value
        }
        func point() -> CGPoint? {
            guard let x = next(), let y = next() else { return nil }
            return CGPoint(x: x, y: y)
        }

        while index < tokens.count {
            if case .command(let c) = tokens[index] {
                command = c
                index += 1
            }
            switch command {
            case "M":
                guard let p = point() else { return nil }
                path.move(to: p)
                current = p
                command = "L"   // M 之后成对的数字按 L 处理
            case "L":
                guard let p = point() else { return nil }
                path.addLine(to: p)
                current = p
            case "H":
                guard let x = next() else { return nil }
                current.x = x
                path.addLine(to: current)
            case "V":
                guard let y = next() else { return nil }
                current.y = y
                path.addLine(to: current)
            case "C":
                guard let c1 = point(), let c2 = point(), let p = point() else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p
            case "Z":
                path.closeSubpath()
                if index < tokens.count, case .number = tokens[index] { return nil }
            default:
                return nil
            }
        }
        return path.isEmpty ? nil : path
    }

    private static func tokenize(_ d: String) -> [Token] {
        let range = NSRange(d.startIndex..., in: d)
        return tokenPattern.matches(in: d, range: range).compactMap { match in
            guard let r = Range(match.range, in: d) else { return nil }
            let text = d[r]
            if let first = text.first, first.isLetter, text.count == 1 { return .command(first) }
            return Double(text).map { .number(CGFloat($0)) }
        }
    }
}
