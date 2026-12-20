import AppKit

let app=NSApplication.shared
app.setActivationPolicy(.accessory)
let output=URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)

@MainActor final class ChromePreview: NSView {
    let edge=SessionEdgeView(frame:.zero)
    let bar=SessionControlBar(frame:.zero)
    let cover=SessionDockCoverView(frame:.zero)
    var light=false
    var progress: CGFloat=1
    override init(frame:NSRect) {
        super.init(frame:frame)
        addSubview(edge);addSubview(cover);addSubview(bar)
    }
    required init?(coder:NSCoder){fatalError()}
    override func layout() {
        super.layout();edge.frame=bounds
        cover.frame=ControlSessionChrome.dockCoverFrame(in:bounds,visibleFrame:NSRect(x:0,y:64,width:bounds.width,height:bounds.height-64))
        bar.frame=ControlSessionChrome.barFrame(in:bounds)
        bar.layoutSubtreeIfNeeded()
        edge.alphaValue=progress
    }
    override func draw(_ dirtyRect:NSRect) {
        let first=light ? NSColor(calibratedRed:0.86,green:0.90,blue:0.95,alpha:1) : NSColor(calibratedRed:0.08,green:0.12,blue:0.18,alpha:1)
        let second=light ? NSColor(calibratedRed:0.66,green:0.74,blue:0.84,alpha:1) : NSColor(calibratedRed:0.16,green:0.20,blue:0.30,alpha:1)
        NSGradient(starting:first,ending:second)?.draw(in:bounds,angle:-60)
        // A wide mock Dock is deliberately drawn underneath the opaque rail.
        // Native preview must obscure it completely, including both side wings.
        NSColor.systemPink.setFill()
        NSRect(x: bounds.midX-430, y: 0, width: 860, height: 64).fill()
        let color=light ? NSColor.black : NSColor.white
        func centered(_ text:String,y:CGFloat,font:NSFont,alpha:CGFloat) {
            let attrs:[NSAttributedString.Key:Any]=[.font:font,.foregroundColor:color.withAlphaComponent(alpha)]
            let size=(text as NSString).size(withAttributes:attrs)
            (text as NSString).draw(at:NSPoint(x:bounds.midX-size.width/2,y:y),withAttributes:attrs)
        }
        centered("Режим управления",y:bounds.midY+8,font:.systemFont(ofSize:26,weight:.medium),alpha:0.78)
        centered("Ваши окна остаются доступными",y:bounds.midY-28,font:.systemFont(ofSize:14),alpha:0.45)
        centered("Предпросмотр интерфейса · не снимок экрана",y:bounds.height-42,font:.systemFont(ofSize:10),alpha:0.35)
    }
}

Task { @MainActor in
    do {
        for name in ["dark","light"] {
            let view=ChromePreview(frame:NSRect(x:0,y:0,width:1440,height:900));view.light=name=="light"
            view.appearance=NSAppearance(named:name=="light" ? .aqua:.darkAqua)
            view.layoutSubtreeIfNeeded()
            guard let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds),let context=NSGraphicsContext(bitmapImageRep:bitmap) else {fatalError("bitmap")}
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
            view.displayIgnoringOpacity(view.bounds,in:context);NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("session-\(name).png"))
        }
        // Render deterministic animation samples from our own view only.
        let view=ChromePreview(frame:NSRect(x:0,y:0,width:960,height:600))
        for i in 0..<30 {
            view.edge.phase=Double(i)*0.18;view.progress=CGFloat(min(1,Double(i)/6))
            view.layoutSubtreeIfNeeded();view.edge.alphaValue=view.progress
            let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds)!,context=NSGraphicsContext(bitmapImageRep:bitmap)!
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
            view.displayIgnoringOpacity(view.bounds,in:context);NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent(String(format:"frame-%02d.png",i)))
        }
        let control=SessionControlBar(frame:NSRect(x:0,y:0,width:530,height:72))
        var stops=0;control.onStop={stops+=1}
        control.stopButton.performClick(nil)
        precondition(stops==1,"Native stop button action must be local and synchronous")
        let offset=ControlSessionChrome.barFrame(in:NSRect(x:-1920,y:100,width:1920,height:1080))
        precondition(offset.midX == -960 && offset.minY==118,"Display placement must preserve nonzero and negative screen origins")
        let cover=SessionDockCoverView(frame:NSRect(x:0,y:0,width:100,height:104))
        let event=NSEvent.mouseEvent(with:.leftMouseDown, location:.zero, modifierFlags:[], timestamp:0, windowNumber:0, context:nil, eventNumber:1, clickCount:1, pressure:1)!
        cover.mouseDown(with:event)
        cover.rightMouseDown(with:event);cover.otherMouseDown(with:event);cover.scrollWheel(with:event)
        control.mouseDown(with:event);control.rightMouseDown(with:event);control.otherMouseDown(with:event);control.scrollWheel(with:event)
        precondition(stops==1 && cover.acceptsFirstMouse(for:event),"Rail input must be swallowed without Stop or hidden Dock activation")
        let reserved=ControlSessionChrome.dockCoverFrame(in:NSRect(x:-1920,y:100,width:1920,height:1080),visibleFrame:NSRect(x:-1920,y:228,width:1920,height:929))
        precondition(reserved.minX == -1920 && reserved.minY==100 && reserved.width==1920 && reserved.height>=144,"Cover the full reserved Dock region on offset displays")
        // Exercise production NSPanel construction and WindowServer layering, not
        // just a view hierarchy with a painted mock Dock. AppKit's floating-panel
        // setter can silently lower an already configured screenSaver window.
        let frontmost=NSWorkspace.shared.frontmostApplication?.processIdentifier
        let chrome=ControlSessionChrome()
        chrome.show(onStop: {})
        defer { chrome.hide() }
        try await Task.sleep(nanoseconds:100_000_000)
        let panels=chrome.edgePanels+chrome.dockPanels+chrome.barPanels
        guard panels.count == NSScreen.screens.count*3,
              panels.allSatisfy({ $0.level == .screenSaver && $0.isVisible && !$0.isKeyWindow && !$0.canBecomeKey }) else {
            throw NSError(domain:"ChromeLayerCheck",code:1,userInfo:[NSLocalizedDescriptionKey:"Production chrome panels must stay at screenSaver level after floating-panel setup"])
        }
        let rows=CGWindowListCopyWindowInfo(.optionOnScreenOnly,kCGNullWindowID) as? [[String:Any]] ?? []
        let dockRows=rows.filter { $0[kCGWindowOwnerName as String] as? String == "Dock" }
        let dockLevel=dockRows.compactMap { ($0[kCGWindowLayer as String] as? NSNumber)?.intValue }.max() ?? Int(CGWindowLevelForKey(.dockWindow))
        for panel in panels {
            guard let row=rows.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == panel.windowNumber }),
                  let layer=(row[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == panel.level.rawValue, layer > dockLevel else {
                throw NSError(domain:"ChromeLayerCheck",code:2,userInfo:[NSLocalizedDescriptionKey:"WindowServer must place every indicator panel above Dock"])
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost else {
            throw NSError(domain:"ChromeLayerCheck",code:3,userInfo:[NSLocalizedDescriptionKey:"Showing chrome must not activate the agent"])
        }
        chrome.hide()
        precondition(!chrome.isVisible && panels.allSatisfy { !$0.isVisible },"Cleanup must synchronously remove all real panels")
        print("Production panels: WindowServer layer 1000 > Dock \(dockLevel); nonactivating and synchronous cleanup PASS.")
        print("Native chrome rendered off-screen in light/dark; stop-button target/action and offset-display geometry passed. No display capture, input injection, settings or activation.")
        exit(0)
    } catch {fputs("\(error)\n",stderr);exit(1)}
}
// Real NSWindow lifecycle requires the AppKit main-thread event loop.
app.run()
