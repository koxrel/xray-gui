import Foundation

public protocol ProxyManaging: AnyObject, Sendable {
    var logCallback: (@Sendable (String) -> Void)? { get set }

    func getNetworkServices() async -> [String]
    func enableGlobalProxy(httpPort: Int, socksPort: Int) async
    func enablePacProxy(pacUrl: String) async
    /// - Parameter force: when true, disables the system proxy even if this
    ///   session never enabled it (explicit user intent, e.g. selecting Manual).
    func disableProxy(force: Bool) async
    func applyProxyMode(_ mode: ProxyMode, httpPort: Int, socksPort: Int, pacUrl: String) async
    func disableProxySync()
}

public extension ProxyManaging {
    /// Session-guarded disable: a no-op unless this session enabled the proxy.
    func disableProxy() async {
        await disableProxy(force: false)
    }
}
