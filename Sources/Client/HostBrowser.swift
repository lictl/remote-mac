import Foundation
import Network

/// A host discovered on the LAN.
struct DiscoveredHost: Equatable {
    /// Key for the remembered passphrase = Bonjour service name (unique within a network; if the
    /// host's computer name changes, the passphrase must be entered again).
    /// Not the ID from the TXT record: in testing, NWBrowser's TXT browsing missed newly registered services, so it's unreliable.
    let id: String
    /// Bonjour service name (the host's computer name; the system appends " (2)" on collisions).
    let name: String
    let endpoint: NWEndpoint
}

/// Continuously browses for hosts on the LAN and calls back on the **main thread** when the list
/// changes (deduplicated, sorted by name). Decoupled from connecting: browsing only says which hosts
/// exist; the user picks one in the connect window.
final class HostBrowser {
    var onChange: (([DiscoveredHost]) -> Void)?

    private let queue = DispatchQueue(label: "icu.lucas.RemoteMac.client.browser")
    private var browser: NWBrowser?

    func start() {
        queue.async { [weak self] in
            guard let self, self.browser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: LANService.type, domain: nil), using: .init())
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let hosts = Self.hosts(from: results)
                DispatchQueue.main.async { self?.onChange?(hosts) }
            }
            browser.stateUpdateHandler = { state in
                if case .failed(let error) = state { NSLog("[RemoteMac-Client] LAN browsing failed: \(error)") }
            }
            browser.start(queue: self.queue)
            self.browser = browser
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.browser?.cancel()
            self?.browser = nil
        }
    }

    /// Browse results → host list. One host may appear once per interface (Wi-Fi + Ethernet) → dedupe by name.
    static func hosts(from results: Set<NWBrowser.Result>) -> [DiscoveredHost] {
        var byID: [String: DiscoveredHost] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            if byID[name] == nil { byID[name] = DiscoveredHost(id: name, name: name, endpoint: result.endpoint) }
        }
        return byID.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
