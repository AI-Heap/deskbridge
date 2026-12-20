import Foundation
import Network

// Native loopback WebSockets are independent of the WSS/HTTPS uplink. The
// local authority authenticates Chrome without an uplink. The server separately
// proves its scoped upstream relay key, which never travels to this computer.
// WebSocket-specific close releases the actual upstream connection. Inherited
// URLSessionTask.cancel() can finish Swift work while leaving that socket alive.
private func retireLocalRelay(_ socket: URLSessionWebSocketTask) {
    socket.cancel(with: .goingAway, reason: nil)
}

private final class LocalRelaySessionDelegate: NSObject, URLSessionWebSocketDelegate {
    private let lock = NSLock()
    private var opens: [Int: LocalRelayPending<Void>] = [:]
    func register(_ socket: URLSessionWebSocketTask, _ pending: LocalRelayPending<Void>) {
        lock.lock(); opens[socket.taskIdentifier] = pending; lock.unlock()
    }
    func take(_ socketID: Int) -> LocalRelayPending<Void>? {
        lock.lock(); defer { lock.unlock() }; return opens.removeValue(forKey: socketID)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        take(task.taskIdentifier)?.finish(.failure(error ?? AgentError.message("Local relay handshake closed")))
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard `protocol` == BrowserBridgeTransport.relayProtocol else {
            take(webSocketTask.taskIdentifier)?.finish(.failure(AgentError.message("Local relay protocol mismatch")))
            retireLocalRelay(webSocketTask); return
        }
        take(webSocketTask.taskIdentifier)?.finish(.success(()))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        if let socket = task as? URLSessionWebSocketTask { retireLocalRelay(socket) } else { task.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

// Callback APIs may complete late (or not at all after URLSession invalidation).
// The lock owns the single-shot continuation; cancellation resumes the Swift
// task independently of the network callback, which can never resume it twice.
private final class LocalRelayPending<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var completed = false
    private var earlyResult: Result<Value, Error>?
    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if completed {
            let result = earlyResult!; earlyResult = nil; lock.unlock()
            continuation.resume(with: result); return false
        }
        self.continuation = continuation; lock.unlock(); return true
    }
    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let waiting = continuation; continuation = nil
        if waiting == nil { earlyResult = result }
        lock.unlock(); waiting?.resume(with: result)
    }
}

// Mutable state is lock-confined; injected I/O and URLSession callbacks may run
// on arbitrary threads. The production driver always uses WebSocket-specific
// close, not inherited URLSessionTask.cancel(). No command/frame retry here.
final class BrowserCloudSocket: @unchecked Sendable {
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
        let id = UUID(), wait = LocalRelayPending<Value>()
        register(id) { wait.finish(.failure($0)) }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self.cancel(AgentError.message("Browser cloud callback deadline exceeded")) }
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

final class BrowserBridgeTransport: @unchecked Sendable {
    static let relayProtocol = "openclaw-extension-relay.v2"
    static let extensionOrigin = "chrome-extension://kcdjddhmeafeomebliikmbpblkmkfoig"
    static let uploadBatchCount = 128
    static let uploadBatchBytes = 10 * 1024 * 1024
    static let duplexProtocol = "duplex-v1"

    static func uploadBatch(_ events: [[String: Any]]) throws -> [[String: Any]] {
        var result: [[String: Any]] = [], bytes = 1024
        for event in events.prefix(uploadBatchCount) {
            let size = try jsonData(event).count + 1
            guard bytes + size <= uploadBatchBytes else {
                if result.isEmpty { throw AgentError.message("Browser bridge frame exceeds uplink budget") }
                break
            }
            result.append(event); bytes += size
        }
        return result
    }
    private struct Local {
        let socket: NWConnection
        let port: UInt16
        var receivePaused = false
        var authenticated = false
        var challenge: [String: Any]?
        var lastTraffic = Date()
        var pendingDownBytes = 0
    }
    // Mutable frames/bytes are confined to BrowserBridgeTransport.queue. Other
    // fields are immutable cross-task handles: URLSession task + thread-safe
    // AsyncStream continuation, with a single consumer for wakeups.
    private final class LocalUplink: @unchecked Sendable {
        let socket: URLSessionWebSocketTask
        let wakeups: AsyncStream<Void>
        let wake: AsyncStream<Void>.Continuation
        var frames: [String] = []
        var bytes = 0
        init(_ socket: URLSessionWebSocketTask) {
            self.socket = socket
            var continuation: AsyncStream<Void>.Continuation?
            wakeups = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation = $0 }
            wake = continuation!
        }
    }
    private let localUpstream: BrowserLocalUpstream?
    private var localUplinks: [String: LocalUplink] = [:]
    private var localTasks: [String: Task<Void, Never>] = [:]
    private let authority: BrowserRelayAuthority
    private let config: AgentConfig
    private let ports: [UInt16]
    private let queue = DispatchQueue(label: "@@namespace@@.@@lower@@.browser-bridge")
    private var listeners: [NWListener] = []
    private var clients: [String: Local] = [:]
    private var up: [[String: Any]] = []
    private var upSequence = 0, upAck = 0, downAck = 0, buffered = 0
    private var clientEpoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var serverEpoch: String?
    private var timer: DispatchSourceTimer?
    private var task: Task<Void, Never>?
    private var stopped = false
    private var bindFailure: UInt16?
    private var transportLabel = "ожидаю сервер"
    private var reportedStatus = ""
    private var uplink: BrowserCloudSocket?
    private var uplinkGeneration = 0
    private var wakeSender: AsyncStream<Void>.Continuation?
    private var lastUplinkReply = Date()
    private let session: URLSession
    private let cloudSession: URLSession?
    private let localSessionDelegate: LocalRelaySessionDelegate?
    private let status: @Sendable (String) -> Void
    init(config: AgentConfig, ports: [UInt16] = [24789], allowInsecureLoopbackForTests: Bool = false,
         localUpstream: BrowserLocalUpstream? = nil,
         status: @escaping @Sendable (String) -> Void) throws {
        guard !ports.isEmpty, ports.count <= 8, Set(ports).count == ports.count, ports.allSatisfy({$0 >= 1024}) else {
            throw AgentError.message("Некорректные локальные порты браузера")
        }
        for endpoint in config.endpoints {
            guard let url = URL(string: endpoint), url.scheme == "https" ||
                    (allowInsecureLoopbackForTests && url.scheme == "http" && url.host == "127.0.0.1") else {
                throw AgentError.message("Внешний браузерный транспорт требует HTTPS")
            }
        }
        if let localUpstream {
            guard ports.count == 1, !ports.contains(UInt16(localUpstream.url.port!)),
                  localUpstream.key != BrowserRelayAuthority(deviceToken: config.token).key,
                  localUpstream.key.map({ String(format: "%02x", $0) }).joined() != config.token else {
                throw AgentError.message("Local relay needs its own port and scoped key")
            }
        }
        self.localUpstream = localUpstream
        self.config = config; self.ports = ports; self.status = status
        authority = BrowserRelayAuthority(deviceToken: config.token)
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 8; settings.timeoutIntervalForResource = 12
        if localUpstream != nil {
            cloudSession = nil
            // A persistent WebSocket is not a 12-second HTTP resource. Keep
            // Foundation's standard budgets; auth and sends have their own
            // bounded cancellation-aware deadlines below. Official relay pings
            // arrive every 20 seconds, well inside the 60-second idle budget.
            settings.timeoutIntervalForRequest = 60; settings.timeoutIntervalForResource = 604800
            // Do not send loopback relay traffic through a system proxy or reuse
            // cookie/HTTP credentials. Redirects and HTTP auth are refused.
            settings.urlCredentialStorage = nil; settings.httpCookieStorage = nil
            settings.connectionProxyDictionary = ["HTTPEnable":0, "HTTPSEnable":0, "SOCKSEnable":0,
                                                   "ProxyAutoConfigEnable":0, "ProxyAutoDiscoveryEnable":0]
            let delegate = LocalRelaySessionDelegate(); localSessionDelegate = delegate
            session = URLSession(configuration: settings, delegate: delegate, delegateQueue: nil)
        } else {
            localSessionDelegate = nil; session = URLSession(configuration: settings)
            // HTTP retains its 8s/12s budgets. A WSS connection is a persistent
            // resource; application callbacks/heartbeat have separate deadlines.
            let persistent = URLSessionConfiguration.ephemeral
            persistent.timeoutIntervalForRequest = 60; persistent.timeoutIntervalForResource = 604800
            cloudSession = URLSession(configuration: persistent)
        }
    }
    func start() throws {
        for port in ports {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true; options.maximumMessageSize = 4 * 1024 * 1024
            options.setClientRequestHandler(queue) { protocols, headers in
                let origin = headers.first { $0.name.lowercased() == "origin" }?.value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let accepted = protocols == [Self.relayProtocol] && origin == Self.extensionOrigin
                return NWProtocolWebSocket.Response(status: accepted ? .accept : .reject,
                                                     subprotocol: accepted ? Self.relayProtocol : nil)
            }
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, port: port) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.bindFailure = port; self?.report(nil) }
            }
            listeners.append(listener); listener.start(queue: queue)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in self?.heartbeat() }; timer.resume(); self.timer = timer
        if localUpstream == nil { task = Task { [weak self] in await self?.run() } }
        else { transportLabel = "локальный relay" }
        status("Браузер: localhost · ожидаю расширение")
    }
    private func report(_ transport: String?) {
        queue.async {
            if let transport { self.transportLabel = transport }
            let active = self.clients.values.filter { $0.authenticated }.count
            let value: String
            if let port = self.bindFailure { value="Браузер: локальный порт \(port) недоступен" }
            else { value="Браузер: \(active) подключено · localhost · \(self.transportLabel)" }
            if self.reportedStatus != value { self.reportedStatus=value; self.status(value) }
        }
    }
    private func accept(_ connection: NWConnection, port: UInt16) {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.stopped else { connection.cancel(); return }
                guard self.clients.count < 8 else { connection.cancel(); return }
                self.clients[id] = Local(socket: connection, port: port)
                self.receive(id, connection, port: port)
            case .failed, .cancelled: self.close(id)
            default: break
            }
        }
        connection.start(queue: queue)
    }
    private func receive(_ id: String, _ connection: NWConnection, port: UInt16) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, self.clients[id] != nil else { return }
            guard error == nil, let data, data.count <= 4 * 1024 * 1024,
                  let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                  metadata.opcode == .text, let text = String(data: data, encoding: .utf8) else { self.close(id); return }
            self.clients[id]?.lastTraffic = Date()
            guard let object = try? dictionary(data) else { self.close(id); return }
            if self.clients[id]?.authenticated != true {
                do {
                    if object["type"] as? String == "auth.hello", self.clients[id]?.challenge == nil {
                        let challenge = try self.authority.challenge(object)
                        self.clients[id]?.challenge = challenge
                        self.send(id, String(data: try jsonData(challenge), encoding: .utf8)!)
                    } else if let challenge = self.clients[id]?.challenge {
                        let accepted = try self.authority.complete(object, challenge: challenge)
                        self.clients[id]?.challenge = nil; self.clients[id]?.authenticated = true
                        self.send(id, String(data: try jsonData(accepted), encoding: .utf8)!)
                        self.enqueue(["op":"open","connection":id,"port":Int(port),"origin":Self.extensionOrigin])
                    } else { self.close(id); return }
                } catch { self.close(id); return }
            } else if object["type"] as? String == "pong" {
                // Local auth and heartbeat work even when no uplink is available.
            } else { self.enqueue(["op": "text", "connection": id, "text": text]) }
            if let channel = self.localUplinks[id], channel.frames.count >= 256 {
                // Backpressure the extension's TCP socket instead of dropping a
                // healthy cold-tab burst faster than local WebSocket sends.
                self.clients[id]?.receivePaused = true
            } else { self.receive(id, connection, port: port) }
        }
    }
    private func send(_ id: String, _ text: String) {
        guard let local = clients[id] else { return }
        let size = text.utf8.count
        if localUpstream != nil {
            guard local.pendingDownBytes + size <= 8 * 1024 * 1024 else { close(id); return }
            clients[id]?.pendingDownBytes += size
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "browser", metadata: [metadata])
        local.socket.send(content: Data(text.utf8), contentContext: context, isComplete: true,
                          completion: .contentProcessed { [weak self] error in
            guard let self, self.localUpstream != nil || error != nil else { return }
            self.queue.async {
                if self.localUpstream != nil, self.clients[id] != nil { self.clients[id]?.pendingDownBytes -= size }
                if error != nil { self.close(id) }
            }
        })
    }
    private func heartbeat() {
        for (id, client) in clients {
            if Date().timeIntervalSince(client.lastTraffic) > (client.authenticated ? 45 : 20) { close(id) }
            else if client.authenticated { send(id, "{\"type\":\"ping\"}") }
        }
    }
    private func enqueue(_ event: [String: Any]) {
        if localUpstream != nil { enqueueLocal(event); return }
        var event = event; upSequence += 1; event["seq"] = upSequence
        buffered += (try? jsonData(event).count) ?? 0
        guard buffered <= 8 * 1024 * 1024 else { reset(server: serverEpoch); return }
        up.append(event)
        wakeSender?.yield(())
    }
    private func close(_ id: String) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.socket.cancel()
        enqueue(["op": "close", "connection": id])
    }
    private func reset(server: String?) {
        uplinkGeneration += 1
        wakeSender?.finish(); wakeSender = nil
        uplink?.cancel(); uplink = nil
        let old = clients; clients.removeAll()
        for client in old.values { client.socket.cancel() }
        up.removeAll(); buffered = 0; upSequence = 0; upAck = 0; downAck = 0
        clientEpoch = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        serverEpoch = server
        status("Браузер: новая сессия relay · ожидаю переподключение")
    }
    // All state/buffer changes stay on queue. A lost upstream retires its local
    // extension socket: no queued command/result survives into another session.
    private func enqueueLocal(_ event: [String: Any]) {
        guard let id = event["connection"] as? String else { return }
        switch event["op"] as? String {
        case "open":
            guard !stopped, let target = localUpstream, localUplinks[id] == nil else { return }
            var request = URLRequest(url: target.url)
            request.setValue(Self.extensionOrigin, forHTTPHeaderField: "Origin")
            request.setValue(Self.relayProtocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
            let ws = session.webSocketTask(with: request)
            ws.maximumMessageSize = 4 * 1024 * 1024
            let channel = LocalUplink(ws); localUplinks[id] = channel
            localTasks[id] = Task { [weak self] in await self?.runLocal(id, channel, key: target.key) }
        case "text":
            guard let channel = localUplinks[id], let text = event["text"] as? String else { close(id); return }
            guard channel.frames.count < 512, channel.bytes + text.utf8.count <= 8 * 1024 * 1024 else { close(id); return }
            channel.frames.append(text); channel.bytes += text.utf8.count; channel.wake.yield(())
        case "close":
            if let channel = localUplinks.removeValue(forKey: id) {
                channel.wake.finish(); channel.frames.removeAll(); channel.bytes = 0
                retireLocalRelay(channel.socket)
            }
            localTasks[id]?.cancel()
        default: break
        }
    }
    private func openLocal(_ ws: URLSessionWebSocketTask) async throws {
        guard let delegate = localSessionDelegate else { throw AgentError.message("Local relay disabled") }
        let pending = LocalRelayPending<Void>(); delegate.register(ws, pending)
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard pending.install(continuation) else { return }
                guard !Task.isCancelled else { pending.finish(.failure(CancellationError())); return }
                ws.resume()
            }
        }, onCancel: {
            delegate.take(ws.taskIdentifier)?.finish(.failure(CancellationError())); retireLocalRelay(ws)
        })
    }
    private func localSend(_ ws: URLSessionWebSocketTask, _ text: String) async throws {
        let pending = LocalRelayPending<Void>()
        let deadline = Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled {
                pending.finish(.failure(AgentError.message("Local relay send expired"))); retireLocalRelay(ws)
            }
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard pending.install(continuation) else { return }
                guard !Task.isCancelled else { pending.finish(.failure(CancellationError())); return }
                ws.send(.string(text)) { error in
                    if let error { pending.finish(.failure(error)) } else { pending.finish(.success(())) }
                }
            }
        }, onCancel: { pending.finish(.failure(CancellationError())); retireLocalRelay(ws) })
    }
    private func localReceive(_ ws: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message {
        let pending = LocalRelayPending<URLSessionWebSocketTask.Message>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard pending.install(continuation) else { return }
                guard !Task.isCancelled else { pending.finish(.failure(CancellationError())); return }
                ws.receive { pending.finish($0) }
            }
        }, onCancel: { pending.finish(.failure(CancellationError())); retireLocalRelay(ws) })
    }
    private func localText(_ ws: URLSessionWebSocketTask, auth: Bool = false) async throws -> String {
        guard case .string(let text) = try await localReceive(ws), text.utf8.count <= (auth ? 16384 : 4 * 1024 * 1024) else {
            throw AgentError.message("Invalid local relay frame")
        }
        return text
    }
    private func takeLocal(_ id: String, _ channel: LocalUplink) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in queue.async {
            guard !self.stopped, self.localUplinks[id] === channel else {
                continuation.resume(throwing: AgentError.message("Local relay retired")); return
            }
            guard !channel.frames.isEmpty else { continuation.resume(returning: nil); return }
            let text = channel.frames.removeFirst(); channel.bytes -= text.utf8.count
            if channel.frames.count < 128, let local = self.clients[id], local.receivePaused {
                self.clients[id]?.receivePaused = false
                self.receive(id, local.socket, port: local.port)
            }
            continuation.resume(returning: text)
        }}
    }
    private func deliverLocal(_ id: String, _ channel: LocalUplink, text: String, received: Date) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async {
            guard !self.stopped, self.localUplinks[id] === channel,
                  Date().timeIntervalSince(received) <= 2,
                  let object = try? dictionary(Data(text.utf8)),
                  !(object["type"] as? String ?? "").hasPrefix("auth.") else {
                continuation.resume(throwing: AgentError.message("Stale or invalid local relay frame")); return
            }
            if let expires = object["expires"] as? Double, expires < Date().timeIntervalSince1970 {
                continuation.resume(throwing: AgentError.message("Expired local relay frame")); return
            }
            self.send(id, text); continuation.resume()
        }}
    }
    private func runLocal(_ id: String, _ channel: LocalUplink, key: Data) async {
        let ws = channel.socket
        defer {
            retireLocalRelay(ws)
            queue.async { self.close(id); self.localTasks.removeValue(forKey: id); self.report("локальный relay · ожидаю расширение") }
        }
        await withTaskCancellationHandler(operation: {
        do {
            try Task.checkCancellation()
            let deadline = Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if !Task.isCancelled {
                    retireLocalRelay(ws); self.queue.async { self.close(id) }
                }
            }
            do {
                try await openLocal(ws)
                let auth = try BrowserRelayAuthClient(scopedKey: key)
                try await localSend(ws, String(data: jsonData(auth.hello()), encoding: .utf8)!)
                let challenge = try BrowserRelayAuthClient.frame(Data(try await localText(ws, auth: true).utf8))
                let response = try auth.respond(challenge)
                try await localSend(ws, String(data: jsonData(response), encoding: .utf8)!)
                let accepted = try BrowserRelayAuthClient.frame(Data(try await localText(ws, auth: true).utf8))
                try auth.accept(accepted); deadline.cancel()
            } catch { deadline.cancel(); throw error }
            report("локальный relay · v2")
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in channel.wakeups {
                        try Task.checkCancellation()
                        while let text = try await self.takeLocal(id, channel) {
                            // localSend enforces a bounded, cancellation-aware
                            // single send; failed or uncertain sends are not retried.
                            try await self.localSend(ws, text)
                        }
                    }
                }
                group.addTask {
                    while !Task.isCancelled {
                        let text = try await self.localText(ws), received = Date()
                        if let object = try? dictionary(Data(text.utf8)), object["type"] as? String == "ping" {
                            // Local listener has its own independent heartbeat.
                            try await self.localSend(ws, "{\"type\":\"pong\"}")
                        } else { try await self.deliverLocal(id, channel, text: text, received: received) }
                    }
                }
                do { _ = try await group.next() }
                catch {
                    retireLocalRelay(ws); channel.wake.finish(); group.cancelAll(); throw error
                }
                retireLocalRelay(ws); channel.wake.finish(); group.cancelAll()
            }
        } catch { /* Fail closed; never fall back to cloud or reconnect here. */ }
        }, onCancel: {
            // Task cancellation alone does not resume URLSession receive() or
            // AsyncStream.next(). Retire both before structured children join.
            retireLocalRelay(ws); channel.wake.finish()
        })
    }
    private func snapshot(after sent: Int? = nil, generation: Int) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in queue.async {
            guard !self.stopped, generation == self.uplinkGeneration else {
                continuation.resume(throwing: AgentError.message("Browser uplink retired")); return
            }
            // Preserve wire order; a cold multi-tab CDP burst must not spend
            // dozens of network roundtrips behind its own debugger events.
            let pending = self.up.filter { ($0["seq"] as? Int ?? 0) > max(sent ?? self.upAck, self.upAck) }
            guard let batch = try? Self.uploadBatch(pending) else {
                self.reset(server: self.serverEpoch)
                continuation.resume(throwing: AgentError.message("Browser uplink budget exceeded")); return
            }
            var result: [String: Any] = ["client_epoch": self.clientEpoch, "down_ack": self.downAck,
                                       "events": batch, "uplink_generation":generation]
            if let epoch = self.serverEpoch { result["server_epoch"] = epoch }
            continuation.resume(returning: result)
        }}
    }
    private func apply(_ response: [String: Any], generation: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async {
            // A canceled receive may already be queued here when fallback starts.
            guard !self.stopped, generation == self.uplinkGeneration else {
                continuation.resume(throwing: AgentError.message("Browser uplink retired")); return
            }
            guard let epoch = response["server_epoch"] as? String, epoch.count == 32,
                  let ack = response["up_ack"] as? Int, let events = response["events"] as? [[String: Any]] else {
                continuation.resume(throwing: AgentError.message("Invalid browser bridge reply")); return
            }
            if response["reset"] as? Bool == true || (self.serverEpoch != nil && self.serverEpoch != epoch) {
                self.reset(server: epoch)
                continuation.resume(throwing: AgentError.message("Browser server epoch changed")); return
            }
            self.serverEpoch = epoch
            guard ack >= self.upAck, ack <= self.upSequence else {
                continuation.resume(throwing: AgentError.message("Invalid browser bridge acknowledgement")); return
            }
            self.upAck = ack
            self.lastUplinkReply = Date()
            self.up.removeAll { ($0["seq"] as? Int ?? 0) <= ack }
            self.buffered = self.up.reduce(0) { $0 + ((try? jsonData($1).count) ?? 0) }
            for event in events {
                guard let sequence = event["seq"] as? Int, let id = event["connection"] as? String else { continue }
                if sequence <= self.downAck { continue }
                guard sequence == self.downAck + 1 else {
                    continuation.resume(throwing: AgentError.message("Browser bridge sequence gap")); return
                }
                // Commit BEFORE sending to the local socket: an uncertain send
                // is never repeated into the browser by an uplink retry.
                self.downAck = sequence
                self.wakeSender?.yield(())
                switch event["op"] as? String {
                case "close": self.close(id)
                case "text":
                    guard let text = event["text"] as? String else { continue }
                    let object = (try? dictionary(Data(text.utf8))) ?? [:]
                    if let expires = event["expires"] as? Double, expires < Date().timeIntervalSince1970 {
                        if object["seq"] as? Int != nil {
                            let error: [String: Any] = ["type": "error", "seq": object["seq"] ?? 0,
                                "message": "Browser action expired during uplink loss; not replayed"]
                            if let data = try? jsonData(error), let text = String(data: data, encoding: .utf8) {
                                self.enqueue(["op": "text", "connection": id, "text": text])
                            }
                        } else { self.close(id) }
                        continue
                    }
                    self.send(id, text)
                default: break
                }
            }
            continuation.resume()
        }}
    }
    private func request(_ base: String, websocket: Bool) throws -> URLRequest {
        guard var url = URLComponents(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/devices/\(config.device_id)/browser-bridge" + (websocket ? "/ws" : "")) else {
            throw AgentError.message("Invalid bridge URL")
        }
        if websocket {
            url.scheme = url.scheme == "http" ? "ws" : "wss"
            url.queryItems = [URLQueryItem(name: "transport", value: Self.duplexProtocol)]
        }
        guard let endpoint = url.url else { throw AgentError.message("Invalid bridge URL") }
        var request = URLRequest(url: endpoint)
        request.setValue(config.token, forHTTPHeaderField: "X-Agent-Token")
        if let user = config.basic_user, let password = config.basic_password {
            request.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return request
    }
    private func beginUplink(_ socket: BrowserCloudSocket?) async throws -> (Int, AsyncStream<Void>) {
        try await withCheckedThrowingContinuation { continuation in queue.async {
            guard !self.stopped else {
                socket?.cancel(); continuation.resume(throwing: CancellationError()); return
            }
            self.wakeSender?.finish(); self.uplink?.cancel()
            self.uplinkGeneration += 1; self.uplink = socket
            self.lastUplinkReply = Date()
            let stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { self.wakeSender = $0 }
            self.wakeSender?.yield(())
            continuation.resume(returning: (self.uplinkGeneration, stream))
        }}
    }
    private func endUplink(_ generation: Int) {
        queue.async {
            guard generation == self.uplinkGeneration else { return }
            self.uplinkGeneration += 1
            self.wakeSender?.finish(); self.wakeSender = nil
            self.uplink?.cancel(); self.uplink = nil
        }
    }
    private func pulse(_ generation: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in queue.async {
            guard !self.stopped, generation == self.uplinkGeneration,
                  Date().timeIntervalSince(self.lastUplinkReply) < 8 else {
                continuation.resume(throwing: AgentError.message("Browser uplink heartbeat expired")); return
            }
            self.wakeSender?.yield(())
            continuation.resume()
        }}
    }
    private func receive(_ ws: BrowserCloudSocket) async throws -> [String: Any] {
        switch try await ws.receive(timeout: 8) {
        case .data(let data): return try dictionary(data)
        case .string(let text): return try dictionary(Data(text.utf8))
        @unknown default: throw AgentError.message("Invalid bridge frame")
        }
    }
    private func webSocket(_ base: String) async throws {
        guard let cloudSession else { throw CancellationError() }
        let native = cloudSession.webSocketTask(with: try request(base, websocket: true))
        native.maximumMessageSize = 12 * 1024 * 1024
        let ws = BrowserCloudSocket(native)
        let (generation, wakeups) = try await beginUplink(ws)
        // Controlled retirement while the socket is live, before Foundation's
        // resource expiry can leave a completed task with a live peer socket.
        let lifetime = Task {
            try? await Task.sleep(nanoseconds: 6 * 86400 * 1_000_000_000)
            if !Task.isCancelled { ws.cancel(AgentError.message("Browser cloud lifetime expired")) }
        }
        defer { lifetime.cancel(); ws.cancel(); endUplink(generation) }
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation(); ws.resume()
            // An old server ignores the query and responds with its legacy envelope.
            let first = try await snapshot(generation: generation)
            try await ws.send(jsonData(first), timeout: 8)
            let response = try await receive(ws)
            try await apply(response, generation: generation)
            if response["transport"] as? String == Self.duplexProtocol {
                let sent = (first["events"] as? [[String: Any]])?.last?["seq"] as? Int ?? 0
                try await duplex(ws, generation: generation, wakeups: wakeups, sent: sent)
                return
            }
            while !Task.isCancelled {
                let data = try jsonData(await snapshot(generation: generation))
                try await ws.send(data, timeout: 8)
                try await apply(receive(ws), generation: generation)
                report("WSS")
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }, onCancel: { ws.cancel(); self.endUplink(generation) })
    }
    private func duplex(_ ws: BrowserCloudSocket, generation: Int,
                        wakeups: AsyncStream<Void>, sent initialSent: Int) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    let reply = try await self.receive(ws)
                    guard reply["transport"] as? String == Self.duplexProtocol else {
                        throw AgentError.message("Browser duplex negotiation changed")
                    }
                    try await self.apply(reply, generation: generation)
                    self.report("WSS · duplex")
                }
            }
            group.addTask {
                var sent = initialSent
                for await _ in wakeups {
                    try Task.checkCancellation()
                    while true {
                        let envelope = try await self.snapshot(after: sent, generation: generation)
                        let events = envelope["events"] as? [[String: Any]] ?? []
                        try await ws.send(jsonData(envelope), timeout: 8)
                        if let last = events.last?["seq"] as? Int { sent = last }
                        // Stream the next batch without waiting for its ACK.
                        if events.isEmpty { break }
                    }
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    try await self.pulse(generation)
                }
            }
            do { _ = try await group.next() }
            catch { ws.cancel(); group.cancelAll(); endUplink(generation); throw error }
            ws.cancel(); group.cancelAll(); endUplink(generation)
        }
    }
    private func poll(_ base: String, duration: TimeInterval) async throws {
        let (generation, _) = try await beginUplink(nil)
        defer { endUplink(generation) }
        let until = Date().addingTimeInterval(duration)
        while !Task.isCancelled && Date() < until {
            var request = try request(base, websocket: false)
            request.httpMethod = "POST"; request.httpBody = try jsonData(await snapshot(generation: generation))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AgentError.message("Browser bridge unavailable") }
            try await apply(try dictionary(data), generation: generation); report("HTTPS")
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    private func run() async {
        while !Task.isCancelled {
            for base in config.endpoints {
                if Task.isCancelled { return }
                if config.preferred_transport != "poll" {
                    do { try await webSocket(base) } catch {
                        if !Task.isCancelled { report("внешний канал восстанавливается") }
                    }
                }
                if Task.isCancelled { return }
                do { try await poll(base, duration: config.preferred_transport == "poll" ? 3600 : 30) } catch { }
            }
            if Task.isCancelled { return }
            report("внешний канал восстанавливается")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
    func localPairing(port: UInt16 = 24789) -> String { authority.pairing(port: port) }
    /// Await the transport loop and its structured children after requesting stop.
    func waitUntilStopped() async {
        await task?.value
        let pending: [Task<Void, Never>] = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Array(self.localTasks.values)) }
        }
        for pendingTask in pending { await pendingTask.value }
    }
    func stop() {
        task?.cancel()
        if localUpstream == nil { session.invalidateAndCancel() }
        queue.async {
            self.stopped = true; self.uplink?.cancel(); self.uplink = nil
            self.cloudSession?.finishTasksAndInvalidate()
            self.uplinkGeneration += 1; self.wakeSender?.finish(); self.wakeSender = nil
            self.timer?.cancel(); self.timer = nil
            for listener in self.listeners { listener.cancel() }; self.listeners.removeAll()
            for id in Array(self.localUplinks.keys) { self.enqueueLocal(["op":"close", "connection":id]) }
            // Let WebSocket-specific close reach its peer before invalidating
            // this session. Single-shot gates still make task join bounded.
            if self.localUpstream != nil { self.session.finishTasksAndInvalidate() }
            let clients = self.clients; self.clients.removeAll()
            for client in clients.values { client.socket.cancel() }
        }
    }
}
