import AppKit
import ApplicationServices
import Foundation

// No onboarding, credentials, production transport, activation or permission request.
// All mutations are AXPress on the owned fixture button. Generic input is refused.
@main struct LiveIntegration {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--screen-permission-status") {
            print(CGPreflightScreenCaptureAccess() ? "granted" : "denied"); return
        }
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func save(_ file: String, _ value: [String: Any]) {
            if let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted,.sortedKeys]) { try? bytes.write(to: root.appendingPathComponent(file), options: .atomic) }
        }
        guard AXIsProcessTrusted() else { save("result.json",["state":"blocked","reason":"Accessibility not granted; no prompt requested"]); return }
        var focusStatus: AXError = .failure
        func focusedElement() -> CFTypeRef? {
            var result: CFTypeRef?
            focusStatus = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &result)
            return result
        }
        func focusMetadata(_ element: CFTypeRef?) -> [String:Any] {
            var output:[String:Any]=["status":focusStatus.rawValue]
            if let element, CFGetTypeID(element)==AXUIElementGetTypeID() {
                let ax=element as! AXUIElement;var pid:pid_t=0;AXUIElementGetPid(ax,&pid);output["pid"]=pid
                var role:CFTypeRef?;if AXUIElementCopyAttributeValue(ax,kAXRoleAttribute as CFString,&role) == .success{output["role"]=role as? String ?? ""}
            }
            return output
        }
        let keyboardFocus = focusedElement(), initialFocusStatus = focusStatus
        let initialFocusMetadata=focusMetadata(keyboardFocus)
        func focusUnchanged() -> Bool {
            let current = focusedElement()
            guard initialFocusStatus == focusStatus else { return false }
            if let keyboardFocus, let current { return CFEqual(keyboardFocus,current) }
            return initialFocusStatus == .noValue && keyboardFocus == nil && current == nil
        }
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let receiver=Process()
        receiver.executableURL=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("FixtureReceiver.app/Contents/MacOS/FixtureReceiver")
        receiver.arguments=[root.path];receiver.standardOutput=FileHandle.nullDevice;receiver.standardError=FileHandle.nullDevice
        func fixtureCount() -> Int {
            guard let data=try? Data(contentsOf:root.appendingPathComponent("receiver-state.json")),data.count<4096,
                  let value=try? JSONSerialization.jsonObject(with:data) as? [String:Any] else{return -1}
            return value["count"] as? Int ?? -1
        }
        func cleanupReceiver(){
            try? Data().write(to:root.appendingPathComponent("stop-receiver"))
            if receiver.isRunning{receiver.terminate()}
        }
        let driver = NativeDesktopDriver(), overlay = AgentCursorOverlay()
        let controller = ComputerUseController(driver:driver,overlay:overlay); controller.guiAvailable=true
        var runtime:CuaDriverRuntime?, stage="initial", finished=false
        let timer=Timer.scheduledTimer(withTimeInterval:65,repeats:false) { _ in
            Task { @MainActor in
                guard !finished else {return}; finished=true;controller.stop();runtime?.close()
                save("result.json",["state":"blocked","stage":stage,"reason":"timeout; no replay"]);cleanupReceiver();app.terminate(nil)
            }
        }
        func require(_ yes: Bool, _ text: String) throws { if !yes {throw AutomationError.invalid(text)} }
        func find(_ node:[String:Any], key:String, text:String, path:[String]=["tree"]) -> (String?,[String])? {
            if node[key] as? String == text {return (node["ref"] as? String,path+[key])}
            for (i,child) in (node["children"] as? [[String:Any]] ?? []).enumerated() { if let found=find(child,key:key,text:text,path:path+["children",String(i)]) {return found} }
            return nil
        }
        func unchanged() -> Bool { (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)==foreground && focusUnchanged() }
        Task { @MainActor in
            var evidence:[String:Any]=["input_scope":"owned fixture AXPress only","screenshot_requested":false,"activation_requested":false,"production_started":false]
            do {
                stage="receiver-ready"
                try receiver.run()
                let readyURL=root.appendingPathComponent("receiver-ready.json")
                for _ in 0..<100 {
                    if FileManager.default.fileExists(atPath:readyURL.path){break}
                    try await Task.sleep(nanoseconds:50_000_000)
                }
                let ready=try JSONSerialization.jsonObject(with:Data(contentsOf:readyURL)) as! [String:Any]
                guard let targetPID=ready["pid"] as? Int32,targetPID==receiver.processIdentifier,
                      let windowID=ready["window_id"] as? Int,windowID>0 else{throw AutomationError.invalid("receiver identity mismatch")}
                evidence["focus_before_receiver"]=initialFocusMetadata
                evidence["focus_after_receiver"]=focusMetadata(focusedElement())
                stage="real-sdk-observation"
                runtime=try CuaDriverRuntime(path:Bundle.main.privateFrameworksURL!.appendingPathComponent("libcua_driver_sdk.dylib").path,sessionLabel:"@@lower@@-owned-real-live")
                runtime!.diagnostic = { save("sdk-envelope.json",$0) }
                let args:[String:Any]=["pid":Int(targetPID),"window_id":windowID,"tree_format":"markdown","max_elements":80,"max_depth":8,"timeout_ms":1500,"include_screenshot":false]
                let first=try await runtime!.call("get_window_state",arguments:args);save("sdk-full.json",first)
                guard let sid=first["snapshot_id"] as? String else {throw AutomationError.invalid("real SDK missing snapshot_id")}
                var next=args;next["since"]=sid
                let delta=try await runtime!.call("get_window_state",arguments:next);save("sdk-delta.json",delta)
                evidence["sdk_full_bytes"]=try JSONSerialization.data(withJSONObject:first).count
                evidence["sdk_delta_bytes"]=try JSONSerialization.data(withJSONObject:delta).count
                evidence["real_sdk_observed"]=true
                evidence["focus_after_sdk"]=focusMetadata(focusedElement())
                evidence["initial_focus_status"]=initialFocusStatus.rawValue
                evidence["current_focus_status"]=focusStatus.rawValue
                try require(initialFocusStatus == .success || initialFocusStatus == .noValue,"owner keyboard focus is unobservable; AX status \(initialFocusStatus.rawValue)")
                try require(unchanged(),"owner focus changed during observation")
                let receiverAX=AXUIElementCreateApplication(targetPID)
                var rawWindows:CFTypeRef?
                let windowsStatus=AXUIElementCopyAttributeValue(receiverAX,kAXWindowsAttribute as CFString,&rawWindows)
                var geometry:[[String:Any]]=[]
                for window in rawWindows as? [AXUIElement] ?? [] {
                    var p:CFTypeRef?,s:CFTypeRef?;var point=CGPoint.zero,size=CGSize.zero
                    let a=AXUIElementCopyAttributeValue(window,kAXPositionAttribute as CFString,&p),b=AXUIElementCopyAttributeValue(window,kAXSizeAttribute as CFString,&s)
                    if a == .success,b == .success,let p,let s,CFGetTypeID(p)==AXValueGetTypeID(),CFGetTypeID(s)==AXValueGetTypeID(){_ = AXValueGetValue(p as! AXValue,.cgPoint,&point);_ = AXValueGetValue(s as! AXValue,.cgSize,&size)}
                    geometry.append(["x":point.x,"y":point.y,"width":size.width,"height":size.height,"position_status":a.rawValue,"size_status":b.rawValue])
                }
                save("receiver-geometry.json",["ax_status":windowsStatus.rawValue,"ax_windows":geometry,"cg_windows":(CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []).filter {($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == targetPID}])
                stage="production-passive-bind"
                let opened=try await controller.execute(["op":"computer_start","app":"pid:\(targetPID)","window_id":windowID,"reason":"owned fixture live acceptance","alternatives_checked":true])
                let id=opened["session"] as! String
                try require(unchanged(),"passive bind changed owner focus")
                let before=try await controller.execute(["op":"computer_inspect","session":id]);save("native-before.json",before)
                guard let tree=before["tree"] as? [String:Any],let target=find(tree,key:"title",text:"Cua fixture button")?.0,let countPath=find(tree,key:"value",text:"Count: 0")?.1 else {throw AutomationError.invalid("fixture AX button/count not found")}
                stage="production-bounded-chain"
                let chain=try await controller.execute(["op":"computer_run_steps","session":id,"steps":[["action":"click","ref":target],["action":"wait","seconds":0.1],["action":"inspect"],["action":"assert","path":countPath,"equals":"Count: 1"]]])
                save("chain.json",chain);try require(chain["ok"] as? Bool == true && fixtureCount() == 1,"chain effect not verified")
                try require(unchanged(),"AX chain changed owner focus")
                evidence["live_chain_effect_verified"]=true
                stage="native-delta-and-stale-ref"
                let full=try await controller.execute(["op":"computer_observe","session":id])
                let difference=try await controller.execute(["op":"computer_observe","session":id,"since":full["snapshot_id"]!]);save("native-delta.json",difference)
                var staleRefused=false
                do { _=try await controller.execute(["op":"computer_click","session":id,"ref":target]) } catch { staleRefused=true }
                try require(staleRefused && fixtureCount()==1,"stale ref not refused before input")
                // Refresh after stale-ref assertion: the queued action must itself
                // be valid, otherwise refusal would not demonstrate Stop.
                let fresh=try await controller.execute(["op":"computer_inspect","session":id])
                guard let freshTree=fresh["tree"] as? [String:Any],let queuedTarget=find(freshTree,key:"title",text:"Cua fixture button")?.0 else {throw AutomationError.invalid("fresh queued target unavailable")}
                stage="busy-and-stop"
                let work=Task { @MainActor in try await controller.execute(["op":"computer_run_steps","session":id,"steps":[["action":"wait","seconds":0.5],["action":"click","ref":queuedTarget]]]) }
                try await Task.sleep(nanoseconds:30_000_000)
                var busyRefused=false
                do { _=try await controller.execute(["op":"computer_type","session":id,"text":"must not send"]) } catch {busyRefused=true}
                _=try await controller.execute(["op":"computer_stop","session":id])
                let stopped=try await work.value;save("stopped-chain.json",stopped)
                try await Task.sleep(nanoseconds:150_000_000)
                try require(busyRefused && stopped["ok"] as? Bool == false && controller.sessionID == nil && fixtureCount() == 1,"Stop/busy effect failed")
                evidence["busy_refused"]=true;evidence["stop_api_prevents_queued_input"]=true;evidence["manual_stop_button_checked"]=false
                try require(unchanged(),"owner focus changed during live check")
                evidence["physical_pointer_unchanged"]=(CGEvent(source:nil)?.location ?? .zero)==pointer;evidence["pointer_motion_attribution"]="No global cursor API used; concurrent owner movement is not attributable to agent";evidence["frontmost_unchanged"]=true;evidence["keyboard_focus_unchanged"]=true;evidence["fixture_clicks"]=fixtureCount();evidence["state"]="passed"
                finished=true;timer.invalidate();save("result.json",evidence)
            } catch {
                guard !finished else{return};finished=true;timer.invalidate();evidence["state"]="blocked";evidence["stage"]=stage;evidence["reason"]=error.localizedDescription;evidence["physical_pointer_unchanged"]=(CGEvent(source:nil)?.location ?? .zero)==pointer;evidence["frontmost_unchanged"]=(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)==foreground;save("result.json",evidence)
            }
            controller.stop();runtime?.close();cleanupReceiver();app.terminate(nil)
        }
        app.run()
    }
}
