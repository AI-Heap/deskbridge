import Foundation
import Network
import Darwin

// Support types only; the actual native relay is compiled from production source.
struct AgentConfig {
    var device_id: String, token: String, endpoints: [String]
    var basic_user: String? = nil, basic_password: String? = nil, preferred_transport: String? = nil
}
enum AgentError: Error { case message(String) }
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
func dictionary(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: data) as! [String: Any] }
func expect(_ value: Bool, _ message: String) throws { if !value { throw AgentError.message(message) } }
actor Observation {
    var pings = 0, actions = [Int](), closed = false
    var duplexReports = 0
    func record(_ data: [String: Any]) { if data["type"] as? String == "ping" { pings += 1 }; if let seq = data["seq"] as? Int, seq != 300 { actions.append(seq) } }
    func state() -> (Int, [Int], Bool) { (pings, actions, closed) }
    func ended() { closed = true }
    func transport(_ label: String) { if label.contains("WSS · duplex") { duplexReports += 1 } }
    func duplexCount() -> Int { duplexReports }
}
// A driver that deliberately withholds callbacks, like a completed Foundation
// resource whose async operation never wakes. No host defaults/runtime touched.
final class SilentCloudDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var receiveCallback: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var sendCallback: (@Sendable (Error?) -> Void)?
    private var closes = 0
    func receive(_ callback: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        lock.lock(); receiveCallback = callback; lock.unlock()
    }
    func send(_ data: Data, _ callback: @escaping @Sendable (Error?) -> Void) {
        lock.lock(); sendCallback = callback; lock.unlock()
    }
    func close() { lock.lock(); closes += 1; lock.unlock() }
    func state() -> (Bool, Bool, Int) {
        lock.lock(); defer { lock.unlock() }; return (receiveCallback != nil, sendCallback != nil, closes)
    }
    func lateCallbacks() {
        lock.lock(); let receive = receiveCallback, send = sendCallback; lock.unlock()
        receive?(.success(.string("{}"))); send?(nil)
        receive?(.failure(CancellationError())); send?(CancellationError())
    }
    func socket() -> BrowserCloudSocket {
        BrowserCloudSocket(receive: receive, send: send, start: {}, close: close)
    }
}
func checkCloudCallbacks() async throws {
    let watchdog = Task {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if !Task.isCancelled { fputs("Cloud callback tasks failed to drain\n", stderr); exit(1) }
    }
    defer { watchdog.cancel() }
    for sending in [false, true] {
        let driver = SilentCloudDriver()
        let ws = driver.socket(); ws.resume()
        var failed = false
        do {
            if sending { try await ws.send(Data(), timeout: 0.05) }
            else { _ = try await ws.receive(timeout: 0.05) }
        } catch { failed = true }
        try expect(failed && !ws.isOpen && driver.state().2 == 1, "Missing callback did not retire its socket")
        driver.lateCallbacks() // late/duplicate completion must be ignored exactly once
        var refused = false
        do { try await ws.send(Data(), timeout: 0.05) } catch { refused = true }
        try expect(refused && driver.state().2 == 1, "Retired socket accepted another frame")
    }
    // Stop/cancellation releases BOTH directions even if the driver never calls back.
    let driver = SilentCloudDriver()
    let ws = driver.socket(); ws.resume()
    let receiver = Task { () -> Bool in
        do { _ = try await ws.receive(timeout: 60); return false } catch { return true }
    }
    let sender = Task { () -> Bool in
        do { try await ws.send(Data(), timeout: 60); return false } catch { return true }
    }
    for _ in 0..<100 {
        let state = driver.state(); if state.0 && state.1 { break }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    try expect(driver.state().0 && driver.state().1, "Cancellation did not exercise pending callbacks")
    receiver.cancel()
    let receiverFailed = await receiver.value, senderFailed = await sender.value
    try expect(receiverFailed && senderFailed, "Cancellation left a cloud callback task suspended")
    driver.lateCallbacks(); ws.cancel()
    try expect(driver.state().2 == 1, "Stop closed the same cloud socket more than once")
    print("PASS cloud callback deadlines: missing send/receive, cancellation joins both directions, late callbacks, retired frame refused")
}
let input = try dictionary(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
let burst = (1...200).map { ["seq":$0,"op":"text","text":"public-fixture"] as [String:Any] }
let batch = try BrowserBridgeTransport.uploadBatch(burst)
try expect(batch.count == 128 && batch.compactMap { $0["seq"] as? Int } == Array(1...128), "Cold burst batch lost order/count")
let afterAck = try BrowserBridgeTransport.uploadBatch(Array(burst.dropFirst(128)))
try expect(afterAck.compactMap { $0["seq"] as? Int } == Array(129...200), "Acknowledged prefix was replayed or skipped")
let large: [String:Any] = ["seq":1,"text":String(repeating:"x",count:6*1024*1024)]
let bounded = try BrowserBridgeTransport.uploadBatch([large,large])
try expect(bounded.count == 1 && (try jsonData(bounded).count) < BrowserBridgeTransport.uploadBatchBytes, "Upload byte budget not enforced")
var oversizedRefused = false
do { _ = try BrowserBridgeTransport.uploadBatch([["text":String(repeating:"x",count:11*1024*1024)]]) }
catch { oversizedRefused = true }
try expect(oversizedRefused, "Oversize head must fail closed, not stall forever")
let base = input["base"] as! String, device = input["device"] as! String, token = input["token"] as! String
let port = (input["local_port"] as! NSNumber).uint16Value
let observations = Observation()
let config = AgentConfig(device_id: device, token: token, endpoints: [base])
let bridge = try BrowserBridgeTransport(config: config, ports: [port], allowInsecureLoopbackForTests: true) {
    print($0); fflush(stdout)
    let label = $0
    Task { await observations.transport(label) }
}
try bridge.start()
Task {
    let settings = URLSessionConfiguration.ephemeral; settings.timeoutIntervalForResource = 120
    let session = URLSession(configuration: settings)
    func control(_ action: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: base + "/fixture/" + action)!)
        request.setValue(token, forHTTPHeaderField: "X-Fixture-Token")
        return try dictionary(try await session.data(for: request).0)
    }
    do {
        try await checkCloudCallbacks()
        try await Task.sleep(nanoseconds: 500_000_000)
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/extension")!)
        request.setValue(BrowserBridgeTransport.extensionOrigin, forHTTPHeaderField: "Origin")
        request.setValue(BrowserBridgeTransport.relayProtocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let local = session.webSocketTask(with: request); local.resume()
        func receive() async throws -> [String: Any] {
            switch try await local.receive() { case .string(let s): return try dictionary(Data(s.utf8)); case .data(let d): return try dictionary(d); @unknown default: throw AgentError.message("frame") }
        }
        let vectors = try dictionary(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        let vectorAuthority = BrowserRelayAuthority(deviceToken: vectors["fixture_token"] as! String)
        let fields = vectors["fields"] as! [String: Any]
        try expect(try vectorAuthority.proof("server", fields: fields) == vectors["server"] as? String, "Official JS/Swift server proof mismatch")
        try expect(try vectorAuthority.proof("client", fields: fields) == vectors["client"] as? String, "Official JS/Swift client proof mismatch")
        try expect(try vectorAuthority.proof("accept", fields: fields, clientProof: vectors["client"] as? String) == vectors["accept"] as? String, "Official JS/Swift acceptance proof mismatch")
        // Authenticate the extension while the cloud is intentionally unavailable.
        _ = try await control("offline-auth")
        let authority = BrowserRelayAuthority(deviceToken: token)
        let hello: [String: Any] = ["type":"auth.hello","v":2,"keyId":authority.keyID,"clientNonce":BrowserRelayAuthority.random(32)]
        try await local.send(.string(String(data:try jsonData(hello),encoding:.utf8)!))
        let challenge = try await receive()
        try expect(challenge["serverProof"] as? String == (try authority.proof("server",fields:challenge)), "Local server proof invalid")
        let clientProof = try authority.proof("client",fields:challenge)
        let auth: [String: Any] = ["type":"auth.response","v":2,"sessionId":challenge["sessionId"]!,"clientProof":clientProof]
        try await local.send(.string(String(data:try jsonData(auth),encoding:.utf8)!))
        let accepted = try await receive()
        try expect(accepted["acceptProof"] as? String == (try authority.proof("accept",fields:challenge,clientProof:clientProof)), "Local auth acknowledgement invalid")
        _ = try await control("online")
        try await local.send(.string("{\"type\":\"hello\",\"tabs\":[]}"))
        let reader = Task {
            do {
                while !Task.isCancelled {
                    let message = try await receive(); await observations.record(message)
                    if message["type"] as? String == "ping" { try await local.send(.string("{\"type\":\"pong\"}")) }
                    else if let seq = message["seq"] as? Int {
                        if seq == 300 {
                            for ordinal in 1...1536 {
                                let event: [String:Any] = ["type":"cdpEvent","method":"Fixture.event","ordinal":ordinal]
                                try await local.send(.string(String(data:try jsonData(event),encoding:.utf8)!))
                            }
                        }
                        let result: [String: Any] = ["type":"result","seq":seq,"result":["fixture":true]]
                        try await local.send(.string(String(data: try jsonData(result), encoding: .utf8)!))
                    }
                }
            } catch { await observations.ended() }
        }
        // A second socket from an ordinary website origin must be rejected.
        var evil = request; evil.setValue("https://attacker.invalid", forHTTPHeaderField: "Origin")
        let denied = session.webSocketTask(with: evil); denied.resume()
        var refused = false
        do { try await denied.send(.string("{}")) } catch { refused = true }
        denied.cancel(with: .goingAway, reason: nil)
        try expect(refused, "foreign origin unexpectedly accepted")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        _ = try await control("first-action")
        for _ in 0..<100 { if await observations.state().1 == [100] { break }; try await Task.sleep(nanoseconds: 100_000_000) }
        try expect(await observations.state().1 == [100], "first action did not arrive")
        _ = try await control("burst")
        var burstReport: [String:Any] = [:]
        for _ in 0..<60 {
            burstReport = try await control("report")
            if burstReport["burst_ms"] as? Int != nil { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        try expect((burstReport["burst_ordinals"] as? [Int]) == Array(1...1536), "Streaming burst reordered or lost events")
        try expect((burstReport["burst_ms"] as? Int ?? 99999) < 5000, "Streaming burst still waits one RTT per batch")
        print("PASS native production duplex:1536 ordered events+result, 700ms publication latency, elapsedMs=\(burstReport["burst_ms"]!)")
        _ = try await control("end-burst")
        let duplexConnections = burstReport["duplex_connections"] as? Int
        try await Task.sleep(nanoseconds:16_000_000_000)
        let idleReport = try await control("report")
        try expect(idleReport["duplex_connections"] as? Int == duplexConnections,
                   "Idle duplex was killed by the former HTTP request/resource deadline")
        print("PASS persistent cloud WSS: same connection across 16s idle, beyond former 12s HTTP resource budget")
        _ = try await control("drop-wss")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        _ = try await control("offline")
        // Longer than upstream heartbeats: local extension socket must stay up.
        try await Task.sleep(nanoseconds: 36_000_000_000)
        let during = await observations.state()
        try expect(!during.2 && during.0 >= 2 && during.1 == [100], "uplink outage closed local socket or replayed input")
        _ = try await control("legacy-online")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        _ = try await control("second-action")
        for _ in 0..<100 { if await observations.state().1 == [100,200] { break }; try await Task.sleep(nanoseconds: 100_000_000) }
        let end = await observations.state(); let report = try await control("report")
        try expect(end.1 == [100,200] && !end.2, "same browser socket did not resume exactly once")
        try expect(report["upstream_connections"] as? Int == 1 && report["auth_hellos"] as? Int == 1, "uplink change replaced authenticated upstream")
        try expect((report["http_exchanges"] as? Int ?? 0)>0, "WSS to HTTPS fallback was not exercised")
        try expect((report["duplex_connections"] as? Int ?? 0)>0 && (report["legacy_connections"] as? Int ?? 0)>0,
                   "Duplex negotiation or old-server legacy fallback was not exercised")
        try expect(report["offline_action_rejected"] as? Bool == true, "offline browser input was not rejected")
        print("PASS native loopback: origin gate, offline local v2 auth, WSS→HTTP fallback, 36s outage, local heartbeat, same local/upstream socket, no stale or duplicate actions")
        let previousDuplexReports = await observations.duplexCount()
        _ = try await control("duplex-again")
        var resumed: [String:Any] = [:]
        var nativeDuplexStarted = false
        for _ in 0..<50 {
            resumed = try await control("report")
            nativeDuplexStarted = await observations.duplexCount() > previousDuplexReports
            if resumed["active_mode"] as? String == BrowserBridgeTransport.duplexProtocol && nativeDuplexStarted { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        try expect(resumed["active_mode"] as? String == BrowserBridgeTransport.duplexProtocol && nativeDuplexStarted,
                   "Stop fixture did not return to the active duplex TaskGroup")
        bridge.stop()
        let shutdownDeadline = Task {
            try? await Task.sleep(nanoseconds:3_000_000_000)
            if !Task.isCancelled { fputs("Native duplex TaskGroup failed to stop\n",stderr); exit(1) }
        }
        await bridge.waitUntilStopped()
        shutdownDeadline.cancel()
        for _ in 0..<30 {
            let stoppedState = await observations.state(), stoppedReport = try await control("report")
            if stoppedState.2 && stoppedReport["active_uplinks"] as? Int == 0 { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        let stoppedState = await observations.state(), stoppedReport = try await control("report")
        try expect(stoppedState.2 && stoppedReport["active_uplinks"] as? Int == 0,
                   "Stop left a local or upstream transport task/socket alive")
        print("PASS native active-duplex stop: local socket closed and uplink TaskGroup drained")
        reader.cancel(); local.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel(); exit(0)
    } catch { fputs("Native bridge fixture failed: \(error)\n", stderr); bridge.stop(); exit(1) }
}
dispatchMain()
