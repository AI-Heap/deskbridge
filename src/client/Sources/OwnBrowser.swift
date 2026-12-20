import AppKit
import Darwin
import Security

// Independent @@stem@@ protocol: native stdio ↔ private authenticated Unix IPC.
// No OpenClaw relay/runtime, TCP listener, shared relay key or browser token.
enum OwnBrowserWire {
    static let host = "@@namespace@@.@@lower@@_browser"
    static let extensionID = "@@extension_id@@"
    static let origin = "chrome-extension://" + extensionID + "/"
    static let maxFrame = 900_000
    // Injection is internal-only for a signed project fixture; production does
    // not read a root override from CLI, environment, preferences or IPC.
    static var fixtureRoot:URL?
    static var fixtureApplications:[String:URL]=[:]
    static var root: URL { fixtureRoot ?? URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Library/Application Support/@@name@@/browser-v1") }
    static var socketPath: String { root.appendingPathComponent("control.sock").path }
    static let browsers = ["chrome":("Google/Chrome", "/Applications/Google Chrome.app", "com.google.Chrome"),
                           "yandex":("Yandex/YandexBrowser", "/Applications/Yandex.app", "ru.yandex.desktop.yandex-browser")]
    static func frame(_ object:[String:Any]) throws -> Data {
        let data = try jsonData(object)
        guard !data.isEmpty,data.count<=maxFrame else {throw AgentError.message("browser_frame_limit")}
        var count=UInt32(data.count).littleEndian
        return withUnsafeBytes(of:&count){Data($0)} + data
    }
    static func read(_ handle:FileHandle) throws -> [String:Any]? {
        func exact(_ count:Int) throws -> Data {
            var data=Data()
            while data.count<count {guard let next=try handle.read(upToCount:count-data.count),!next.isEmpty else {break};data.append(next)}
            return data
        }
        let header=try exact(4)
        if header.isEmpty{return nil}
        guard header.count==4 else{throw AgentError.message("browser_partial_frame")}
        let size=header.enumerated().reduce(UInt32(0)){$0 | UInt32($1.element) << UInt32(8*$1.offset)}
        guard size>0,size<=maxFrame else{throw AgentError.message("browser_frame_limit")}
        let body=try exact(Int(size));guard body.count==Int(size) else{throw AgentError.message("browser_partial_frame")}
        let result=try dictionary(body)
        guard result["v"] as? Int == 1 else{throw AgentError.message("browser_protocol")}
        return result
    }
    static func address(_ path:String) throws -> sockaddr_un {
        var value=sockaddr_un();value.sun_family=sa_family_t(AF_UNIX)
        let bytes=Array(path.utf8)+[0]
        guard bytes.count<=MemoryLayout.size(ofValue:value.sun_path) else{throw AgentError.message("browser_socket_path")}
        withUnsafeMutableBytes(of:&value.sun_path){$0.copyBytes(from:bytes)}
        value.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        return value
    }
    static func sameApp(_ pid:pid_t) -> Bool {
        var own:SecCode?,ownStatic:SecStaticCode?,peer:SecCode?,requirement:SecRequirement?
        guard SecCodeCopySelf([], &own)==errSecSuccess,let own,
              SecCodeCopyStaticCode(own,[],&ownStatic)==errSecSuccess,let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic,[],&requirement)==errSecSuccess,
              SecCodeCopyGuestWithAttributes(nil,[kSecGuestAttributePid:pid] as CFDictionary,[],&peer)==errSecSuccess,
              let peer,let requirement else{return false}
        return SecCodeCheckValidity(peer,SecCSFlags(rawValue:kSecCSStrictValidate),requirement)==errSecSuccess
    }
    static func processInfo(_ pid:pid_t) -> kinfo_proc? {
        var value=kinfo_proc(),size=MemoryLayout<kinfo_proc>.size
        var mib:[Int32]=[CTL_KERN,KERN_PROC,KERN_PROC_PID,pid]
        guard sysctl(&mib,u_int(mib.count),&value,&size,nil,0)==0,size==MemoryLayout<kinfo_proc>.size,
              value.kp_eproc.e_ucred.cr_uid==getuid() else{return nil}
        return value
    }
    static func browserParent(_ browser:String, pid:pid_t = getppid()) -> Bool {
        guard processInfo(pid) != nil else{return false}
        guard let spec=browsers[browser] else{return false}
        let path=fixtureApplications[browser] ?? URL(fileURLWithPath:spec.1)
        let teams=["chrome":"EQHXZ8M8AV","yandex":"477EAT77S3"]
        var installed:SecStaticCode?,requirement:SecRequirement?,parent:SecCode?,information:CFDictionary?
        guard SecStaticCodeCreateWithPath(path as CFURL,[],&installed)==errSecSuccess,let installed,
              SecStaticCodeCheckValidity(installed,SecCSFlags(rawValue:kSecCSStrictValidate),nil)==errSecSuccess,
              SecCodeCopySigningInformation(installed,SecCSFlags(rawValue:kSecCSSigningInformation),&information)==errSecSuccess,
              let values=information as? [String:Any],values[kSecCodeInfoTeamIdentifier as String] as? String==teams[browser],
              values[kSecCodeInfoIdentifier as String] as? String==spec.2,
              SecCodeCopyDesignatedRequirement(installed,[],&requirement)==errSecSuccess,
              SecCodeCopyGuestWithAttributes(nil,[kSecGuestAttributePid:pid] as CFDictionary,[],&parent)==errSecSuccess,
              let parent,let requirement else{return false}
        return SecCodeCheckValidity(parent,SecCSFlags(rawValue:kSecCSStrictValidate),requirement)==errSecSuccess
    }
}

enum OwnBrowserNativeHost {
    // Called only by the browser through the exact origin-locked manifest.
    static func run(_ args:[String]) -> Int32 {
        signal(SIGPIPE,SIG_IGN)
        guard args.count==4,args[1]=="--own-browser-native",OwnBrowserWire.browsers[args[2]] != nil,
              args[3]==OwnBrowserWire.origin else{FileHandle.standardError.write(Data("@@stem@@ native: origin refused\n".utf8));return 1}
        guard OwnBrowserWire.browserParent(args[2]) else{FileHandle.standardError.write(Data("@@stem@@ native: browser signature refused\n".utf8));return 1}
        var fd:Int32 = -1
        do {
            var address=try OwnBrowserWire.address(OwnBrowserWire.socketPath)
            let end=Date().addingTimeInterval(8)
            var wake=false
            repeat {
                fd=socket(AF_UNIX,SOCK_STREAM,0)
                let result=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
                if result==0{break};close(fd);fd = -1
                guard BrowserWakePolicy.allowed() else { return 0 }
                if !wake {
                    wake=true;let options=NSWorkspace.OpenConfiguration();options.activates=false
                    options.arguments=["--browser-auto-wake"]
                    NSWorkspace.shared.openApplication(at:Bundle.main.bundleURL,configuration:options,completionHandler:{_,_ in})
                }
                RunLoop.main.run(until:Date().addingTimeInterval(0.2))
            }while Date()<end
            guard fd>=0 else{FileHandle.standardError.write(Data("@@stem@@ native: app connection unavailable\n".utf8));return 1}
            var uid:uid_t=0,gid:gid_t=0,pid:pid_t=0,size=socklen_t(MemoryLayout<pid_t>.size)
            guard getpeereid(fd,&uid,&gid)==0,uid==getuid(),getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size)==0,
                  OwnBrowserWire.sameApp(pid) else{FileHandle.standardError.write(Data("@@stem@@ native: app signature refused\n".utf8));close(fd);return 1}
            let socketFD=fd
            let peer=FileHandle(fileDescriptor:socketFD,closeOnDealloc:true);fd = -1
            try peer.write(contentsOf:OwnBrowserWire.frame(["v":1,"type":"native","browser":args[2],"origin":args[3]]))
            // stdin and native-output have separate single writers; end either direction -> exit host,
            // letting chrome.runtime.Port revoke the extension's active authority immediately.
            DispatchQueue.global(qos:.utility).async {
                do {while let object=try OwnBrowserWire.read(.standardInput){try peer.write(contentsOf:OwnBrowserWire.frame(object))}}catch{}
                shutdown(socketFD,SHUT_RDWR);exit(0)
            }
            while let object=try OwnBrowserWire.read(peer){try FileHandle.standardOutput.write(contentsOf:OwnBrowserWire.frame(object))}
            return 0
        }catch{if fd>=0{close(fd)};return 1}
    }
}

enum OwnBrowserSetup {
    static func install(_ browser:String) throws -> URL {
        guard let spec=OwnBrowserWire.browsers[browser],let executable=Bundle.main.executableURL,
              Bundle.main.bundleIdentifier=="@@namespace@@.@@lower@@-agent" else{throw AgentError.message("unknown_browser")}
        guard FileManager.default.fileExists(atPath:spec.1) else{throw AgentError.message("Сначала установите выбранный браузер")}
        let profile=URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Library/Application Support/"+spec.0)
        guard FileManager.default.fileExists(atPath:profile.path) else{throw AgentError.message("Сначала запустите выбранный браузер")}
        let folder=Bundle.main.resourceURL!.appendingPathComponent("browser-extension")
        let identity=try dictionary(Data(contentsOf:folder.appendingPathComponent("identity.json")))
        guard identity["extensionId"] as? String==OwnBrowserWire.extensionID else{throw AgentError.message("extension_identity_mismatch")}
        let registration=profile.appendingPathComponent("NativeMessagingHosts")
        let native=OwnBrowserWire.root.appendingPathComponent("native-hosts")
        for directory in [registration,OwnBrowserWire.root,native] {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            var info=stat()
            guard lstat(directory.path,&info)==0,info.st_mode&S_IFMT==S_IFDIR,info.st_uid==getuid(),info.st_mode&0o022==0 else{throw AgentError.message("unsafe_native_host_directory")}
        }
        let launcher=native.appendingPathComponent(browser+".sh")
        let manifest=registration.appendingPathComponent(OwnBrowserWire.host+".json")
        if FileManager.default.fileExists(atPath:manifest.path) {
            let existing=try dictionary(BrowserBootstrap.ownedFile(manifest))
            guard existing["name"] as? String==OwnBrowserWire.host,existing["path"] as? String==launcher.path,
                  existing["allowed_origins"] as? [String]==[OwnBrowserWire.origin] else{throw AgentError.message("Чужой native-host сохранён без изменений")}
        }
        if FileManager.default.fileExists(atPath:launcher.path) {
            guard String(data:try BrowserBootstrap.ownedFile(launcher),encoding:.utf8)?.hasPrefix("#!/bin/sh\n# @@stem@@ own browser native host v1\n")==true else{throw AgentError.message("foreign_native_host_launcher")}
        }
        let script="#!/bin/sh\n# @@stem@@ own browser native host v1\nexec "+BrowserBootstrap.quote(executable.path)+" --own-browser-native "+browser+" \"$@\"\n"
        try BrowserBootstrap.write(Data(script.utf8),to:launcher,mode:0o700)
        try BrowserBootstrap.write(jsonData(["name":OwnBrowserWire.host,"description":"@@name@@ browser connection","path":launcher.path,"type":"stdio","allowed_origins":[OwnBrowserWire.origin]]),to:manifest)
        return folder
    }
}

private final class OwnBrowserPeer: @unchecked Sendable {
    let id=UUID().uuidString,handle:FileHandle
    let writes=DispatchQueue(label:"@@namespace@@.@@lower@@.browser.write")
    init(_ fd:Int32){handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)}
    func send(_ object:[String:Any]) {
        writes.async { [self] in do {try handle.write(contentsOf:OwnBrowserWire.frame(object))}catch{shutdown(handle.fileDescriptor,SHUT_RDWR)} }
    }
    func close(){shutdown(handle.fileDescriptor,SHUT_RDWR)}
}

@MainActor final class OwnBrowserBroker {
    private struct Client {let peer:OwnBrowserPeer;let helperPID:pid_t;var browserPID:pid_t=0;var browserStarted:Date?;var browser="",instance="",version="";var lastSeen=Date(),lastPing=Date();var native=false;var sessionsV1=false}
    private struct Authority {let id:String,connection:String;let pid:pid_t,started:Date;let created=ProcessInfo.processInfo.systemUptime;var touched=ProcessInfo.processInfo.systemUptime;var busy=false}
    private var listener:Int32 = -1,source:DispatchSourceRead?,timer:Timer?
    private var clients:[String:Client]=[:]
    private var pending:[String:([String:Any]) -> Void]=[:],pendingPeer:[String:String]=[:]
    private let computer:ComputerUseController
    private let report:(String)->Void
    private let expectedVersion:String
    private var authorities:[String:Authority]=[:]
    private var pendingSession:[String:String]=[:]
    private var goalSessions=Set<String>()
    private var commandsDispatched=0
    private var refusals:[String:Int]=[:]
    private func refused(_ reason:String){refusals[reason,default:0]+=1}
    init(computer:ComputerUseController?=nil,report:@escaping(String)->Void = {_ in}){
        self.computer=computer ?? .shared;self.report=report
        let manifest=Bundle.main.resourceURL?.appendingPathComponent("browser-extension/manifest.json")
        let object=manifest.flatMap{try? Data(contentsOf:$0)}.flatMap{try? dictionary($0)}
        expectedVersion=object?["version"] as? String ?? ""
    }
    private func reportConnections(){let count=clients.values.filter{!$0.instance.isEmpty}.count;report(count==0 ? "Браузеры @@gen@@: подключить расширение…":"Браузеры @@gen@@: \(count) подключено")}
    func start() throws {
        guard listener<0 else{return}
        guard !expectedVersion.isEmpty else{throw AgentError.message("own_extension_resources_missing")}
        let fm=FileManager.default,root=OwnBrowserWire.root
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var info=stat()
        guard lstat(root.path,&info)==0,info.st_mode&S_IFMT==S_IFDIR,info.st_uid==getuid(),info.st_mode&0o077==0 else{throw AgentError.message("unsafe_browser_directory")}
        // Never unlink a live or foreign socket. A stale own endpoint is removed only after refused connect.
        if lstat(OwnBrowserWire.socketPath,&info)==0 {
            guard info.st_mode&S_IFMT==S_IFSOCK,info.st_uid==getuid() else{throw AgentError.message("foreign_browser_socket")}
            let probe=socket(AF_UNIX,SOCK_STREAM,0);var addr=try OwnBrowserWire.address(OwnBrowserWire.socketPath)
            let result=withUnsafePointer(to:&addr){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(probe,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
            let reason=errno;close(probe)
            guard result != 0,reason==ECONNREFUSED else{throw AgentError.message("browser_socket_busy")}
            guard unlink(OwnBrowserWire.socketPath)==0 else{throw AgentError.message("browser_socket_unlink")}
        }else if errno != ENOENT{throw AgentError.message("browser_socket_stat")}
        let fd=socket(AF_UNIX,SOCK_STREAM,0);guard fd>=0 else{throw AgentError.message("browser_socket")}
        var address=try OwnBrowserWire.address(OwnBrowserWire.socketPath)
        let bound=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
        guard bound==0,chmod(OwnBrowserWire.socketPath,0o600)==0,listen(fd,8)==0 else{close(fd);throw AgentError.message("browser_socket_bind")}
        _=fcntl(fd,F_SETFL,O_NONBLOCK);_=fcntl(fd,F_SETFD,FD_CLOEXEC);listener=fd
        let read=DispatchSource.makeReadSource(fileDescriptor:fd,queue:.main)
        read.setEventHandler{[weak self] in self?.accept()};read.resume();source=read
        timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in Task{@MainActor in self?.heartbeat()}}
        reportConnections()
    }
    private func accept() {
        while true {
            let fd=Darwin.accept(listener,nil,nil);if fd<0{return}
            // BSD accept inherits O_NONBLOCK from the listening socket (unlike
            // Linux). FileHandle's framed reader needs an explicitly blocking fd.
            let flags=fcntl(fd,F_GETFL)
            guard flags>=0,fcntl(fd,F_SETFL,flags & ~O_NONBLOCK)==0 else{refused("peer_flags");close(fd);continue}
            _=fcntl(fd,F_SETFD,FD_CLOEXEC)
            var noPipe:Int32=1;_=setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noPipe,socklen_t(MemoryLayout<Int32>.size))
            var uid:uid_t=0,gid:gid_t=0,pid:pid_t=0,size=socklen_t(MemoryLayout<pid_t>.size)
            guard clients.count<16,getpeereid(fd,&uid,&gid)==0,uid==getuid(),getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size)==0 else{refused("peer_identity");close(fd);continue}
            guard OwnBrowserWire.sameApp(pid) else{refused("peer_signature");close(fd);continue}
            let peer=OwnBrowserPeer(fd);clients[peer.id]=Client(peer:peer,helperPID:pid)
            DispatchQueue.global(qos:.utility).async{[weak self] in
                do{while let object=try OwnBrowserWire.read(peer.handle){Task{@MainActor in self?.receive(peer.id,object)}}}catch{}
                Task{@MainActor in self?.remove(peer.id)}
            }
        }
    }
    private func receive(_ id:String,_ message:[String:Any]) {
        guard var client=clients[id],let type=message["type"] as? String else{return}
        client.lastSeen=Date();clients[id]=client
        if !client.native {
            guard type=="native",message["origin"] as? String==OwnBrowserWire.origin,
                  let browser=message["browser"] as? String,OwnBrowserWire.browsers[browser] != nil,
                  let helper=OwnBrowserWire.processInfo(client.helperPID) else{refused("native_hello");remove(id);return}
            let browserPID=helper.kp_eproc.e_ppid
            guard OwnBrowserWire.browserParent(browser,pid:browserPID),
                  let app=NSRunningApplication(processIdentifier:browserPID),let started=app.launchDate,!app.isTerminated else{refused("browser_process_identity");remove(id);return}
            client.native=true;client.browser=browser;client.browserPID=browserPID;client.browserStarted=started;clients[id]=client;return
        }
        if type=="hello",let instance=message["instance"] as? String,UUID(uuidString:instance) != nil {
            guard message["version"] as? String==expectedVersion else{refused("extension_update_required");client.peer.send(["v":1,"type":"incompatible","expectedVersion":expectedVersion]);return}
            guard client.instance.isEmpty,!clients.values.contains(where:{$0.peer.id != id && $0.browser==client.browser && $0.instance==instance}) else{refused("duplicate_instance");remove(id);return}
            client.instance=instance;client.version=expectedVersion
            client.sessionsV1=(message["capabilities"] as? [String] ?? []).contains("sessions-v1");clients[id]=client
            reportConnections()
            client.peer.send(["v":1,"type":"welcome","browser":client.browser,"connection":id,"capabilities":["sessions-v1"]]);return
        }
        guard !client.instance.isEmpty else{remove(id);return}
        if type=="stop" {
            if let sid=message["session"] as? String {
                if client.sessionsV1,authorities[sid]?.connection==id {end(sid)}
            }else{for sid in authorities.values.filter({$0.connection==id}).map({$0.id}){end(sid)}}
            return
        }
        if type=="result",let request=message["id"] as? String,pendingPeer[request]==id,
           !client.sessionsV1 || message["session"] as? String==pendingSession[request],
           let result=message["result"] as? [String:Any] {
            finish(request,result)
        }
    }
    private func valid(_ authority:Authority) -> Bool {
        guard let client=clients[authority.connection],!client.instance.isEmpty,
              client.browserPID==authority.pid,client.browserStarted==authority.started,
              ProcessInfo.processInfo.systemUptime-authority.created<1800,
              ProcessInfo.processInfo.systemUptime-authority.touched<600,
              let app=NSRunningApplication(processIdentifier:authority.pid),!app.isTerminated,app.launchDate==authority.started,
              OwnBrowserWire.browserParent(client.browser,pid:authority.pid) else{return false}
        return true
    }
    private func remove(_ id:String) {
        guard let client=clients.removeValue(forKey:id) else{return};client.peer.close()
        for sid in authorities.values.filter({$0.connection==id}).map({$0.id}){end(sid)}
        for key in pendingPeer.filter({$0.value==id}).map({$0.key}){finish(key,["ok":false,"unknownOutcome":true,"error":"browser_disconnected","cleanupComplete":false])}
        reportConnections()
    }
    private func heartbeat() {
        for authority in Array(authorities.values) {if !valid(authority){end(authority.id)}}
        for (id,value) in clients {
            var client=value
            if Date().timeIntervalSince(client.lastSeen)>45{remove(id)}
            else if Date().timeIntervalSince(client.lastPing)>=15{client.lastPing=Date();clients[id]=client;client.peer.send(["v":1,"type":"ping"])}
        }
    }
    func stop(){timer?.invalidate();timer=nil;for id in Array(clients.keys){remove(id)};source?.cancel();source=nil;if listener>=0{close(listener);listener = -1;unlink(OwnBrowserWire.socketPath)}}
    private func begin(_ connection:String) throws -> Authority {
        guard authorities.count<4,let client=clients[connection],!client.instance.isEmpty,let started=client.browserStarted,
              client.sessionsV1 || !authorities.values.contains(where:{$0.connection==connection}) else{throw AgentError.message("browser_session_limit_or_legacy_peer_busy")}
        let authority=Authority(id:UUID().uuidString,connection:connection,pid:client.browserPID,started:started)
        guard valid(authority) else{throw AgentError.message("browser_process_authority_invalid")}
        try computer.addBrowserAuthority(authority.id){[weak self] in self?.end(authority.id)}
        authorities[authority.id]=authority;return authority
    }
    private func checked(_ sid:String,_ connection:String) throws -> Authority {
        // A request for another profile must not revoke that profile's lease.
        guard var authority=authorities[sid],authority.connection==connection else{throw AgentError.message("browser_session_mismatch")}
        guard valid(authority) else{end(sid);throw AgentError.message("browser_session_expired")}
        guard !authority.busy else{throw AgentError.message("browser_session_busy")}
        authority.busy=true;authority.touched=ProcessInfo.processInfo.systemUptime;authorities[sid]=authority;return authority
    }
    func execute(_ payload:[String:Any]) async throws -> [String:Any] {
        let op=payload["op"] as? String ?? ""
        if op=="browser_extension_status" {
            return ["running":listener>=0,"connections":clients.values.filter{!$0.instance.isEmpty}.map{["connection":$0.peer.id,"browser":$0.browser,"instance":$0.instance,"extensionVersion":$0.version,"capabilities":$0.sessionsV1 ? ["sessions-v1"]:[]]},"goalRunning":!goalSessions.isEmpty,"sessions":authorities.values.map{["session":$0.id,"connection":$0.connection,"busy":$0.busy]},"session":authorities.count==1 ? authorities.keys.first! : "","maxSessions":4,"refusals":refusals,"nativeClients":clients.values.filter{$0.native}.count,"expectedExtensionVersion":expectedVersion,"commandsDispatched":commandsDispatched]
        }
        if op=="browser_extension_start",let id=payload["connection"] as? String {
            let authority=try begin(id)
            return ["session":authority.id,"connection":id,"browser":clients[id]!.browser]
        }
        if op=="browser_extension_end" {
            guard let sid=payload["session"] as? String,authorities[sid] != nil else{throw AgentError.message("browser_session_mismatch")}
            end(sid);return ["stopped":true]
        }
        if op=="browser_extension_command" {
            guard let sid=payload["session"] as? String,let connection=payload["connection"] as? String,
                  let command=payload["command"] as? [String:Any],let commandOp=command["op"] as? String,
                  ["tabs","createTab","closeTab","attach","detach","cdp"].contains(commandOp),try jsonData(command).count<=16000 else{throw AgentError.message("browser_session_or_command_invalid")}
            let authority=try checked(sid,connection)
            return await request(command,authority:authority,timeout:12)
        }
        guard op=="browser_extension_goal",let connection=payload["connection"] as? String,
              let plan=payload["plan"] as? [String:Any],let ms=plan["timeoutMs"] as? Int,(1000...120000).contains(ms),try jsonData(plan).count<=12000 else{throw AgentError.message("explicit_browser_connection_and_plan_required")}
        let authority=try begin(connection);goalSessions.insert(authority.id)
        defer{goalSessions.remove(authority.id);end(authority.id)}
        _=try checked(authority.id,connection)
        let started=ProcessInfo.processInfo.systemUptime
        var result=await request(["op":"goal","plan":plan],authority:authority,timeout:Double(ms)/1000+2)
        result["nativeElapsedMs"]=Int((ProcessInfo.processInfo.systemUptime-started)*1000);return result
    }
    private func request(_ command:[String:Any],authority:Authority,timeout:Double) async -> [String:Any] {
        guard let client=clients[authority.connection] else{return ["ok":false,"error":"browser_disconnected","unknownOutcome":true]}
        let request=UUID().uuidString
        return await withCheckedContinuation{continuation in
            pending[request]={continuation.resume(returning:$0)};pendingPeer[request]=client.peer.id;pendingSession[request]=authority.id
            commandsDispatched+=1
            var message=command;message["v"]=1;message["type"]="command";message["id"]=request
            // Session identity is native authority, never supplied by the caller.
            message.removeValue(forKey:"session");if client.sessionsV1{message["session"]=authority.id}
            client.peer.send(message)
            Task{@MainActor [weak self] in try? await Task.sleep(nanoseconds:UInt64(timeout*1_000_000_000));guard let self,self.pending[request] != nil else{return};self.end(authority.id)}
        }
    }
    private func finish(_ request:String,_ result:[String:Any]) {
        guard let done=pending.removeValue(forKey:request) else{return}
        pendingPeer.removeValue(forKey:request)
        let sid=pendingSession.removeValue(forKey:request)
        var result=result
        if let sid,var authority=authorities[sid] {
            if valid(authority){
                authority.busy=false;authority.touched=ProcessInfo.processInfo.systemUptime;authorities[sid]=authority
                if result["unknownOutcome"] as? Bool==true {end(sid)}
            }
            else{end(sid);result=["ok":false,"error":"authority_ended","unknownOutcome":true]}
        }else{result=["ok":false,"error":"authority_ended","unknownOutcome":true]}
        done(result)
    }
    private func end(_ sid:String) {
        guard let authority=authorities.removeValue(forKey:sid) else{return}
        computer.removeBrowserAuthority(sid)
        let peer=clients[authority.connection]
        for request in pendingSession.filter({$0.value==sid}).map({$0.key}) {
            if let peer,peer.sessionsV1{peer.peer.send(["v":1,"type":"cancel","id":request,"session":sid])}
            let done=pending.removeValue(forKey:request);pendingPeer.removeValue(forKey:request);pendingSession.removeValue(forKey:request)
            done?(["ok":false,"unknownOutcome":true,"error":"cancelled_or_timeout","cleanupComplete":false])
        }
        if let peer {
            if peer.sessionsV1{peer.peer.send(["v":1,"type":"revoke","session":sid])}
            else{remove(authority.connection)}
        }
    }
}
