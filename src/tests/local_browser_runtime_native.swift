import AppKit
import Foundation

final class ConnectionManager {func load() throws -> AgentConfig? {fatalError("Fixture must never read Keychain")}}

func expect(_ condition: @autoclosure () -> Bool, _ text:String) {if !condition(){fatalError(text)}}
@MainActor final class FakeDesktop: DesktopDriver {
    var accessibility=false,screenCapture=false
    var stopHandler:(()->Void)?
    var position=CGPoint(x:10,y:10)
    var events:[String]=[]
    var onMouseDown:(()->Void)?
    var focusPoint: CGPoint?
    var onKey: (() -> Void)?
    var onPresentation: (() -> Void)?
    var typedAt: CGPoint?
    let observation=ProcessTargetInput()
    func pointer()->CGPoint{position}
    func focusedPoint()->CGPoint?{focusPoint}
    func presentPointer(_ point:CGPoint){position=point;onPresentation?()}
    func move(_ p:CGPoint,dragging:Bool)throws{try observation.requireObservation();position=p;events.append(dragging ? "drag":"move")}
    func mouse(_ p:CGPoint,down:Bool,right:Bool,count:Int){events.append(down ? "down":"up");if down{onMouseDown?()}}
    func type(_ text:String)throws{try observation.requireObservation();typedAt=position;events.append("type:"+text)}
    func key(_ key:String)throws{try observation.requireObservation();events.append("key:"+key);onKey?()}
    func scroll(_ lines:Int32){events.append("scroll")}
    func focus(_ app:String)throws{events.append("focus:"+app)}
    func inspect(_ app:String?,limit:Int)throws->[String:Any]{observation.didObserve();return ["app":"Fixture","tree":["role":"AXButton","ref":"@fixture:e1","title":"Тестовая кнопка"]]}
    func pointForRef(_ ref:String)throws->CGPoint{guard ref=="@fixture:e1" else{throw AgentError.message("stale")};return CGPoint(x:100,y:100)}
    func pressRef(_ ref:String)throws{events.append("press:"+ref)}
    func capture(_ display:CGDirectDisplayID,width:Int)async throws->[String:Any]{["image_base64":Data("fixture-not-a-real-screen".utf8).base64EncodedString(),"image_width":width,"discard_after_ack":true]}
}
@MainActor final class FakeOverlay:CursorPresentation {
    var visible=false,activity="",pulses=0
    var position=CGPoint.zero
    var placements:[CGPoint]=[]
    var onStop:(()->Void)?
    func setStopHandler(_ handler:@escaping ()->Void){onStop=handler}
    func show(){visible=true}
    func place(_ point:CGPoint,activity:String){self.activity=activity;position=point;placements.append(point)}
    func pulse(){pulses+=1}
    func hide(){visible=false}
}
// No real defaults/TCC/native host/Chrome: injected memory preferences, fake UI,
// isolated project state and the existing official standalone relay only.
final class MemoryPreferences: BrowserRuntimePreferences {
    var values:[String:Any]=[:]
    func object(forKey key:String)->Any?{values[key]}
    func bool(forKey key:String)->Bool{values[key] as? Bool ?? false}
    func string(forKey key:String)->String?{values[key] as? String}
    func set(_ value:Any?,forKey key:String){values[key]=value}
    func removeObject(forKey key:String){values.removeValue(forKey:key)}
}
setbuf(stdout,nil)
let app=NSApplication.shared;app.setActivationPolicy(.accessory)
let root=URL(fileURLWithPath:CommandLine.arguments[1]),source=URL(fileURLWithPath:CommandLine.arguments[2]),port=UInt16(CommandLine.arguments[3])!
try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:root.path)
Task { @MainActor in
    var runtime:LocalBrowserRuntime?
    do {
        let preferences=MemoryPreferences(),desktop=FakeDesktop(),overlay=FakeOverlay()
        desktop.accessibility=true
        let computer=ComputerUseController(driver:desktop,overlay:overlay);computer.guiAvailable=true
        let fixtureResources=root.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at:fixtureResources,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let marker=root.appendingPathComponent("started"),late=root.appendingPathComponent("late")
        let script="""
        import fs from 'node:fs';
        if(process.argv[2]==='--probe') {await import(\(String(reflecting:source.appendingPathComponent("runner.mjs").absoluteString)));}
        else {for await(const chunk of process.stdin){};console.log(JSON.stringify({progress:{phase:'created',targetId:'owned-fixture'}}));fs.writeFileSync(\(String(reflecting:marker.path)), 'started',{mode:0o600});setTimeout(()=>{fs.writeFileSync(\(String(reflecting:late.path)),'bad',{mode:0o600});console.log('{"ok":true}')},10000);}
        """
        try Data(script.utf8).write(to:fixtureResources.appendingPathComponent("runner.mjs"))
        let config=AgentConfig(device_id:"public-fixture",token:"not-a-browser-key",endpoints:["https://fixture.invalid"],workspace:root.path,allowed_roots:[root.path],tunnel_hosts:[],state_dir:root.path)
        var rebinds:[Bool]=[],relayProcesses:[Process]=[]
        let manager=LocalBrowserRuntime(config:config,ports:[24789],defaults:preferences,resources:fixtureResources,relayPort:port,computer:computer,makeRelay:{let process=Process();relayProcesses.append(process);return process},rebind:{rebinds.append($0 != nil)},report:{print($0)})
        runtime=manager
        let before=try await manager.execute(["op":"browser_local_status"])
        expect(before["enabled"] as? Bool == false && !FileManager.default.fileExists(atPath:root.appendingPathComponent("local-browser").path),"Default must remain inert")
        let enabled=try await manager.execute(["op":"browser_local_setup","enable":true])
        expect(enabled["relayAuthenticated"] as? Bool == true && rebinds == [true],"Explicit isolated setup must authenticate official relay and rebind")
        let keyFile=root.appendingPathComponent("local-browser/credentials/browser-extension-relay.secret")
        let key=try BrowserBootstrap.ownedFile(keyFile,limit:128)
        expect(key.count==64,"Own scoped key must be32hex bytes")
        print("PASS native isolated opt-in: private files + official Bun relay v2 proof; no browser/nativehost/defaults")
        kill(relayProcesses[0].processIdentifier,SIGKILL)
        for _ in 0..<150 {if relayProcesses.count==2 && relayProcesses[1].isRunning,let state=try? await manager.execute(["op":"browser_local_status"]),state["error"] as? String == "" {break};try await Task.sleep(nanoseconds:50_000_000)}
        expect(relayProcesses.count==2 && relayProcesses[1].isRunning,"Owned relay must recover after loss without command replay")
        print("PASS owned relay watchdog restart; parent0755 allowed, child private")
        let task=Task { @MainActor in try await manager.execute(["op":"browser_goal","plan":["timeoutMs":30000]]) }
        for _ in 0..<100 {if FileManager.default.fileExists(atPath:marker.path){break};try await Task.sleep(nanoseconds:20_000_000)}
        expect(FileManager.default.fileExists(atPath:marker.path) && !overlay.visible && computer.scope == .browser,"Owned browser child must run without desktop overlay")
        computer.stop()
        let interrupted=try await task.value
        let cancelled=interrupted["unknownOutcome"] as? Bool == true && interrupted["createdTarget"] as? String == "owned-fixture"
        expect(cancelled && !overlay.visible && computer.sessionID==nil && !FileManager.default.fileExists(atPath:late.path),"Explicit Stop must kill own child and forbid delayed action")
        let disabled=try await manager.execute(["op":"browser_local_setup","enable":false])
        expect(disabled["enabled"] as? Bool == false && rebinds == [true,false],"Only explicit disable selects cloud")
        let retainedKey=try BrowserBootstrap.ownedFile(keyFile,limit:128)
        expect(retainedKey==key,"No key rotation/reset")
        print("PASS native Stop kills owned goal, joins promptly, no late action; explicit disable only, scoped key preserved")
        manager.stop();exit(0)
    }catch{runtime?.stop();fputs("Local runtime fixture failed: \(error)\n",stderr);exit(1)}
}
app.run()
