import Foundation
import Darwin
import CryptoKit

let agentVersion = "0.8.26"

// GUI ownership must be acquired BEFORE menu creation, Keychain, onboarding,
// browser startup or network work. The per-device journal lock is too late.
final class GUIInstanceLock {
    private let fd: Int32
    private init(_ fd: Int32) { self.fd = fd }
    static func acquire(directory: URL) throws -> GUIInstanceLock? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("gui.lock").path,
                      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgentError.message("Не удалось проверить запущенный экземпляр") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd); throw AgentError.message("Некорректный файл блокировки приложения")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno; close(fd)
            if code == EWOULDBLOCK { return nil }
            throw AgentError.message("Не удалось заблокировать экземпляр приложения")
        }
        return GUIInstanceLock(fd)
    }
    deinit { close(fd) }
}
// Browser reconnect may wake a stopped service, never override an explicit Quit.
enum BrowserWakePolicy {
    static let key = "browserWakeSuppressedByQuit"
    static func allowed(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.synchronize()
        return !defaults.bool(forKey: key)
    }
    static func setSuppressed(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: key)
        defaults.synchronize()
    }
}

struct AgentConfig: Codable {
    var device_id: String
    var token: String
    var endpoints: [String]
    var workspace: String
    var allowed_roots: [String]
    var tunnel_hosts: [String]
    var state_dir: String
    var basic_user: String?
    var basic_password: String?
    var preferred_transport: String?

    static func load(_ path: String) throws -> AgentConfig {
        let c = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try c.validate()
        return c
    }
    func validate() throws {
        let c = self
        guard !c.device_id.isEmpty, !c.token.isEmpty, !c.endpoints.isEmpty else { throw AgentError.message("Неполная конфигурация") }
        for e in c.endpoints {
            guard let u = URL(string: e), u.scheme == "https", u.host != nil,
                  u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else {
                throw AgentError.message("Endpoint должен использовать HTTPS")
            }
        }
        guard c.allowed_roots.contains(where: { $0 == "/" || c.workspace == $0 || c.workspace.hasPrefix($0 + "/") }) else {
            throw AgentError.message("Рабочая папка вне allowed_roots")
        }
    }
    private func canonicalURL(_ url: URL) -> URL {
        // URL.resolvingSymlinksInPath can leave the entire path unchanged when
        // its final file does not exist. Resolve the existing ancestor first,
        // otherwise creating a new file through a directory symlink escapes roots.
        var ancestor = url.standardizedFileURL
        var suffix: [String] = []
        while ancestor.path != "/" && !FileManager.default.fileExists(atPath: ancestor.path) {
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        var result = ancestor.resolvingSymlinksInPath()
        for component in suffix.reversed() { result.appendPathComponent(component) }
        return result.standardizedFileURL
    }
    func checkedPath(_ path: String) throws -> URL {
        let raw = path.hasPrefix("/") ? path : (workspace as NSString).appendingPathComponent(path)
        let url = canonicalURL(URL(fileURLWithPath: raw))
        let ok = allowed_roots.contains { root in
            let r = canonicalURL(URL(fileURLWithPath: root)).path
            return r == "/" || url.path == r || url.path.hasPrefix(r + "/")
        }
        guard ok else { throw AgentError.message("Путь вне разрешённых папок") }
        return url
    }
}
enum AgentError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return "Error" }
}
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
func dictionary(_ data: Data) throws -> [String: Any] {
    guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AgentError.message("Invalid JSON") }
    return d
}

final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: [String: Any]] = [:]
    private let file: URL
    private var instanceFD: Int32 = -1
    init(_ directory: String) throws {
        let dir = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        file = dir.appendingPathComponent("journal.json")
        instanceFD = open(dir.appendingPathComponent("instance.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard instanceFD >= 0, lockf(instanceFD, F_TLOCK, 0) == 0 else {
            if instanceFD >= 0 { close(instanceFD); instanceFD = -1 }
            throw AgentError.message("Для этого устройства уже запущен другой экземпляр")
        }
        if FileManager.default.fileExists(atPath: file.path) {
            entries = try dictionary(Data(contentsOf: file)) as? [String: [String: Any]] ?? [:]
            for (key, entry) in entries where entry["state"] as? String == "started" {
                entries[key] = ["state": "outcome_unknown", "result": ["error": "Клиент перезапущен во время команды; повторного запуска не было"], "acked": false, "at": Date().timeIntervalSince1970]
            }
            try save()
        }
    }
    deinit { if instanceFD >= 0 { close(instanceFD) } }
    private func save() throws {
        let data = try jsonData(entries)
        guard data.count < 64 * 1024 * 1024 else { throw AgentError.message("Журнал заполнен; команда не запущена") }
        try data.write(to: file, options: [.atomic])
        chmod(file.path, 0o600)
        let fd = open(file.path, O_RDONLY)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }
    func record(_ id: String, state: String, result: [String: Any] = [:]) throws {
        lock.lock(); defer { lock.unlock() }
        let old = entries[id]
        entries[id] = ["state": state, "result": result, "acked": false, "at": Date().timeIntervalSince1970]
        // Keep all unacknowledged outcomes and a bounded recent set of acknowledged IDs.
        let acknowledged = entries.filter { $0.value["acked"] as? Bool == true }.sorted { ($0.value["at"] as? Double ?? 0) > ($1.value["at"] as? Double ?? 0) }
        // Tombstones are retained: pruning IDs would allow an old dispatched job to execute again.
        if acknowledged.count > 2048 {
            for (key, value) in acknowledged.dropFirst(256) {
                entries[key] = ["state": value["state"] ?? "completed", "result": ["note": "Result acknowledged by backend"], "acked": true, "at": value["at"] ?? 0]
            }
        }
        do { try save() } catch { entries[id] = old; throw error }
    }
    func get(_ id: String) -> [String: Any]? { lock.lock(); defer { lock.unlock() }; return entries[id] }
    func acknowledge(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if entries[id] != nil {
            entries[id]?["acked"] = true
            if let result = entries[id]?["result"] as? [String: Any], result["discard_after_ack"] as? Bool == true {
                entries[id]?["result"] = ["note": "Binary result acknowledged by server"]
            }
            try? save()
        }
    }
    func unsent() -> [(String, [String: Any])] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.value["acked"] as? Bool != true && $0.value["state"] as? String != "started" }.map { ($0.key, $0.value) }
    }
}

final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var clipped = false
    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        let space = max(0, 256 * 1024 - data.count)
        data.append(d.prefix(space))
        if d.count > space { clipped = true }
    }
    func snapshot() -> (String, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (String(decoding: data, as: UTF8.self), clipped)
    }
}

// App-owned registration keeps headless/fixture execution inert by default.
@MainActor enum BrowserOperationRegistry {
    static var handler: (([String:Any]) async throws -> [String:Any])?
    static func execute(_ payload:[String:Any]) async throws -> [String:Any] {
        guard let handler else {throw AgentError.message("Локальный браузер доступен только в запущенном @@name@@")}
        return try await handler(payload)
    }
}

func execute(_ payload: [String: Any], config: AgentConfig) async -> (String, [String: Any]) {
    if (payload["op"] as? String ?? "").hasPrefix("browser_") {
        do { let result=try await BrowserOperationRegistry.execute(payload)
            return (result["ok"] as? Bool == false ? (result["unknownOutcome"] as? Bool == true ? "outcome_unknown" : "failed") : "completed", result)
        } catch {return (error is CancellationError ? "outcome_unknown" : "failed",["error":error.localizedDescription,"unknownOutcome":error is CancellationError])}
    }
    if (payload["op"] as? String ?? "").hasPrefix("computer_") {
        do { return ("completed", try await ComputerUseController.shared.execute(payload)) }
        catch { return ("failed", ["error":error.localizedDescription]) }
    }
    let desktopAvailable = await MainActor.run { ComputerUseController.shared.guiAvailable }
    return await Task.detached(priority: .utility) {
        do {
            switch payload["op"] as? String {
            case "info":
                return ("completed", ["version": agentVersion, "os": ProcessInfo.processInfo.operatingSystemVersionString, "host": ProcessInfo.processInfo.hostName, "capabilities": ["exec", "files", "tcp", "pty", "journal", "wss", "https-poll"] + (desktopAvailable ? ["computer-use", "accessibility-tree"] : [])])
            case "file_stat":
                let url = try config.checkedPath(payload["path"] as? String ?? "")
                let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
                var hash = SHA256(), size = 0
                while let chunk = try h.read(upToCount: 262144), !chunk.isEmpty { hash.update(data: chunk); size += chunk.count }
                return ("completed", ["size": size, "sha256": hash.finalize().map { String(format: "%02x", $0) }.joined()])
            case "file_read":
                let url = try config.checkedPath(payload["path"] as? String ?? "")
                let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
                let offset = max(0, (payload["offset"] as? NSNumber)?.uint64Value ?? 0)
                try h.seek(toOffset: offset)
                let count = min(max(payload["length"] as? Int ?? 262144, 1), 1024 * 1024)
                let data = try h.read(upToCount: count) ?? Data()
                return ("completed", ["data": data.base64EncodedString(), "offset": offset, "bytes": data.count, "eof": data.count < count, "discard_after_ack": true])
            case "file_write":
                let url = try config.checkedPath(payload["path"] as? String ?? "")
                guard let encoded = payload["data"] as? String, let data = Data(base64Encoded: encoded), data.count <= 1024 * 1024 else { throw AgentError.message("Invalid file chunk") }
                let mode = payload["mode"] as? String ?? "create"
                let fm = FileManager.default
                let offset = (payload["offset"] as? NSNumber)?.uint64Value ?? 0
                if mode == "create" {
                    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                    guard fd >= 0 else { throw AgentError.message("Файл существует или недоступен") }
                    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    try h.write(contentsOf: data); try h.synchronize(); try h.close()
                } else if mode == "append" {
                    guard fm.fileExists(atPath: url.path) else { throw AgentError.message("Файл не найден") }
                    let fd = open(url.path, O_RDWR | O_NOFOLLOW)
                    guard fd >= 0 else { throw AgentError.message("Не удалось открыть файл") }
                    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? h.close() }
                    let end = try h.seekToEnd()
                    if end == offset {
                        try h.write(contentsOf: data); try h.synchronize()
                    } else if end >= offset + UInt64(data.count) {
                        try h.seek(toOffset: offset)
                        guard try h.read(upToCount: data.count) == data else { throw AgentError.message("Конфликт содержимого при возобновлении") }
                    } else { throw AgentError.message("Несовпадение смещения файла") }
                } else { throw AgentError.message("Режим записи должен быть create или append") }
                return ("completed", ["bytes": data.count, "offset": offset])
            case "exec":
                guard let argv = payload["argv"] as? [String], let executable = argv.first, executable.hasPrefix("/"), argv.count <= 256 else { throw AgentError.message("argv должен начинаться с абсолютного пути программы") }
                let cwd = try config.checkedPath(payload["cwd"] as? String ?? config.workspace)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = Array(argv.dropFirst())
                p.currentDirectoryURL = cwd
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
                if let extra = payload["env"] as? [String: String] { env.merge(extra) { _, new in new } }
                p.environment = env
                let out = Pipe(), err = Pipe(), input = Pipe()
                p.standardOutput = out; p.standardError = err; p.standardInput = input
                let ob = OutputBuffer(), eb = OutputBuffer()
                let readers = DispatchGroup()
                try p.run()
                try? input.fileHandleForWriting.close()
                for (handle, buffer) in [(out.fileHandleForReading, ob), (err.fileHandleForReading, eb)] {
                    readers.enter()
                    DispatchQueue.global().async {
                        while true {
                            let d = handle.availableData
                            if d.isEmpty { break }
                            buffer.append(d)
                        }
                        readers.leave()
                    }
                }
                let timeout = min(max(payload["timeout"] as? Double ?? 60, 1), 3600)
                let deadline = DispatchWorkItem {
                    if p.isRunning {
                        p.terminate()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                p.waitUntilExit(); deadline.cancel()
                // Detached grandchildren may keep pipes open: never wait indefinitely for their output.
                let drained = readers.wait(timeout: .now() + 2) == .success
                if !drained { try? out.fileHandleForReading.close(); try? err.fileHandleForReading.close() }
                let (stdout, ot) = ob.snapshot(), (stderr, et) = eb.snapshot()
                return ("completed", ["exit_code": Int(p.terminationStatus), "stdout": stdout, "stderr": stderr, "truncated": ot || et || !drained])
            default: throw AgentError.message("Неизвестная операция")
            }
        } catch { return ("failed", ["error": error.localizedDescription]) }
    }.value
}
