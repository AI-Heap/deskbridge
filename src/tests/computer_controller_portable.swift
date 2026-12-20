// Platform stand-ins only. The runner appends the UNCHANGED production
// DesktopDriver protocols and ComputerUseController below this prelude.
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if !canImport(CoreGraphics)
typealias CGDirectDisplayID = UInt32
func CGMainDisplayID() -> UInt32 { 1 }
func CGDisplayBounds(_ id: UInt32) -> CGRect { CGRect(x:0,y:0,width:1920,height:1080) }
func CGGetActiveDisplayList(_ count: UInt32, _ displays: UnsafeMutablePointer<UInt32>?, _ total: UnsafeMutablePointer<UInt32>?) {
    total?.pointee=1; if count > 0 { displays?.pointee=1 }
}
#endif
final class NSWorkspace { static let shared = NSWorkspace(); var accessibilityDisplayShouldReduceMotion = true }
enum AgentError: Error, LocalizedError { case message(String); var errorDescription:String? {if case let .message(s)=self{return s};return nil} }
@MainActor final class NativeDesktopDriver: DesktopDriver {
    var accessibility=true,screenCapture=false,independentMouseAvailable=true
    var stopHandler:(()->Void)?
    var events=[String](),point=CGPoint.zero,index=0
    func observationTarget() throws -> [String:Any] { ["pid":1,"window_id":2,"process_start":3] }
    func pointer()->CGPoint {point}
    func focusedPoint()->CGPoint? {nil}
    func presentPointer(_ p:CGPoint){point=p}
    func move(_ p:CGPoint,dragging:Bool)throws{point=p;events.append("move")}
    func mouse(_ p:CGPoint,down:Bool,right:Bool,count:Int)throws{events.append(down ? "down":"up")}
    func type(_ text:String)throws{events.append("type:"+text)}
    func key(_ key:String)throws{events.append("key:"+key)}
    func scroll(_ lines:Int32)throws{events.append("scroll")}
    func focus(_ app:String)throws{events.append("focus")}
    func inspect(_ app:String?,limit:Int)throws->[String:Any]{index+=1;return ["pid":1,"app":"Fixture","window_identity":"2","tree":["role":"AXButton","title":"ready","ref":"@\(index):e1"]]}
    func pointForRef(_ ref:String)throws->CGPoint{point}
    func pressRef(_ ref:String)throws{events.append("press")}
    func capture(_ display:CGDirectDisplayID,width:Int)async throws->[String:Any]{throw AgentError.message("capture forbidden")}
    func cancelInput(){events.append("clear")}
}
@MainActor final class AgentCursorOverlay: CursorPresentation {
    var visible=false
    func setStopHandler(_ handler:@escaping ()->Void){}
    func show(){visible=true}
    func place(_ point:CGPoint,activity:String){}
    func pulse(){}
    func hide(){visible=false}
}

@main struct ControllerChecks {
    @MainActor static func main() async throws {
        var count=0
        func expect(_ ok:Bool,_ message:String){count+=1;if !ok{fatalError(message)}}
        let trajectory = (0...100).map { ComputerUseController.interpolated(.zero, CGPoint(x:100,y:50), Double($0)/100) }
        expect(trajectory.first == .zero && trajectory.last == CGPoint(x:100,y:50) && zip(trajectory,trajectory.dropFirst()).allSatisfy { $0.x <= $1.x && $0.y <= $1.y }, "Cua minimum-jerk parity endpoints and monotonic path")
        expect(abs(trajectory[25].x-10.3515625)<0.00001 && ComputerUseController.interpolated(.zero,CGPoint(x:100,y:50),-1) == .zero, "upstream min_jerk golden sample and clamp")
        let driver=NativeDesktopDriver(),overlay=AgentCursorOverlay()
        let controller=ComputerUseController(driver:driver,overlay:overlay);controller.guiAvailable=true
        let start:[String:Any]=["op":"computer_start","app":"Fixture","reason":"test","alternatives_checked":true]
        var unknown=start;unknown["engine"]="cua"
        do{_=try await controller.execute(unknown);fatalError("unknown engine") }catch{}
        expect(driver.events.isEmpty,"no silent Cua input fallback")
        var invalidWindow=start;invalidWindow["window_id"]=true
        do{_=try await controller.execute(invalidWindow);fatalError("boolean window identity") }catch{}
        var exactWindow=start;exactWindow["window_id"]=42
        do{_=try await controller.execute(exactWindow);fatalError("unsupported exact binding") }catch{}
        expect(driver.events.isEmpty,"invalid or unsupported window binding never falls back to focus")
        let opened=try await controller.execute(start),id=opened["session"] as! String
        let batch=try await controller.execute(["op":"computer_run_steps","session":id,"steps":[
            ["action":"inspect"],["action":"assert","path":["tree","title"],"equals":"ready"],["action":"type","text":"Привет"]]])
        expect(batch["ok"] as? Bool == true && driver.events.contains("type:Привет"),"production controller dispatches chain")
        expect(controller.sessionID==id && overlay.visible,"chain retains whole-task session")
        let full=try await controller.execute(["op":"computer_observe","session":id])
        let delta=try await controller.execute(["op":"computer_observe","session":id,"since":full["snapshot_id"]!])
        expect((delta["changed"] as? [String:Any])?.isEmpty == true,"production compact since")
        let failed=try await controller.execute(["op":"computer_run_steps","session":id,"steps":[
            ["action":"inspect"],["action":"assert","path":["tree","title"],"equals":"wrong"],["action":"type","text":"bad"]]])
        expect(failed["ok"] as? Bool == false && !driver.events.contains("type:bad"),"production stops on mismatch")
        let before=driver.events
        do{_=try await controller.execute(["op":"computer_cua_observe","session":id]);fatalError("no Cua library") }catch{}
        expect(driver.events==before,"missing Cua refuses without native fallback")
        let timed=try await controller.execute(["op":"computer_run_steps","session":id,"timeout_seconds":0.1,"steps":[["action":"wait","seconds":0.3],["action":"type","text":"late"]]])
        expect(timed["ok"] as? Bool == false && !driver.events.contains("type:late"),"deadline inside native wait")
        let pending=Task { @MainActor in try await controller.execute(["op":"computer_run_steps","session":id,"steps":[["action":"wait","seconds":0.3],["action":"type","text":"after-stop"]]]) }
        try await Task.sleep(nanoseconds:20_000_000)
        do{_=try await controller.execute(["op":"computer_type","session":id,"text":"concurrent"]);fatalError("busy input") }catch{}
        _=try await controller.execute(["op":"computer_stop","session":id])
        let stopped=try await pending.value
        expect(stopped["ok"] as? Bool == false && controller.sessionID==nil && !overlay.visible,"Stop clears busy chain")
        expect(!driver.events.contains("type:after-stop") && !driver.events.contains("type:concurrent"),"one executor; no input after Stop")
        let browser=try controller.startBrowser(app:"Fixture",reason:"browser"),browserID=browser["session"] as! String
        do{_=try await controller.execute(["op":"computer_run_steps","session":browserID,"steps":[["action":"type","text":"browser-leak"]]]);fatalError("scope leak") }catch{}
        expect(!overlay.visible && !driver.events.contains("type:browser-leak"),"browser authority cannot use desktop chains")
        _=try await controller.execute(["op":"computer_stop","session":browserID])
        let eventsBeforeBrowsers=driver.events
        var ended=Set<String>()
        for number in 1...4 {
            let sid="browser-\(number)"
            try controller.addBrowserAuthority(sid) {ended.insert(sid);controller.removeBrowserAuthority(sid)}
        }
        expect(controller.browserAuthorityCount==4 && controller.sessionID==nil && !overlay.visible,"four browser authorities do not bind desktop or show overlay")
        do{try controller.addBrowserAuthority("fifth") {};fatalError("fifth browser authority") }catch{}
        do{_=try await controller.execute(start);fatalError("desktop must stay exclusive") }catch{}
        do{_=try await controller.execute(["op":"computer_type","session":"browser-2","text":"browser-leak"]);fatalError("independent browser authority leaked screen input") }catch{}
        let status=try await controller.execute(["op":"computer_status"])
        expect(status["scope"] as? String=="browser" && (status["browser_sessions"] as? [String])?.count==4,"browser authorities exposed in native status")
        _=try await controller.execute(["op":"computer_stop","session":"browser-1"])
        expect(ended==Set(["browser-1"]) && controller.browserAuthorityCount==3,"scoped browser Stop preserves siblings")
        controller.stop()
        expect(ended.count==4 && controller.browserAuthorityCount==0,"owner StopAll revokes all browser authorities")
        expect(driver.events==eventsBeforeBrowsers,"browser authority lifecycle never binds or clears desktop input")
        print("PASS: \(count) production-controller assertions with platform stubs (not macOS acceptance)")
    }
}
