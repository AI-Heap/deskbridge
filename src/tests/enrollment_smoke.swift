import AppKit
import Foundation
import Security
import LocalAuthentication

// Probe the production GUI lock in a fresh process, before any AppKit/store use.
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--lock-probe" {
    do {
        guard let lock = try GUIInstanceLock.acquire(directory: URL(fileURLWithPath: CommandLine.arguments[2])) else { exit(23) }
        withExtendedLifetime(lock) { exit(0) }
    } catch { exit(24) }
}

func require(_ condition: @autoclosure () -> Bool, _ text: String) {
    if !condition() { fatalError(text) }
}
final class MemoryStore: SecureConnectionStore {
    var values: [String: Data] = [:]
    var failConnection = false
    func get(_ account: String) throws -> Data? { values[account] }
    func set(_ account: String, data: Data) throws {
        if failConnection && account == "connection" { throw AgentError.message("fixture storage failure") }
        values[account] = data
    }
    func remove(_ account: String) throws { values.removeValue(forKey: account) }
}
final class FixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!, cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self, didLoad:data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError:error) }
    }
    override func stopLoading() { }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let directory=URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
let lockDirectory = directory.appendingPathComponent("gui-lock")
var heldLock = try GUIInstanceLock.acquire(directory: lockDirectory)
require(heldLock != nil, "First GUI owns the early lock")
func probeLock(_ expected: Int32) throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--lock-probe", lockDirectory.path]
    try child.run(); child.waitUntilExit()
    require(child.terminationStatus == expected, "Second process must not pass GUI startup")
}
try withExtendedLifetime(heldLock) { try probeLock(23) }
heldLock = nil
try probeLock(0)
let symlinkDirectory = directory.appendingPathComponent("symlink-lock")
try FileManager.default.createDirectory(at: symlinkDirectory, withIntermediateDirectories: true)
let link = symlinkDirectory.appendingPathComponent("gui.lock")
try? FileManager.default.removeItem(at: link)
try FileManager.default.createSymbolicLink(at: link, withDestinationURL: lockDirectory.appendingPathComponent("gui.lock"))
do { _ = try GUIInstanceLock.acquire(directory: symlinkDirectory); fatalError("Symlink lock accepted") } catch {}
var silentReads = 0
let locked = KeychainConnectionStore(interactionAllowed: false, copyMatching: { query, _ in
    let values = query as NSDictionary
    require((values[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true,
            "Automatic read must forbid system password prompts")
    silentReads += 1
    return errSecInteractionNotAllowed
})
do { _ = try ConnectionManager(store: locked).load(); fatalError("Locked store treated as missing pairing") }
catch ConnectionStoreError.authenticationRequired {}
require(silentReads == 1, "No repeated Keychain read after denial")
print("Early GUI singleton, process exit/reacquire, symlink refusal and silent locked-Keychain handling passed")
let store=MemoryStore()
let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[FixtureProtocol.self]
let session=URLSession(configuration:config)
let manager=ConnectionManager(store:store,session:session,activationURL:URL(string:"https://activation.example.invalid/v1/activate")!)
let response=try JSONSerialization.data(withJSONObject:["device_id":"fixture-device","token":"long-local-only-fixture-token","name":"Fixture","endpoints":["https://agent.example.invalid"]])
var claims:[String]=[]
FixtureProtocol.handler={ request in
    // URLProtocol may expose the body through a stream rather than httpBody.
    var data=request.httpBody
    if data == nil,let stream=request.httpBodyStream { stream.open();defer{stream.close()};var result=Data();var buffer=[UInt8](repeating:0,count:4096);while stream.hasBytesAvailable {let count=stream.read(&buffer,maxLength:buffer.count);if count<=0 {break};result.append(buffer,count:count)};data=result }
    let payload=try JSONDecoder().decode(PendingActivation.self,from:data!)
    require(payload.code=="ABC234","Normalize clipboard code")
    claims.append(payload.claim_secret)
    return (200,response)
}
let controller=EnrollmentWindowController()
controller.codeField.stringValue="abc234"
controller.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification))
require(controller.codeField.stringValue=="ABC234" && controller.connectButton.isEnabled,"Six-character activation input")
for (name,appearance) in [("light",NSAppearance.Name.aqua),("dark",.darkAqua)] {
    controller.window?.appearance=NSAppearance(named:appearance)
    let view=controller.window!.contentView!;view.layoutSubtreeIfNeeded()
    require(view.bounds.width<=440 && view.bounds.height<=310,"Compact activation window")
    if let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds),let context=NSGraphicsContext(bitmapImageRep:bitmap) {
        controller.window!.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context;NSColor.windowBackgroundColor.setFill();view.bounds.fill();view.displayIgnoringOpacity(view.bounds,in:context);NSGraphicsContext.restoreGraphicsState()
        }
        try bitmap.representation(using:.png,properties:[:])?.write(to:directory.appendingPathComponent("activation-\(name).png"))
    }
}
Task {
    do {
        let initial=try manager.load(); require(initial == nil,"Fresh installation has no pairing")
        store.failConnection=true
        do { _=try await manager.activate("abc234");fatalError("Storage failure must be surfaced") } catch { }
        require(store.values["pending-activation"] != nil,"Keep retry proof if local persistence fails")
        store.failConnection=false
        let paired=try await manager.activate(" abc234 ")
        require(claims.count==2 && claims[0]==claims[1],"Retry must recover exactly the same server claim")
        require(paired.device_id=="fixture-device","Activation identity")
        require(store.values["pending-activation"] == nil,"Remove one-time code after saving")
        let restored=try ConnectionManager(store:store,session:session).load()
        require(restored?.token==paired.token,"Pairing survives a new manager instance")
        FixtureProtocol.handler={_ in (409,Data())}
        do {_=try await manager.activate("DEF567");fatalError("Used code cannot activate")}catch{}
        FixtureProtocol.handler={_ in (200,try JSONSerialization.data(withJSONObject:["device_id":"x","token":"x","name":"x","endpoints":["http://insecure.example.invalid"]]))}
        do {_=try await manager.activate("DEF567");fatalError("Insecure endpoint must be rejected")}catch{}
        let preserved=try manager.load();require(preserved?.device_id=="fixture-device","Bad response must not replace a working pairing")
        print("Activation UI, validation, credential persistence and lost-response recovery passed; no real Keychain or network used")
        exit(0)
    } catch {fputs("\(error)\n",stderr);exit(1)}
}
dispatchMain()
