import Foundation
import Network
import Darwin

final class StreamManager: @unchecked Sendable {
    let queue = DispatchQueue(label: "@@namespace@@.@@lower@@.streams")
    let config: AgentConfig
    let terminalWrites = DispatchQueue(label: "@@namespace@@.@@lower@@.pty-writes")
    private var outbound: Task<Void, Never>?
    var sockets: [String: NWConnection] = [:]
    var terminals: [String: (Int32, pid_t)] = [:]
    var emit: (@Sendable ([String: Any]) async -> Void)?
    init(_ config: AgentConfig) { self.config = config }
    func handle(_ msg: [String: Any]) {
        queue.async { self.process(msg) }
    }
    func activeCount() -> Int { queue.sync { sockets.count + terminals.count } }
    private func send(_ msg: [String: Any]) {
        let previous = outbound
        outbound = Task { await previous?.value; await emit?(msg) }
    }
    private func process(_ msg: [String: Any]) {
        guard let id = msg["stream"] as? String else { return }
        switch msg["type"] as? String {
        case "stream_open":
            guard sockets.count + terminals.count < 16, sockets[id] == nil, terminals[id] == nil else { return }
            if msg["kind"] as? String == "pty" { openTerminal(id, msg: msg); return }
            let host = msg["host"] as? String ?? "127.0.0.1"
            guard config.tunnel_hosts.contains(host), let port = msg["port"] as? Int,
                  let p = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 0), port > 0 else {
                send(["type": "stream_error", "stream": id, "error": "Адрес туннеля не разрешён"]); return
            }
            let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
            sockets[id] = c
            c.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    self.send(["type": "stream_opened", "stream": id]); self.readSocket(id, c)
                case .failed(let e): self.finish(id, error: e.localizedDescription)
                default: break
                }
            }
            c.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) {
                if self.sockets[id] === c, c.state != .ready { self.finish(id, error: "TCP connect timeout") }
            }
        case "stream_data":
            guard let s = msg["data"] as? String, let d = Data(base64Encoded: s), d.count <= 65536 else { finish(id, error: "Invalid frame"); return }
            if let c = sockets[id] {
                c.send(content: d, completion: .contentProcessed { e in if let e { self.queue.async { self.finish(id, error: e.localizedDescription) } } })
            } else if let (fd, _) = terminals[id] {
                // Writes are bounded; a slow PTY must not block the network queue.
                let writeFD = dup(fd)
                guard writeFD >= 0 else { finish(id, error: "PTY closed"); return }
                _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)
                terminalWrites.async {
                    defer { close(writeFD) }
                    d.withUnsafeBytes { raw in
                        var offset = 0
                        while offset < d.count {
                            let n = Darwin.write(writeFD, raw.baseAddress!.advanced(by: offset), d.count-offset)
                            if n <= 0 { break }; offset += n
                        }
                    }
                }
            }
        case "stream_resize":
            if let (fd, _) = terminals[id] {
                var size = winsize(ws_row: UInt16(clamping: msg["rows"] as? Int ?? 30), ws_col: UInt16(clamping: msg["cols"] as? Int ?? 100), ws_xpixel: 0, ws_ypixel: 0)
                _ = ioctl(fd, TIOCSWINSZ, &size)
            }
        case "stream_close": finish(id)
        default: break
        }
    }
    private func readSocket(_ id: String, _ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, done, error in
            Task {
                if let data, !data.isEmpty { await self.emit?(["type": "stream_data", "stream": id, "data": data.base64EncodedString()]) }
                self.queue.async {
                    if done || error != nil { self.finish(id, error: error?.localizedDescription) }
                    else if self.sockets[id] === c { self.readSocket(id, c) }
                }
            }
        }
    }
    private func openTerminal(_ id: String, msg: [String: Any]) {
        do {
            let cwd = try config.checkedPath((msg["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? config.workspace).path
            var master: Int32 = -1
            var size = winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
            let executable = strdup("/bin/zsh")!, arg0 = strdup("zsh")!, arg1 = strdup("-f")!, cwdC = strdup(cwd)!
            defer { free(executable); free(arg0); free(arg1); free(cwdC) }
            var argv: [UnsafeMutablePointer<CChar>?] = [arg0, arg1, nil]
            // forkpty makes the slave a controlling terminal. The child only calls async-signal-safe libc functions before exec.
            let pid = argv.withUnsafeMutableBufferPointer { args -> pid_t in
                let child = forkpty(&master, nil, nil, &size)
                if child == 0 {
                    _ = chdir(cwdC)
                    execv(executable, args.baseAddress!)
                    _exit(127)
                }
                return child
            }
            guard pid > 0 else { throw AgentError.message("Не удалось создать PTY") }
            terminals[id] = (master, pid)
            send(["type": "stream_opened", "stream": id])
            let output = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
            output.setEventHandler { [weak self] in
                guard let self else { return }
                var buf = [UInt8](repeating: 0, count: 32768)
                let n = Darwin.read(master, &buf, buf.count)
                if n > 0 { self.send(["type": "stream_data", "stream": id, "data": Data(buf.prefix(n)).base64EncodedString()]) }
                else { output.cancel(); self.finish(id) }
            }
            output.setCancelHandler { }
            terminalSources[id] = output
            output.resume()
        } catch { send(["type": "stream_error", "stream": id, "error": error.localizedDescription]) }
    }
    private var terminalSources: [String: DispatchSourceRead] = [:]
    private func finish(_ id: String, error: String? = nil) {
        let existed = sockets[id] != nil || terminals[id] != nil
        sockets.removeValue(forKey: id)?.cancel()
        terminalSources.removeValue(forKey: id)?.cancel()
        if let (fd, pid) = terminals.removeValue(forKey: id) {
            _ = kill(-pid, SIGHUP); _ = kill(pid, SIGHUP)
            close(fd)
            DispatchQueue.global().async { var status: Int32 = 0; _ = waitpid(pid, &status, 0) }
        }
        if existed {
            var m: [String: Any] = ["type": error == nil ? "stream_close" : "stream_error", "stream": id]
            if let error { m["error"] = error }; send(m)
        }
    }
    func closeAll() {
        queue.async { for id in Array(self.sockets.keys) + Array(self.terminals.keys) { self.finish(id) } }
    }
}
