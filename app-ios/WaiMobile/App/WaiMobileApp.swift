@preconcurrency import BackgroundTasks
import SwiftUI
import UIKit

@MainActor
final class WaiMobileAppDelegate: NSObject, UIApplicationDelegate {
    static var refreshHandler: (@MainActor () async -> Bool)?

    static var bgRefreshIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "waisland.mobile").refresh"
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        LocalNotificationCoordinator.shared.configureAtLaunch()
        let taskID = Self.bgRefreshIdentifier
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                Self.handleBackgroundRefresh(refreshTask)
            }
        }
        return true
    }

    static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: bgRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handleBackgroundRefresh(_ task: BGAppRefreshTask) {
        scheduleBackgroundRefresh()
        let work = Task { @MainActor in
            let ok = await (refreshHandler?() ?? false)
            task.setTaskCompleted(success: ok)
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}

@main
struct WaiMobileApp: App {
    @UIApplicationDelegateAdaptor(WaiMobileAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = MobileBridgeModel()

    var body: some Scene {
        WindowGroup {
            RootTabView(model: model)
                .preferredColorScheme(.dark)
                .tint(WaiMobileInk.running)
                .onOpenURL { url in
                    if url.host == "inbox" {
                        model.pendingSelectNeedsYouTab = true
                    } else if url.host == "chat",
                              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                              let targetId = comps.queryItems?.first(where: { $0.name == "targetId" })?.value,
                              !targetId.isEmpty {
                        model.pendingNavigationTargetId = targetId
                    } else {
                        Task { _ = await model.pairFromURI(url.absoluteString) }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        model.handleSceneDidBecomeActive()
                    case .background:
                        model.handleSceneDidEnterBackground()
                    default:
                        break
                    }
                }
        }
    }
}
