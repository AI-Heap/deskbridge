import AppKit
import Foundation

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
let app=NSApplication.shared;app.setActivationPolicy(.accessory)
let directory=URL(fileURLWithPath:CommandLine.arguments[1]);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
Task { @MainActor in
    do {
        // Exercise the production invalidation gate without AX/TCC or owner input.
        let nativeInput=ProcessTargetInput()
        try nativeInput.requireObservation()
        nativeInput.invalidateObservation()
        expect(nativeInput.observationRequired,"Physical interference must mark stale input")
        do { try nativeInput.requireObservation();fatalError("Stale coordinates/keyboard must be blocked") } catch {}
        nativeInput.didObserve();try nativeInput.requireObservation()
        expect(!nativeInput.observationRequired,"Fresh inspection revalidates the same input session")
        let unicodeFixture=String(repeating:"a",count:15)+"🙂"+String(repeating:"б",count:40)
        let chunks=NativeDesktopDriver.textChunks(unicodeFixture)
        expect(chunks.flatMap{$0}==Array(unicodeFixture.utf16) && chunks.allSatisfy{$0.count<=16} && chunks[0].count==15,"Unicode input chunks must preserve emoji and long text without CGEvent truncation")
        let desktop=FakeDesktop(),overlay=FakeOverlay()
        let computer=ComputerUseController(driver:desktop,overlay:overlay)
        let start:[String:Any]=["op":"computer_start","app":"Fixture","reason":"Need to test the graphical fixture after checking CLI and API alternatives","alternatives_checked":true]
        do{_=try await computer.execute(start);fatalError("No GUI must refuse")}catch{}
        computer.guiAvailable=true
        var permission="";computer.onPermissionsNeeded={permission=$0}
        do{_=try await computer.execute(start);fatalError("Missing AX must refuse")}catch{}
        expect(permission=="accessibility" && !overlay.visible,"No overlay or actions without Accessibility")
        let browser=try computer.startBrowser(app:"Fixture",reason:"Browser-only fixture")
        let browserID=browser["session"] as! String
        expect(computer.scope == .browser && !overlay.visible && overlay.placements.isEmpty && desktop.events.isEmpty,"Browser authority must never show a cursor/fringe or focus desktop, even without AX")
        var cancelled=false
        for op in ["computer_inspect","computer_screenshot","computer_move","computer_click","computer_drag","computer_type","computer_key","computer_scroll"] {
            do{_=try await computer.execute(["op":op,"session":browserID,"text":"blocked","x":10.0,"y":10.0]);fatalError("Browser authority must reject all desktop operations")}catch{}
        }
        expect(desktop.events.isEmpty && !overlay.visible && overlay.placements.isEmpty,"Rejected browser desktop operations must have no input or presentation")
        _=try computer.registerOwnedWork(session:browserID){cancelled=true}
        _=try await computer.execute(["op":"computer_stop","session":browserID])
        expect(cancelled && computer.sessionID==nil && computer.scope==nil && !overlay.visible,"Explicit Stop must cancel browser-owned work and clear authority")
        do{try computer.checkOwnedWork(session:browserID);fatalError("Late browser work must be rejected")}catch{}
        desktop.accessibility=true
        let textOnly=try await computer.execute(start)
        let textOnlyID=textOnly["session"] as! String
        expect(overlay.visible && textOnly["screen_capture"] as? Bool == false,"AX-only session must not require screen permission")
        _=try await computer.execute(["op":"computer_inspect","session":textOnlyID])
        do{_=try await computer.execute(["op":"computer_screenshot","session":textOnlyID]);fatalError("Missing screen permission must refuse capture")}catch{}
        expect(overlay.visible && computer.sessionID==textOnlyID,"Denied screenshot must not end a valid AX-only session")
        _=try await computer.execute(["op":"computer_stop","session":textOnlyID])
        // A native control invokes the same local cancellation callback; no server round-trip.
        let bar=SessionControlBar(frame:NSRect(x:0,y:0,width:530,height:72))
        bar.onStop={overlay.onStop?()}
        let local=try await computer.execute(start)
        expect(local["stop_key"] == nil && local["stop_control"] as? String == "button","Start must advertise the actual Stop button, never Escape")
        let ignored=NSEvent.mouseEvent(with:.leftMouseDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        let cover=SessionDockCoverView(frame:NSRect(x:0,y:0,width:100,height:104))
        bar.mouseDown(with:ignored);bar.rightMouseDown(with:ignored);bar.otherMouseDown(with:ignored);bar.scrollWheel(with:ignored)
        cover.mouseDown(with:ignored);cover.rightMouseDown(with:ignored);cover.otherMouseDown(with:ignored);cover.scrollWheel(with:ignored)
        _=try await computer.execute(["op":"computer_key","session":local["session"]!,"key":"escape"])
        expect(computer.sessionID == local["session"] as? String && overlay.visible,"Rail input and Escape must not cancel the session")
        bar.stopButton.performClick(nil)
        expect(computer.sessionID==nil && !overlay.visible && desktop.stopHandler==nil,"Local stop button must synchronously clear the session and all presentation")
        let countAfterStop=desktop.events.count
        do{_=try await computer.execute(["op":"computer_type","session":local["session"]!,"text":"late"]);fatalError("Local stop must reject queued input")}catch{}
        expect(desktop.events.count==countAfterStop,"Queued input cannot execute after local cancellation")
        desktop.screenCapture=true
        do{_=try await computer.execute(["op":"computer_start"]);fatalError("GUI rationale is required")}catch{}
        let opened=try await computer.execute(start);let id=opened["session"] as! String
        expect(overlay.visible && desktop.stopHandler != nil,"Start has a visible cursor and local stop")
        desktop.observation.invalidateObservation()
        let beforeInvalidated=desktop.events.count
        do { _=try await computer.execute(["op":"computer_type","session":id,"text":"stale"]);fatalError("Invalidated keyboard target must reject input") } catch {}
        do { _=try await computer.execute(["op":"computer_click","session":id,"x":100.0,"y":100.0]);fatalError("Invalidated numeric target must reject input") } catch {}
        expect(computer.sessionID==id && overlay.visible && desktop.events.count==beforeInvalidated,"Interference blocks stale input without ending/hiding the session")
        _=try await computer.execute(["op":"computer_inspect","session":id])
        _=try await computer.execute(["op":"computer_type","session":id,"text":"reobserved"])
        expect(computer.sessionID==id && desktop.events.last=="type:reobserved","Fresh inspect recovers the same session")
        do{_=try await computer.execute(["op":"computer_type","session":"wrong","text":"bad"]);fatalError("Wrong session must refuse")}catch{}
        expect(!desktop.events.contains("type:bad"),"Wrong session cannot type")
        _=try await computer.execute(["op":"computer_inspect","session":id])
        _=try await computer.execute(["op":"computer_click","session":id,"ref":"@fixture:e1"])
        expect(desktop.events.contains("press:@fixture:e1") && overlay.pulses==1,"AX action remains visibly animated")
        let beforeTyping=desktop.events.count
        desktop.focusPoint=CGPoint(x:420,y:310)
        _=try await computer.execute(["op":"computer_type","session":id,"text":"Привет"])
        expect(desktop.typedAt==desktop.focusPoint && overlay.position==desktop.focusPoint,"Typing cursor must reach the actual focused field before text delivery")
        expect(Array(desktop.events.dropFirst(beforeTyping))==["type:Привет"],"Following focus is presentation-only: no hover, click or global mouse event")
        desktop.onKey={desktop.focusPoint=CGPoint(x:500,y:380)}
        let beforeTab=desktop.events.count
        _=try await computer.execute(["op":"computer_key","session":id,"key":"tab"])
        expect(overlay.position==CGPoint(x:500,y:380) && Array(desktop.events.dropFirst(beforeTab))==["key:tab"],"Tab must visually follow the new focus without a synthetic click")
        desktop.onKey=nil;desktop.focusPoint=nil
        let retained=overlay.position
        _=try await computer.execute(["op":"computer_type","session":id,"text":"no-geometry"])
        expect(overlay.position==retained,"Unavailable focus geometry must not invent a pointer target")
        _=try await computer.execute(["op":"computer_key","session":id,"key":"cmd+a"])
        let shot=try await computer.execute(["op":"computer_screenshot","session":id,"width":99999])
        expect(shot["image_width"] as? Int==1600,"Bound screenshot size")
        _=try await computer.execute(["op":"computer_stop","session":id])
        expect(!overlay.visible && desktop.stopHandler==nil,"Session stop removes overlay and cancellation callback")
        do{_=try await computer.execute(["op":"computer_type","session":id,"text":"after stop"]);fatalError("Ended session must refuse")}catch{}
        let focusCancel=try await computer.execute(start);let focusCancelID=focusCancel["session"] as! String
        desktop.focusPoint=CGPoint(x:700,y:500)
        desktop.onPresentation={computer.stop()}
        let beforeFocusCancel=desktop.events.count
        do{_=try await computer.execute(["op":"computer_type","session":focusCancelID,"text":"must-not-send"]);fatalError("Focus animation must respect local cancellation")}catch{}
        expect(computer.sessionID==nil && !overlay.visible && desktop.events.count==beforeFocusCancel,"Cancelling a focus animation cannot send pending text")
        desktop.onPresentation=nil;desktop.focusPoint=nil
        let openedAgain=try await computer.execute(start);let next=openedAgain["session"] as! String
        desktop.onMouseDown={computer.stop()}
        do{_=try await computer.execute(["op":"computer_click","session":next,"x":100.0,"y":100.0,"count":2]);fatalError("Cancelled click must stop")}catch{}
        expect(desktop.events.suffix(2)==["down","up"],"Cancellation must release a pressed button without a second click")
        desktop.onMouseDown=nil
        var now=Date();computer.clock={now}
        let thinking=try await computer.execute(start);let thinkingID=thinking["session"] as! String
        expect(overlay.activity=="думаю","Start must visibly think rather than hide the mode")
        now=now.addingTimeInterval(121);computer.expireIfNeeded()
        expect(computer.sessionID==thinkingID && overlay.visible,"A normal reasoning pause must keep cursor and control mode")
        _=try await computer.execute(["op":"computer_think","session":thinkingID,"seconds":900.0])
        now=now.addingTimeInterval(700);computer.expireIfNeeded()
        expect(computer.sessionID==thinkingID && overlay.visible,"An explicit nonblocking thinking lease keeps presentation alive")
        let state=try await computer.execute(["op":"computer_status"])
        expect(state["activity"] as? String == "думаю","Status reports thinking distinctly from completed")
        _=try await computer.execute(["op":"computer_type","session":thinkingID,"text":"resume"])
        expect(desktop.events.last=="type:resume" && overlay.activity=="думаю","Same session resumes and returns to thinking after an action")
        for invalid in [Double.nan,0.0,1801.0] {
            do{_=try await computer.execute(["op":"computer_think","session":thinkingID,"seconds":invalid]);fatalError("Invalid thinking lease must fail")}catch{}
        }
        now=now.addingTimeInterval(901);computer.expireIfNeeded()
        expect(computer.sessionID==nil && !overlay.visible,"An abandoned thinking lease still expires")
        let capped=try await computer.execute(start)
        _=try await computer.execute(["op":"computer_think","session":capped["session"]!,"seconds":1800.0])
        now=now.addingTimeInterval(1700)
        _=try await computer.execute(["op":"computer_think","session":capped["session"]!,"seconds":1800.0])
        now=now.addingTimeInterval(101);computer.expireIfNeeded()
        expect(computer.sessionID==nil && !overlay.visible,"Thinking cannot extend the absolute session lifetime")
        let localThinking=try await computer.execute(start)
        _=try await computer.execute(["op":"computer_think","session":localThinking["session"]!])
        overlay.onStop?()
        expect(computer.sessionID==nil && !overlay.visible,"Local stop remains immediate while thinking")
        do{_=try await computer.execute(["op":"computer_think","session":localThinking["session"]!]);fatalError("Thinking must never revive a stopped session")}catch{}
        _=try await computer.execute(start);desktop.accessibility=false
        do{_=try await computer.execute(["op":"computer_type","session":computer.sessionID!,"text":"bad"]);fatalError("Revoked AX must stop")}catch{}
        expect(!overlay.visible,"Revoking permission stops presentation")
        let end=ComputerUseController.interpolated(.zero,CGPoint(x:100,y:40),1)
        let middle=ComputerUseController.interpolated(.zero,CGPoint(x:100,y:40),0.5)
        expect(end==CGPoint(x:100,y:40) && middle==CGPoint(x:50,y:20),"Motion ends exactly on target")
        let journal=try Journal(directory.appendingPathComponent("journal").path)
        try journal.record("image",state:"completed",result:["image_base64":"fixture","discard_after_ack":true])
        journal.acknowledge("image")
        let saved=journal.get("image")!["result"] as! [String:Any]
        expect(saved["image_base64"]==nil,"Acknowledged image must not fill the local replay journal")
        for screen in [NSRect(x:0,y:0,width:1512,height:982),NSRect(x:-1920,y:100,width:1920,height:1080)] {
            for x in [screen.minX+1,screen.midX,screen.maxX-60,screen.maxX-1] {
                for y in [screen.minY+1,screen.midY,screen.maxY-1] {
                    let point=NSPoint(x:x,y:y),layout=CursorBadgeLayout.make(point:point,screen:screen)
                    let globalLabel=layout.labelFrame.offsetBy(dx:layout.frame.minX,dy:layout.frame.minY)
                    expect(screen.contains(globalLabel) && NSRect(origin:.zero,size:layout.frame.size).contains(layout.labelFrame),"Status label must stay fully on-screen and inside its real panel, including display offsets/corners")
                    expect(NSPoint(x:layout.frame.minX+layout.tip.x,y:layout.frame.minY+layout.tip.y)==point,"Clamping a badge must never displace the true pointer tip")
                    if x==screen.maxX-1 {expect(layout.labelOnLeft && globalLabel.maxX<point.x,"Near the right edge the complete label must flip to the left")}
                }
            }
        }
        for (name,point) in [("center",NSPoint(x:600,y:500)),("right",NSPoint(x:1511,y:500)),("bottom-right",NSPoint(x:1511,y:1))] {
            let layout=CursorBadgeLayout.make(point:point,screen:NSRect(x:0,y:0,width:1512,height:982))
            let badge=CursorBadgeView(frame:NSRect(origin:.zero,size:layout.frame.size));badge.activity="думаю";badge.tip=layout.tip;badge.labelFrame=layout.labelFrame
            let bitmap=badge.bitmapImageRepForCachingDisplay(in:badge.bounds)!,context=NSGraphicsContext(bitmapImageRep:bitmap)!
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
            NSColor(calibratedRed:0.16,green:0.2,blue:0.3,alpha:1).setFill();badge.bounds.fill()
            badge.displayIgnoringOpacity(badge.bounds,in:context);NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using:.png,properties:[:])!.write(to:directory.appendingPathComponent("cursor-layout-\(name).png"))
        }
        for (name,activity) in [("waiting","жду"),("thinking","думаю"),("click","нажимаю")] {
            let badge=CursorBadgeView(frame:NSRect(x:0,y:0,width:128,height:96));badge.activity=activity
            if name=="click"{badge.pulseAt=Date.timeIntervalSinceReferenceDate-0.2}
            if let bitmap=badge.bitmapImageRepForCachingDisplay(in:badge.bounds),let context=NSGraphicsContext(bitmapImageRep:bitmap){
                NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context;NSColor.clear.setFill();badge.bounds.fill(using:.copy);badge.displayIgnoringOpacity(badge.bounds,in:context);NSGraphicsContext.restoreGraphicsState()
                try bitmap.representation(using:.png,properties:[:])?.write(to:directory.appendingPathComponent("cursor-\(name).png"))
            }
        }
        print("Computer-use permission/session isolation, AX actions, pointer animation, cancellation release, idle/revoke cleanup and image journal checks passed; all desktop input/capture mocked")
        exit(0)
    }catch{fputs("\(error)\n",stderr);exit(1)}
}
// A physical AppKit main-thread run loop is required for native window checks.
app.run()
