import Foundation

public enum XrayStatsError: LocalizedError {
    case commandFailed(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case let .commandFailed(message):
            return "Xray stats query failed: \(message)"
        case let .invalidResponse(message):
            return "Invalid Xray stats response: \(message)"
        }
    }
}

/// Reads per-tunnel traffic counters from Xray's `metrics` HTTP listener
/// (`GET /debug/vars`, Go expvar JSON).
///
/// This replaced spawning `xray api statsquery` once per tunnel per second.
/// Each spawn exec'd a ~33 MB Go binary (~100M instructions, ~28 MB RSS) just to
/// read two integers over gRPC; the HTTP endpoint returns the same counters in
/// well under a millisecond over a kept-alive loopback connection, with no child
/// process, pipes, or termination-handler bridging to go wrong.
public final class XrayStatsClient: TunnelStatsQuerying, Sendable {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // In Global/PAC mode the system proxy points at the very xray instance
        // being queried. An empty dictionary opts this session out of system
        // proxy settings so loopback stats requests always connect directly.
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func queryStats(apiPort: Int) async throws -> TunnelTrafficStats {
        guard let url = URL(string: "http://127.0.0.1:\(apiPort)/debug/vars") else {
            throw XrayStatsError.commandFailed("invalid stats port \(apiPort)")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            // URLSession honours task cancellation; surface it as cancellation
            // rather than as a failed query against a healthy tunnel.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw XrayStatsError.commandFailed(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw XrayStatsError.commandFailed("HTTP \(http.statusCode)")
        }
        return try Self.parseMetricsResponse(data)
    }

    /// Parses the expvar document served by Xray's metrics listener, summing the
    /// HTTP and SOCKS inbound counters. Expected shape:
    /// `{"stats": {"inbound": {"http-in": {"uplink": 1, "downlink": 2}, ...}}}`.
    /// A missing inbound or counter means no traffic yet and counts as zero.
    static func parseMetricsResponse(_ data: Data) throws -> TunnelTrafficStats {
        let decoded: MetricsResponse
        do {
            decoded = try JSONDecoder().decode(MetricsResponse.self, from: data)
        } catch {
            throw XrayStatsError.invalidResponse(error.localizedDescription)
        }

        var uplink: UInt64 = 0
        var downlink: UInt64 = 0
        for tag in ["http-in", "socks-in"] {
            guard let counters = decoded.stats?.inbound?[tag] else { continue }
            uplink += counters.uplink ?? 0
            downlink += counters.downlink ?? 0
        }
        return TunnelTrafficStats(uplinkBytes: uplink, downlinkBytes: downlink)
    }
}

private struct MetricsResponse: Decodable {
    struct Stats: Decodable {
        var inbound: [String: Counters]?
    }

    struct Counters: Decodable {
        var uplink: UInt64?
        var downlink: UInt64?
    }

    var stats: Stats?
}
