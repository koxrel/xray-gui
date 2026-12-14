import Foundation

/// Outcome of a single `networksetup` invocation.
struct NetworkSetupResult: Sendable {
    let output: String
    let errorOutput: String
    let exitCode: Int32

    var succeeded: Bool { exitCode == 0 }
}

protocol NetworkSetupExecuting: Sendable {
    func run(_ args: [String]) async -> NetworkSetupResult
    func runSync(_ args: [String]) -> NetworkSetupResult
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private final class ProxySessionState: @unchecked Sendable {
    private let lock = NSLock()
    private var hasManagedSystemProxy = false

    var isManagingSystemProxy: Bool {
        lock.withLock { hasManagedSystemProxy }
    }

    func markManaged() {
        lock.withLock {
            hasManagedSystemProxy = true
        }
    }

    func clear() {
        lock.withLock {
            hasManagedSystemProxy = false
        }
    }
}

/// Lock-protected mutable box so the Sendable manager can expose a settable log callback.
private final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (String) -> Void)?

    var current: (@Sendable (String) -> Void)? {
        get { lock.withLock { callback } }
        set { lock.withLock { callback = newValue } }
    }

    func emit(_ message: String) {
        current?(message)
    }
}

/// Thread-safe counter for aggregating per-service results inside a task group.
/// Children stay Void-returning on purpose — value-returning task groups have
/// dropped continuation-resumed results in release builds before (see the note
/// in ProxyCoordinator.refreshTunnelStatistics).
private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.withLock { value += 1 }
    }

    var current: Int {
        lock.withLock { value }
    }
}

private struct NetworkSetupExecutor: NetworkSetupExecuting {
    func run(_ args: [String]) async -> NetworkSetupResult {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            process.arguments = args
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            do {
                process.terminationHandler = { proc in
                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: NetworkSetupResult(
                        output: String(data: outData, encoding: .utf8) ?? "",
                        errorOutput: String(data: errData, encoding: .utf8) ?? "",
                        exitCode: proc.terminationStatus
                    ))
                }
                try process.run()
            } catch {
                continuation.resume(returning: NetworkSetupResult(
                    output: "",
                    errorOutput: error.localizedDescription,
                    exitCode: -1
                ))
            }
        }
    }

    func runSync(_ args: [String]) -> NetworkSetupResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = args
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return NetworkSetupResult(
                output: String(data: outData, encoding: .utf8) ?? "",
                errorOutput: String(data: errData, encoding: .utf8) ?? "",
                exitCode: process.terminationStatus
            )
        } catch {
            return NetworkSetupResult(output: "", errorOutput: error.localizedDescription, exitCode: -1)
        }
    }
}

public final class DefaultProxyManager: ProxyManaging, Sendable {
    private let executor: any NetworkSetupExecuting
    private let sessionState: ProxySessionState
    private let logSink = LogSink()

    public var logCallback: (@Sendable (String) -> Void)? {
        get { logSink.current }
        set { logSink.current = newValue }
    }

    public convenience init() {
        self.init(executor: NetworkSetupExecutor())
    }

    init(executor: any NetworkSetupExecuting) {
        self.executor = executor
        self.sessionState = ProxySessionState()
    }

    private func log(_ message: String) {
        logSink.emit(message)
    }

    /// Runs one networksetup command, logging any failure with full context.
    /// networksetup reports some errors on stdout with exit 0 and others on
    /// stderr with a non-zero exit; only the latter are detectable here.
    @discardableResult
    private func runLogged(_ args: [String]) async -> NetworkSetupResult {
        let result = await executor.run(args)
        if !result.succeeded {
            let stderr = result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr.isEmpty ? stdout : stderr
            log("[Proxy] networksetup \(args.joined(separator: " ")) failed (exit \(result.exitCode)): \(detail)")
        }
        return result
    }

    public func getNetworkServices() async -> [String] {
        let result = await runLogged(["-listallnetworkservices"])
        return result.output
            .components(separatedBy: "\n")
            .dropFirst() // Skip header line
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }

    public func enableGlobalProxy(httpPort: Int, socksPort: Int) async {
        let services = await getNetworkServices()
        guard !services.isEmpty else {
            log("[Proxy] Cannot enable global proxy: no enabled network services found")
            return
        }
        let verified = AtomicCounter()
        await withTaskGroup(of: Void.self) { group in
            for service in services {
                group.addTask {
                    await self.runLogged(["-setwebproxy", service, "127.0.0.1", "\(httpPort)"])
                    await self.runLogged(["-setsecurewebproxy", service, "127.0.0.1", "\(httpPort)"])
                    await self.runLogged(["-setsocksfirewallproxy", service, "127.0.0.1", "\(socksPort)"])
                    await self.runLogged(["-setwebproxystate", service, "on"])
                    await self.runLogged(["-setsecurewebproxystate", service, "on"])
                    await self.runLogged(["-setsocksfirewallproxystate", service, "on"])
                    // An enabled PAC (this app's or another proxy app's) takes
                    // precedence over the static proxy in macOS, silently
                    // hijacking traffic — it must be turned off here.
                    await self.runLogged(["-setautoproxystate", service, "off"])
                    // Read the state back so a silently ignored write is visible.
                    let state = await self.runLogged(["-getwebproxy", service])
                    if state.output.contains("Enabled: Yes") {
                        verified.increment()
                    }
                }
            }
        }
        sessionState.markManaged()

        let enabledCount = verified.current
        if enabledCount == 0 {
            log("[Proxy] FAILED to enable global proxy on any of \(services.count) service(s) — see errors above")
        } else {
            log("[Proxy] Global proxy 127.0.0.1 (HTTP :\(httpPort), SOCKS :\(socksPort)) enabled on \(enabledCount)/\(services.count) service(s)")
        }
    }

    public func enablePacProxy(pacUrl: String) async {
        // Validate PAC URL scheme -- only http/https allowed
        guard let url = URL(string: pacUrl),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            log("[Proxy] Invalid PAC URL '\(pacUrl)' — must be an http(s) URL")
            return
        }

        let services = await getNetworkServices()
        guard !services.isEmpty else {
            log("[Proxy] Cannot enable PAC proxy: no enabled network services found")
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for service in services {
                group.addTask {
                    await self.runLogged(["-setautoproxyurl", service, pacUrl])
                    await self.runLogged(["-setautoproxystate", service, "on"])
                    await self.runLogged(["-setwebproxystate", service, "off"])
                    await self.runLogged(["-setsecurewebproxystate", service, "off"])
                    await self.runLogged(["-setsocksfirewallproxystate", service, "off"])
                }
            }
        }
        sessionState.markManaged()
        log("[Proxy] PAC proxy (\(pacUrl)) applied to \(services.count) service(s)")
    }

    /// - Parameter force: skips the session guard. Used for explicit user intent
    ///   (switching to Manual mode) so a system proxy left enabled by a crashed
    ///   or previous session can always be cleared.
    public func disableProxy(force: Bool) async {
        guard force || sessionState.isManagingSystemProxy else { return }
        let services = await getNetworkServices()
        await withTaskGroup(of: Void.self) { group in
            for service in services {
                group.addTask {
                    await self.runLogged(["-setwebproxystate", service, "off"])
                    await self.runLogged(["-setsecurewebproxystate", service, "off"])
                    await self.runLogged(["-setsocksfirewallproxystate", service, "off"])
                    await self.runLogged(["-setautoproxystate", service, "off"])
                }
            }
        }
        sessionState.clear()
        log("[Proxy] System proxy disabled on \(services.count) service(s)")
    }

    public func applyProxyMode(_ mode: ProxyMode, httpPort: Int, socksPort: Int, pacUrl: String) async {
        switch mode {
        case .global:
            await enableGlobalProxy(httpPort: httpPort, socksPort: socksPort)
        case .pac:
            await enablePacProxy(pacUrl: pacUrl)
        case .manual:
            await disableProxy(force: false)
        }
    }

    // MARK: - Synchronous cleanup for app termination

    public func disableProxySync() {
        guard sessionState.isManagingSystemProxy else { return }
        let services = getNetworkServicesSync()
        let group = DispatchGroup()

        for service in services {
            group.enter()
            DispatchQueue.global().async {
                _ = self.executor.runSync(["-setwebproxystate", service, "off"])
                _ = self.executor.runSync(["-setsecurewebproxystate", service, "off"])
                _ = self.executor.runSync(["-setsocksfirewallproxystate", service, "off"])
                _ = self.executor.runSync(["-setautoproxystate", service, "off"])
                group.leave()
            }
        }

        group.wait()
        sessionState.clear()
    }

    private func getNetworkServicesSync() -> [String] {
        executor.runSync(["-listallnetworkservices"]).output
            .components(separatedBy: "\n")
            .dropFirst()
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }
}
