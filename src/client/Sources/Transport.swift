import Foundation

// One socket owns its callbacks. Foundation can complete a task without waking
// async receive/send; our continuations are released by cancellation/deadline,
// independently of the network callback. A late callback cannot resume twice.
private final class AgentTransportWait<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var finished = false
    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if finished {
            let result = self.result!; self.result = nil; lock.unlock()
            continuation.resume(with: result); return false
        }
        self.continuation = continuation; lock.unlock(); return true
    }
    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation; self.continuation = nil
        if continuation == nil { self.result = result }
        lock.unlock(); continuation?.resume(with: result)
    }
}

struct AgentTransportTiming: Sendable {
    var hello: TimeInterval = 10
    var receive: TimeInterval = 35
    var send: TimeInterval = 8
    var heartbeat: TimeInterval = 10
    var fallbackPoll: TimeInterval = 60
    var pollPause: TimeInterval = 0.5
    var retryDelay: TimeInterval? = nil
    // Retire while the socket is still live, before Foundation's 7-day budget.
    var lifetime: TimeInterval = 6 * 86400
}

// Mutable state is lock-confined; injected I/O and URLSession callbacks may run
// on arbitrary threads. The production driver always uses WebSocket-specific
// close, not inherited URLSessionTask.cancel(). No command/frame retry here.
final class AgentWebSocket: @unchecked Sendable {
    typealias Receiver = (@escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) -> Void
    typealias Sender = (Data, @escaping @Sendable (Error?) -> Void) -> Void
    private let lock = NSLock()
    private var terminal: Error?
    private var pending: [UUID: @Sendable (Error) -> Void] = [:]
    private let receiveIO: Receiver
    private let sendIO: Sender
    private let startIO: () -> Void
    private let closeIO: () -> Void
    init(receive: @escaping Receiver, send: @escaping Sender, start: @escaping () -> Void, close: @escaping () -> Void) {
        receiveIO = receive; sendIO = send; startIO = start; closeIO = close
    }
    convenience init(_ task: URLSessionWebSocketTask) {
        self.init(receive: { task.receive(completionHandler: $0) },
                  send: { task.send(.data($0), completionHandler: $1) },
                  start: { task.resume() }, close: { task.cancel(with: .goingAway, reason: nil) })
    }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return terminal == nil }
    func resume() { if isOpen { startIO() } }
    func cancel(_ error: Error = CancellationError()) {
        lock.lock()
        guard terminal == nil else { lock.unlock(); return }
        terminal = error; let callbacks = Array(pending.values); pending.removeAll(); lock.unlock()
        closeIO()
        for callback in callbacks { callback(error) }
    }
    private func register(_ id: UUID, _ callback: @escaping @Sendable (Error) -> Void) {
        lock.lock()
        if let terminal { lock.unlock(); callback(terminal); return }
        pending[id] = callback; lock.unlock()
    }
    private func remove(_ id: UUID) { lock.lock(); pending.removeValue(forKey: id); lock.unlock() }
    private func perform<Value>(_ timeout: TimeInterval,
                                start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void) async throws -> Value {
        let id = UUID(), wait = AgentTransportWait<Value>()
        register(id) { wait.finish(.failure($0)) }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self.cancel(AgentError.message("Transport callback deadline exceeded")) }
        }
        defer { deadline.cancel(); remove(id) }
        let value: Value = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard wait.install(continuation) else { return }
                guard !Task.isCancelled, isOpen else { wait.finish(.failure(CancellationError())); return }
                start { [weak self] result in
                    wait.finish(result)
                    if case .failure(let error) = result { self?.cancel(error) }
                }
            }
        }, onCancel: { self.cancel() })
        try Task.checkCancellation()
        guard isOpen else { throw CancellationError() }
        return value
    }
    func receive(timeout: TimeInterval) async throws -> URLSessionWebSocketTask.Message {
        try await perform(timeout, start: receiveIO)
    }
    func send(_ data: Data, timeout: TimeInterval) async throws {
        let _: Void = try await perform(timeout) { completion in
            sendIO(data) { error in completion(error.map { .failure($0) } ?? .success(())) }
        }
    }
}

actor AgentEngine {
    let config: AgentConfig
    let journal: Journal
    let streams: StreamManager
    let status: @Sendable (String) -> Void
    var socket: AgentWebSocket?
    var endpoint: String?
    var running = Set<String>()
    var runningControls = Set<String>()
    var updating = false
    var stopped = false
    var lastSeen = Date()
    let session: URLSession
    let webSocketSession: URLSession
    let socketFactory: (@Sendable (URLRequest) -> AgentWebSocket)?
    let httpLoader: (@Sendable (URLRequest) async throws -> (Data, URLResponse))?
    let timing: AgentTransportTiming
    init(config: AgentConfig, socketFactory: (@Sendable (URLRequest) -> AgentWebSocket)? = nil,
         httpLoader: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil,
         timing: AgentTransportTiming = AgentTransportTiming(), status: @escaping @Sendable (String) -> Void) throws {
        self.config = config; self.status = status
        self.socketFactory = socketFactory; self.httpLoader = httpLoader; self.timing = timing
        journal = try Journal(config.state_dir)
        streams = StreamManager(config)
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30; c.timeoutIntervalForResource = 45
        c.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: c)
        let persistent = URLSessionConfiguration.ephemeral
        persistent.timeoutIntervalForRequest = 60; persistent.timeoutIntervalForResource = 604800
        webSocketSession = URLSession(configuration: persistent)
    }
    private func http(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if let httpLoader { return try await httpLoader(request) }
        return try await session.data(for: request)
    }
    func request(_ base: String, path: String) throws -> URLRequest {
        guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else { throw AgentError.message("Invalid URL") }
        var r = URLRequest(url: url)
        r.setValue(config.token, forHTTPHeaderField: "X-Agent-Token")
        if let u = config.basic_user, let p = config.basic_password {
            r.setValue("Basic " + Data("\(u):\(p)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return r
    }
    func run() async {
        streams.emit = { [weak self] msg in await self?.send(msg) }
        var failures = 0
        while !stopped && !Task.isCancelled {
            for base in config.endpoints {
                if stopped || Task.isCancelled { break }
                endpoint = base
                status("Подключение…")
                if config.preferred_transport != "poll" {
                    do { try await webSocket(base); failures = 0 }
                    catch { if !stopped { status("Переподключение…") } }
                    if stopped || Task.isCancelled { break }
                }
                do {
                    // Use HTTPS polling for a minute, then re-probe WSS. Commands/results have identical IDs.
                    try await poll(base, duration: config.preferred_transport == "poll" ? 3600 : timing.fallbackPoll)
                    failures = 0
                } catch { if !stopped { status("Соединение потеряно · переподключение…") } }
            }
            if stopped || Task.isCancelled { break }
            failures += 1
            await MainActor.run { ComputerUseController.shared.stop() }
            status("Сервер недоступен · повтор \(failures)")
            let delay = timing.retryDelay ?? (min(pow(2, Double(min(failures, 5))), 30) + Double.random(in: 0...1))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }
    func webSocket(_ base: String) async throws {
        var r = try request(base, path: "/v1/devices/\(config.device_id)/ws")
        var parts = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!
        parts.scheme = "wss"; r.url = parts.url
        let ws: AgentWebSocket
        if let socketFactory { ws = socketFactory(r) }
        else {
            let task = webSocketSession.webSocketTask(with: r)
            task.maximumMessageSize = 12 * 1024 * 1024
            ws = AgentWebSocket(task)
        }
        socket = ws; lastSeen = Date(); ws.resume()
        let heartbeat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self.timing.heartbeat * 1_000_000_000))
                if Task.isCancelled || self.stopped || self.socket !== ws || !ws.isOpen { break }
                if Date().timeIntervalSince(self.lastSeen) > self.timing.receive {
                    self.disconnect(ws); break
                }
                await self.send(["type": "heartbeat"])
            }
        }
        let lifetime = Task {
            try? await Task.sleep(nanoseconds: UInt64(self.timing.lifetime * 1_000_000_000))
            if !Task.isCancelled { self.disconnect(ws) }
        }
        defer {
            heartbeat.cancel(); lifetime.cancel(); disconnect(ws)
        }
        try await withTaskCancellationHandler(operation: {
            let first = try await ws.receive(timeout: timing.hello)
            guard !stopped, socket === ws, ws.isOpen else { throw CancellationError() }
            lastSeen = Date()
            let hello = try parse(first)
            guard hello["type"] as? String == "hello" else { throw AgentError.message("Invalid server hello") }
            status("Подключён · WSS · \(URL(string: base)?.host ?? "")")
            await flush()
            while !stopped {
                let message = try await ws.receive(timeout: timing.receive)
                guard !stopped, socket === ws, ws.isOpen else { throw CancellationError() }
                lastSeen = Date()
                await handle(try parse(message))
            }
        }, onCancel: { ws.cancel() })
    }
    func parse(_ m: URLSessionWebSocketTask.Message) throws -> [String: Any] {
        switch m {
        case .string(let s): return try dictionary(Data(s.utf8))
        case .data(let d): return try dictionary(d)
        @unknown default: throw AgentError.message("Unknown frame")
        }
    }
    func poll(_ base: String, duration: TimeInterval) async throws {
        let until = Date().addingTimeInterval(duration)
        while !stopped && !Task.isCancelled && Date() < until {
            await flush()
            let (d, response) = try await http(request(base, path: "/v1/devices/\(config.device_id)/poll"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AgentError.message("Polling rejected") }
            guard !stopped, !Task.isCancelled else { throw CancellationError() }
            status("Подключён · HTTPS polling · \(URL(string: base)?.host ?? "")")
            let b = try dictionary(d)
            for msg in b["messages"] as? [[String: Any]] ?? [] { await handle(msg) }
            try? await Task.sleep(nanoseconds: UInt64(timing.pollPause * 1_000_000_000))
        }
    }
    func send(_ msg: [String: Any]) async {
        do {
            let data = try jsonData(msg)
            if let socket {
                do { try await socket.send(data, timeout: timing.send) }
                catch {
                    disconnect(socket)
                    throw error
                }
            } else if let endpoint, msg["type"] as? String == "result" {
                var r = try request(endpoint, path: "/v1/devices/\(config.device_id)/results")
                r.httpMethod = "POST"; r.httpBody = data; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let (_, response) = try await http(r)
                if (response as? HTTPURLResponse)?.statusCode == 200, let id = msg["id"] as? String { journal.acknowledge(id) }
            }
        } catch { /* Durable results are retried by flush after reconnect. Streams close instead of replaying bytes. */ }
    }
    func flush() async {
        for (id, entry) in journal.unsent() { await send(["type": "result", "id": id, "state": entry["state"] ?? "outcome_unknown", "result": entry["result"] ?? [:]]) }
    }
    func handle(_ msg: [String: Any]) async {
        let type = msg["type"] as? String ?? ""
        // Refuse new work while the owner is in Installer. Unaccepted commands
        // remain on the backend; already-started work is never replayed.
        if updating && (type == "command" || type.hasPrefix("stream_") || type.hasPrefix("remote_")) { return }
        if type.hasPrefix("remote_") {
            return // Human remote desktop has been retired.
        }
        if type.hasPrefix("stream_") { streams.handle(msg); return }
        if type == "ack", let id = msg["id"] as? String { journal.acknowledge(id); return }
        guard type == "command", let id = msg["id"] as? String, let payload = msg["payload"] as? [String: Any], !running.contains(id) else { return }
        if let entry = journal.get(id) {
            let state = entry["state"] as? String ?? "outcome_unknown"
            await send(["type": "result", "id": id, "state": state == "started" ? "outcome_unknown" : state, "result": entry["result"] ?? [:]])
            return
        }
        // Limit execution concurrency; backend will redeliver unaccepted commands.
        let control = ["browser_extension_end", "browser_extension_status", "computer_stop", "computer_status"].contains(payload["op"] as? String ?? "")
        guard running.count < 8, control || running.count - runningControls.count < 4 else { return }
        do {
            if (msg["expires"] as? Double ?? 0) < Date().timeIntervalSince1970 {
                try journal.record(id, state: "expired", result: ["error": "Срок команды истёк"])
                await flush(); return
            }
            try journal.record(id, state: "started")
        } catch {
            await send(["type": "result", "id": id, "state": "failed", "result": ["error": "Команда не запущена: \(error.localizedDescription)"]]); return
        }
        running.insert(id)
        if control { runningControls.insert(id) }
        Task {
            let (state, result) = await execute(payload, config: config)
            await self.finished(id, state: state, result: result)
        }
    }
    func finished(_ id: String, state: String, result: [String: Any]) async {
        running.remove(id)
        runningControls.remove(id)
        do { try journal.record(id, state: state, result: result) }
        catch {
            await send(["type": "result", "id": id, "state": "outcome_unknown", "result": ["error": "Команда была запущена, но результат не удалось сохранить"]]); return
        }
        await send(["type": "result", "id": id, "state": state, "result": result])
    }
    private func disconnect(_ socket: AgentWebSocket) {
        socket.cancel()
        guard self.socket === socket else { return }
        self.socket = nil; streams.closeAll()
        status(stopped ? "Отключён" : "Соединение потеряно · переподключение…")
        Task { @MainActor in ComputerUseController.shared.stop() }
    }
    func activeJobCount() -> Int { running.count }
    func pauseForUpdate() -> Bool {
        guard !updating, running.isEmpty, streams.activeCount() == 0 else { return false }
        updating = true
        return true
    }
    func resumeAfterUpdate() { updating = false }
    func reconnect() {
        socket?.cancel(); socket = nil; streams.closeAll()
        if !stopped { status("Переподключение…") }
        Task { @MainActor in ComputerUseController.shared.stop() }
    }
    func stop() {
        stopped = true; socket?.cancel(); socket = nil
        streams.closeAll(); session.invalidateAndCancel(); webSocketSession.finishTasksAndInvalidate()
        Task { @MainActor in ComputerUseController.shared.stop() }
        status("Отключён")
    }
}
