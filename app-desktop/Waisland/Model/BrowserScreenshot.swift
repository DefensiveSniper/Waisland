import Foundation
import ImageIO
import os

extension BrowserDriver {
    struct Viewport: Equatable {
        let document: Int
        let navigation: Int
        let width, height, x, y, scale, zoom: Double
    }

    struct Shot {
        let id = UUID().uuidString
        let viewport: Viewport
        let width, height: Int
        let png: Data
    }

    private func viewport() async throws -> Viewport {
        let metrics = try await cdp.call("Page.getLayoutMetrics")
        guard let view = metrics["cssVisualViewport"] as? [String: Any],
              let width = view["clientWidth"] as? Double, let height = view["clientHeight"] as? Double,
              width > 0, height > 0 else { throw Failure(message: "浏览器视口尺寸无效") }
        return Viewport(document: cdp.page.document, navigation: cdp.page.navigation, width: width, height: height,
                        x: view["pageX"] as? Double ?? 0, y: view["pageY"] as? Double ?? 0,
                        scale: view["scale"] as? Double ?? 1, zoom: view["zoom"] as? Double ?? 1)
    }

    // 页面回复和工具共用一个通道，串行抓帧以免并发捕获同一合成表面。
    func capture(context: String = "") async throws -> Shot {
        let document = cdp.page.document
        while cdp.capturing && !cdp.page.closed { try await Task.sleep(for: .milliseconds(15)) }
        cdp.capturing = true
        defer { cdp.capturing = false }
        if cdp.page.readable { try await cdp.page.prepareClick() }
        let view = try await viewport()
        guard document == view.document, !cdp.page.closed else { throw Failure(message: "截图前页面已切换") }
        let start = ContinuousClock.now
        let log = Logger(subsystem: "Waisland", category: "BrowserCapture")
        let info = "\(context) document=\(document) viewport=\(view.width)x\(view.height) ready=\(cdp.page.readable)"
        do {
            let result = try await cdp.call("Page.captureScreenshot", ["format": "png"], timeout: 20)
            guard try await viewport() == view, let base64 = result["data"] as? String,
                  let data = Data(base64Encoded: base64),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int else {
                throw Failure(message: "视口已变化或图像无效，请重新截图")
            }
            log.debug("capture \(info, privacy: .public) elapsed=\(String(describing: start.duration(to: .now)))")
            return Shot(viewport: view, width: width, height: height, png: data)
        } catch {
            log.error("capture \(info, privacy: .public) elapsed=\(String(describing: start.duration(to: .now))) \(error.localizedDescription)")
            throw error
        }
    }

    func screenshot() async throws -> Data { try await capture().png }

    // 只有最近一张截图有效，审批后复核视口和实际画面，防止旧坐标落到新内容上。
    func click(shotID: String, x: Double, y: Double) async throws -> String {
        guard let shot, shot.id == shotID, x >= 0, y >= 0,
              x < Double(shot.width), y < Double(shot.height),
              try await viewport() == shot.viewport else { throw Failure(message: "坐标越界或截图已过期，请重新截图") }
        self.shot = nil
        let fresh = try await capture()
        guard fresh.viewport == shot.viewport, fresh.png == shot.png else {
            throw Failure(message: "画面发生变化，请重新截图")
        }
        try await dispatchClick(x * shot.viewport.width / Double(shot.width), y * shot.viewport.height / Double(shot.height))
        return "已派发坐标点击，请核对页面结果"
    }
}
