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
    private var model: Phase0Model?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    static let backgroundFlushTimeout: TimeInterval = 3

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let model = Phase0Model()
        self.model = model
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = RootViewController(model: model)
        window.makeKeyAndVisible()
        self.window = window
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        endBackgroundTask()
        model?.sceneDidBecomeActive()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        model?.sceneWillResignActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        guard let model else { return }
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Sidecarchy sleeping flush") { [weak self] in
            self?.endBackgroundTask()
        }
        model.controller.sceneDidEnterBackground { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundTask() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundFlushTimeout) { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
