import Foundation
import Network

/// 局域网上发现到的一台被控端。
struct DiscoveredHost: Equatable {
    /// 记口令用的键 = Bonjour 服务名(同一网络内唯一;被控端改了电脑名需重新填一次口令)。
    /// 不用 TXT 记录里的 ID:实测 NWBrowser 的 TXT 浏览拿不到新注册的服务,不可靠。
    let id: String
    /// Bonjour 服务名(被控端的电脑名;重名时系统会加 " (2)")。
    let name: String
    let endpoint: NWEndpoint
}

/// 持续浏览局域网上的被控端,列表变化时在**主线程**回调(已去重、按名字排序)。
/// 与连接解耦:浏览只负责"有哪些",连哪台由用户在连接窗里选。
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
                if case .failed(let error) = state { NSLog("[RemoteMac-Client] 局域网浏览失败: \(error)") }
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

    /// 浏览结果 → 被控端列表。同一台被控端可能经多个网卡(Wi-Fi + 有线)各出现一次 → 按名字去重。
    static func hosts(from results: Set<NWBrowser.Result>) -> [DiscoveredHost] {
        var byID: [String: DiscoveredHost] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            if byID[name] == nil { byID[name] = DiscoveredHost(id: name, name: name, endpoint: result.endpoint) }
        }
        return byID.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
