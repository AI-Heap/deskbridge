import AppKit
import ServiceManagement
import ApplicationServices

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    let stateItem = NSMenuItem(title: "Не подключён", action: nil, keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Запускать при входе", action: #selector(toggleLogin), keyEquivalent: "")
    var engine: AgentEngine?
    var updater: AgentUpdater?
    let updateBadge = NSImageView()
    var task: Task<Void, Never>?
    var lastStatus = "Не подключён"
    var permissions: PermissionsWindowController?
    var permissionsApproved = false
    var useFullDiskAccess = false
    var loginSetupFailed = false
    var makePermissions: @MainActor () -> PermissionsWindowController = { PermissionsWindowController() }
    private var connectionGeneration = 0
    var permissionPreferences: UserDefaults = .standard
    var permissionRestart: (@MainActor () -> Void)?
    let stopComputerItem = NSMenuItem(title: "Остановить управление экраном", action: #selector(stopComputerUse), keyEquivalent: "")
    let connectionManager = ConnectionManager()
    private var guiInstance: GUIInstanceLock?
    private var unlockingConnection = false
    let unlockConnectionItem = NSMenuItem(title: "Разрешить доступ к сохранённому подключению…", action: #selector(unlockConnection), keyEquivalent: "")
    var activationWindow: EnrollmentWindowController?
    var browserBridge: BrowserBridgeTransport?
    var localBrowserRuntime: LocalBrowserRuntime?
    var ownBrowser: OwnBrowserBroker?
    var legacyBrowserStatus=""
    let browserItem = NSMenuItem(title: "Браузер: ожидаю подключения", action: nil, keyEquivalent: "")
    var connectionConfig: AgentConfig? {
        didSet { if let config = connectionConfig { prepareBrowserBridge(config) } }
    }
    @objc func showBrowserSetup() {
        let alert = NSAlert()
        alert.messageText = "Расширение @@gen@@"
        alert.informativeText = "Выберите браузер. Покажу папку нашего расширения: один раз включите режим разработчика на странице расширений и нажмите «Загрузить распакованное». Прежнее расширение OpenClaw отключите, чтобы два исполнителя не спорили за вкладки. Уже открытые браузеры не закрываются; чужие настройки автоматически не меняются."
        alert.addButton(withTitle:"Chrome");alert.addButton(withTitle:"Яндекс");alert.addButton(withTitle:"Позже")
        let choice=alert.runModal()
        guard choice == .alertFirstButtonReturn || choice == .alertSecondButtonReturn else{return}
        let browser=choice == .alertFirstButtonReturn ? "chrome":"yandex"
        do {
            let folder=try OwnBrowserSetup.install(browser)
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            let page=URL(string:browser=="chrome" ? "chrome://extensions":"browser://extensions")!
            NSWorkspace.shared.open([page],withApplicationAt:URL(fileURLWithPath:OwnBrowserWire.browsers[browser]!.1),configuration:NSWorkspace.OpenConfiguration(),completionHandler:nil)
        } catch {
            let errorAlert=NSAlert();errorAlert.messageText="Не удалось подключить расширение"
            errorAlert.informativeText=error.localizedDescription;errorAlert.runModal()
        }
    }
    func prepareBrowserBridge(_ config: AgentConfig) {
        // Independent local transport starts even if the legacy relay is unavailable.
        if ownBrowser == nil {
            let own=OwnBrowserBroker(report:{[weak self] label in self?.browserItem.title=label})
            do {
                try own.start();ownBrowser=own
                // Owner requested automatic direct setup. Register only our own
                // exact native-host name from the installed app, never from a
                // development copy; browser extension loading remains explicit.
                if Bundle.main.bundleURL.standardizedFileURL.path=="/Applications/@@name@@.app" {
                    for (browser,spec) in OwnBrowserWire.browsers {
                        let profile=URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Library/Application Support/"+spec.0)
                        if FileManager.default.fileExists(atPath:profile.path),FileManager.default.fileExists(atPath:spec.1){do{_=try OwnBrowserSetup.install(browser)}catch{browserItem.title="Браузеры @@gen@@: требуется настройка…"}}
                    }
                }
            }catch{browserItem.title="Браузер: собственный канал недоступен"}
        }
        BrowserOperationRegistry.handler={ [weak self] payload in
            guard let self else{throw CancellationError()}
            if (payload["op"] as? String ?? "").hasPrefix("browser_extension_") {
                guard let own=self.ownBrowser else{throw AgentError.message("own_browser_unavailable")};return try await own.execute(payload)
            }
            guard let runtime=self.localBrowserRuntime else{throw AgentError.message("legacy_browser_unavailable")};return try await runtime.execute(payload)
        }
        guard browserBridge == nil else { return }
        do {
            let saved = UserDefaults.standard.array(forKey: "browserRelayPorts") as? [Int] ?? (FileManager.default.fileExists(atPath:"/Applications/Yandex.app") ? [24789,24790] : [24789])
            let ports = saved.compactMap { UInt16(exactly: $0) }
            // Absent means the existing cloud duplex transport. A configured but
            // invalid local target fails closed; it must never silently use WAN.
            let local = try BrowserLocalUpstream.selected(UserDefaults.standard.object(forKey: "browserLocalUpstreamConfig")) {
                url, limit in try BrowserBootstrap.ownedFile(url, limit: limit)
            }
            let bridge = try BrowserBridgeTransport(config: config, ports: ports, localUpstream: local) { [weak self] value in
                DispatchQueue.main.async { self?.legacyBrowserStatus=value }
            }
            try bridge.start(); browserBridge = bridge
            if localBrowserRuntime == nil {
                let runtime = LocalBrowserRuntime(config:config,ports:ports,rebind:{ [weak self] local in
                    guard let self else {throw CancellationError()}
                    self.browserBridge?.stop();await self.browserBridge?.waitUntilStopped();self.browserBridge=nil
                    let replacement=try BrowserBridgeTransport(config:config,ports:ports,localUpstream:local){ [weak self] value in
                        DispatchQueue.main.async{self?.legacyBrowserStatus=value}
                    }
                    try replacement.start();self.browserBridge=replacement
                },report:{ [weak self] value in self?.legacyBrowserStatus=value })
                localBrowserRuntime=runtime
                Task{await runtime.restore()}
            }
        } catch { legacyBrowserStatus = "Браузер: прежний канал недоступен" }
    }
    private var terminationSignals: [DispatchSourceSignal] = []
    private var exiting = false
    let legacyConfigPath: String?
    init(configPath: String?) {
        self.legacyConfigPath = configPath; super.init()
        makePermissions = { [weak self] in PermissionsWindowController(scopeEnabled: { [weak self] in self?.useFullDiskAccess == true }) }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        for code in [SIGTERM, SIGINT] {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler { [weak self] in self?.finishExit() }
            source.resume(); terminationSignals.append(source)
        }
        beginGUIStartup()
    }
    func beginGUIStartup(deadline: Date = Date().addingTimeInterval(30)) {
        // The predecessor must exit before acquiring its lock. Return to AppKit
        // immediately so LaunchServices can acknowledge this handoff.
        if let index = CommandLine.arguments.firstIndex(of: "--relaunch-after"),
           CommandLine.arguments.count > index + 1,
           let pid = Int32(CommandLine.arguments[index + 1]), pid > 0, kill(pid, 0) == 0 {
            guard Date() < deadline else { NSApp.terminate(nil); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.beginGUIStartup(deadline: deadline) }
            return
        }
        do {
            let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/@@name@@")
            guard let lock = try GUIInstanceLock.acquire(directory: directory) else { NSApp.terminate(nil); return }
            guiInstance = lock
        } catch {
            fputs("@@name@@: GUI startup refused\n", stderr); NSApp.terminate(nil); return
        }
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(named: NSImage.Name("StatusIconTemplate"))
        icon?.isTemplate = true
        icon?.size = NSSize(width: 18, height: 18)
        item.button?.image = icon
        item.button?.setAccessibilityLabel("@@name@@")
        update(lastStatus)
        let menu = NSMenu()
        menu.addItem(stateItem)
        unlockConnectionItem.target = self; unlockConnectionItem.isHidden = true
        menu.addItem(unlockConnectionItem)
        browserItem.action = #selector(showBrowserSetup); browserItem.target = self
        menu.addItem(browserItem)
        menu.addItem(NSMenuItem(title: "Версия \(agentVersion)", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        let permissionsItem = NSMenuItem(title: "Доступы и разрешения…", action: #selector(showPermissions), keyEquivalent: "")
        permissionsItem.target = self; menu.addItem(permissionsItem)
        loginItem.target = self; menu.addItem(loginItem)
        let retry = NSMenuItem(title: "Переподключить", action: #selector(reconnect), keyEquivalent: ""); retry.target = self; menu.addItem(retry)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Выход", action: #selector(quitApp), keyEquivalent: "q"); quit.target = self; menu.addItem(quit)
        stopComputerItem.target = self; stopComputerItem.isHidden = true
        menu.insertItem(stopComputerItem, at: 1)
        item.menu = menu
        configureUpdates(menu)
        let computer = ComputerUseController.shared
        computer.guiAvailable = true
        computer.onStateChanged = { [weak self, weak computer] active in
            self?.stopComputerItem.title = (computer?.scope == .browser || (computer?.browserAuthorityCount ?? 0) > 0) ? "Остановить управление браузером":"Остановить управление экраном"
            self?.stopComputerItem.isHidden = !active
        }
        computer.onPermissionsNeeded = { [weak self] kind in
            DispatchQueue.main.async { self?.showComputerPermission(kind) }
        }
        refreshLogin()
        finishLaunch()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reconnect), name: NSWorkspace.didWakeNotification, object: nil)
    }
    @objc func stopComputerUse() { ComputerUseController.shared.stop() }
    func configureUpdates(_ menu: NSMenu) {
        guard let path = Bundle.main.url(forResource: "SigningCertificate", withExtension: "pem"),
              let certificate = try? Data(contentsOf: path),
              let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") else { return }
        let updates = AgentUpdater(certificate: certificate, currentBuild: build)
        updater = updates
        // The preceding separator belongs to this block; never interleave status items.
        let position = menu.items.firstIndex(where: { $0.action == #selector(quitApp) }) ?? menu.items.count
        menu.insertItem(updates.checkItem, at: position)
        menu.insertItem(updates.installItem, at: position + 1)
        menu.insertItem(updates.noteItem, at: position + 2)
        menu.insertItem(.separator(), at: position + 3)
        updates.changed = { [weak self] available in
            guard let self, let button = self.item.button else { return }
            self.item.length = available ? 38 : NSStatusItem.squareLength
            self.updateBadge.isHidden = !available
            self.updateBadge.frame = NSRect(x: 24, y: 5, width: 12, height: 12)
            button.imagePosition = available ? .imageLeft : .imageOnly
            button.setAccessibilityLabel(available ? "@@name@@ · доступно обновление" : "@@name@@")
        }
        updateBadge.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Доступно обновление")
        updateBadge.contentTintColor = .systemBlue
        updateBadge.isHidden = true
        item.button?.addSubview(updateBadge)
        updates.reserveInstallation = { [weak self] in
            guard let self, ComputerUseController.shared.sessionID == nil else { return false }
            if let engine = self.engine {
                guard await engine.pauseForUpdate() else { return false }
                guard ComputerUseController.shared.sessionID == nil else { await engine.resumeAfterUpdate(); return false }
            }
            return true
        }
        updates.resumeWork = { [weak self] in await self?.engine?.resumeAfterUpdate() }
        updates.start()
    }
    func showComputerPermission(_ kind: String) { showPermissions() }
    func finishLaunch() {
        configureFirstLaunchAutostart()
        loadConnection()
    }
    @objc func unlockConnection() {
        guard !unlockingConnection else { return }
        unlockingConnection = true
        defer { unlockingConnection = false }
        loadConnection(interactive: true)
    }
    func loadConnection(interactive: Bool = false) {
        do {
            // Import the existing developer pairing once; new installations
            // have no config file and use only the activation code + Keychain.
            // Automatic startup never opens a password dialog. An ACL/locked
            // item is not a missing pairing and must not trigger re-enrollment.
            let reader = ConnectionManager(store: KeychainConnectionStore(interactionAllowed: interactive))
            connectionConfig = try reader.load()
            if connectionConfig == nil, let path = legacyConfigPath, FileManager.default.fileExists(atPath: path) {
                let old = try AgentConfig.load(path)
                try reader.save(old); connectionConfig = old
            }
            unlockConnectionItem.isHidden = true
            if connectionConfig != nil { checkPermissionsAndStart() }
            else { showActivation() }
        } catch {
            update("Сохранённое подключение: нужен доступ к Связке ключей")
            unlockConnectionItem.isHidden = false
        }
    }
    func showActivation(error: String? = nil) {
        update("Нужен код подключения")
        if activationWindow == nil {
            let controller = EnrollmentWindowController()
            controller.activate = { [weak self] code in
                guard let self else { throw AgentError.message("Приложение закрыто") }
                return try await self.connectionManager.activate(code)
            }
            controller.onConnected = { [weak self] config in
                self?.connectionConfig = config; self?.checkPermissionsAndStart()
            }
            controller.onQuit = { [weak self] in self?.quitApp() }
            activationWindow = controller
        }
        activationWindow?.present(error: error)
    }
    func configureFirstLaunchAutostart() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "loginSetupAttempted") else { return }
        // Try once only. A later explicit opt-out must survive every launch.
        defaults.set(true, forKey: "loginSetupAttempted")
        let status = SMAppService.mainApp.status
        if status != .enabled && status != .requiresApproval {
            do { try SMAppService.mainApp.register() }
            catch { loginSetupFailed = true }
        }
        refreshLogin()
    }
    func checkPermissionsAndStart() {
        // Connecting/browser work does not require every optional desktop grant.
        useFullDiskAccess = PermissionLaunchPolicy.canStartWithWholeDisk(
            consent: permissionPreferences.bool(forKey: "wholeDiskApproved"), state: DiskAccess.check())
        permissionsApproved = true; start()
    }
    @objc func showPermissions() {
        if permissions == nil {
            let controller = makePermissions()
            controller.onRestart = { [weak self] verified in
                guard let self else { return }
                if verified { self.permissionPreferences.set(true, forKey: "wholeDiskApproved") }
                if let restart = self.permissionRestart { restart() } else { self.requestExit(relaunch: true) }
            }
            permissions = controller
        }
        permissions?.present()
    }
    func update(_ value: String) {
        lastStatus = value; stateItem.title = value
        item.button?.toolTip = "@@name@@ · \(value)"
        // Keep the template image: AppKit chooses its tint for the menu-bar appearance.
        // Opacity communicates connection state without disabling the menu.
        item.button?.alphaValue = value.hasPrefix("Подключён") ? 1.0 : 0.35
        item.button?.setAccessibilityValue(value)
    }
    func start() {
        guard engine == nil else { return }
        guard updater?.installerOpen != true else { return }
        guard var c = connectionConfig else { showActivation(); return }
        guard permissionsApproved else { showPermissions(); return }
        do {
            // Whole-disk scope is enabled only after the owner's onboarding choice.
            // OS file ownership, protected system volumes and TCC still apply.
            if useFullDiskAccess { c.allowed_roots = ["/"] }
            connectionGeneration += 1; let generation = connectionGeneration
            let e = try AgentEngine(config: c) { [weak self] s in DispatchQueue.main.async {
                guard let self, !self.exiting, self.connectionGeneration == generation else { return }
                self.update(s)
            } }
            engine = e
            update("Подключение…")
            task = Task { await e.run() }
        } catch { update("Нет конфигурации · \(error.localizedDescription)") }
    }
    func refreshLogin() {
        let s = SMAppService.mainApp.status
        loginItem.state = (s == .enabled || s == .requiresApproval) ? .on : .off
        if s == .requiresApproval { loginItem.title = "Автозапуск: подтвердить в настройках…" }
        else if loginSetupFailed && s != .enabled { loginItem.title = "Включить автозапуск повторно…" }
        else { loginItem.title = "Запускать при входе" }
    }
    @objc func toggleLogin() {
        UserDefaults.standard.set(true, forKey: "loginSetupAttempted")
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            loginSetupFailed = false
        } catch {
            let alert = NSAlert(); alert.messageText = "Не удалось изменить автозапуск"; alert.informativeText = error.localizedDescription; alert.runModal()
        }
        refreshLogin()
    }
    @objc func reconnect() {
        if let engine { Task { await engine.reconnect() } }
        else { start() }
    }
    @objc func quitApp() { requestExit(relaunch: false) }
    func requestExit(relaunch: Bool) {
        Task {
            let active = await engine?.activeJobCount() ?? 0
            DispatchQueue.main.async {
                if active > 0 {
                    let alert = NSAlert()
                    alert.messageText = "Выполняются команды: \(active)"
                    alert.informativeText = "При выходе связь закроется. Отдельные процессы могут продолжить работу, а их результат — остаться неизвестным."
                    alert.addButton(withTitle: relaunch ? "Перезапустить" : "Выйти"); alert.addButton(withTitle: "Отмена")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
                if relaunch {
                    let options = NSWorkspace.OpenConfiguration()
                    options.createsNewApplicationInstance = true
                    options.arguments = ["--relaunch-after", String(ProcessInfo.processInfo.processIdentifier)]
                    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options) { _, error in
                        DispatchQueue.main.async {
                            if let error {
                                let alert = NSAlert(); alert.messageText = "Не удалось перезапустить приложение"
                                alert.informativeText = error.localizedDescription; alert.runModal()
                            } else { self.finishExit() }
                        }
                    }
                } else { self.finishExit(suppressBrowserWake: true) }
            }
        }
    }
    func finishExit(suppressBrowserWake: Bool = false) {
        guard !exiting else { return }; exiting = true
        guard guiInstance != nil else { NSApp.terminate(nil); return }
        updater?.stop()
        // Store the explicit Quit before closing IPC; reconnect cannot undo it.
        if suppressBrowserWake { BrowserWakePolicy.setSuppressed(true) }
        ComputerUseController.shared.stop()
        ownBrowser?.stop()
        localBrowserRuntime?.stop();BrowserOperationRegistry.handler=nil
        browserBridge?.stop()
        permissions?.dismiss(); connectionGeneration += 1
        task?.cancel()
        ScreenCaptureSetup.cancelPending()
        Task { await engine?.stop(); DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    func applicationWillTerminate(_ notification: Notification) {
        guard guiInstance != nil else { return }
        ComputerUseController.shared.stop();ownBrowser?.stop();localBrowserRuntime?.stop();browserBridge?.stop(); task?.cancel()
    }
}

let args = CommandLine.arguments
if args.contains("--own-browser-native") {exit(OwnBrowserNativeHost.run(args))}
if args.contains("--browser-bootstrap") { exit(BrowserBootstrap.run(arguments:args)) }
// Preflight-only helper: MUST exit before config, Keychain, autostart or AppKit.
if args.contains("--disk-permission-status") {
    print(DiskAccess.check().rawValue); exit(0)
}
if args.contains("--screen-permission-status") {
    print(CGPreflightScreenCaptureAccess() ? "granted" : "denied")
    exit(0)
}
func argument(_ flag: String) -> String? {
    if let i = args.firstIndex(of: flag), args.count > i+1 { return args[i+1] }; return nil
}
let base = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
let defaultConfig = base.appendingPathComponent("config/device.json").path
let configPath = argument("--config") ?? UserDefaults.standard.string(forKey: "configPath") ?? defaultConfig
if args.contains("--version") { print(agentVersion); exit(0) }
if args.contains("--headless") {
    do {
        let config = try AgentConfig.load(configPath)
        let engine = try AgentEngine(config: config) { s in fputs("\(s)\n", stderr) }
        Task { await engine.run() }
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        source.setEventHandler { Task { await engine.stop(); exit(0) } }
        interrupt.setEventHandler { Task { await engine.stop(); exit(0) } }
        source.resume(); interrupt.resume()
        dispatchMain()
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
} else {
    // Recheck the wake fence here too: an openApplication request may have
    // been queued just before the owner confirmed Quit in the previous process.
    if args.contains("--browser-auto-wake") && !BrowserWakePolicy.allowed() { exit(0) }
    BrowserWakePolicy.setSuppressed(false)
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let legacyPath = argument("--config") ?? UserDefaults.standard.string(forKey: "configPath") ?? defaultConfig
        let delegate = AppDelegate(configPath: legacyPath)
        app.delegate = delegate
        app.run()
    }
}
