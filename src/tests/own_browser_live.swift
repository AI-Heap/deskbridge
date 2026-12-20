import AppKit
import Darwin

// Separate signed project app: no production startup, login setup, pairing,
// preferences, native registration or owner browser-profile changes.
final class ConnectionManager {func load() throws -> AgentConfig? {throw AgentError.message("fixture_pairing_forbidden")}}
let project=Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let run=Bundle.main.object(forInfoDictionaryKey:"@@stem@@OwnFixtureRun") as? String ?? "a1"
let root=project.appendingPathComponent(".build/own-ext-"+run)
OwnBrowserWire.fixtureRoot=root.appendingPathComponent("ipc")
let mixed=Bundle.main.object(forInfoDictionaryKey:"@@stem@@OwnFixtureMixed") as? Bool == true
if mixed{OwnBrowserWire.fixtureApplications["yandex"]=project.appendingPathComponent(".build/yandex-check/Yandex.app")}
if CommandLine.arguments.contains("--own-browser-native") {exit(OwnBrowserNativeHost.run(CommandLine.arguments))}

func createReceipt(_ name:String,_ value:[String:Any]) throws {
    let path=root.appendingPathComponent(name+".json")
    let fd=open(path.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
    guard fd>=0 else{throw AgentError.message("existing_receipt_no_replay")}
    let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true);try f.write(contentsOf:jsonData(value));try f.synchronize();try f.close()
}
@MainActor func waitUntil(_ end:Date,_ test:() async throws -> Bool) async throws {
    while Date()<end {if try await test(){return};try await Task.sleep(nanoseconds:100_000_000)}
    throw AgentError.message("fixture_wait_timeout")
}
let app=NSApplication.shared
app.setActivationPolicy(.accessory)
Task{@MainActor in
    let computer=ComputerUseController(driver:NativeDesktopDriver(),overlay:AgentCursorOverlay())
    computer.guiAvailable=true
    let broker=OwnBrowserBroker(computer:computer)
    var browsers:[Process]=[],receipt:[String:Any]=[:],created=false
    do {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try createReceipt("pending",["pid":getpid(),"scope":"signed fixture / isolated Chrome profiles"]);created=true
        guard computer.driver.accessibility else{throw AgentError.message("existing_ax_grant_required_no_prompt")}
        try broker.start()
        let source=Bundle.main.resourceURL!.appendingPathComponent("browser-extension")
        for number in 1...2 {
            let name=mixed && number==2 ? "yandex":"chrome"
            let profile=root.appendingPathComponent("chrome\(number)")
            let registration=profile.appendingPathComponent("NativeMessagingHosts")
            try FileManager.default.createDirectory(at:registration,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let host=root.appendingPathComponent("host\(number).sh")
            let script="#!/bin/sh\nexec "+BrowserBootstrap.quote(Bundle.main.executablePath!)+" --own-browser-native "+name+" \"$@\" 2>>"+BrowserBootstrap.quote(root.appendingPathComponent("native\(number).log").path)+"\n"
            try BrowserBootstrap.write(Data(script.utf8),to:host,mode:0o700)
            try BrowserBootstrap.write(jsonData(["name":OwnBrowserWire.host,"description":"@@stem@@ signed project fixture","type":"stdio","path":host.path,"allowed_origins":[OwnBrowserWire.origin]]),to:registration.appendingPathComponent(OwnBrowserWire.host+".json"))
            let browser=Process()
            browser.executableURL=name=="chrome" ? URL(fileURLWithPath:"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"):OwnBrowserWire.fixtureApplications["yandex"]!.appendingPathComponent("Contents/MacOS/Yandex")
            browser.arguments=["--headless=new","--no-first-run","--no-default-browser-check","--disable-background-networking","--enable-unsafe-extension-debugging","--remote-debugging-port=0","--user-data-dir="+profile.path,"about:blank"]
            if name=="yandex"{browser.arguments!.append("--load-extension="+source.path)}
            browser.standardInput=FileHandle.nullDevice
            let log=root.appendingPathComponent("chrome\(number).log");FileManager.default.createFile(atPath:log.path,contents:nil,attributes:[.posixPermissions:0o600])
            let output=try FileHandle(forWritingTo:log);browser.standardOutput=output;browser.standardError=output
            try browser.run();browsers.append(browser)
            let portFile=profile.appendingPathComponent("DevToolsActivePort")
            try await waitUntil(Date().addingTimeInterval(12)){FileManager.default.fileExists(atPath:portFile.path)}
            let lines=try String(contentsOf:portFile,encoding:.utf8).split(separator:"\n").map(String.init)
            guard lines.count>=2,UInt16(lines[0]) != nil,lines[1].hasPrefix("/devtools/browser/") else{throw AgentError.message("fixture_cdp_endpoint")}
            let ws=URLSession.shared.webSocketTask(with:URL(string:"ws://127.0.0.1:"+lines[0]+lines[1])!);ws.resume()
            try await ws.send(.string(String(data:jsonData(["id":1,"method":"Extensions.loadUnpacked","params":["path":source.path]]),encoding:.utf8)!))
            let response=try await ws.receive();ws.cancel(with:.goingAway,reason:nil)
            guard case .string(let text)=response else{throw AgentError.message("fixture_extension_load")}
            let loaded=try dictionary(Data(text.utf8))
            if name=="chrome" {guard let result=loaded["result"] as? [String:Any],result["id"] as? String==OwnBrowserWire.extensionID else{throw AgentError.message("fixture_extension_load")}}
            receipt["load-"+name]=loaded
        }
        try await waitUntil(Date().addingTimeInterval(35)) {
            let status=try await broker.execute(["op":"browser_extension_status"])
            return (status["connections"] as? [[String:Any]])?.count==2
        }
        let status=try await broker.execute(["op":"browser_extension_status"])
        let connections=status["connections"] as! [[String:Any]]
        receipt["connections"]=connections
        if mixed {guard Set(connections.compactMap{$0["browser"] as? String})==Set(["chrome","yandex"]) else{throw AgentError.message("mixed_browser_identity")}}
        guard Set(connections.compactMap{$0["instance"] as? String}).count==2 else{throw AgentError.message("profile_identity_collision")}
        let plan=try dictionary(Data(contentsOf:Bundle.main.resourceURL!.appendingPathComponent("iana-browser-plan.json")))
        var results:[[String:Any]]=[]
        for connection in connections {
            let result=try await broker.execute(["op":"browser_extension_goal","connection":connection["connection"]!,"plan":plan])
            results.append(result)
            receipt["goals"]=results
            guard result["ok"] as? Bool==true,result["cleanupComplete"] as? Bool==true,result["preservedOwnerTargets"] as? Bool==true else{throw AgentError.message("fixture_real_goal_failed")}
        }
        receipt["goals"]=results
        let selected=connections[0]["connection"] as! String
        let opened=try await broker.execute(["op":"browser_extension_start","connection":selected])
        let session=opened["session"] as! String
        let presentation=try await computer.execute(["op":"computer_status"])
        guard presentation["scope"] as? String=="browser",presentation["screen_overlay"] as? Bool==false,NSApp.windows.filter({$0.isVisible}).isEmpty else{throw AgentError.message("browser_must_not_show_desktop_overlay")}
        receipt["browserScopeWithoutDesktopWindows"]=true
        var desktopRejected=false
        do{_=try await computer.execute(["op":"computer_key","session":session,"key":"escape"])}catch{desktopRejected=true}
        guard desktopRejected else{throw AgentError.message("browser_scope_accepted_desktop_key")}
        func command(_ body:[String:Any]) async throws -> [String:Any] {
            let result=try await broker.execute(["op":"browser_extension_command","connection":selected,"session":session,"command":body])
            guard result["ok"] as? Bool==true else{throw AgentError.message("fixture_generic_command_failed")}
            return result
        }
        let newTab=try await command(["op":"createTab","url":"https://www.iana.org/domains"])
        let tabID=newTab["tabId"] as! Int
        _=try await command(["op":"attach","tabId":tabID])
        let form="""
        (()=>{const f=document.createElement('form');f.style='position:fixed;left:20px;top:20px;background:white;padding:20px;z-index:2147483647';const i=document.createElement('input');i.id='@@lower@@-fixture-input';const b=document.createElement('button');b.textContent='Проверить';b.id='@@lower@@-fixture-button';const o=document.createElement('output');o.id='@@lower@@-fixture-output';f.append(i,b,o);f.onsubmit=e=>{e.preventDefault();o.value=i.value};document.body.replaceChildren(f);i.focus();return true})()
        """
        _=try await command(["op":"cdp","tabId":tabID,"method":"Runtime.evaluate","params":["expression":form,"returnByValue":true]])
        let text="@@short@@ — 123"
        _=try await command(["op":"cdp","tabId":tabID,"method":"Input.insertText","params":["text":text]])
        let observation=try await command(["op":"cdp","tabId":tabID,"method":"Runtime.evaluate","params":["expression":"(()=>{const r=document.getElementById('@@lower@@-fixture-button').getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2,value:document.getElementById('@@lower@@-fixture-input').value}})()","returnByValue":true]])
        let value=((observation["result"] as? [String:Any])?["result"] as? [String:Any])?["value"] as? [String:Any]
        guard value?["value"] as? String==text,let x=value?["x"] as? Double,let y=value?["y"] as? Double else{throw AgentError.message("fixture_exact_typing_mismatch")}
        for type in ["mousePressed","mouseReleased"] {
            _=try await command(["op":"cdp","tabId":tabID,"method":"Input.dispatchMouseEvent","params":["type":type,"x":x,"y":y,"button":"left","clickCount":1]])
        }
        let verified=try await command(["op":"cdp","tabId":tabID,"method":"Runtime.evaluate","params":["expression":"document.getElementById('@@lower@@-fixture-output').value","returnByValue":true]])
        guard ((verified["result"] as? [String:Any])?["result"] as? [String:Any])?["value"] as? String==text else{throw AgentError.message("fixture_form_click_mismatch")}
        receipt["realFormTypingAndClick"]=true
        Task{@MainActor in try? await Task.sleep(nanoseconds:100_000_000);computer.stop()}
        let cancelled=try await broker.execute(["op":"browser_extension_command","connection":selected,"session":session,"command":["op":"cdp","tabId":tabID,"method":"Runtime.evaluate","params":["expression":"new Promise(r=>setTimeout(()=>r('read-only-done'),1500))","awaitPromise":true,"returnByValue":true]]])
        receipt["cancelled"]=cancelled
        var lateRejected=false
        do{_=try await broker.execute(["op":"browser_extension_command","connection":selected,"session":session,"command":["op":"cdp","tabId":tabID,"method":"Input.insertText","params":["text":"MUST_NOT_RUN"]]])}
        catch{lateRejected=true}
        receipt["lateInputRejected"]=lateRejected
        guard cancelled["ok"] as? Bool==false,cancelled["unknownOutcome"] as? Bool==true,lateRejected else{throw AgentError.message("fixture_stop_failed")}
        let beforeReconnect=try await broker.execute(["op":"browser_extension_status"])
        broker.stop();try broker.start()
        try await waitUntil(Date().addingTimeInterval(40)) {
            let status=try await broker.execute(["op":"browser_extension_status"])
            return (status["connections"] as? [[String:Any]])?.count==2
        }
        let reconnected=try await broker.execute(["op":"browser_extension_status"])
        let renewed=reconnected["connections"] as! [[String:Any]]
        let oldIds=Set(connections.compactMap{$0["connection"] as? String})
        guard Set(renewed.compactMap{$0["instance"] as? String})==Set(connections.compactMap{$0["instance"] as? String}),
              oldIds.isDisjoint(with:Set(renewed.compactMap{$0["connection"] as? String})),
              reconnected["commandsDispatched"] as? Int==beforeReconnect["commandsDispatched"] as? Int,
              computer.sessionID==nil else{throw AgentError.message("fixture_reconnect_or_replay_failed")}
        receipt["automaticReconnectWithoutCommandReplay"]=true
        receipt["renewedConnections"]=renewed
        receipt["after"]=try await computer.execute(["op":"computer_status"])
        receipt["ok"]=computer.sessionID==nil
    }catch{receipt["ok"]=false;receipt["error"]=String(describing:error).prefix(300).description;receipt["status"]=(try? await broker.execute(["op":"browser_extension_status"])) ?? [:]}
    computer.stop();broker.stop()
    receipt["browserPids"]=browsers.map{$0.processIdentifier}
    for browser in browsers where browser.isRunning {browser.terminate()}
    receipt["fixtureBrowsersStopped"]=true
    if created {try? createReceipt("result",receipt)}
    app.terminate(nil)
}
app.run()
