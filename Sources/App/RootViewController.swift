import SwiftUI
import UIKit

/// Root of the single window scene. Shows Home until a session is
/// streaming, then the edge-to-edge stream. Reports the window's pixel geometry (rotation,
/// Stage Manager resizes) to the session controller, which debounces re-`hello`s.
final class RootViewController: UIViewController {
    private let model: AppModel
    private let idle: UIHostingController<HomeView>
    private var streaming: StreamingViewController?
    /// True while the scene is in the background; applied to any streaming view created then.
    private(set) var isRenderingPaused = false

    private var isStreaming: Bool { streaming != nil }
    /// The streaming child, while one is embedded.
    var streamingViewController: StreamingViewController? { streaming }

    init(model: AppModel) {
        self.model = model
        idle = UIHostingController(rootView: HomeView(model: model))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embed(idle)
        model.onPhaseChange = { [weak self] phase in
            self?.setStreaming(phase == .streaming)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        reportGeometry()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.reportGeometry() }
    }

    private func reportGeometry() {
        let scale = view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }
        model.controller.updateGeometry(DisplayGeometry(points: view.bounds.size, scale: scale))
    }

    /// Synchronously pauses (background) or resumes (foreground) all Metal presentation.
    func setRenderingPaused(_ paused: Bool) {
        isRenderingPaused = paused
        streaming?.setRenderingPaused(paused)
    }

    // MARK: Full-screen presentation

    override var prefersStatusBarHidden: Bool { isStreaming }
    override var prefersHomeIndicatorAutoHidden: Bool { isStreaming }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { isStreaming ? .all : [] }

    private func setStreaming(_ on: Bool) {
        guard on != isStreaming else { return }
        if on {
            let vc = StreamingViewController(model: model)
            vc.setRenderingPaused(isRenderingPaused)
            if idle.presentedViewController != nil { idle.dismiss(animated: false) }
            unembed(idle)
            embed(vc)
            streaming = vc
        } else if let vc = streaming {
            vc.resetDisplay()
            unembed(vc)
            streaming = nil
            embed(idle)
        }
        UIApplication.shared.isIdleTimerDisabled = on
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        becomeFirstResponder()
    }

    private func embed(_ child: UIViewController) {
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }

    private func unembed(_ child: UIViewController) {
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    // MARK: Keyboard (⌘⌥D toggles the status pill)

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let toggle = UIKeyCommand(title: "Toggle Status", action: #selector(toggleStatus), input: "d", modifierFlags: [.command, .alternate])
        toggle.wantsPriorityOverSystemBehavior = true
        return [toggle]
    }

    @objc private func toggleStatus() {
        model.statusExpanded.toggle()
    }
}
