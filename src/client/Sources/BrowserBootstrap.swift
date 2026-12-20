import AppKit
import Darwin
import CoreFoundation

// Origin-locked native bootstrap for the official extension. No relay key is
// written to a manifest, command line, log, clipboard, or release package.
struct BrowserBootstrap {
    static let origin = BrowserBridgeTransport.extensionOrigin + "/"
    static let name = "ai.openclaw.browser_bootstrap"
    static var root: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/@@name@@/browser-native") }
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
    static func ownedFile(_ url: URL, limit: Int = 65536) throws -> Data {
        var before = stat()
        guard lstat(url.path, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1, before.st_mode & 0o077 == 0,
              before.st_size >= 0, before.st_size <= limit else { throw AgentError.message("Небезопасный native-host файл") }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw AgentError.message("Native-host файл недоступен") }; defer { close(fd) }
        var opened = stat(); guard fstat(fd, &opened) == 0, opened.st_ino == before.st_ino, opened.st_dev == before.st_dev else { throw AgentError.message("Native-host файл изменился") }
        var bytes = [UInt8](repeating: 0, count: limit + 1); let count = read(fd, &bytes, bytes.count)
        guard count >= 0, count <= limit else { throw AgentError.message("Native-host файл слишком большой") }
        return Data(bytes.prefix(count))
    }
    static func write(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".@@lower@@-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: mode]) else { throw AgentError.message("Не удалось сохранить native-host") }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard rename(temporary.path, url.path) == 0 else { throw AgentError.message("Не удалось заменить native-host") }
    }
    static func install(browser: String = "chrome", port: UInt16 = 24789) throws {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let profile = home.appendingPathComponent(browser == "yandex" ? "Library/Application Support/Yandex/YandexBrowser" : "Library/Application Support/Google/Chrome")
        guard FileManager.default.fileExists(atPath: profile.path), let executable = Bundle.main.executableURL,
              Bundle.main.bundleIdentifier == "@@namespace@@.@@lower@@-agent" else { throw AgentError.message("Сначала запустите поддерживаемый браузер") }
        let directory = profile.appendingPathComponent("NativeMessagingHosts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for directory in [directory, root] {
            var attributes = stat()
            guard lstat(directory.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFDIR,
                  attributes.st_uid == getuid(), attributes.st_mode & 0o022 == 0 else { throw AgentError.message("Небезопасная папка native-host") }
        }
        let manifest = directory.appendingPathComponent(name + ".json")
        let launcher = root.appendingPathComponent("bootstrap-" + browser + ".sh")
        if FileManager.default.fileExists(atPath: manifest.path) {
            let old = try ownedFile(manifest)
            guard let object = try? dictionary(old), object["name"] as? String == name,
                  let path = object["path"] as? String else { throw AgentError.message("Неизвестный native-host: сохранён без изменений") }
            if path != launcher.path {
                let expected = home.appendingPathComponent(".openclaw/browser/native-messaging/").path
                guard path.hasPrefix(expected), String(data: try ownedFile(URL(fileURLWithPath:path)), encoding:.utf8)?.hasPrefix("#!/bin/sh\n# OpenClaw native messaging bootstrap v1\n") == true else {
                    throw AgentError.message("Чужой native-host сохранён без изменений")
                }
                let backup = root.appendingPathComponent("previous-" + browser + ".json")
                if !FileManager.default.fileExists(atPath:backup.path) { try write(old, to:backup) }
            }
        }
        let script = "#!/bin/sh\n# @@name@@ browser bootstrap v1\nexec " + quote(executable.path) + " --browser-bootstrap --native-manifest " + quote(manifest.path) + " \"$@\"\n"
        try write(Data(script.utf8), to:launcher, mode:0o700)
        let object: [String: Any] = ["name":name,"description":"@@name@@ local browser transport","type":"stdio",
            "path":launcher.path,"allowed_origins":[origin],"@@lower@@_relay_port":Int(port)]
        try write(try jsonData(object), to:manifest)
    }
    static func parse(_ raw: Data) throws -> [String: Any] {
        guard raw.count <= 4096, let text = String(data:raw,encoding:.utf8) else { throw AgentError.message("invalid_frame") }
        guard let object = try? dictionary(raw) else { throw AgentError.message("invalid_request") }
        guard let nonce = object["nonce"] as? String,
              BrowserRelayAuthority.decode(nonce,bytes:16) != nil || BrowserRelayAuthority.decode(nonce,bytes:32) != nil,
              let version = object["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1, let operation = object["op"] as? String,
              operation == "bootstrap" || operation == "ensure_relay" else { throw AgentError.message("invalid_request") }
        let keys = operation == "bootstrap" ? ["v","op","nonce"] : ["v","op","nonce","relayPort"]
        let pattern = "\\\"(?:v|op|nonce|relayPort)\\\"\\s*:"
        let matches = try NSRegularExpression(pattern:pattern).numberOfMatches(in:text,range:NSRange(text.startIndex...,in:text))
        guard Set(object.keys) == Set(keys), matches == keys.count else { throw AgentError.message("invalid_request") }
        return object
    }
    static func response(_ request: [String: Any], authority: BrowserRelayAuthority, port: UInt16) throws -> [String: Any] {
        if request["op"] as? String == "bootstrap" {
            return ["v":1,"ok":true,"nonce":request["nonce"]!,"pairingString":authority.pairing(port:port)]
        }
        guard request["relayPort"] as? Int == Int(port) else { throw AgentError.message("invalid_request") }
        return ["v":1,"ok":true,"nonce":request["nonce"]!,"relay":"running"]
    }
    static func readExactly(_ count: Int) throws -> Data {
        var result=Data()
        while result.count<count {
            let part=FileHandle.standardInput.readData(ofLength:count-result.count)
            guard !part.isEmpty else { throw AgentError.message("invalid_frame") }; result.append(part)
        }
        return result
    }
    static func run(arguments: [String]) -> Int32 {
        var answer: [String: Any] = ["v":1,"ok":false,"code":"pairing_unavailable"]
        do {
            guard arguments.count == 5, arguments[1] == "--browser-bootstrap", arguments[2] == "--native-manifest", arguments[4] == origin else { throw AgentError.message("origin_forbidden") }
            let manifestURL = URL(fileURLWithPath:arguments[3]).standardizedFileURL
            let allowed = ["Library/Application Support/Google/Chrome/NativeMessagingHosts/", "Library/Application Support/Yandex/YandexBrowser/NativeMessagingHosts/"].map {
                URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent($0).appendingPathComponent(name+".json").standardizedFileURL
            }
            guard allowed.contains(manifestURL), let manifest = try? dictionary(ownedFile(manifestURL)),
                  manifest["name"] as? String == name, manifest["allowed_origins"] as? [String] == [origin],
                  let launcher = manifest["path"] as? String,
                  launcher.hasPrefix(root.path + "/"), let source = String(data:try ownedFile(URL(fileURLWithPath:launcher)),encoding:.utf8),
                  source.hasPrefix("#!/bin/sh\n# @@name@@ browser bootstrap v1\n"),
                  let portNumber = manifest["@@lower@@_relay_port"] as? Int, let port = UInt16(exactly:portNumber), port >= 1024 else { throw AgentError.message("manifest_invalid") }
            let header = try readExactly(4)
            guard header.count == 4 else { throw AgentError.message("invalid_frame") }
            let length = header.enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << UInt32($1.offset*8)) }
            guard length > 0, length <= 4096 else { throw AgentError.message("invalid_frame") }
            let body = try readExactly(Int(length))
            guard body.count == length else { throw AgentError.message("invalid_frame") }
            let request = try parse(body)
            if request["op"] as? String == "ensure_relay", request["relayPort"] as? Int != Int(port) { throw AgentError.message("invalid_request") }
            guard BrowserWakePolicy.allowed() else { throw AgentError.message("app_quit_by_owner") }
            guard let config = try ConnectionManager(store: KeychainConnectionStore(interactionAllowed: false)).load() else { throw AgentError.message("pairing_unavailable") }
            let authority = BrowserRelayAuthority(deviceToken:config.token)
            if request["op"] as? String == "ensure_relay" {
                guard request["relayPort"] as? Int == Int(port) else { throw AgentError.message("invalid_request") }
                // Waking the normal app preserves the local listener's owner and signing identity.
                let options = NSWorkspace.OpenConfiguration(); options.activates = false
                options.arguments = ["--browser-auto-wake"]
                var done = false, launched = false
                NSWorkspace.shared.openApplication(at:Bundle.main.bundleURL,configuration:options) { app,error in launched = app != nil && error == nil; done=true }
                let deadline = Date().addingTimeInterval(5)
                while !done && Date()<deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.05)) }
                guard done && launched else { throw AgentError.message("pairing_unavailable") }
            }
            answer = try response(request,authority:authority,port:port)
        } catch {
            let code: String
            if case AgentError.message(let value) = error, ["origin_forbidden","manifest_invalid","invalid_frame","invalid_request"].contains(value) { code=value }
            else { code="pairing_unavailable" }
            answer=["v":1,"ok":false,"code":code]
        }
        guard let data = try? jsonData(answer), data.count < 1048576 else { return 1 }
        let count = UInt32(data.count)
        FileHandle.standardOutput.write(Data((0..<4).map { UInt8((count >> UInt32($0*8)) & 255) }))
        FileHandle.standardOutput.write(data)
        return 0
    }
}
