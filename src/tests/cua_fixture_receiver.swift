import AppKit
import Foundation

@MainActor final class ReceiverActions: NSObject {
    let label: NSTextField
    let root: URL
    var count=0
    init(_ label:NSTextField,_ root:URL){self.label=label;self.root=root}
    func save(_ value:[String:Any],file:String){
        if let data=try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]){try? data.write(to:root.appendingPathComponent(file),options:.atomic)}
    }
    @objc func pressed(_ sender:Any?){count+=1;label.stringValue="Count: \(count)";save(["count":count],file:"receiver-state.json")}
}

final class FixturePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@main struct Receiver {
    @MainActor static func main(){
        // A separate ordinary UI target, with no Cua/authorization/input engine.
        let app=NSApplication.shared;app.setActivationPolicy(.accessory)
        let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let panel=FixturePanel(contentRect:NSRect(x:80,y:80,width:340,height:140),styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.title="@@stem@@ owned fixture target";panel.hidesOnDeactivate=false;panel.becomesKeyOnlyIfNeeded=true
        let label=NSTextField(labelWithString:"Count: 0");label.frame=NSRect(x:20,y:80,width:290,height:25)
        let actions=ReceiverActions(label,root)
        let button=NSButton(title:"Cua fixture button",target:actions,action:#selector(ReceiverActions.pressed(_:)))
        button.frame=NSRect(x:20,y:25,width:290,height:30)
        panel.contentView?.addSubview(label);panel.contentView?.addSubview(button);panel.orderFrontRegardless()
        actions.save(["count":0],file:"receiver-state.json")
        actions.save(["pid":ProcessInfo.processInfo.processIdentifier,"window_id":panel.windowNumber],file:"receiver-ready.json")
        let start=Date()
        let timer=Timer.scheduledTimer(withTimeInterval:0.1,repeats:true){_ in
            if FileManager.default.fileExists(atPath:root.appendingPathComponent("stop-receiver").path) || Date().timeIntervalSince(start)>90{app.terminate(nil)}
        }
        withExtendedLifetime((actions,timer)){app.run()}
    }
}
