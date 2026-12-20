import AppKit
import Security
import LocalAuthentication

protocol SecureConnectionStore {
    func get(_ account: String) throws -> Data?
    func set(_ account: String, data: Data) throws
    func remove(_ account: String) throws
}
enum ConnectionStoreError: LocalizedError {
    case authenticationRequired
    case unavailable(OSStatus)
    var errorDescription: String? {
        switch self {
        case .authenticationRequired: return "Нужен доступ к сохранённому подключению в Связке ключей macOS."
        case .unavailable: return "Сохранённое подключение сейчас недоступно. Повторите позже; данные не удалены."
        }
    }
}
final class KeychainConnectionStore: SecureConnectionStore {
    private let service = "@@namespace@@.@@lower@@-agent"
    private let interactionAllowed: Bool
    private let copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    init(interactionAllowed: Bool = true,
         copyMatching: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) {
        self.interactionAllowed = interactionAllowed; self.copyMatching = copyMatching
    }
    private func query(_ account: String) -> [String: Any] {
        var value: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if !interactionAllowed {
            let context = LAContext(); context.interactionNotAllowed = true
            value[kSecUseAuthenticationContext as String] = context
        }
        return value
    }
    private func check(_ status: OSStatus) throws {
        if status == errSecSuccess { return }
        if [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled].contains(status) {
            throw ConnectionStoreError.authenticationRequired
        }
        throw ConnectionStoreError.unavailable(status)
    }
    func get(_ account: String) throws -> Data? {
        var q = query(account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        // Browser bootstrap is a background helper, not an owner unlock action.
        // A denied/locked item must fail closed instead of repeatedly prompting.
        var result: CFTypeRef?
        let status = copyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status); return result as? Data
    }
    func set(_ account: String, data: Data) throws {
        let q = query(account)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = q; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try check(SecItemAdd(item as CFDictionary, nil))
        } else { try check(status) }
    }
    func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
struct PendingActivation: Codable {
    let code: String
    let claim_secret: String
}
struct ActivationResponse: Codable {
    let device_id: String
    let token: String
    let name: String
    let endpoints: [String]
    let basic_user: String?
    let basic_password: String?
}
final class ConnectionManager {
    let store: SecureConnectionStore
    let session: URLSession
    let activationURL: URL
    init(store: SecureConnectionStore = KeychainConnectionStore(), session: URLSession? = nil,
         activationURL: URL = URL(string: "@@activation@@/v1/activate")!) {
        self.store = store; self.activationURL = activationURL
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: config)
        }
    }
    static func normalize(_ code: String) -> String {
        code.components(separatedBy: .whitespacesAndNewlines).joined().uppercased()
    }
    static func valid(_ code: String) -> Bool {
        code.count == 6 && code.allSatisfy { "23456789ABCDEFGHJKLMNPQRSTUVWXYZ".contains($0) }
    }
    func load() throws -> AgentConfig? {
        guard let data = try store.get("connection") else { return nil }
        let config = try JSONDecoder().decode(AgentConfig.self, from: data)
        try config.validate(); return config
    }
    func save(_ config: AgentConfig) throws {
        try config.validate()
        try store.set("connection", data: JSONEncoder().encode(config))
    }
    func pending(_ code: String) throws -> PendingActivation {
        if let data = try store.get("pending-activation"),
           let existing = try? JSONDecoder().decode(PendingActivation.self, from: data), existing.code == code { return existing }
        // Persist before sending. Retrying after a lost response claims the same
        // device, not a second identity, and cannot reuse the code on another Mac.
        let claim = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let pending = PendingActivation(code: code, claim_secret: claim)
        try store.set("pending-activation", data: JSONEncoder().encode(pending))
        return pending
    }
    func activate(_ input: String) async throws -> AgentConfig {
        let code = Self.normalize(input)
        guard Self.valid(code) else { throw AgentError.message("Введите код из 6 букв и цифр.") }
        let body = try pending(code)
        var request = URLRequest(url: activationURL)
        request.httpMethod = "POST"; request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data: Data; let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw AgentError.message("Не удалось связаться с сервером. Проверьте интернет и повторите — код не потеряется.") }
        guard let http = response as? HTTPURLResponse else { throw AgentError.message("Сервер не ответил. Попробуйте ещё раз.") }
        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 400, 410: throw AgentError.message("Код неверный или срок его действия истёк. Проверьте код или попросите новый у @@gen@@.")
            case 409: throw AgentError.message("Этот код уже использован на другом компьютере. Попросите у @@gen@@ новый.")
            case 429: throw AgentError.message("Слишком много попыток. Подождите минуту и повторите.")
            default: throw AgentError.message("Сервер временно недоступен. Попробуйте позже.")
            }
        }
        guard data.count < 65536, let answer = try? JSONDecoder().decode(ActivationResponse.self, from: data) else {
            throw AgentError.message("Сервер вернул неполные данные. Повторите попытку.")
        }
        let home = NSHomeDirectory()
        let state = (home as NSString).appendingPathComponent("Library/Application Support/@@name@@/state")
        let config = AgentConfig(device_id: answer.device_id, token: answer.token, endpoints: answer.endpoints,
            workspace: home, allowed_roots: [home], tunnel_hosts: ["127.0.0.1", "::1", "localhost"],
            state_dir: state, basic_user: answer.basic_user, basic_password: answer.basic_password)
        try save(config)
        try? store.remove("pending-activation")
        return config
    }
}

final class EnrollmentWindowController: NSWindowController, NSTextFieldDelegate {
    let codeField = NSTextField(string: "")
    let connectButton = NSButton(title: "Подключить", target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let cancelButton = NSButton(title: "Выход", target: nil, action: nil)
    var activate: ((String) async throws -> AgentConfig)?
    var onConnected: ((AgentConfig) -> Void)?
    var onQuit: (() -> Void)?
    var busy = false
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 270),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "@@name@@"; window.isReleasedWhenClosed = false
        super.init(window: window)
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "Подключение к @@dat@@")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let body = NSTextField(wrappingLabelWithString: "Введите код из 6 символов, который вам передали.")
        body.font = .systemFont(ofSize: 13); body.preferredMaxLayoutWidth = 372
        codeField.font = .monospacedSystemFont(ofSize: 26, weight: .medium)
        codeField.alignment = .center; codeField.placeholderString = "ABC234"; codeField.delegate = self
        codeField.heightAnchor.constraint(equalToConstant: 44).isActive = true
        errorLabel.font = .systemFont(ofSize: 12); errorLabel.textColor = .systemRed
        errorLabel.preferredMaxLayoutWidth = 372; errorLabel.isHidden = true
        connectButton.target = self; connectButton.action = #selector(submit)
        connectButton.bezelStyle = .rounded; connectButton.keyEquivalent = "\r"; connectButton.isEnabled = false
        cancelButton.target = self; cancelButton.action = #selector(quit); cancelButton.bezelStyle = .rounded
        let actions = NSStackView(views: [NSView(), cancelButton, connectButton]); actions.spacing = 10
        for view in [title, body, codeField, errorLabel, actions] as [NSView] {
            stack.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalToConstant: 372)
        ])
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func controlTextDidChange(_ notification: Notification) {
        codeField.stringValue = String(ConnectionManager.normalize(codeField.stringValue).prefix(6))
        errorLabel.isHidden = true
        connectButton.isEnabled = !busy && ConnectionManager.valid(codeField.stringValue)
    }
    func present(error: String? = nil) {
        if let error { showError(error) }
        showWindow(nil); NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(codeField)
    }
    func showError(_ text: String) {
        errorLabel.stringValue = text; errorLabel.isHidden = false
        window?.setContentSize(NSSize(width: 420, height: 310))
    }
    @objc func submit() {
        guard !busy, ConnectionManager.valid(codeField.stringValue), let activate else { return }
        let code = codeField.stringValue
        busy = true; codeField.isEditable = false; connectButton.isEnabled = false
        connectButton.title = "Подключаем…"; errorLabel.isHidden = true
        Task { @MainActor in
            do {
                let config = try await activate(code)
                self.close(); self.onConnected?(config)
            } catch { self.showError(error.localizedDescription) }
            self.busy = false; self.codeField.isEditable = true
            self.connectButton.title = "Подключить"
            self.connectButton.isEnabled = ConnectionManager.valid(self.codeField.stringValue)
        }
    }
    @objc private func quit() { onQuit?() }
}
