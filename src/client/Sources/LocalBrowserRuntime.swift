import Foundation
import Darwin

// Own child only. Stop uses SIGKILL (no post-Stop browser cleanup commands).
// Process lifecycle/cancellation is serialized on MainActor; pipe readers only
// append to OutputBuffer's lock-confined state.
@MainActor final class BrowserOwnedProcess {
    let process = Process()
    private var cancelled = false
    func cancel() { cancelled = true; if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    func run(executable: URL, arguments: [String], environment: [String:String], input: Data,
             timeout: TimeInterval) async throws -> [String:Any] {
        guard !cancelled else { throw CancellationError() }
        let out = Pipe(), err = Pipe(), stdin = Pipe(), output = OutputBuffer(), errors = OutputBuffer()
        process.executableURL = executable; process.arguments = arguments; process.environment = environment
        process.standardInput = stdin; process.standardOutput = out; process.standardError = err
        try process.run()
        defer {if process.isRunning{cancel()}}
        let readers = DispatchGroup()
        for (handle, buffer) in [(out.fileHandleForReading,output),(err.fileHandleForReading,errors)] {
            readers.enter(); DispatchQueue.global().async {
                while true { let bytes=handle.availableData; if bytes.isEmpty {break};buffer.append(bytes) }
                readers.leave()
            }
        }
        try stdin.fileHandleForWriting.write(contentsOf: input); try stdin.fileHandleForWriting.close()
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout*1_000_000_000))
            if !Task.isCancelled { self?.cancel() }
        }
        let process=self.process
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos:.utility).async {process.waitUntilExit();_=readers.wait(timeout:.now()+1);continuation.resume()}
        }
        timer.cancel(); try? out.fileHandleForReading.close(); try? err.fileHandleForReading.close()
        let (text,truncated)=output.snapshot()
        if cancelled {
            var result:[String:Any]=["ok":false,"error":"cancelled","unknownOutcome":true,"cleanupComplete":false]
            for line in text.split(separator:"\n") {
                if let message=try? dictionary(Data(line.utf8)),let progress=message["progress"] as? [String:Any],progress["phase"] as? String == "created",let id=progress["targetId"] as? String,id.count<=128,id.range(of:"^[A-Za-z0-9._:-]+$",options:.regularExpression) != nil {result["createdTarget"]=id}
            }
            return result
        }
        guard !truncated, let last=text.split(separator:"\n").last, let data=String(last).data(using:.utf8),data.count<=32768,
              let result=try? dictionary(data) else {throw AgentError.message("Локальный браузер: некорректный результат процесса")}
        guard process.terminationStatus==0 || result["ok"] as? Bool == false else {throw AgentError.message("Локальный процесс завершился с ошибкой")}
        return result
    }
}

// One execution boundary for production and the signed, project-only live check.
// The caller owns relay readiness and its one-goal slot; this function owns the
// visible native authority and cancels ONLY its child on explicit Stop.
@MainActor enum NativeBrowserGoal {
    static func environment(root:URL) -> [String:String] {
        ["HOME":NSHomeDirectory(),"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","TMPDIR":NSTemporaryDirectory(),"LANG":"en_US.UTF-8",
         "OPENCLAW_STATE_DIR":root.path,"OPENCLAW_OAUTH_DIR":root.appendingPathComponent("credentials").path,
         "OPENCLAW_CONFIG_PATH":root.appendingPathComponent("openclaw.json").path]
    }
    static func execute(plan:[String:Any],child:BrowserOwnedProcess,computer:ComputerUseController,
                        resources:URL,package:URL,executable:URL,environment:[String:String],
                        relayURL:String,keyFile:URL,started:TimeInterval = ProcessInfo.processInfo.systemUptime) async throws -> [String:Any] {
        guard let milliseconds=plan["timeoutMs"] as? Int,(1000...120000).contains(milliseconds),
              try jsonData(plan).count<=12000 else {throw AgentError.message("Некорректный план локального браузера")}
        let opened=try computer.startBrowser(app:"com.google.Chrome",reason:"Локальная публичная DOM-задача; существующие вкладки не изменяются")
        let session=opened["session"] as! String
        // Install cleanup before registering work, so a revoked grant during
        // registration cannot leave an orphaned visible session.
        defer {if computer.sessionID==session{computer.stop()}}
        let lease=try computer.registerOwnedWork(session:session){child.cancel()}
        defer {computer.releaseOwnedWork(lease)}
        var result=try await child.run(executable:executable,arguments:[resources.appendingPathComponent("runner.mjs").path,package.path],environment:environment,
            input:jsonData(["relayURL":relayURL,"keyPath":keyFile.path,"plan":plan]),timeout:Double(milliseconds)/1000+2)
        result["nativeElapsedMs"]=Int((ProcessInfo.processInfo.systemUptime-started)*1000)
        if computer.sessionID != session {
            result["ok"]=false;result["unknownOutcome"]=true;result["cleanupComplete"]=false;result["error"]="cancelled"
            return result
        }
        do {try computer.checkOwnedWork(session:session)}
        catch {result["ok"]=false;result["unknownOutcome"]=true;result["error"]="session_authority_ended"}
        return result
    }
}

protocol BrowserRuntimePreferences {
    func object(forKey:String) -> Any?
    func bool(forKey:String) -> Bool
    func string(forKey:String) -> String?
    func set(_ value:Any?,forKey:String)
    func removeObject(forKey:String)
}
extension UserDefaults: BrowserRuntimePreferences {}

@MainActor final class LocalBrowserRuntime {
    static let packageRoot = URL(fileURLWithPath:"/Applications/OpenClaw.app/Contents/Resources/runtime/lib/node_modules/openclaw")
    static let bun = URL(fileURLWithPath:"/Applications/OpenClaw.app/Contents/Resources/runtime/bin/bun")
    private let root: URL, defaults: BrowserRuntimePreferences, resources: URL, package: URL, executable: URL
    private let ports: [UInt16], relayPort: UInt16, computer: ComputerUseController
    private let rebind: (BrowserLocalUpstream?) async throws -> Void
    private let report: (String) -> Void
    private let makeRelay: () -> Process
    private var relay: Process?, probe: BrowserOwnedProcess?, goal: BrowserOwnedProcess?, watchdog: Task<Void,Never>?
    private var stopping=false, starting=false, generation=0
    private enum RelayStartError: Error {case portUnavailable}
    private var failure=""
    private var enabled: Bool { defaults.bool(forKey:"browserLocalRuntimeEnabled") }
    private var configFile: URL { root.appendingPathComponent("openclaw.json") }
    private var keyFile: URL { root.appendingPathComponent("credentials/browser-extension-relay.secret") }
    private var bridgeFile: URL { root.appendingPathComponent("bridge.json") }
    private var relayURL: String { "http://127.0.0.1:\(relayPort)" }
    init(config: AgentConfig, ports:[UInt16], defaults:BrowserRuntimePreferences = UserDefaults.standard,
         resources:URL? = nil, package:URL? = nil, executable:URL? = nil,
         relayPort:UInt16 = 24791, computer:ComputerUseController? = nil, makeRelay:@escaping () -> Process = {Process()},
         rebind:@escaping (BrowserLocalUpstream?) async throws -> Void, report:@escaping (String)->Void) {
        root=URL(fileURLWithPath:config.state_dir).appendingPathComponent("local-browser")
        self.makeRelay=makeRelay;self.ports=ports;self.defaults=defaults;self.resources=resources ?? Bundle.main.resourceURL!.appendingPathComponent("local-browser")
        self.package=package ?? Self.packageRoot;self.executable=executable ?? Self.bun;self.relayPort=relayPort;self.computer=computer ?? .shared;self.rebind=rebind;self.report=report
    }
    private var environment:[String:String] { NativeBrowserGoal.environment(root:root) }
    private func directory(_ url:URL, createMissing:Bool, privateMode:Bool = true) throws {
        var info=stat()
        if lstat(url.path,&info) != 0 {
            guard createMissing, errno==ENOENT, mkdir(url.path,0o700)==0 else {throw AgentError.message("Не удалось создать частную папку браузера")}
            guard lstat(url.path,&info)==0 else {throw AgentError.message("Не удалось проверить папку браузера")}
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid==getuid(), info.st_mode & (privateMode ? 0o077 : 0o022) == 0 else {throw AgentError.message("Папка локального браузера должна принадлежать владельцу и иметь режим 0700")}
    }
    private func create(_ file:URL, data:Data) throws {
        let fd=open(file.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else {throw AgentError.message("Частный файл браузера уже существует или недоступен")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        try handle.write(contentsOf:data);try handle.synchronize();try handle.close()
    }
    private func prepare(createMissing:Bool = true) throws {
        guard ports == [24789], relayPort != 24789 else {throw AgentError.message("Локальный исполнитель требует единственный Chrome listener24789")}
        guard FileManager.default.isExecutableFile(atPath:executable.path), FileManager.default.fileExists(atPath:package.appendingPathComponent("dist/extensions/browser/relay-daemon-entry.js").path),
              FileManager.default.fileExists(atPath:resources.appendingPathComponent("runner.mjs").path) else {throw AgentError.message("Установленный официальный runtime или ресурсы браузера недоступны")}
        // Existing per-owner config is never replaced by an unrelated local mode.
        if let selected=defaults.object(forKey:"browserLocalUpstreamConfig") {
            guard selected as? String == bridgeFile.path else {throw AgentError.message("Уже выбран другой локальный relay")}
        }
        try directory(root.deletingLastPathComponent(),createMissing:false,privateMode:false);try directory(root,createMissing:createMissing);try directory(root.appendingPathComponent("credentials"),createMissing:createMissing)
    }
    private func prepareFiles(createMissing:Bool = true) throws {
        // No rotation/reset: reuse only our existing private scoped key.
        if !FileManager.default.fileExists(atPath:keyFile.path) {
            guard createMissing, !FileManager.default.fileExists(atPath:bridgeFile.path), !FileManager.default.fileExists(atPath:configFile.path) else {throw AgentError.message("Scoped key отсутствует; автоматического сброса нет")}
            let data=Data((0..<32).map{_ in UInt8.random(in:0...255)})
            try create(keyFile,data:Data(data.map{String(format:"%02x",$0)}.joined().utf8))
        }
        let official:[String:Any] = ["browser":["enabled":true,"defaultProfile":"chrome","extensionRelay":["allowLegacyAuth":false],"profiles":["chrome":["driver":"extension","cdpPort":Int(relayPort)]]]]
        let bridge:[String:Any] = ["mode":"local-extension-v2","relay_url":"ws://127.0.0.1:\(relayPort)/extension","scoped_relay_key_path":keyFile.path]
        for (file,object) in [(configFile,official),(bridgeFile,bridge)] {
            let expected=try jsonData(object)
            if FileManager.default.fileExists(atPath:file.path) {guard try jsonData(dictionary(BrowserBootstrap.ownedFile(file,limit:4096)))==expected else {throw AgentError.message("Конфигурация локального браузера изменена; автоматической перезаписи нет")}}
            else {guard createMissing else {throw AgentError.message("Локальная конфигурация отсутствует")};try create(file,data:expected)}
        }
        _=try BrowserLocalUpstream.load(bridgeFile.path,readPrivate:{try BrowserBootstrap.ownedFile($0,limit:$1)})
    }
    private func startRelay() async throws {
        guard !starting,!stopping else {throw AgentError.message("Локальный relay запускается или остановлен")}
        starting=true;defer{starting=false}
        let current=generation
        if let relay,relay.isRunning{return}
        // Refuse a foreign listener; never authenticate to an already occupied port.
        let fd=socket(AF_INET,SOCK_STREAM,0)
        guard fd>=0 else{throw RelayStartError.portUnavailable}
        var reuse:Int32=1;_=setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&reuse,socklen_t(MemoryLayout<Int32>.size))
        var address=sockaddr_in();address.sin_len=UInt8(MemoryLayout<sockaddr_in>.size);address.sin_family=sa_family_t(AF_INET)
        address.sin_port=relayPort.bigEndian;address.sin_addr.s_addr=inet_addr("127.0.0.1")
        let bound=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))}}
        close(fd);guard bound==0 else{throw RelayStartError.portUnavailable}
        let process=makeRelay();process.executableURL=executable
        process.arguments=[package.appendingPathComponent("dist/extensions/browser/relay-daemon-entry.js").path,"--port",String(relayPort)]
        process.environment=environment;process.standardInput=FileHandle.nullDevice;process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
        try process.run();relay=process
        do {
            try await Task.sleep(nanoseconds:300_000_000)
            guard !stopping,current==generation,process.isRunning else {throw AgentError.message("Локальный relay не запущен")}
            let child=BrowserOwnedProcess();probe=child;defer{probe=nil}
            let result=try await child.run(executable:executable,arguments:[resources.appendingPathComponent("runner.mjs").path,"--probe"],environment:environment,
                input:jsonData(["relayURL":relayURL,"keyPath":keyFile.path]),timeout:6)
            guard !stopping,current==generation,process.isRunning,result["relayAuthenticated"] as? Bool == true else {throw AgentError.message("Локальный relay не подтвердил scoped key")}
            failure="";report("Браузер: локальный relay готов · ожидаю расширение")
        } catch {if process.isRunning{kill(process.processIdentifier,SIGKILL)};if relay===process{relay=nil};throw error}
    }
    private func watch() {
        watchdog?.cancel()
        let current=generation
        watchdog=Task { @MainActor [weak self] in
            var delay:UInt64=2
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:delay*1_000_000_000)
                guard let self,!Task.isCancelled,!self.stopping,self.generation==current else{return}
                if self.relay?.isRunning == true {delay=2;continue}
                guard !self.starting else{continue}
                if self.goal != nil {self.goal?.cancel();self.computer.stop()}
                self.failure="relay offline";self.report("Браузер: локальный relay недоступен")
                do {
                    do{try self.prepare(createMissing:false);try self.prepareFiles(createMissing:false)}
                    catch{self.failure="unsafe local configuration";return}
                    try await self.startRelay();delay=2
                } catch RelayStartError.portUnavailable {self.failure="local relay port unavailable";return}
                catch {self.failure="relay restart failed";delay=min(delay*2,30)}
            }
        }
    }
    func restore() async {
        guard !stopping,defaults.object(forKey:"browserLocalRuntimeEnabled") != nil,enabled else{return}
        do {try prepare(createMissing:false);try prepareFiles(createMissing:false)}
        catch {failure="unsafe local configuration";report("Браузер: локальная конфигурация недоступна");return}
        do {try await startRelay()}
        catch RelayStartError.portUnavailable {failure="local relay port unavailable";report("Браузер: порт занят · без fallback");return}
        catch {failure="local runtime unavailable";report("Браузер: локальный runtime недоступен · повтор подключения")}
        watch()
    }
    func stop() {
        stopping=true;generation+=1;watchdog?.cancel();watchdog=nil;probe?.cancel();goal?.cancel()
        if let relay,relay.isRunning{kill(relay.processIdentifier,SIGKILL)};relay=nil
    }
    func execute(_ payload:[String:Any]) async throws -> [String:Any] {
        switch payload["op"] as? String {
        case "browser_local_status":return ["enabled":enabled,"relayRunning":relay?.isRunning == true,"relayAuthenticated":relay?.isRunning == true && !starting && failure.isEmpty,"goalRunning":goal != nil,"error":failure]
        case "browser_local_setup":
            guard let enable=payload["enable"] as? Bool else{throw AgentError.message("Нужно явное enable")}
            guard goal==nil else{throw AgentError.message("Сначала остановите текущую браузерную задачу")}
            if !enable {
                guard defaults.object(forKey:"browserLocalUpstreamConfig")==nil || defaults.string(forKey:"browserLocalUpstreamConfig")==bridgeFile.path else {throw AgentError.message("Выбранный relay не принадлежит этому менеджеру")}
                stop();defaults.set(false,forKey:"browserLocalRuntimeEnabled")
                if defaults.string(forKey:"browserLocalUpstreamConfig")==bridgeFile.path{defaults.removeObject(forKey:"browserLocalUpstreamConfig")}
                try await rebind(nil);return ["enabled":false]
            }
            try prepare();try prepareFiles();stopping=false;try await startRelay()
            defaults.set(bridgeFile.path,forKey:"browserLocalUpstreamConfig");defaults.set(true,forKey:"browserLocalRuntimeEnabled")
            let local=try BrowserLocalUpstream.load(bridgeFile.path,readPrivate:{try BrowserBootstrap.ownedFile($0,limit:$1)})
            try await rebind(local);watch();return ["enabled":true,"relayAuthenticated":true,"extensionConnectionVerified":false]
        case "browser_goal":
            let goalStarted=ProcessInfo.processInfo.systemUptime
            guard enabled,!stopping,!starting,failure.isEmpty,relay?.isRunning==true,goal==nil,let plan=payload["plan"] as? [String:Any],let milliseconds=plan["timeoutMs"] as? Int,(1000...120000).contains(milliseconds),
                  try jsonData(plan).count<=12000 else{throw AgentError.message("Локальный браузер не готов или план некорректен")}
            let child=BrowserOwnedProcess();goal=child
            defer {goal=nil}
            return try await NativeBrowserGoal.execute(plan:plan,child:child,computer:computer,
                resources:resources,package:package,executable:executable,environment:environment,
                relayURL:relayURL,keyFile:keyFile,started:goalStarted)
        default:throw AgentError.message("Неизвестная браузерная операция")
        }
    }
}
