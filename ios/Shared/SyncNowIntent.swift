import AppIntents
import Foundation

/// The widget's Sync button. A LiveActivityIntent runs in the app's process, which iOS launches
/// in the background without opening the app (an ordinary AppIntent would run in the widget
/// extension, which only has seconds for a small sync, WidgetSync; the app runs its full sync
/// with its background upload session).
/// Widget buttons work only once the iPhone is unlocked, so Health can be read when it runs.
/// Compiled into both targets: the widget needs the type for its Button; only the app (built
/// with HKR_APP) syncs.
struct SyncNowIntent: AppIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Sync Health Data Now"
    static let description = IntentDescription("Sends new Health data to your server.")
    static let isDiscoverable = true

    func perform() async throws -> some IntentResult {
        #if HKR_APP
        await WidgetBridge.syncNow()
        #endif
        // The system reloads the widget's timeline when this returns.
        return .result()
    }
}

#if HKR_APP
/// The same action in Shortcuts and Siri. A Shortcuts automation (Time of Day, Run
/// Immediately) can run it at set times, without opening the app.
struct HealthRelayShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SyncNowIntent(), phrases: ["Sync \(.applicationName)"],
                    shortTitle: "Sync Now", systemImageName: "arrow.triangle.2.circlepath")
    }
}
#endif
