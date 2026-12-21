import Combine
import Foundation
import UIKit
import WidgetKit

/// The app's side of the widget: writes what it shows to the shared Keychain group
/// (WidgetSnapshot, WidgetStore) when
/// the sync state or the server's state changes, asks WidgetKit to reload only when the
/// widget would show something new, and runs the widget's Sync button (SyncNowIntent).
@MainActor
enum WidgetBridge {
    private static var watching: AnyCancellable?

    /// Follows SyncStatus and AppModel from launch on. Changes come in bursts (a sync start and
    /// end, the server's answer): one write a second at most.
    static func start() {
        guard watching == nil, WidgetStore.shared != nil else { return }
        let status = SyncStatus.shared, model = AppModel.shared
        watching = Publishers.MergeMany(
            status.$running.map { _ in () }.eraseToAnyPublisher(),
            status.$lastSuccess.map { _ in () }.eraseToAnyPublisher(),
            status.$lastError.map { _ in () }.eraseToAnyPublisher(),
            model.$settings.map { _ in () }.eraseToAnyPublisher(),
            model.$reachable.map { _ in () }.eraseToAnyPublisher(),
            model.$revoked.map { _ in () }.eraseToAnyPublisher(),
            model.$needsHealthAccess.map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .seconds(1), scheduler: RunLoop.main)
        .sink { _ in Task { await publish() } }
    }

    /// Writes the snapshot, and asks for a widget reload if it shows something new.
    static func publish() async {
        // The widget's copy of the address and token (it uploads too, WidgetSync): written
        // here as well for an update from build 15, and after a write the lock refused.
        AppModel.shared.settings.shareWithWidget()
        let pending = await SyncEngine.shared.pending
        let snapshot = make(model: AppModel.shared, status: SyncStatus.shared, pending: pending, now: .now)
        let old = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)
        var compare = snapshot
        compare.written = old?.written ?? .distantPast
        guard compare != old else { return }
        WidgetStore.save(snapshot, WidgetStore.snapshotKey)
        if WidgetSnapshot.needsReload(from: old, to: snapshot) {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetStore.kind)
        }
    }

    /// The snapshot for the app's state now.
    static func make(model: AppModel, status: SyncStatus, pending: PendingSync?, now: Date) -> WidgetSnapshot {
        let settings = model.settings
        var s = WidgetSnapshot()
        s.server = settings.isComplete ? settings.baseURL?.absoluteString : nil
        s.lastSuccess = status.lastSuccess
        s.lastUploaded = status.lastUploaded
        s.waitingForUnlock = pending == .locked
        s.problem = problem(configured: settings.isComplete, revoked: model.revoked,
                            needsHealthAccess: model.needsHealthAccess, outcome: status.lastOutcome)
        s.reachable = model.reachable
        s.reachableChecked = model.reachableChecked
        s.written = now
        return s
    }

    /// The problem the widget shows, from the app's state; nil when syncing works. A sync
    /// that stopped because the phone was locked or ran out of background time is no problem:
    /// it is owed and runs later.
    nonisolated static func problem(configured: Bool, revoked: Bool, needsHealthAccess: Bool, outcome: String?) -> WidgetSnapshot.Problem? {
        guard configured else { return .notConfigured }
        if revoked || outcome == "unauthorized" { return .revoked }
        if needsHealthAccess { return .needsHealthAccess }
        switch outcome {
        case nil, "ok", "locked", "cancelled": return nil
        case "upload failed": return .uploadFailed
        case "not configured": return .notConfigured
        default: return .failed
        }
    }

    /// The widget's Sync button, in the app's process launched in the background. Syncs like
    /// leaving the app does, within the background time iOS gives (uploads under way then go
    /// on in the system), and checks the server so the widget shows whether it answered.
    /// Returns within about 25 s, before that time runs out; the sync goes on until it ends.
    static func syncNow() async {
        let model = AppModel.shared
        guard model.isConfigured, !model.erasing else { return }
        Log.info("widget: Sync tapped, \(AppState.now.description)")
        guard UIApplication.shared.isProtectedDataAvailable else {
            // A Shortcuts automation on a locked phone: Health cannot be read; the sync is owed
            // for the unlock like any other skipped while locked.
            _ = await SyncEngine.shared.backgroundRun(.widget)
            await publish()
            return
        }
        let work = Task { await SyncEngine.shared.syncAll(trigger: .widget, allAux: false) }
        let task = BackgroundTask.begin("widget sync") {
            work.cancel()
            SyncEngine.shared.backgroundTimeOver()
        }
        Task {
            await work.value
            await model.refreshServer()
            await publish()
            task.end()
        }
        await firstOf(work, seconds: 25)
        await publish()
    }

    /// Returns when `work` ends or after `seconds`, whichever comes first; `work` goes on.
    nonisolated static func firstOf(_ work: Task<Void, Never>, seconds: Double) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = CompletionOnce { cont.resume() }
            Task {
                await work.value
                once.call()
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.call()
            }
        }
    }
}
