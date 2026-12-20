import Foundation

private struct TestFailure: Error { let message: String }
private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(message: message) }
}
private func envelope(_ value: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": "fixture"]], "structuredContent": value])
}
private func bindEnvelope(quality: String = "exact", mutation: Bool = true) -> Data {
    envelope(["status": "ok", "mode": "bind", "target_id": "target-capability", "binding_quality": quality,
              "mutation_allowed": mutation, "binding_route": "native_cdp_window",
              "tabs": [["tab_id": "tab-capability", "active": false]]])
}
private func snapshotValue(id: String = "p1", actions: [String] = ["click", "type", "scroll"]) -> [String: Any] {
    ["status": "ok", "mode": "snapshot", "target_id": "target-capability", "tab_id": "tab-capability",
     "snapshot": ["id": id, "format": "semantic_v2", "complete": false],
     "page": ["title": "Fixture", "url": "https://example.invalid/"], "outline": "button Save",
     "refs": [["ref": id + ":1", "role": "button", "name": "Save", "value": NSNull(),
               "actions": actions, "visibility": "visible", "frame": "main"]]]
}

/// Thread-safe fake only: no sockets, native windows, input, files or Cua ABI.
private final class Fake: @unchecked Sendable {
    typealias Callback = @Sendable (Result<Data, CuaBrowser.TransportFailure>) -> Void
    private let lock = NSLock()
    private var recorded: [CuaBrowser.Request] = []
    private var callbacks: [Callback] = []
    private var cancellations = 0
    private var manual = false
    private var queue: [Data]
    private var failed = false
    let started: AsyncStream<CuaBrowser.Request>
    private let events: AsyncStream<CuaBrowser.Request>.Continuation

    init(_ queue: [Data] = []) {
        self.queue = queue
        (started, events) = AsyncStream.makeStream()
    }
    func setManual() { lock.withLock { manual = true } }
    func setFailure() { lock.withLock { failed = true } }
    var count: Int { lock.withLock { recorded.count } }
    var cancelCount: Int { lock.withLock { cancellations } }
    var calls: [CuaBrowser.Request] { lock.withLock { recorded } }
    func completeLast(_ data: Data) { lock.withLock { callbacks.last }?(.success(data)) }
    func complete(_ index: Int, _ data: Data) { lock.withLock { callbacks[index] }(.success(data)) }
    func send(_ request: CuaBrowser.Request, _ callback: @escaping Callback) -> CuaBrowser.Cancellation {
        let state = lock.withLock { () -> (Bool, Bool, Data?) in
            recorded.append(request); callbacks.append(callback)
            return (manual, failed, queue.isEmpty ? nil : queue.removeFirst())
        }
        events.yield(request)
        if !state.0 {
            if state.1 { callback(.failure(.uncertain)) }
            else { callback(.success(state.2 ?? Self.response(request))) }
        }
        return CuaBrowser.Cancellation { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.cancellations += 1 }
        }
    }
    static func response(_ request: CuaBrowser.Request) -> Data {
        if request.tool == .snapshot { return envelope(snapshotValue()) }
        let args = try! JSONSerialization.jsonObject(with: request.argumentsJSON) as! [String: Any]
        var result: [String: Any] = ["status": "ok", "target_id": args["target_id"]!, "tab_id": args["tab_id"]!,
                                     "ref": args["ref"]!, "route": "trusted", "delivery_mode": "background"]
        if request.tool == .scroll { result["action"] = "scroll" }
        return envelope(result)
    }
}

@MainActor private func binding(_ data: Data = bindEnvelope()) throws -> CuaBrowser.HostBinding {
    try CuaBrowser.HostBinding(pid: 42, windowID: 9_007_199_254_740_993, session: "host-session",
                               selectedTabID: "tab-capability", connectionGeneration: UUID(), bindEnvelope: data)
}
@MainActor private func browser(_ fake: Fake, lifetime: Double = 600) throws -> CuaBrowser {
    try CuaBrowser(binding: binding(), policy: .existingConnectionOnly, lifetimeSeconds: lifetime, transport: fake.send)
}
@MainActor private func fails<T>(_ expected: CuaBrowser.Failure, _ body: @MainActor () async throws -> T) async throws {
    do { _ = try await body(); throw TestFailure(message: "expected failure: \(expected)") }
    catch let failure as CuaBrowser.Failure { try expect(failure == expected, "got \(failure), expected \(expected)") }
}

@main @MainActor private struct Tests {
    static func main() async throws {
        try await run("immutable host binding and unavailable transport") {
            let fake = Fake()
            try await fails(.invalidBinding) { try binding(bindEnvelope(quality: "heuristic")) }
            try await fails(.invalidBinding) { try binding(bindEnvelope(mutation: false)) }
            try await fails(.invalidBinding) {
                try CuaBrowser.HostBinding(pid: 0, windowID: 9, session: "s", selectedTabID: "tab-capability",
                                           connectionGeneration: UUID(), bindEnvelope: bindEnvelope())
            }
            try await fails(.invalidBinding) {
                try CuaBrowser.HostBinding(pid: 42, windowID: 9, session: "s", selectedTabID: "raw-cdp-id",
                                           connectionGeneration: UUID(), bindEnvelope: bindEnvelope())
            }
            try await fails(.unsafeTransport) {
                try CuaBrowser(binding: binding(), policy: .unavailable, transport: fake.send)
            }
            try expect(fake.count == 0, "unsafe construction dispatched")
        }
        try await run("exact upstream wire allowlist, background and ref consumption") {
            let fake = Fake(), b = try browser(fake)
            let snap = try await b.snapshot()
            try expect(snap.complete == false && snap.elements.count == 1, "typed snapshot")
            let receipt = try await b.click(snap.elements[0].ref)
            try expect(receipt.requiresObservation, "receipt must require verification")
            try await fails(.staleRef) { try await b.click(snap.elements[0].ref) }
            try expect(fake.count == 2, "replayed click")
            let read = fake.calls[0], write = fake.calls[1]
            let a = try JSONSerialization.jsonObject(with: read.argumentsJSON) as! [String: Any]
            try expect(Set(a.keys) == ["target_id", "tab_id", "session", "snapshot_format", "include_screenshot"], "snapshot allowlist")
            try expect(a["snapshot_format"] as? String == "semantic_v2" && a["include_screenshot"] as? Bool == false, "snapshot mode")
            let w = try JSONSerialization.jsonObject(with: write.argumentsJSON) as! [String: Any]
            try expect(write.tool.rawValue == "browser_click", "exact tool")
            try expect(Set(w.keys) == ["target_id", "tab_id", "session", "ref", "input_route", "delivery_mode"], "click allowlist")
            try expect(w["input_route"] as? String == "trusted" && w["delivery_mode"] as? String == "background", "trusted background")
            try expect(write.binding.windowID == 9_007_199_254_740_993 && write.binding.pid == 42, "native identity lost")
            try expect(write.binding.connectionGeneration == b.binding.connectionGeneration, "connection generation changed")
            try expect(w["target_id"] as? String == b.binding.targetID && w["tab_id"] as? String == b.binding.tabID, "retargeted")
        }
        try await run("new observation and foreign-instance refs rejected") {
            let fake = Fake(), b = try browser(fake)
            let old = try await b.snapshot()
            _ = try await b.snapshot()
            try await fails(.staleRef) { try await b.click(old.elements[0].ref) }
            let other = try browser(Fake())
            try await fails(.staleRef) { try await other.click(old.elements[0].ref) }
            try expect(fake.count == 2, "stale ref dispatched")
        }
        try await run("typed scroll and bounded deltas") {
            let fake = Fake(), b = try browser(fake)
            let ref = try await b.snapshot().elements[0].ref
            for delta in [Double.nan, .infinity, 2001, 0] {
                try await fails(.invalidInput) { try await b.scroll(ref, deltaY: delta) }
            }
            _ = try await b.scroll(ref, deltaX: -20, deltaY: 120)
            let request = fake.calls[1]
            let args = try JSONSerialization.jsonObject(with: request.argumentsJSON) as! [String: Any]
            try expect(request.tool.rawValue == "browser_pointer" && args["action"] as? String == "scroll", "invented scroll tool")
            try expect(Set(args.keys) == ["target_id", "tab_id", "session", "ref", "input_route", "delivery_mode", "action", "delta_x", "delta_y"], "scroll allowlist")
        }
        try await run("unsupported type/key and newline submit refused without dispatch") {
            let fake = Fake(), b = try browser(fake)
            let ref = try await b.snapshot().elements[0].ref
            try await fails(.unsupportedType) { try await b.type("safe text", into: ref, replace: true) }
            for text in ["submit\n", "submit\r", "a\tb", "a b", String(repeating: "x", count: 16_385)] {
                try await fails(.invalidInput) { try await b.type(text, into: ref) }
            }
            try await fails(.unsupportedKey) { try await b.key(.enter, on: ref) }
            try expect(fake.count == 1, "unsupported input dispatched")
        }
        try await run("action capability required") {
            let fake = Fake([envelope(snapshotValue(actions: ["type", "future_action"]))]), b = try browser(fake)
            let ref = try await b.snapshot().elements[0].ref
            try await fails(.actionUnavailable) { try await b.click(ref) }
            try await fails(.actionUnavailable) { try await b.scroll(ref, deltaY: 20) }
            try expect(fake.count == 1, "undeclared capability dispatched")
        }
        try await run("wrong target, old format and malformed namespace are terminal") {
            var target = snapshotValue(); target["tab_id"] = "other-tab"
            var format = snapshotValue(); format["snapshot"] = ["id": "p1", "format": "dom_refs_v1", "complete": true]
            var ref = snapshotValue(); ref["refs"] = [["ref": "p0:1", "role": "button", "name": "x", "actions": ["click"], "visibility": "visible"]]
            for (value, expected) in [(target, CuaBrowser.Failure.wrongTarget), (format, .invalidResponse), (ref, .invalidResponse)] {
                let fake = Fake([envelope(value)]), b = try browser(fake)
                try await fails(expected) { try await b.snapshot() }
                try await fails(.stopped) { try await b.snapshot() }
                try expect(fake.count == 1, "invalid output replay")
            }
        }
        try await run("screenshots, file paths and image content rejected") {
            for key in ["screenshot", "output_path", "path"] {
                var value = snapshotValue(); value[key] = "forbidden"
                let b = try browser(Fake([envelope(value)]))
                try await fails(.unexpectedOutput) { try await b.snapshot() }
            }
            let image = try JSONSerialization.data(withJSONObject: ["structuredContent": snapshotValue(), "content": [["type": "image", "data": "secret"]]])
            let b = try browser(Fake([image]))
            try await fails(.unexpectedOutput) { try await b.snapshot() }
        }
        try await run("proof booleans and malformed content are not coerced") {
            var badBind = try JSONSerialization.jsonObject(with: bindEnvelope()) as! [String: Any]
            var proof = badBind["structuredContent"] as! [String: Any]
            proof["mutation_allowed"] = 1; badBind["structuredContent"] = proof
            try await fails(.invalidBinding) { try binding(JSONSerialization.data(withJSONObject: badBind)) }
            var value = snapshotValue(); value["snapshot"] = ["id": "p1", "format": "semantic_v2", "complete": 1]
            let b = try browser(Fake([envelope(value)]))
            try await fails(.invalidResponse) { try await b.snapshot() }
            let mixed = try JSONSerialization.data(withJSONObject: ["structuredContent": snapshotValue(), "content": [42, ["type": "image", "data": "bad"]]])
            let c = try browser(Fake([mixed]))
            try await fails(.unexpectedOutput) { try await c.snapshot() }
        }
        try await run("response and observation limits") {
            var large = snapshotValue(); large["outline"] = String(repeating: "x", count: 131_073)
            var refs = snapshotValue(); refs["refs"] = Array(repeating: (refs["refs"] as! [[String: Any]])[0], count: 513)
            var duplicate = snapshotValue(); duplicate["refs"] = Array(repeating: (duplicate["refs"] as! [[String: Any]])[0], count: 2)
            for data in [Data(repeating: 32, count: 1_048_577), envelope(large), envelope(refs), envelope(duplicate)] {
                let b = try browser(Fake([data]))
                try await fails(.invalidResponse) { try await b.snapshot() }
            }
            let fake = Fake(), b = try browser(fake)
            try await fails(.invalidInput) { try await b.snapshot(timeoutSeconds: .infinity) }
            try await fails(.invalidInput) { try await b.snapshot(timeoutSeconds: 11) }
            try expect(fake.count == 0, "invalid deadline dispatched")
        }
        try await run("mutation wrong route and refusal cannot replay") {
            for response in [envelope(["status": "refused", "refusal": ["code": "browser_input_incomplete"]]),
                             envelope(["status": "ok", "target_id": "target-capability", "tab_id": "tab-capability", "ref": "p1:1", "route": "dom_event", "delivery_mode": "background"])] {
                let fake = Fake([envelope(snapshotValue()), response]), b = try browser(fake)
                let ref = try await b.snapshot().elements[0].ref
                let decoded = try JSONSerialization.jsonObject(with: response) as! [String: Any]
                let status = (decoded["structuredContent"] as! [String: Any])["status"] as? String
                let expected: CuaBrowser.Failure = status == "refused" ? .refused("browser_input_incomplete") : .invalidResponse
                try await fails(expected) { try await b.click(ref) }
                try await fails(.stopped) { try await b.snapshot() }
                try expect(fake.count == 2, "mutation replayed")
            }
        }
        try await run("one busy operation, Stop, duplicate and late callbacks") {
            let fake = Fake(); fake.setManual()
            let b = try browser(fake)
            var events = fake.started.makeAsyncIterator()
            let task = Task { try await b.snapshot() }
            let request = await events.next()!
            try await fails(.busy) { try await b.snapshot() }
            b.stop(); b.stop()
            try await fails(.stopped) { try await task.value }
            fake.completeLast(Fake.response(request)); fake.completeLast(Fake.response(request))
            await Task.yield()
            try await fails(.stopped) { try await b.snapshot() }
            try expect(fake.count == 1 && fake.cancelCount == 1, "Stop not single cancellation")
        }
        try await run("old completion cannot settle a new pending operation") {
            let fake = Fake(); fake.setManual()
            let b = try browser(fake)
            var events = fake.started.makeAsyncIterator()
            let first = Task { try await b.snapshot() }
            _ = await events.next()
            fake.complete(0, envelope(snapshotValue()))
            _ = try await first.value
            let second = Task { try await b.snapshot() }
            _ = await events.next()
            fake.complete(0, envelope(snapshotValue()))
            await Task.yield()
            try await fails(.busy) { try await b.snapshot() }
            fake.complete(1, envelope(snapshotValue(id: "p2")))
            let value = try await second.value
            try expect(value.id == "p2" && fake.count == 2, "stale completion accepted")
        }
        try await run("already cancelled caller never dispatches") {
            let fake = Fake(), b = try browser(fake)
            let task = Task { try await b.snapshot() }
            task.cancel()
            try await fails(.cancelled) { try await task.value }
            try expect(fake.count == 0, "cancelled caller dispatched")
        }
        try await run("timeout cancels once; late completion cannot revive") {
            let fake = Fake(); fake.setManual()
            let b = try browser(fake)
            try await fails(.deadline) { try await b.snapshot(timeoutSeconds: 0.01) }
            fake.completeLast(envelope(snapshotValue()))
            await Task.yield()
            try await fails(.stopped) { try await b.snapshot() }
            try expect(fake.count == 1 && fake.cancelCount == 1, "deadline replay or missing cancellation")
        }
        try await run("cancelled mutation has unknown outcome and cannot replay") {
            let fake = Fake(), b = try browser(fake)
            var events = fake.started.makeAsyncIterator()
            let ref = try await b.snapshot().elements[0].ref
            _ = await events.next()
            fake.setManual()
            let task = Task { try await b.click(ref) }
            let request = await events.next()!
            task.cancel()
            try await fails(.cancelled) { try await task.value }
            fake.completeLast(Fake.response(request))
            await Task.yield()
            try await fails(.stopped) { try await b.click(ref) }
            try expect(fake.count == 2 && fake.cancelCount == 1, "cancelled mutation replay")
        }
        try await run("transport uncertainty and lifetime expiry fail closed") {
            let fake = Fake(); fake.setFailure()
            let b = try browser(fake)
            try await fails(.transportUncertain) { try await b.snapshot() }
            try await fails(.stopped) { try await b.snapshot() }
            let never = Fake(), expired = try browser(never, lifetime: 0.000001)
            try await Task.sleep(nanoseconds: 1_000_000)
            try await fails(.deadline) { try await expired.snapshot() }
            try expect(never.count == 0, "expired authority dispatched")
        }
        print("PASS: CuaBrowser fake-transport contracts only; no live CDP proof")
    }
    static func run(_ title: String, _ test: @MainActor () async throws -> Void) async throws {
        try await test(); print("PASS: " + title)
    }
}
