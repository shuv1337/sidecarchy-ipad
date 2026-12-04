import UIKit

/// Tracks the `UIBackgroundTaskIdentifier`s begun for background `sleeping` flushes.
///
/// Every completion path (flush finished, fallback deadline, expiration) ends the specific task
/// it was created for, and each task is ended at most once, so a stale timer from a rapid
/// background → foreground → background cycle can never end a newer task.
@MainActor
final class BackgroundTaskTracker {
    typealias Begin = @MainActor (_ name: String, _ expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias End = @MainActor (UIBackgroundTaskIdentifier) -> Void

    private let beginTask: Begin
    private let endTask: End
    /// Tasks begun and not yet ended, oldest first.
    private(set) var live: [UIBackgroundTaskIdentifier] = []

    init(begin: @escaping Begin, end: @escaping End) {
        beginTask = begin
        endTask = end
    }

    /// Backed by `UIApplication.shared`.
    static func application() -> BackgroundTaskTracker {
        BackgroundTaskTracker(
            begin: { name, expiration in
                UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
            },
            end: { UIApplication.shared.endBackgroundTask($0) }
        )
    }

    /// Begins a task whose expiration handler ends exactly that task.
    @discardableResult
    func begin(name: String) -> UIBackgroundTaskIdentifier {
        let box = TaskIDBox()
        let id = beginTask(name) { [weak self, box] in
            self?.end(box.id)
        }
        box.id = id
        if id != .invalid { live.append(id) }
        return id
    }

    /// Ends `id` if it is still live; a no-op for `.invalid`, unknown, or already-ended IDs.
    func end(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid, let index = live.firstIndex(of: id) else { return }
        live.remove(at: index)
        endTask(id)
    }

    /// Ends every live task (the scene is active again).
    func endAll() {
        for id in live { end(id) }
    }
}

@MainActor
private final class TaskIDBox {
    var id: UIBackgroundTaskIdentifier = .invalid
}
