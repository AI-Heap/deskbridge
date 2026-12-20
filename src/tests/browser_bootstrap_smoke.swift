import AppKit
import Foundation

struct AgentConfig { let token: String }
enum AgentError: Error { case message(String) }
struct BrowserBridgeTransport { static let extensionOrigin="chrome-extension://kcdjddhmeafeomebliikmbpblkmkfoig" }
enum BrowserWakePolicy {
    static func allowed() -> Bool { fatalError("Fixture must never query wake state") }
}
struct KeychainConnectionStore {
    init(interactionAllowed: Bool) { fatalError("Fixture must never access Keychain") }
}
final class ConnectionManager {
    init(store: KeychainConnectionStore) {}
    func load() throws -> AgentConfig? { fatalError("Fixture must never read a real Keychain") } }
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]) }
func dictionary(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with:data) as! [String:Any] }
func expect(_ value: Bool,_ message:String) { if !value { fatalError(message) } }
func refuses(_ body: () throws -> Void, _ message:String) { do { try body();fatalError(message) } catch {} }
let directory=URL(fileURLWithPath:CommandLine.arguments[1]);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
let nonce=BrowserRelayAuthority.random(16)
let request: [String:Any]=["v":1,"op":"bootstrap","nonce":nonce]
let parsed=try BrowserBootstrap.parse(jsonData(request))
let authority=BrowserRelayAuthority(deviceToken:"public-test-device-token")
let response=try BrowserBootstrap.response(parsed,authority:authority,port:24789)
expect(response["ok"] as? Bool == true && (response["pairingString"] as? String)?.hasPrefix("ws://127.0.0.1:24789/extension#")==true,"Native pairing must target this Mac, not cloud")
for text in ["{\"v\":1,\"v\":1,\"op\":\"bootstrap\",\"nonce\":\"\(nonce)\"}","{\"v\":true,\"op\":\"bootstrap\",\"nonce\":\"\(nonce)\"}","{\"v\":1.1,\"op\":\"bootstrap\",\"nonce\":\"\(nonce)\"}","{\"v\":1,\"op\":\"bootstrap\",\"nonce\":\"bad\"}"] {
    refuses({ _=try BrowserBootstrap.parse(Data(text.utf8)) },"Malformed or duplicate native request accepted")
}
let ensure:[String:Any]=["v":1,"op":"ensure_relay","nonce":nonce,"relayPort":24790]
refuses({_ = try BrowserBootstrap.response(ensure,authority:authority,port:24789)},"Native request must not select another listener")
let hello:[String:Any]=["type":"auth.hello","v":2,"keyId":authority.keyID,"clientNonce":BrowserRelayAuthority.random(32)]
let challenge=try authority.challenge(hello)
refuses({_ = try authority.challenge(hello)},"Native v2 must reject replayed nonce")
let proof=try authority.proof("client",fields:challenge)
let answer:[String:Any]=["type":"auth.response","v":2,"sessionId":challenge["sessionId"]!,"clientProof":proof]
expect(try authority.complete(answer,challenge:challenge)["type"] as? String == "auth.ok","Valid local proof refused")
// Public fixture output consumed by the actual official JavaScript auth client.
// This catches admission bounds (not just matching HMAC implementations).
let interop: [String:Any] = ["fixtureOnly":true,"token":authority.key.map { String(format:"%02x",$0) }.joined(),
    "relayUrl":"ws://127.0.0.1:24789/extension","challenge":challenge,
    "accepted":try authority.complete(answer,challenge:challenge)]
try jsonData(interop).write(to:directory.appendingPathComponent("official-client-interop.json"))
var wrong=answer;wrong["clientProof"]=BrowserRelayAuthority.random(32)
refuses({_ = try authority.complete(wrong,challenge:challenge)},"Wrong v2 proof accepted")
var expired=challenge;expired["expiresAtMs"]=1
refuses({_ = try authority.complete(answer,challenge:expired)},"Expired v2 proof accepted")
let file=directory.appendingPathComponent("private.json")
try BrowserBootstrap.write(Data("fixture".utf8),to:file)
expect(try BrowserBootstrap.ownedFile(file)==Data("fixture".utf8),"Private native file unreadable")
try FileManager.default.setAttributes([.posixPermissions:0o644],ofItemAtPath:file.path)
refuses({_ = try BrowserBootstrap.ownedFile(file)},"Group/world readable native file accepted")
try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
let link=directory.appendingPathComponent("symlink.json");try? FileManager.default.removeItem(at:link)
try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
refuses({_ = try BrowserBootstrap.ownedFile(link)},"Native file symlink accepted")
print("PASS native bootstrap: strict nonce/version/duplicate keys, port binding, local v2 proof/replay/expiry, private-file modes and no symlinks; no real Keychain or browser registration")
