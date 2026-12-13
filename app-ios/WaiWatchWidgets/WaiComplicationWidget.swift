import SwiftUI
import WaiMobileCore
import WidgetKit

struct WaiComplicationEntry: TimelineEntry {
    let date: Date
    let summary: WatchComplicationSummary
}

struct WaiComplicationProvider: TimelineProvider {
    func placeholder(in context: Context) -> WaiComplicationEntry {
        WaiComplicationEntry(date: Date(), summary: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (WaiComplicationEntry) -> Void) {
        completion(WaiComplicationEntry(date: Date(), summary: WatchComplicationStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WaiComplicationEntry>) -> Void) {
        let now = Date()
        let entry = WaiComplicationEntry(date: now, summary: WatchComplicationStore.load())
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

/// 表盘复杂功能微型 8×8 WAI 像素精灵（与主端同点阵，随 Pantone 状态色变色）。
private struct WaiComplicationMascot: View {
    let tint: Color
    let size: CGFloat

    private static let art = [
        ".@....@.",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".##..##.",
        "..#..#..",
    ]

    var body: some View {
        Canvas { ctx, canvasSize in
            let cell = min(canvasSize.width / 8, canvasSize.height / 8)
            let ox = (canvasSize.width - cell * 8) / 2
            let oy = (canvasSize.height - cell * 8) / 2
            for (r, row) in Self.art.enumerated() {
                for (c, ch) in row.enumerated() where ch == "#" || ch == "@" {
                    let rect = CGRect(x: ox + CGFloat(c) * cell, y: oy + CGFloat(r) * cell, width: cell, height: cell)
                    ctx.fill(Path(rect), with: .color(ch == "@" ? Color.white : tint))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 表盘复杂功能视图：展示 WAI 像素精灵、四状态 Pantone 语义色与待决数，零网络依赖。
struct WaiComplicationEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WaiComplicationEntry

    private var tint: Color {
        switch entry.summary.status {
        case .running: return Color(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255)
        case .waiting: return Color(red: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255)
        case .done: return Color(red: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255)
        case .standby: return Color(red: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255)
        case .offline: return Color(red: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255)
        }
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 2) {
                        WaiComplicationMascot(tint: tint, size: 15)
                        if entry.summary.pendingCount > 0 {
                            Text("\(entry.summary.pendingCount)")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .foregroundStyle(tint)
                        } else {
                            Text("WAI")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        }
                    }
                }

            case .accessoryCorner:
                Text(entry.summary.pendingCount > 0 ? "\(entry.summary.pendingCount)" : "WAI")
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .foregroundStyle(tint)
                    .widgetLabel {
                        Text(entry.summary.headline)
                    }

            case .accessoryInline:
                Label {
                    Text(entry.summary.pendingCount > 0 ? "WAI · \(entry.summary.pendingCount) 项待处理" : "WAI · \(entry.summary.headline)")
                } icon: {
                    Image(systemName: entry.summary.pendingCount > 0 ? "bell.badge.fill" : "circle.fill")
                }

            default:
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(tint)
                        .frame(width: 4)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("WAI")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(tint)
                            if entry.summary.pendingCount > 0 {
                                Text("· \(entry.summary.pendingCount) 待处理")
                                    .font(.caption2.weight(.semibold))
                            }
                        }
                        Text(entry.summary.headline)
                            .font(.footnote.weight(.medium))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .widgetURL(URL(string: "waisland://inbox"))
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

struct WaiComplicationWidget: Widget {
    let kind = "WaiComplicationWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WaiComplicationProvider()) { entry in
            WaiComplicationEntryView(entry: entry)
        }
        .configurationDisplayName("WAI 状态")
        .description("显示 WAI 像素精灵、运行状态色与待审批数量，轻点直达收件箱。")
        .supportedFamilies([
            .accessoryCircular,
            .accessoryCorner,
            .accessoryRectangular,
            .accessoryInline,
        ])
    }
}

@main
struct WaiWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        WaiComplicationWidget()
    }
}
