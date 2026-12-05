import Network

/// Browsing for our declared Bonjour service triggers the system prompt without opening a
/// pairing listener or starting its countdown.
@MainActor
final class LocalNetworkPermissionPrimer {
    private var browser: NWBrowser?

    deinit { browser?.cancel() }

    func start(ready: @escaping @MainActor () -> Void) {
        stop()
        let browser = NWBrowser(for: .bonjour(type: PairingService.serviceType, domain: "local."), using: .tcp)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready, .failed:
                    ready()
                default:
                    break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
