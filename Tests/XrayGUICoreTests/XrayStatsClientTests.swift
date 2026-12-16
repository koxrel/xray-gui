import Foundation
import Testing
@testable import XrayGUICore

@Suite("XrayStatsClient Tests")
struct XrayStatsClientTests {

    private func parse(_ json: String) throws -> TunnelTrafficStats {
        try XrayStatsClient.parseMetricsResponse(Data(json.utf8))
    }

    @Test("parseMetricsResponse sums HTTP and SOCKS inbound traffic counters")
    func parseSumsInboundTraffic() throws {
        let stats = try parse("""
        {
          "stats": {
            "inbound": {
              "http-in": { "uplink": 128, "downlink": 512 },
              "socks-in": { "uplink": 256, "downlink": 1024 }
            },
            "outbound": {},
            "user": {}
          }
        }
        """)

        #expect(stats.uplinkBytes == 384)
        #expect(stats.downlinkBytes == 1536)
    }

    /// Exact shape captured from a live Xray 26.3.27 metrics listener, including
    /// the unrelated expvar keys that must be ignored.
    @Test("parseMetricsResponse ignores unrelated expvar keys and other inbounds")
    func parseIgnoresUnrelatedKeys() throws {
        let stats = try parse("""
        {
          "cmdline": ["xray", "run", "-c", "cfg.json"],
          "memstats": { "Alloc": 123456, "PauseNs": [0, 1, 2] },
          "observatory": {},
          "stats": {
            "inbound": {
              "socks-in": { "downlink": 1632, "uplink": 276 },
              "other-in": { "downlink": 999, "uplink": 999 }
            },
            "outbound": {},
            "user": {}
          }
        }
        """)

        #expect(stats.uplinkBytes == 276)
        #expect(stats.downlinkBytes == 1632)
    }

    @Test("parseMetricsResponse treats missing inbounds and counters as zero")
    func parseMissingCountersAsZero() throws {
        let partial = try parse(#"{"stats": {"inbound": {"http-in": {"uplink": 64}}}}"#)
        #expect(partial.uplinkBytes == 64)
        #expect(partial.downlinkBytes == 0)

        // A tunnel that has seen no traffic may not have registered counters yet;
        // that is "0 bytes", not an error.
        for json in [#"{"stats": {"inbound": {}}}"#, #"{"stats": {}}"#, "{}"] {
            let empty = try parse(json)
            #expect(empty.uplinkBytes == 0)
            #expect(empty.downlinkBytes == 0)
        }
    }

    @Test("parseMetricsResponse throws for malformed JSON")
    func parseInvalidJsonThrows() {
        #expect(throws: XrayStatsError.self) {
            try XrayStatsClient.parseMetricsResponse(Data("not-json".utf8))
        }
    }

    @Test("queryStats fails fast with XrayStatsError when nothing is listening")
    func queryUnreachablePortThrows() async {
        // Port 1 on loopback: connection refused immediately, no timeout wait.
        await #expect(throws: XrayStatsError.self) {
            _ = try await XrayStatsClient().queryStats(apiPort: 1)
        }
    }
}
