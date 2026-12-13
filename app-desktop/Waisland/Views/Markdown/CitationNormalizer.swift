import Foundation
import WaiMobileCore

/// 桌面端引用归一入口：复用 WaiMobileCore 解析器并注入本机来源标题缓存。
enum CitationNormalizer {
    typealias Reference = WaiMobileCore.CitationNormalizer.Reference
    typealias Result = WaiMobileCore.CitationNormalizer.Result

    static func normalize(_ raw: String) -> Result {
        WaiMobileCore.CitationNormalizer.normalize(raw) { url in
            CitationSourceStore.shared.source(for: url)?.title
        }
    }

    static func isBadgeLabel(_ label: String) -> Bool {
        WaiMobileCore.CitationNormalizer.isBadgeLabel(label)
    }
}
