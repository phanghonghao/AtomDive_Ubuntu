import Foundation

// Wire-level v2 coverage without a live peer.
// xcrun swiftc -swift-version 5 -target arm64-apple-macosx14.0 -parse-as-library \
//   client/Sources/{Action,Pairing,Realtime}.swift client/Tests/V2WireTests.swift -o /tmp/v2wiretests
@main
struct V2WireTests {
    static func decode(_ json: String) throws -> WireEvent {
        try JSONDecoder().decode(WireEvent.self, from: Data(json.utf8))
    }

    static func main() throws {
        let hex = String(repeating: "a", count: 64)
        let code = "ad1 192.168.1.3 8443 \(hex) \(hex)"
        let pair = try Pairing(code)
        precondition(pair.authority == "192.168.1.3:8443")
        for address in ["8.8.8.8", "0.0.0.0", "::", "fe80::1", "172.32.1.2", "100.63.0.2"] {
            precondition((try? Pairing("ad1 \(address) 8443 \(hex) \(hex)")) == nil)
        }
        for invalid in [code + " x", String(code.dropLast()), code.replacingOccurrences(of: "8443", with: "0"),
                        code.replacingOccurrences(of: "192.168.1.3", with: "user@example.net")] {
            precondition((try? Pairing(invalid)) == nil)
        }
        // agent.waiting.wait_ms drives the delayed desktop.refresh() in Companion.
        let waiting = try decode(#"{"type":"agent.waiting","frame_id":4,"needs_refresh":true,"wait_ms":1200}"#)
        precondition(waiting.waitMS == 1200 && waiting.needsRefresh == true && waiting.frameID == 4)
        let waiting0 = try decode(#"{"type":"agent.waiting","frame_id":4,"needs_refresh":false,"wait_ms":0}"#)
        precondition(waiting0.waitMS == 0)

        // Interim user-facing text arrives as a standalone event before its decision.
        let say = try decode(#"{"type":"agent.say","frame_id":3,"revision":4,"text":"Spotlight 没唤起，改点顶部菜单栏"}"#)
        precondition(say.text == "Spotlight 没唤起，改点顶部菜单栏" && say.frameID == 3 && say.revision == 4)

        // The local client can show a streaming `say` before the action JSON completes.
        precondition(SayStream.text(from: #"{"say":"Spot"#) == "Spot")
        precondition(SayStream.text(from: #"{"say":"","action":{"type":"wait","ms":0}}"#) == "")
        precondition(SayStream.text(from: #"{"say":"请先登录，再继续"#) == "请先登录，再继续")
        precondition(SayStream.text(from: #"{"say":"他说：\"先别点\""#) == "他说：\"先别点\"")
        precondition(SayStream.text(from: #"{"say":"a\u"#) == "a")
        precondition(SayStream.text(from: #"{"action":{"type":"wait"},"say":"late"}"#) == nil)

        // input.nack.acknowledged carries both timestamps + scope.
        let ack = try decode(#"{"type":"input.nack.acknowledged","scope":"desktop","nack_ts_ms":6400000000001,"acked_nack_ts_ms":6400000000002}"#)
        precondition(ack.type == "input.nack.acknowledged" && ack.scope == "desktop")
        precondition(ack.nackTS == 6_400_000_000_001 && ack.ackedNackTS == 6_400_000_000_002)

        // Server-added inspect fields decode through AgentAction (line_budget -> lineBudget).
        let created = try decode(#"{"type":"action.created","action_id":"a1","frame_id":2,"revision":3,"action":{"type":"inspect","bounds":[0,0,1000,1000],"depth":8,"line_budget":80,"mode":"diff"}}"#)
        precondition(created.action?.lineBudget == 80 && created.action?.depth == 8)
        precondition(created.action?.mode == "diff" && created.action?.valid == true)

        // NACK uses the same NTP clock as input_video_capture_ntp_ms: (unix + 2208988800) * 1000.
        let now = Date(timeIntervalSince1970: 1000.25)
        let expected = Int64(((1000.25 + 2_208_988_800) * 1000).rounded(.down))
        let fields = Realtime.nackFields(now: now, previous: 0)
        precondition(fields["type"] as? String == "input.nack")
        precondition(fields["scope"] as? String == "desktop")
        precondition(fields["nack_ts_ms"] as? Int64 == expected)
        precondition(JSONSerialization.isValidJSONObject(fields))
        // Strictly increasing so two takeovers in the same millisecond are not deduped server-side.
        precondition(Realtime.nackTimestamp(now: now, previous: expected) == expected + 1)
        precondition(Realtime.nackTimestamp(now: now, previous: expected + 10) == expected + 11)
        precondition(Realtime.nackTimestamp(now: now, previous: 0) == expected)

        // tool.result.submit: inspect extras are forwarded; plain tool results stay unchanged.
        let inspectFields = Realtime.toolResultFields(id: "a1", output: "btn \"OK\" [10,20]\n",
                                                       mode: "diff", truncated: true, frameID: 2)
        precondition(inspectFields["type"] as? String == "tool.result.submit")
        precondition(inspectFields["call_id"] as? String == "a1")
        precondition(inspectFields["status"] as? String == "completed")
        precondition(inspectFields["output"] as? String == "btn \"OK\" [10,20]\n")
        precondition(inspectFields["mode"] as? String == "diff")
        precondition(inspectFields["truncated"] as? Bool == true)
        precondition(inspectFields["frame_id"] as? Int == 2)
        let plain = Realtime.toolResultFields(id: "a2", output: "ok")
        precondition(!plain.keys.contains("mode") && !plain.keys.contains("truncated") && !plain.keys.contains("frame_id"))
        precondition(JSONSerialization.isValidJSONObject(inspectFields))

        print("PASS: v2 WireEvent fields, inspect action decode, NACK timestamp/payload, tool.result extras")
    }
}
