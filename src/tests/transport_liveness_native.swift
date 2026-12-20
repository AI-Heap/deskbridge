import Foundation
import Darwin

// Compile the actual Transport.swift. No socket, app, key, defaults, native host,
// services or filesystem journal is used by these injected transport fixtures.
struct AgentConfig {
    var device_id = "fixture", token = "public-fixture", endpoints = ["https://fixture.invalid"]
    var state_dir = "/project-fixture-unused"
    var basic_user: String?, basic_password: String?, preferred_transport: String?
}
enum AgentError: Error { case message(String) }
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
func dictionary(_ data: Data) throws -> [String:Any] { try JSONSerialization.jsonObject(with: data) as! [String:Any] }
final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String:[String:Any]] = [:]
    init(_ path: String) throws {}
    func record(_ id: String, state: String, result: [String:Any] = [:]) throws { lock.lock(); defer { lock.unlock() }; rows[id] = ["state":state,"result":result] }
    func get(_ id: String) -> [String:Any]? { lock.lock(); defer { lock.unlock() }; return rows[id] }
    func unsent() -> [String:[String:Any]] { lock.lock(); defer { lock.unlock() }; return rows }
    func acknowledge(_ id: String) { lock.lock(); defer { lock.unlock() }; rows.removeValue(forKey:id) }
}
final class Count: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
final class StreamManager: @unchecked Sendable {
    var emit: (@Sendable ([String:Any]) async -> Void)?
    let closes = Count()
    init(_ config: AgentConfig) {}
    func closeAll() { closes.increment() }
    func activeCount() -> Int { 0 }
    func handle(_ value: [String:Any]) {}
}
@MainActor final class ComputerUseController {
    static let shared = ComputerUseController()
    func stop() {}
}
actor HeldBrowserWork {
    var waiting:[CheckedContinuation<Void,Never>]=[]
    func hold() async {await withCheckedContinuation {waiting.append($0)}}
    func count() -> Int {waiting.count}
    func release() {let old=waiting;waiting=[];for next in old {next.resume()}}
}
let heldBrowserWork=HeldBrowserWork()
let executions = Count()
func execute(_ payload: [String:Any], config: AgentConfig) async -> (String,[String:Any]) {
    executions.increment();if payload["hold"] as? Bool==true {await heldBrowserWork.hold()}; return ("completed",["fixture":true])
}
final class Status: @unchecked Sendable {
    private let lock = NSLock(); private var values = [String]()
    func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var last: String { lock.lock(); defer { lock.unlock() }; return values.last ?? "" }
    func contains(_ value: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values.contains { $0.contains(value) } }
}
final class FakeIO: @unchecked Sendable {
    typealias Read = @Sendable (Result<URLSessionWebSocketTask.Message,Error>) -> Void
    typealias Write = @Sendable (Error?) -> Void
    private let lock = NSLock()
    private var readers = [Read](), writers = [Write](), sent = [[String:Any]]()
    private var receiveCalls = 0
    let closes = Count(), hello: Bool, stalledSend: Bool
    init(hello: Bool = false, stalledSend: Bool = false) { self.hello = hello; self.stalledSend = stalledSend }
    func socket() -> AgentWebSocket {
        AgentWebSocket(receive: { callback in
            self.lock.lock(); self.receiveCalls += 1
            let first = self.receiveCalls == 1 && self.hello
            if !first { self.readers.append(callback) }; self.lock.unlock()
            if first { callback(.success(.string("{\"type\":\"hello\"}"))) }
        }, send: { data, callback in
            self.lock.lock(); self.sent.append((try? dictionary(data)) ?? [:])
            if self.stalledSend { self.writers.append(callback) }; self.lock.unlock()
            if !self.stalledSend { callback(nil) }
        }, start: {}, close: { self.closes.increment() })
    }
    func deliver(_ value: [String:Any]) throws {
        lock.lock(); let reader = readers.isEmpty ? nil : readers.removeFirst(); lock.unlock()
        reader?(.success(.data(try jsonData(value))))
    }
    func lateDuplicates(_ value: [String:Any]) throws {
        lock.lock(); let readers = self.readers, writers = self.writers; lock.unlock()
        for callback in readers {
            callback(.success(.data(try jsonData(value))))
            callback(.failure(AgentError.message("late duplicate")))
        }
        for callback in writers { callback(nil); callback(AgentError.message("late duplicate")) }
    }
    var awaitingReceive: Bool { lock.lock(); defer { lock.unlock() }; return !readers.isEmpty }
    var writes: [[String:Any]] { lock.lock(); defer { lock.unlock() }; return sent }
}
// One full run() scenario: A WSS+HTTP fail, B WSS fails/HTTP works,
// the ordinary retry loop then restores A WSS. No DNS or network request occurs.
final class FallbackRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = [String:Int](), events = [String]()
    func socket(_ request: URLRequest) -> AgentWebSocket {
        let host = request.url!.host!
        lock.lock(); let attempt = (attempts[host] ?? 0) + 1; attempts[host] = attempt
        events.append("wss:\(host):\(attempt)"); lock.unlock()
        return FakeIO(hello:host == "fallback-a.invalid" && attempt > 1).socket()
    }
    func http(_ request: URLRequest) throws -> (Data, URLResponse) {
        let host = request.url!.host!
        lock.lock(); events.append("http:\(host)"); lock.unlock()
        guard host == "fallback-b.invalid", request.url!.path.hasSuffix("/poll") else {
            throw AgentError.message("Injected primary HTTP failure")
        }
        return (try jsonData(["messages":[]]), HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:[:])!)
    }
    var trace: [String] { lock.lock(); defer { lock.unlock() }; return events }
}
func require(_ value: Bool, _ message: String) throws { if !value { throw AgentError.message(message) } }
func settle(_ condition: () -> Bool) async throws {
    for _ in 0..<200 { if condition() { return }; try await Task.sleep(nanoseconds:5_000_000) }
    throw AgentError.message("Fixture did not settle")
}
func settleAsync(_ condition: () async -> Bool) async throws {
    for _ in 0..<200 {if await condition(){return};try await Task.sleep(nanoseconds:5_000_000)}
    throw AgentError.message("Async fixture did not settle")
}
func rejected(_ operation: () async throws -> Void) async throws {
    var failed = false; do { try await operation() } catch { failed = true }
    try require(failed,"Expected transport failure")
}
setbuf(stdout,nil)
Task {
    let watchdog = Task { try? await Task.sleep(nanoseconds:10_000_000_000); if !Task.isCancelled { fputs("Transport fixture join timed out\n",stderr);exit(1) } }
    do {
        let missing = FakeIO(), receiveSocket = missing.socket()
        try await rejected { _ = try await receiveSocket.receive(timeout:0.04) }
        try missing.lateDuplicates(["type":"command"])
        try require(missing.closes.value == 1 && !receiveSocket.isOpen,"Receive timeout failed to retire exactly once")
        print("PASS missing/late/duplicate receive callback: bounded timeout, exactly-once release")

        let blocked = FakeIO(stalledSend:true), duplex = blocked.socket()
        let read = Task { try await duplex.receive(timeout:5) }
        try await rejected { try await duplex.send(Data(),timeout:0.04) }
        try await rejected { _ = try await read.value }
        try blocked.lateDuplicates(["type":"command"])
        try require(blocked.closes.value == 1,"Send failure did not cancel pending receive")
        let cancelled = FakeIO(), cancellable = cancelled.socket()
        let waiting = Task { try await cancellable.receive(timeout:5) }
        try await Task.sleep(nanoseconds:10_000_000); waiting.cancel()
        try await rejected { _ = try await waiting.value }
        try cancelled.lateDuplicates(["type":"command"])
        try require(cancelled.closes.value == 1,"Task cancellation did not close socket")
        print("PASS stuck send cancels sibling receive; task cancellation ignores missing/late callbacks")

        let config = AgentConfig()
        let command: [String:Any] = ["type":"command","id":"owned-fixture-job","payload":["fixture":true],"expires":Date().timeIntervalSince1970+10]
        for mode in ["heartbeat-send", "receive-watchdog", "stop", "reconnect"] {
            let fake = FakeIO(hello:true,stalledSend:mode == "heartbeat-send"), states = Status()
            var timing = AgentTransportTiming(); timing.hello = 0.2; timing.send = 0.04; timing.lifetime = 5
            timing.receive = mode == "receive-watchdog" ? 0.12 : 2
            timing.heartbeat = mode == "heartbeat-send" ? 0.02 : 1
            let channel = fake.socket()
            let engine = try AgentEngine(config:config,socketFactory:{ _ in channel },timing:timing) { states.add($0) }
            try require(engine.webSocketSession.configuration.timeoutIntervalForResource == 604800,"Persistent WSS inherited short HTTP resource deadline")
            try require(engine.session.configuration.timeoutIntervalForResource == 45,"HTTP timeout policy changed")
            let running = Task { try await engine.webSocket("https://fixture.invalid") }
            try await settle { states.last.contains("Подключён") && fake.awaitingReceive }
            if mode == "stop" {
                // Execute one command, then redelivery and unknown-outcome proof.
                try fake.deliver(command)
                try await settle { executions.value == 1 }
                await engine.handle(command)
                let journal = engine.journal
                try journal.record("uncertain",state:"started")
                var uncertain = command; uncertain["id"] = "uncertain"
                await engine.handle(uncertain)
                try require(executions.value == 1,"Transport caused command replay")
                try require(fake.writes.contains { $0["id"] as? String == "uncertain" && $0["state"] as? String == "outcome_unknown" },"Uncertain command was not preserved")
                await engine.stop()
            } else if mode == "reconnect" { await engine.reconnect() }
            if mode == "stop" { _ = try? await running.value }
            else { try await rejected { _ = try await running.value } }
            try fake.lateDuplicates(command)
            try await Task.sleep(nanoseconds:10_000_000)
            try require(!states.last.contains("Подключён"),"Stale Connected status survived \(mode)")
            try require(fake.closes.value == 1,"Socket not closed exactly once: \(mode)")
            let streams = engine.streams
            try require(streams.closes.value > 0,"Streams not retired: \(mode)")
            await engine.stop()
            try require(states.last == "Отключён","Stop status was overwritten")
            print("PASS AgentEngine \(mode): disconnect status, pending operation drainage, no late command")
        }
        let routes = FallbackRoute(), routeStatus = Status()
        var routeConfig = AgentConfig(); routeConfig.endpoints = ["https://fallback-a.invalid", "https://fallback-b.invalid"]
        var routeTiming = AgentTransportTiming(); routeTiming.hello = 0.02
        routeTiming.fallbackPoll = 0.04; routeTiming.pollPause = 0.01; routeTiming.retryDelay = 0.01
        let routeEngine = try AgentEngine(config:routeConfig, socketFactory:{ routes.socket($0) },
                                         httpLoader:{ try routes.http($0) }, timing:routeTiming) { routeStatus.add($0) }
        let routeRun = Task { await routeEngine.run() }
        try await settle { routeStatus.last.contains("Подключён" + " · WSS · fallback-a.invalid") }
        try require(routeStatus.contains("Подключён" + " · HTTPS polling · fallback-b.invalid"),"Full run never accepted HTTP fallback")
        let events = routes.trace
        let expected = ["wss:fallback-a.invalid:1", "http:fallback-a.invalid", "wss:fallback-b.invalid:1", "http:fallback-b.invalid", "wss:fallback-a.invalid:2"]
        var previous = -1
        for event in expected {
            guard let index = events.firstIndex(of:event), index > previous else { throw AgentError.message("Full-run fallback order mismatch: \(events)") }
            previous = index
        }
        await routeEngine.stop(); await routeRun.value
        try require(routeStatus.last == "Отключён","Full run overwrote Stop status")
        print("PASS full AgentEngine.run: WSS failure → HTTP fallback → endpoint switch → WSS recovery; Stop joined")
        try require(executions.value == 1,"Late frame or reconnect replayed command")
        // Four real suspended executions must not consume the reserved Stop/status lane.
        let controlEngine=try AgentEngine(config:config) {_ in}
        for number in 1...4 {
            await controlEngine.handle(["type":"command","id":"held-\(number)","payload":["op":"browser_extension_command","hold":true],"expires":Date().timeIntervalSince1970+10])
        }
        try await settleAsync {await heldBrowserWork.count()==4}
        await controlEngine.handle(["type":"command","id":"fifth-work","payload":["op":"browser_extension_command"],"expires":Date().timeIntervalSince1970+10])
        try require(controlEngine.journal.get("fifth-work")==nil,"Fifth work command bypassed four-work limit")
        await controlEngine.handle(["type":"command","id":"reserved-stop","payload":["op":"browser_extension_end"],"expires":Date().timeIntervalSince1970+10])
        try await settle {controlEngine.journal.get("reserved-stop")?["state"] as? String=="completed"}
        let stillHeld=await heldBrowserWork.count();try require(stillHeld==4,"Control command drained unrelated work")
        await heldBrowserWork.release()
        try await settleAsync {await controlEngine.activeJobCount()==0}
        await controlEngine.stop()
        print("PASS four suspended browser jobs preserve bounded reserved control dispatch")
        watchdog.cancel(); print("PASS no uncertain command re-execution; journal/ID semantics retained"); exit(0)
    } catch { fputs("Transport liveness fixture failed: \(error)\n",stderr);exit(1) }
}
dispatchMain()
