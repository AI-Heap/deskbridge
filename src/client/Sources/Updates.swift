import AppKit
import CryptoKit
import Security

struct AgentRelease: Codable, Equatable {
    let version: String
    let build: Int
    let url: String
    let size: Int64
    let sha256: String
    let minimum_macos: Int

    func validate() throws {
        guard version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil,
              build > 0, size > 0, size <= 536_870_912, minimum_macos >= 13,
              sha256.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
              url == "@@server@@/updates/@@stem@@Agent-\(version)-\(build).pkg" else {
            throw UpdateFailure.invalidRelease
        }
    }
}

enum UpdateFailure: LocalizedError {
    case invalidRelease, signature, download, package
    var errorDescription: String? {
        switch self {
        case .invalidRelease: return "Некорректные сведения об обновлении."
        case .signature: return "Не удалось подтвердить подпись обновления. Установка отменена."
        case .download: return "Сервер обновлений сейчас недоступен. Попробуйте позже."
        case .package: return "Загруженный пакет не прошёл проверку. Установка отменена."
        }
    }
}

enum UpdateVerification {
    struct Envelope: Decodable { let payload: String; let signature: String }
    static func publicKey(_ pem: Data) throws -> SecKey {
        guard let text = String(data: pem, encoding: .utf8),
              let der = Data(base64Encoded: text.components(separatedBy: .newlines)
                .filter { !$0.hasPrefix("-----") }.joined()),
              let cert = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(cert) else { throw UpdateFailure.signature }
        return key
    }
    static func release(_ data: Data, certificate: Data) throws -> AgentRelease {
        guard data.count <= 16_384 else { throw UpdateFailure.invalidRelease }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard let payload = Data(base64Encoded: envelope.payload),
              let signature = Data(base64Encoded: envelope.signature),
              SecKeyVerifySignature(try publicKey(certificate), .rsaSignatureMessagePKCS1v15SHA256,
                payload as CFData, signature as CFData, nil) else { throw UpdateFailure.signature }
        let value = try JSONDecoder().decode(AgentRelease.self, from: payload)
        try value.validate()
        return value
    }
    static func package(_ file: URL, release: AgentRelease) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == release.size else { throw UpdateFailure.package }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty { hash.update(data: block) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == release.sha256 else { throw UpdateFailure.package }
    }
    static func due(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        // A future timestamp must not suppress checks indefinitely after clock correction.
        return last > now || now.timeIntervalSince(last) >= 6 * 60 * 60
    }
}

// Only public, bounded HTTPS requests. Never send pairing, device IDs or cookies.
final class UpdateNetwork: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let feed = URL(string: "@@server@@/updates/latest.json")!
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 600
        config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Release URLs are immutable. No redirect to another server or login page.
        completionHandler(nil)
    }
    func manifest() async throws -> Data {
        var request = URLRequest(url: Self.feed); request.timeoutInterval = 20
        // Stream the small manifest so a broken server cannot force a huge allocation.
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw UpdateFailure.download }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16_384 else { throw UpdateFailure.invalidRelease }
            data.append(byte)
        }
        return data
    }
    func download(_ release: AgentRelease) async throws -> URL {
        try release.validate()
        let (bytes, response) = try await session.bytes(from: URL(string: release.url)!)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw UpdateFailure.download }
        guard response.expectedContentLength == -1 || response.expectedContentLength == release.size else { throw UpdateFailure.package }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("@@lower@@-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let output = root.appendingPathComponent(URL(string: release.url)!.lastPathComponent)
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
        do {
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            var count: Int64 = 0, buffer = Data()
            for try await byte in bytes {
                count += 1
                guard count <= release.size else { throw UpdateFailure.package }
                buffer.append(byte)
                if buffer.count >= 65_536 { try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
            }
            try handle.write(contentsOf: buffer)
            try UpdateVerification.package(output, release: release)
            return output
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}

@MainActor final class AgentUpdater: NSObject {
    let checkItem = NSMenuItem(title: "Проверить обновления…", action: nil, keyEquivalent: "")
    let installItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let noteItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let network = UpdateNetwork()
    let defaults: UserDefaults
    let currentBuild: Int
    let certificate: Data
    var release: AgentRelease?
    var checking = false, downloading = false, installerOpen = false
    var timer: Timer?
    var changed: ((Bool) -> Void)?
    var reserveInstallation: (() async -> Bool)?
    var resumeWork: (() async -> Void)?
    var cachedPackage: URL?
    var operation: Task<Void, Never>?

    init(certificate: Data, currentBuild: Int, defaults: UserDefaults = .standard) {
        self.certificate = certificate; self.currentBuild = currentBuild; self.defaults = defaults
        super.init()
        checkItem.target = self; checkItem.action = #selector(manualCheck)
        installItem.target = self; installItem.action = #selector(install)
        installItem.isHidden = true; noteItem.isHidden = true
    }
    func start() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    func tick(now: Date = Date()) {
        if UpdateVerification.due(last: defaults.object(forKey: "updateLastAttempt") as? Date, now: now) { check(manual: false, now: now) }
    }
    @objc func manualCheck() { check(manual: true) }
    func check(manual: Bool, now: Date = Date()) {
        guard !checking, !downloading, !installerOpen else { return }
        checking = true; checkItem.isEnabled = false
        defaults.set(now, forKey: "updateLastAttempt")
        if manual { noteItem.title = "Проверка обновлений…"; noteItem.isHidden = false }
        operation = Task {
            defer { checking = false; checkItem.isEnabled = true }
            do {
                let candidate = try UpdateVerification.release(try await network.manifest(), certificate: certificate)
                let highWater = max(currentBuild, defaults.integer(forKey: "updateHighestBuild"))
                guard candidate.build >= highWater else { throw UpdateFailure.invalidRelease }
                guard candidate.minimum_macos <= ProcessInfo.processInfo.operatingSystemVersion.majorVersion else {
                    if manual { noteItem.title = "Для новой версии нужна macOS \(candidate.minimum_macos) или новее" }
                    return
                }
                defaults.set(candidate.build, forKey: "updateHighestBuild")
                release = candidate.build > currentBuild ? candidate : nil
                installItem.title = "Установить версию \(candidate.version)…"
                installItem.isHidden = release == nil
                changed?(release != nil)
                if manual { noteItem.title = release == nil ? "Установлена актуальная версия" : "Доступно обновление" }
            } catch {
                // Offline is not a connection failure and does not erase a known update.
                if manual { noteItem.title = "Сейчас не удалось проверить обновления" }
            }
        }
    }
    @objc func install() {
        if installerOpen {
            installerOpen = false
            Task { await resumeWork?() }
            installItem.title = "Установить версию \(release?.version ?? "")…"
            noteItem.title = "Работа продолжена. Если установка отменена, можно повторить позже."
            return
        }
        guard let candidate = release, !checking, !downloading else { return }
        downloading = true; installItem.isEnabled = false; checkItem.isEnabled = false
        noteItem.isHidden = false; noteItem.title = "Загрузка обновления…"
        operation = Task {
            defer { downloading = false; installItem.isEnabled = true; checkItem.isEnabled = true }
            do {
                let package = try await network.download(candidate)
                if let old = cachedPackage { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
                cachedPackage = package
                guard await reserveInstallation?() == true else {
                    noteItem.title = "Завершите текущие команды и управление, затем повторите установку"
                    return
                }
                guard NSWorkspace.shared.open(package) else {
                    await resumeWork?(); throw UpdateFailure.package
                }
                // System Installer owns authorization, replacement and relaunch. Do not
                // stop the sole remote channel merely because the package was opened.
                installerOpen = true
                installItem.title = "Продолжить работу без обновления"
                noteItem.title = "Подтвердите установку в системном окне. Новые команды приостановлены."
            } catch {
                noteItem.title = "Не удалось подготовить обновление. Можно повторить позже."
            }
        }
    }
    func stop() { timer?.invalidate(); timer = nil; operation?.cancel(); network.session.invalidateAndCancel() }
}
