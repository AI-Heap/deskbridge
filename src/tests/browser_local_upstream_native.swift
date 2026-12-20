import Foundation
import Network
import Darwin

// Production bridge/auth compiled unchanged; no AppDelegate or real defaults.
struct AgentConfig {
    var device_id: String, token: String, endpoints: [String]
    var basic_user: String? = nil, basic_password: String? = nil, preferred_transport: String? = nil
}
enum AgentError: Error { case message(String) }
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
func dictionary(_ data: Data) throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: data) as? [String:Any] else { throw AgentError.message("object") }; return result
}
func expect(_ condition: Bool, _ message: String) throws { if !condition { throw AgentError.message(message) } }
func refuses(_ message: String, _ body: () throws -> Void) throws {
    var rejected = false; do { try body() } catch { rejected = true }; try expect(rejected, message)
}
func wire(_ object: [String:Any]) throws -> String { String(data: try jsonData(object), encoding: .utf8)! }
setbuf(stdout, nil)
let key = Data((0..<32).map { UInt8($0) })
let input = try dictionary(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
let base = input["base"] as! String, relay = input["relay"] as! String
let port = (input["local_port"] as! NSNumber).uint16Value
let target = try BrowserLocalUpstream(url: relay, scopedKey: key)
let config = AgentConfig(device_id: "fixture-only", token: "fixture-device-not-relay-key", endpoints: [base + "/cloud"])

for url in ["ws://localhost:18799/extension", "ws://[::1]:18799/extension", "ws://192.168.1.1:18799/extension", "wss://127.0.0.1:18799/extension", "ws://127.0.0.1:80/extension", "ws://user@127.0.0.1:18799/extension", "ws://127.0.0.1:18799/extension?q=1", "ws://127.0.0.1:18799/extension#key", "ws://127.0.0.1:18799/cdp", "ws://127.0.0.1:18799/%65xtension"] {
    try refuses("Unsafe URL accepted: \(url)") { _ = try BrowserLocalUpstream(url: url, scopedKey: key) }
}
try refuses("Self-loop accepted") {
    let loop = try BrowserLocalUpstream(url: "ws://127.0.0.1:\(port)/extension", scopedKey: key)
    _ = try BrowserBridgeTransport(config: config, ports: [port], allowInsecureLoopbackForTests: true, localUpstream: loop) { _ in }
}
try refuses("Multiple local browser listeners silently share one upstream") {
    _ = try BrowserBridgeTransport(config: config, ports: [24789,24790], allowInsecureLoopbackForTests: true, localUpstream: target) { _ in }
}
try refuses("Device-derived local Chrome key reused upstream") {
    let wrong = try BrowserLocalUpstream(url: relay, scopedKey: BrowserRelayAuthority(deviceToken: config.token).key)
    _ = try BrowserBridgeTransport(config: config, ports: [port], allowInsecureLoopbackForTests: true, localUpstream: wrong) { _ in }
}
let absent = try BrowserLocalUpstream.selected(nil) { _, _ in throw AgentError.message("Must not read while disabled") }
try expect(absent == nil, "Default cloud selection changed")
let malformedPreferences: [Any] = [true, 7, "", ["path":"/fixture/config.json"]]
for preference in malformedPreferences {
    try refuses("Malformed preference fell back to cloud") {
        _ = try BrowserLocalUpstream.selected(preference) { _, _ in throw AgentError.message("Unexpected read") }
    }
}
var reads = [String]()
let loaded = try BrowserLocalUpstream.load("/fixture/config.json") { url, _ in
    reads.append(url.path)
    if url.path == "/fixture/config.json" { return try jsonData(["mode":"local-extension-v2", "relay_url":relay, "scoped_relay_key_path":"/fixture/relay.secret"]) }
    return Data(key.map { String(format: "%02x", $0) }.joined().utf8)
}
try expect(loaded.key == key && reads == ["/fixture/config.json", "/fixture/relay.secret"], "Explicit separate local config/key loading failed")
try refuses("Wrong opt-in mode accepted") {
    _ = try BrowserLocalUpstream.load("/fixture/config.json") { _, _ in
        try jsonData(["mode":"auto", "relay_url":relay, "scoped_relay_key_path":"/fixture/relay.secret"])
    }
}
let authority = BrowserRelayAuthority(scopedKey: key)
let changes: [[String:Any]] = [["role":"controller"], ["resource":"/cdp"], ["method":"POST"], ["transport":"http"], ["flow":"controller"], ["clientNonce":BrowserRelayAuthority.random(32)], ["serverNonce":"x"], ["instanceId":"x"], ["sessionId":"x"], ["keyId":"x"], ["v":true], ["issuedAtMs":true], ["extra":0]]
for change in changes {
    let auth = try BrowserRelayAuthClient(scopedKey: key)
    var challenge = try authority.challenge(auth.hello())
    for (field, value) in change { challenge[field] = value }
    challenge["serverProof"] = try authority.proof("server", fields: challenge)
    try refuses("Signed binding/shape mismatch accepted: \(change.keys)") { _ = try auth.respond(challenge) }
    try refuses("Failed auth instance was reusable") { _ = try auth.hello() }
}
for delta in [15000, -1] {
    let auth = try BrowserRelayAuthClient(scopedKey: key)
    var challenge = try authority.challenge(auth.hello())
    challenge["expiresAtMs"] = (challenge["issuedAtMs"] as! Int) + delta
    challenge["serverProof"] = try authority.proof("server", fields: challenge)
    try refuses("Invalid lifetime accepted") { _ = try auth.respond(challenge) }
}
let auth = try BrowserRelayAuthClient(scopedKey: key)
let challenge = try authority.challenge(auth.hello())
let response = try auth.respond(challenge)
let accepted = try authority.complete(response, challenge: challenge)
try auth.accept(accepted)
try refuses("Acceptance replay accepted") { try auth.accept(accepted) }
let expired = try BrowserRelayAuthClient(scopedKey: key)
let expChallenge = try authority.challenge(expired.hello())
let expResponse = try expired.respond(expChallenge)
let expAccepted = try authority.complete(expResponse, challenge: expChallenge)
try refuses("Expired acceptance accepted") { try expired.accept(expAccepted, now: (expChallenge["expiresAtMs"] as! Int)+1) }
for raw in ["{\"v\":2,\"v\":2}", "{\"v\":2,\"\\u0076\":2}", "{\"x\":{\"y\":1}}", "{\"x\":[]}", String(repeating:" ",count:16385)] {
    try refuses("Invalid auth JSON accepted") { _ = try BrowserRelayAuthClient.frame(Data(raw.utf8)) }
}
print("PASS local configuration + strict v2 binding, nonce, timestamps, duplicate keys, fail-closed state/replay")

actor Observation {
    var commands = [Int](), closed = false
    func command(_ seq: Int) { commands.append(seq) }
    func end() { closed = true }
    func state() -> ([Int], Bool) { (commands, closed) }
}
Task {
    let settings = URLSessionConfiguration.ephemeral
    settings.timeoutIntervalForResource = 40
    let session = URLSession(configuration: settings)
    let watchdog = Task { try? await Task.sleep(nanoseconds:90_000_000_000); if !Task.isCancelled { fputs("Fixture global timeout\n",stderr); exit(1) } }
    func control(_ path: String) async throws -> [String:Any] { try dictionary(try await session.data(from: URL(string: base + path)!).0) }
    func receive(_ socket: URLSessionWebSocketTask) async throws -> [String:Any] {
        guard case .string(let text) = try await socket.receive() else { throw AgentError.message("text") }
        return try dictionary(Data(text.utf8))
    }
    do {
        let selectedMode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "all"
        let modes = selectedMode == "all" ? ["normal", "bad-proof", "bad-accept", "missing-protocol", "wrong-protocol", "redirect", "expired", "oversize", "disconnect", "stall"] : [selectedMode]
        for mode in modes {
            _ = try await control("/mode/" + mode)
            let before = try await control("/report")
            let bridge = try BrowserBridgeTransport(config: config, ports: [port], allowInsecureLoopbackForTests: true, localUpstream: target) { _ in }
            try bridge.start()
            try await Task.sleep(nanoseconds:200_000_000)
            var request = URLRequest(url: URL(string:"ws://127.0.0.1:\(port)/extension")!)
            request.setValue(BrowserBridgeTransport.extensionOrigin, forHTTPHeaderField:"Origin")
            request.setValue(BrowserBridgeTransport.relayProtocol, forHTTPHeaderField:"Sec-WebSocket-Protocol")
            let local = session.webSocketTask(with:request); local.resume()
            let localAuth = try BrowserRelayAuthClient(scopedKey:BrowserRelayAuthority(deviceToken:config.token).key)
            try await local.send(.string(wire(localAuth.hello())))
            let answer = try localAuth.respond(await receive(local))
            try await local.send(.string(wire(answer)))
            try localAuth.accept(await receive(local))
            let observation = Observation()
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await receive(local)
                        if message["type"] as? String == "ping" { try await local.send(.string("{\"type\":\"pong\"}")) }
                        else if let seq = message["seq"] as? Int {
                            await observation.command(seq)
                            try await local.send(.string(wire(["type":"result", "seq":seq, "result":["fixture":true]])))
                        }
                    }
                } catch { await observation.end() }
            }
            // Queued before upstream mutual auth completes; it must not leak.
            try? await local.send(.string("{\"type\":\"hello\",\"tabs\":[]}"))
            if mode == "normal" {
                for ordinal in 0..<1536 { try await local.send(.string(wire(["type":"cdpEvent", "ordinal":ordinal]))) }
                var report: [String:Any] = [:]
                for _ in 0..<60 {
                    report = try await control("/report")
                    let frames = report["frames"] as? [[String:Any]] ?? []
                    if frames.contains(where: { $0["type"] as? String == "result" }) && frames.compactMap({$0["ordinal"] as? Int}).count == 1536 { break }
                    try await Task.sleep(nanoseconds:100_000_000)
                }
                try expect(await observation.state().0 == [11], "Local command missing or duplicated")
                let frames = report["frames"] as? [[String:Any]] ?? []
                try expect(frames.compactMap { $0["ordinal"] as? Int } == Array(0..<1536), "Local ordered event stream lost/replayed frames")
                try expect((report["pongs"] as? Int ?? 0) > 0, "Upstream heartbeat not answered locally")
                print("PASS local cold burst: 1536 ordered events + command/result, no loss or replay")
                // Origin lock retained, without any real browser process.
                var foreign = request; foreign.setValue("https://attacker.invalid", forHTTPHeaderField:"Origin")
                let denied = session.webSocketTask(with:foreign); denied.resume()
                var refused = false
                do { try await denied.send(.string("{}")); _ = try await denied.receive() } catch { refused = true }
                denied.cancel(); try expect(refused, "Foreign origin accepted")
            } else {
                if mode == "stall" {
                    for ordinal in 0..<4 {
                        do { try await local.send(.string(wire(["type":"cdpEvent", "ordinal":ordinal, "padding":String(repeating:"x",count:3*1024*1024)]))) } catch { break }
                    }
                }
                for _ in 0..<60 { if await observation.state().1 { break }; try await Task.sleep(nanoseconds:100_000_000) }
                let state = await observation.state()
                try expect(state.1 && state.0.isEmpty, "Failed/expired upstream delivered a command or did not retire extension: \(mode)")
                try await Task.sleep(nanoseconds:300_000_000)
            }
            bridge.stop()
            let stopDeadline = Task { try? await Task.sleep(nanoseconds:3_000_000_000); if !Task.isCancelled { fputs("Stop failed to drain local tasks\n",stderr);exit(1) } }
            await bridge.waitUntilStopped(); stopDeadline.cancel()
            var after: [String:Any] = [:]
            for _ in 0..<30 {
                after = try await control("/report")
                let closed = await observation.state().1
                if after["active"] as? Int == 0 && closed { break }
                try await Task.sleep(nanoseconds:100_000_000)
            }
            try expect(after["connections"] as? Int == (before["connections"] as! Int)+1, "Upstream reconnect/replay on \(mode)")
            let closed = await observation.state().1
            try expect(after["active"] as? Int == 0 && closed, "Stop left a socket active: mode=\(mode), upstreamActive=\(after["active"] ?? "missing"), localObservationClosed=\(closed), localTaskState=\(local.state.rawValue), localCloseCode=\(local.closeCode.rawValue), peerStates=\(after["socket_states"] ?? "missing")")
            try expect(after["cloud"] as? Int == 0 && after["forbidden"] as? Int == 0, "Cloud fallback, redirect or credential leak")
            if ["bad-proof","bad-accept","missing-protocol","wrong-protocol","redirect","stall"].contains(mode) {
                try expect((after["frames"] as? [[String:Any]])?.isEmpty == true, "Frames leaked before upstream mutual auth")
            }
            reader.cancel(); local.cancel(); print("PASS synthetic local upstream \(mode): no WAN/reconnect/replay; stop drained")
            try await Task.sleep(nanoseconds:150_000_000)
        }
        watchdog.cancel(); session.invalidateAndCancel(); exit(0)
    } catch { fputs("Local upstream fixture failed: \(error)\n",stderr); exit(1) }
}
dispatchMain()
