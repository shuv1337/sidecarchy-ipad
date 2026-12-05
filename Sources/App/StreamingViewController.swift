import SwiftUI
import UIKit

/// Full-screen stream: Metal display, input capture layered on top, and the corner status pill.
final class StreamingViewController: UIViewController {
    private let model: Phase0Model
    let displayView: MetalDisplayView
    private let captureView: InputCaptureView
    private let pill: UIHostingController<StatusPillView>

    init(model: Phase0Model) {
        self.model = model
        displayView = MetalDisplayView(mailbox: model.controller.mailbox)
        captureView = InputCaptureView(frame: .zero)
        pill = UIHostingController(rootView: StatusPillView(model: model))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        for v in [displayView, captureView] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                v.topAnchor.constraint(equalTo: view.topAnchor),
                v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        // Both views share bounds, so the display's content rect maps input 1:1.
        displayView.onGeometryChange = { [weak captureView] mapper in
            captureView?.mapper = mapper
        }
        let controller = model.controller
        captureView.onEvent = { event in controller.send(event) }
        captureView.onToggleStatus = { [weak model] in model?.statusExpanded.toggle() }

        addChild(pill)
        pill.sizingOptions = .intrinsicContentSize
        pill.view.backgroundColor = .clear
        pill.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pill.view)
        // Inside the safe area so rounded iPad display corners never clip the pill.
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pill.view.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            pill.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
        ])
        pill.didMove(toParent: self)
    }

    /// Releases this view's own frame state. The shared mailbox belongs to the session
    /// controller and is never cleared here.
    func resetDisplay() {
        displayView.clear()
    }

    func setRenderingPaused(_ paused: Bool) {
        if paused {
            displayView.pauseForBackground()
        } else {
            displayView.resumeFromBackground()
        }
    }
}
