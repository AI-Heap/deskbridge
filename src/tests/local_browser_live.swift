import AppKit
import Foundation
import Darwin

// This target excludes production main/Enrollment. Fail closed if an unused
// bootstrap path ever tries to obtain credentials; no Keychain/defaults/setup.
final class ConnectionManager {
    func load() throws -> AgentConfig? {throw AgentError.message("live_check_pairing_forbidden")}
}

func privateCreate(_ url:URL,_ value:[String:Any]) throws {
    let bytes=try jsonData(value)
    guard bytes.count<=32768 else {throw AgentError.message("receipt_limit")}
    let fd=open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
    guard fd>=0 else {throw AgentError.message("existing_request_do_not_replay")}
    let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    try handle.write(contentsOf:bytes);try handle.synchronize();try handle.close()
    let directory=open(url.deletingLastPathComponent().path,O_RDONLY|O_DIRECTORY|O_CLOEXEC)
    guard directory>=0 else {throw AgentError.message("receipt_directory")}
    defer {close(directory)}
    guard fsync(directory)==0 else {throw AgentError.message("receipt_sync")}
}

@MainActor func visiblePanels() -> [[String:Any]] {
    NSApplication.shared.windows.filter{$0.isVisible}.map {
        ["number":$0.windowNumber,"level":$0.level.rawValue,
         "content":$0.contentView.map{String(describing:type(of:$0))} ?? "none"]
    }
}

let app=NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    guard CommandLine.arguments.count==2 else {exit(64)}
    let directory=URL(fileURLWithPath:CommandLine.arguments[1]).standardizedFileURL
    // Fixed project output location; no arbitrary command/JS executor.
    let project=Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let runs=project.appendingPathComponent(".build/native-browser-live-proof/runs")
    guard directory.deletingLastPathComponent()==runs,
          directory.lastPathComponent.range(of:"^[a-z0-9-]{1,80}$",options:.regularExpression) != nil else {exit(64)}
    var info=stat()
    guard lstat(directory.path,&info)==0,info.st_mode&S_IFMT==S_IFDIR,
          info.st_uid==getuid(),info.st_mode&0o077==0 else {exit(64)}
    let child=BrowserOwnedProcess()
    let computer=ComputerUseController(driver:NativeDesktopDriver(),overlay:AgentCursorOverlay())
    computer.guiAvailable=true
    // No onPermissionsNeeded handler: AX preflight failure never opens a prompt.
    var receipt:[String:Any]=["requestId":directory.lastPathComponent,"pid":getpid(),
        "bundlePath":Bundle.main.bundlePath,"version":agentVersion,
        "build":Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") ?? "",
        "startedAt":ISO8601DateFormatter().string(from:Date()),"pixelAppearanceVerified":false]
    var transitions:[[String:Any]]=[]
    var monitor:Timer?
    var ownsMarker=false
    do {
        try privateCreate(directory.appendingPathComponent("pending.json"),receipt)
        ownsMarker=true
        let plan=try dictionary(BrowserBootstrap.ownedFile(directory.appendingPathComponent("plan.json"),limit:12000))
        let fixedPlan=try dictionary(Data(contentsOf:Bundle.main.resourceURL!.appendingPathComponent("iana-browser-plan.json")))
        guard try jsonData(plan)==jsonData(fixedPlan) else {throw AgentError.message("fixed_iana_plan_required")}
        let state=URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Library/Application Support/@@name@@/state/local-browser")
        let bridge=state.appendingPathComponent("bridge.json")
        // Existing private, explicit local config only. Load validates key and URL.
        _=try BrowserLocalUpstream.load(bridge.path,readPrivate:{try BrowserBootstrap.ownedFile($0,limit:$1)})
        let config=try dictionary(BrowserBootstrap.ownedFile(bridge,limit:4096))
        guard config["relay_url"] as? String=="ws://127.0.0.1:24791/extension",
              let keyPath=config["scoped_relay_key_path"] as? String,
              keyPath==state.appendingPathComponent("credentials/browser-extension-relay.secret").path else {throw AgentError.message("existing_local_bridge_required")}
        receipt["before"]=try await computer.execute(["op":"computer_status"])
        guard computer.driver.accessibility else {throw AgentError.message("existing_ax_grant_unavailable")}
        computer.onStateChanged={active in
            transitions.append(["active":active,"session":computer.sessionID ?? "",
                "atUptime":ProcessInfo.processInfo.systemUptime,"visiblePanels":visiblePanels()])
        }
        var recordedRunning=false
        monitor=Timer.scheduledTimer(withTimeInterval:0.05,repeats:true){_ in
            Task { @MainActor in
                guard !recordedRunning,child.process.isRunning,let session=computer.sessionID else {return}
                recordedRunning=true
                let during:[String:Any]=["active":true,"session":session,"childPid":child.process.processIdentifier,
                    "visiblePanels":visiblePanels(),"activity":computer.activity]
                receipt["during"]=during
                do {try privateCreate(directory.appendingPathComponent("running.json"),during)}
                catch {computer.stop()}
            }
        }
        receipt["goal"]=try await NativeBrowserGoal.execute(plan:plan,child:child,computer:computer,
            resources:Bundle.main.resourceURL!.appendingPathComponent("local-browser"),
            package:LocalBrowserRuntime.packageRoot,executable:LocalBrowserRuntime.bun,
            environment:NativeBrowserGoal.environment(root:state),relayURL:"http://127.0.0.1:24791",keyFile:URL(fileURLWithPath:keyPath))
    } catch {
        // AppKit/Swift errors here contain only local fixed diagnostics; do not
        // serialize library error objects or browser URLs/page text/credentials.
        receipt["harnessError"]=(error as? AgentError).map{String(describing:$0)} ?? "native_live_check_failed"
    }
    monitor?.invalidate();child.cancel();computer.stop()
    receipt["transitions"]=transitions
    receipt["after"]=(try? await computer.execute(["op":"computer_status"])) ?? [:]
    receipt["childRunningAfter"]=child.process.isRunning
    receipt["visiblePanelsAfter"]=visiblePanels()
    let goal=receipt["goal"] as? [String:Any]
    receipt["ok"]=goal?["ok"] as? Bool == true && receipt["during"] != nil && computer.sessionID==nil && !child.process.isRunning && visiblePanels().isEmpty
    if ownsMarker {try? privateCreate(directory.appendingPathComponent("result.json"),receipt)}
    app.terminate(nil)
}
app.run()
