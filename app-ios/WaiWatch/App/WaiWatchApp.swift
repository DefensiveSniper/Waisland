import SwiftUI

@main
struct WaiWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = WatchBridgeModel()
    @State private var selectedPage = 0

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedPage) {
                NavigationStack {
                    WatchInboxView(model: model) {
                        selectedPage = 1
                    }
                }
                .tag(0)

                NavigationStack {
                    WatchChatQuickView(model: model)
                }
                .tag(1)

                NavigationStack {
                    WatchConnectionView(model: model)
                }
                .tag(2)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .tint(WaiWatchInk.running)
            .onOpenURL { url in
                if url.host == "chat" {
                    selectedPage = 1
                } else {
                    selectedPage = 0
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.handleScenePhaseChanged(isActive: phase == .active)
            }
        }
    }
}
