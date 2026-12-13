import ActivityKit
import Foundation
import WaiMobileCore

/// 主 App 与 WaiActivityWidget 共用的 ActivityKit 契约（全部展示态经 ContentState 传递，无需 App Group）。
public struct WaiActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var snapshot: WaiLiveActivitySnapshot

        public init(snapshot: WaiLiveActivitySnapshot) {
            self.snapshot = snapshot
        }
    }

    public var instanceId: String

    public init(instanceId: String = "wai-singleton") {
        self.instanceId = instanceId
    }
}
