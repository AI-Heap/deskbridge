import AppKit
import ApplicationServices
import Foundation

// Owned-window READ-ONLY proof. No production startup/onboarding/login/Keychain,
// no input, activation, screenshot, profile change or permission request.
@main struct CuaLive {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        func save(_ value:[String:Any]) {
            if let data=try? JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]) {
                try? data.write(to:root.appendingPathComponent("result.json"),options:.atomic)
            }
        }
        let before=CGEvent(source:nil)?.location ?? .zero
        let front=NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        guard AXIsProcessTrusted() else {
            do {
                let probe=try CuaDriverRuntime(path:Bundle.main.privateFrameworksURL!.appendingPathComponent("libcua_driver_sdk.dylib").path,sessionLabel:"owned-cua-abi-probe")
                probe.close()
                save(["state":"blocked","real_sdk_abi_initialized":true,"reason":"Accessibility not granted to signed harness; no prompt requested"])
            } catch {
                save(["state":"blocked","real_sdk_abi_initialized":false,"reason":error.localizedDescription])
            }
            return
        }
        let window=NSPanel(contentRect:NSRect(x:80,y:80,width:340,height:140),styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
        window.title="@@stem@@ Cua owned-window check"
        window.hidesOnDeactivate=false
        let label=NSTextField(labelWithString:"Cua: Привет, мир 🙂")
        label.frame=NSRect(x:20,y:75,width:300,height:30)
        let button=NSButton(title:"Only an observation fixture",target:nil,action:nil)
        button.frame=NSRect(x:20,y:25,width:300,height:30)
        window.contentView?.addSubview(label);window.contentView?.addSubview(button)
        window.orderFrontRegardless()
        var runtime:CuaDriverRuntime?
        var finished=false
        let timeout=Timer.scheduledTimer(withTimeInterval:45,repeats:false) { _ in
            Task { @MainActor in
                guard !finished else {return};finished=true;runtime?.close()
                save(["state":"blocked","reason":"Cua observation timeout; no retry"])
                window.close();app.terminate(nil)
            }
        }
        Task { @MainActor in
            do {
                runtime=try CuaDriverRuntime(path:Bundle.main.privateFrameworksURL!.appendingPathComponent("libcua_driver_sdk.dylib").path,sessionLabel:"owned-cua-live")
                let args:[String:Any]=["pid":Int(ProcessInfo.processInfo.processIdentifier),"window_id":window.windowNumber,
                    "tree_format":"markdown","max_elements":80,"max_depth":8,"timeout_ms":1500,"include_screenshot":false]
                let first=try await runtime!.call("get_window_state",arguments:args)
                guard let sid=first["snapshot_id"] as? String,!sid.isEmpty else {throw AutomationError.invalid("Real SDK returned no snapshot_id")}
                var next=args;next["since"]=sid
                let second=try await runtime!.call("get_window_state",arguments:next)
                let after=CGEvent(source:nil)?.location ?? .zero
                let focused=NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                guard !finished else {return};finished=true;timeout.invalidate()
                let original=try JSONSerialization.data(withJSONObject:first),delta=try JSONSerialization.data(withJSONObject:second)
                try original.write(to:root.appendingPathComponent("full.json"));try delta.write(to:root.appendingPathComponent("delta.json"))
                save(["state":"observed","first_snapshot":sid,"second_snapshot":second["snapshot_id"] ?? "",
                      "since_status":second["since_status"] ?? "","full_bytes":original.count,"delta_bytes":delta.count,
                      "physical_pointer_unchanged":before==after,"frontmost_unchanged":front==focused,
                      "input_sent":false,"screenshot_requested":false,"production_started":false])
            } catch {
                guard !finished else {return};finished=true;timeout.invalidate()
                save(["state":"blocked","reason":error.localizedDescription,"input_sent":false])
            }
            runtime?.close();window.close();app.terminate(nil)
        }
        app.run()
    }
}
