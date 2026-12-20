import Foundation
import CryptoKit
import CoreFoundation

// Per-device, domain-separated local authority. The cloud relay key and agent
// token are never given to Chrome; Chrome receives only this derived local key.
final class BrowserRelayAuthority {
    let key: Data
    let keyID: String
    let instanceID = BrowserRelayAuthority.random(16)
    private var replay: [String: Date] = [:]
    init(deviceToken: String) {
        key = Data(HMAC<SHA256>.authenticationCode(for: Data("@@namespace@@.@@lower@@-agent.browser-local.v1".utf8),
                                                  using: SymmetricKey(data: Data(deviceToken.utf8))))
        keyID = Self.encode(Data(SHA256.hash(data: key))).prefix(22).description
    }
    init(scopedKey: Data) {
        key = scopedKey
        keyID = Self.encode(Data(SHA256.hash(data: key))).prefix(22).description
    }
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ text: String, bytes: Int) -> Data? {
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4-text.count%4)%4)
        guard let data = Data(base64Encoded: padded), data.count == bytes, encode(data) == text else { return nil }; return data
    }
    static func random(_ bytes: Int) -> String { encode(Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max) })) }
    func proof(_ kind: String, fields: [String: Any], clientProof: String? = nil) throws -> String {
        let names = ["keyId","instanceId","sessionId","clientNonce","serverNonce","issuedAtMs","expiresAtMs","role","transport","method","resource","flow"]
        var values: [Any] = ["openclaw.browser-relay.auth",2,kind]
        for name in names { guard let value = fields[name] else { throw AgentError.message("Invalid relay proof") }; values.append(value) }
        if kind == "accept" { guard let clientProof else { throw AgentError.message("Missing client proof") }; values.append(clientProof) }
        let data = try JSONSerialization.data(withJSONObject: values, options: [.withoutEscapingSlashes])
        return Self.encode(Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))))
    }
    func challenge(_ hello: [String: Any]) throws -> [String: Any] {
        replay = replay.filter { $0.value > Date() }
        guard Set(hello.keys) == Set(["type","v","keyId","clientNonce"]), hello["type"] as? String == "auth.hello",
              hello["v"] as? Int == 2, hello["keyId"] as? String == keyID,
              let nonce = hello["clientNonce"] as? String, Self.decode(nonce, bytes: 32) != nil,
              replay[nonce] == nil, replay.count < 512 else { throw AgentError.message("Invalid relay hello") }
        replay[nonce] = Date().addingTimeInterval(30)
        let now = Int(Date().timeIntervalSince1970*1000)
        var fields: [String: Any] = ["keyId":keyID,"instanceId":instanceID,"sessionId":Self.random(16),
            "clientNonce":nonce,"serverNonce":Self.random(32),"issuedAtMs":now,"expiresAtMs":now+10000,
            "role":"extension","transport":"websocket","method":"GET","resource":"/extension","flow":"extension"]
        fields["serverProof"] = try proof("server", fields: fields); fields["type"] = "auth.challenge"; fields["v"] = 2
        return fields
    }
    func complete(_ response: [String: Any], challenge: [String: Any]) throws -> [String: Any] {
        guard Set(response.keys) == Set(["type","v","sessionId","clientProof"]), response["type"] as? String == "auth.response",
              response["v"] as? Int == 2, response["sessionId"] as? String == challenge["sessionId"] as? String,
              let expires = challenge["expiresAtMs"] as? Int, expires >= Int(Date().timeIntervalSince1970*1000),
              let client = response["clientProof"] as? String, let actual = Self.decode(client, bytes: 32),
              let expected = Self.decode(try proof("client", fields: challenge), bytes: 32),
              zip(actual,expected).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { throw AgentError.message("Invalid relay client proof") }
        return ["type":"auth.ok","v":2,"sessionId":challenge["sessionId"]!,
                "acceptProof":try proof("accept", fields:challenge,clientProof:client)]
    }
    func pairing(port: UInt16) -> String {
        "ws://127.0.0.1:\(port)/extension#" + key.map { String(format:"%02x",$0) }.joined()
    }
}

// Explicit, Mac-local opt-in. No enrollment payload or remote endpoint selects it.
// This is the Mac's browser-relay scoped key, NOT an agent/Gateway/admin token.
struct BrowserLocalUpstream {
    let url: URL
    let key: Data
    init(url: String, scopedKey: Data) throws {
        guard let parts = URLComponents(string: url), parts.scheme == "ws", parts.host == "127.0.0.1",
              let port = parts.port, (1024...65535).contains(port), parts.percentEncodedPath == "/extension",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let endpoint = parts.url, scopedKey.count == 32 else {
            throw AgentError.message("Invalid local browser relay configuration")
        }
        self.url = endpoint; self.key = scopedKey
    }
    static func selected(_ preference: Any?, readPrivate: (URL, Int) throws -> Data) throws -> Self? {
        guard let preference else { return nil }
        guard let path = preference as? String, !path.isEmpty else {
            throw AgentError.message("Invalid local browser relay preference")
        }
        return try load(path, readPrivate: readPrivate)
    }
    static func load(_ path: String, readPrivate: (URL, Int) throws -> Data) throws -> Self {
        guard path.hasPrefix("/") else { throw AgentError.message("Local relay config requires an absolute path") }
        let object = try dictionary(readPrivate(URL(fileURLWithPath: path), 4096))
        guard Set(object.keys) == Set(["mode", "relay_url", "scoped_relay_key_path"]),
              object["mode"] as? String == "local-extension-v2",
              let url = object["relay_url"] as? String,
              let keyPath = object["scoped_relay_key_path"] as? String, keyPath.hasPrefix("/"),
              let raw = String(data: try readPrivate(URL(fileURLWithPath: keyPath), 128), encoding: .utf8) else {
            throw AgentError.message("Invalid local browser relay configuration")
        }
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 64, hex.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw AgentError.message("Invalid local scoped relay key")
        }
        let bytes = stride(from: 0, to: 64, by: 2).map { offset -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        return try Self(url: url, scopedKey: Data(bytes))
    }
}

// One-shot, connection-bound mutual v2 authentication for the upstream socket.
// The authority used here receives raw scoped key bytes, never a device token.
final class BrowserRelayAuthClient {
    private let authority: BrowserRelayAuthority
    private let nonce = BrowserRelayAuthority.random(32)
    private var state = 0
    private var challenge: [String: Any]?
    private var clientProof: String?
    init(scopedKey: Data) throws {
        guard scopedKey.count == 32 else { throw AgentError.message("Invalid scoped relay key") }
        authority = BrowserRelayAuthority(scopedKey: scopedKey)
    }
    static func frame(_ data: Data) throws -> [String: Any] {
        guard data.count <= 16384 else { throw AgentError.message("Relay auth frame too large") }
        let object = try dictionary(data)
        // Auth frames are flat; reject duplicate keys before JSON dictionary
        // shadowing can hide them (including escaped spellings of a key).
        var quoted = false, escaped = false, colons = 0, depth = 0
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte == 34 { quoted = true }
            else if byte == 58 { colons += 1 }
            else if byte == 123 { depth += 1; if depth != 1 { throw AgentError.message("Nested relay auth frame") } }
            else if byte == 125 { depth -= 1 }
            else if byte == 91 { throw AgentError.message("Nested relay auth frame") }
        }
        guard colons == object.count else { throw AgentError.message("Duplicate relay auth field") }
        return object
    }
    private static func integer(_ value: Any?) -> Int? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue >= 0, value.doubleValue <= 9_007_199_254_740_991,
              value.doubleValue.rounded(.towardZero) == value.doubleValue else { return nil }
        return value.intValue
    }
    private func matches(_ value: Any?, _ expected: String) -> Bool {
        guard let value = value as? String, let actual = BrowserRelayAuthority.decode(value, bytes: 32),
              let wanted = BrowserRelayAuthority.decode(expected, bytes: 32) else { return false }
        return zip(actual, wanted).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
    }
    func hello() throws -> [String: Any] {
        let previous = state; state = -1
        guard previous == 0 else { throw AgentError.message("Relay hello out of order") }
        state = 1
        return ["type":"auth.hello", "v":2, "keyId":authority.keyID, "clientNonce":nonce]
    }
    func respond(_ fields: [String: Any], now: Int = Int(Date().timeIntervalSince1970 * 1000)) throws -> [String: Any] {
        let previous = state; state = -1
        guard previous == 1,
              Set(fields.keys) == Set(["type","v","keyId","instanceId","sessionId","clientNonce","serverNonce","issuedAtMs","expiresAtMs","role","transport","method","resource","flow","serverProof"]),
              fields["type"] as? String == "auth.challenge", Self.integer(fields["v"]) == 2,
              fields["keyId"] as? String == authority.keyID, fields["clientNonce"] as? String == nonce,
              fields["role"] as? String == "extension", fields["transport"] as? String == "websocket",
              fields["method"] as? String == "GET", fields["resource"] as? String == "/extension", fields["flow"] as? String == "extension",
              let instance = fields["instanceId"] as? String, BrowserRelayAuthority.decode(instance, bytes: 16) != nil,
              let session = fields["sessionId"] as? String, BrowserRelayAuthority.decode(session, bytes: 16) != nil,
              let serverNonce = fields["serverNonce"] as? String, BrowserRelayAuthority.decode(serverNonce, bytes: 32) != nil,
              let issued = Self.integer(fields["issuedAtMs"]), let expires = Self.integer(fields["expiresAtMs"]),
              expires > issued, expires - issued <= 10000, abs(now - issued) <= 30000, now <= expires,
              matches(fields["serverProof"], try authority.proof("server", fields: fields)) else {
            throw AgentError.message("Invalid local relay challenge")
        }
        let proof = try authority.proof("client", fields: fields)
        challenge = fields; clientProof = proof; state = 2
        return ["type":"auth.response", "v":2, "sessionId":session, "clientProof":proof]
    }
    func accept(_ fields: [String: Any], now: Int = Int(Date().timeIntervalSince1970 * 1000)) throws {
        let previous = state; state = -1
        guard previous == 2, let challenge, let clientProof,
              Set(fields.keys) == Set(["type","v","sessionId","acceptProof"]),
              fields["type"] as? String == "auth.ok", Self.integer(fields["v"]) == 2,
              fields["sessionId"] as? String == challenge["sessionId"] as? String,
              now <= (Self.integer(challenge["expiresAtMs"]) ?? 0),
              matches(fields["acceptProof"], try authority.proof("accept", fields: challenge, clientProof: clientProof)) else {
            throw AgentError.message("Invalid local relay acceptance")
        }
        state = 3
    }
}
