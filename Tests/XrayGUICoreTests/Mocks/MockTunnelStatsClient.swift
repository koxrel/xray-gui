import Foundation
@testable import XrayGUICore

@MainActor
final class MockTunnelStatsClient: TunnelStatsQuerying {
    var queryCalls: [Int] = []
    var stubbedByPort: [Int: TunnelTrafficStats] = [:]
    var errorsByPort: [Int: Error] = [:]
    /// Runs while a query is "in flight", letting a test mutate coordinator
    /// state mid-refresh.
    var onQuery: (@MainActor (Int) async -> Void)?

    func queryStats(apiPort: Int) async throws -> TunnelTrafficStats {
        queryCalls.append(apiPort)
        await onQuery?(apiPort)
        if let error = errorsByPort[apiPort] {
            throw error
        }
        return stubbedByPort[apiPort] ?? TunnelTrafficStats(uplinkBytes: 0, downlinkBytes: 0)
    }
}
