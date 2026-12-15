import ShelfCore
import SwiftUI
import ShelfWatchCore

/// The Apple Watch app.
@main
struct SpokenShelfWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @State private var model = WatchModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .task { await model.start() }
                // A tap on the widget.
                .onOpenURL { url in
                    guard url == WatchWidgetSnapshot.resumeURL else { return }
                    Task { await model.resumeFromWidget() }
                }
        }
    }
}
