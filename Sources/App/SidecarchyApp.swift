import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Sidecarchy", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

/// UIKit scene lifecycle. Only `sceneDidEnterBackground` sends `sleeping`; `sceneWillResignActive`
/// (Control Center, Notification Center, Stage Manager focus changes) leaves the stream running.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var model: AppModel?
    private lazy var backgroundTasks = BackgroundTaskTracker.application()

    /// Fallback for the `sleeping` flush; the session itself force-closes a stalled flush after
    /// `StreamSession.defaultCloseFlushDeadline` (2.5 s), so this normally never fires.
    static let backgroundFlushTimeout: TimeInterval = 3

    private var root: RootViewController? { window?.rootViewController as? RootViewController }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let model = AppModel()
        self.model = model
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = RootViewController(model: model)
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        root?.setRenderingPaused(false)
        model?.sceneWillEnterForeground()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        backgroundTasks.endAll()
        root?.setRenderingPaused(false)
        model?.sceneDidBecomeActive()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        model?.sceneWillResignActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // Must complete before this method returns: no GPU work may be submitted (or still be
        // unscheduled) once the app is in the background.
        root?.setRenderingPaused(true)
        guard let model else { return }
        model.endPairing()
        let task = backgroundTasks.begin(name: "Sidecarchy sleeping flush")
        model.controller.sceneDidEnterBackground { [weak self] in
            DispatchQueue.main.async { self?.backgroundTasks.end(task) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundFlushTimeout) { [weak self] in
            self?.backgroundTasks.end(task)
        }
    }
}
