import AppKit
import Darwin
import ApplicationServices
import ScreenCaptureKit

// macOS has no public API for Full Disk Access. Probe only the ability to open
// a protected file, then close it without reading bytes. This is an empirical
// access check, not a public grant-state API; actual operations handle OS errors.
// Missing/unexpected probe failures are unknown, never a successful grant.
enum DiskAccessState: String {
    case available, denied, unknown
}
enum PermissionLaunchPolicy {
    static func canStartWithWholeDisk(consent: Bool, state: DiskAccessState) -> Bool {
        consent && state == .available
    }

}
struct DiskAccess {
    // Same signed executable, no AppKit/config/Keychain startup and no bytes read.
    static func fresh() async -> DiskAccessState {
        guard Bundle.main.bundleURL.pathExtension == "app", let executable = Bundle.main.executableURL else { return .unknown }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process(), output = Pipe()
                process.executableURL = executable; process.arguments = ["--disk-permission-status"]
                process.standardOutput = output; process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { continuation.resume(returning: .unknown); return }
                let deadline = Date().addingTimeInterval(2)
                while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL); continuation.resume(returning: .unknown); return }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                guard process.terminationStatus == 0, data.count <= 16, let text = String(data: data, encoding: .utf8) else { continuation.resume(returning: .unknown); return }
                continuation.resume(returning: DiskAccessState(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .unknown)
            }
        }
    }
    static func check(path: String) -> DiskAccessState { check(paths: [path]) }
    static func check(paths: [String] = ["/Library/Application Support/com.apple.TCC/TCC.db",
                                       NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"]) -> DiskAccessState {
        // The user database can be absent on an otherwise authorized Mac.
        // Fall back only for a missing target, never past a denial or other error.
        for path in paths {
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 {
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unknown }
                return .available
            }
            let error = errno
            if error == ENOENT { continue }
            return error == EPERM || error == EACCES ? .denied : .unknown
        }
        return .unknown
    }
}

// This is a settings dashboard, not a permission wizard or connection workflow.
// A closed dashboard owns no timers, observers, requests or continuation actions.
final class PermissionsWindowController: NSWindowController, NSWindowDelegate {
    var onRestart: (@MainActor (Bool) -> Void)?
    let diskProbe: @MainActor () -> DiskAccessState
    let freshDiskProbe: @MainActor () async -> DiskAccessState
    let scopeEnabled: @MainActor () -> Bool
    let stepProbe: @MainActor (DesktopPermissionStep) -> Bool
    let requestStep: @MainActor (DesktopPermissionStep) -> Void
    let openSettings: @MainActor (String) -> Void
    private let presentWindow: @MainActor (NSWindow) -> Void
    let fileButton = NSButton(title: "Настройки", target: nil, action: nil)
    let restartButton = NSButton(title: "Перезапустить @@acc@@", target: nil, action: nil)
    let closeButton = NSButton(title: "Закрыть", target: nil, action: nil)
    let fileStatus = NSTextField(wrappingLabelWithString: "Не проверено")
    let detailLabel = NSTextField(wrappingLabelWithString: "")
    private var statusLabels: [DesktopPermissionStep: NSTextField] = [:]
    private var requestButtons: [DesktopPermissionStep: NSButton] = [:]
    private var settingsButtons: [DesktopPermissionStep: NSButton] = [:]
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var freshTask: Task<Void, Never>?
    private var generation = 0
    private var freshDisk: DiskAccessState?
    private var visitedSettings = false
    private var applying = false
    private(set) var isPresenting = false
    var isPolling: Bool { timer != nil }
    var hasActivationObserver: Bool { observer != nil }
    var fileState: DiskAccessState { freshDisk ?? diskProbe() }

    init(diskProbe: @escaping @MainActor () -> DiskAccessState = { DiskAccess.check() },
         freshDiskProbe: @escaping @MainActor () async -> DiskAccessState = { await DiskAccess.fresh() },
         scopeEnabled: @escaping @MainActor () -> Bool = { false },
         stepProbe: @escaping @MainActor (DesktopPermissionStep) -> Bool = {
             $0 == .screen ? ScreenPermissionStatus.shared.allowed : DesktopPermissionAccess.check($0)
         },
         requestStep: @escaping @MainActor (DesktopPermissionStep) -> Void = { DesktopPermissionAccess.request($0) },
         openSettings: @escaping @MainActor (String) -> Void = { pane in
             if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane), NSWorkspace.shared.open(url) { return }
             NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
         },
         presentWindow: @escaping @MainActor (NSWindow) -> Void = { window in
             NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
         }) {
        self.diskProbe = diskProbe; self.freshDiskProbe = freshDiskProbe
        self.scopeEnabled = scopeEnabled; self.stepProbe = stepProbe
        self.requestStep = requestStep; self.openSettings = openSettings; self.presentWindow = presentWindow
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 610), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Доступы и разрешения"; window.isReleasedWhenClosed = false
        super.init(window: window); window.delegate = self; buildUI(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { timer?.invalidate(); freshTask?.cancel(); if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(stack)
        let title = NSTextField(labelWithString: "Разрешения @@gen@@")
        title.font = .systemFont(ofSize: 20, weight: .semibold); stack.addArrangedSubview(title)
        let intro = NSTextField(wrappingLabelWithString: "Включайте только то, что нужно для ваших задач. Разрешения независимы: настраивать всё сразу не требуется.")
        intro.font = .systemFont(ofSize: 13); intro.preferredMaxLayoutWidth = 592; stack.addArrangedSubview(intro)
        func row(_ title: String, _ description: String, _ status: NSTextField, _ buttons: NSView) {
            let heading = NSTextField(labelWithString: title); heading.font = .systemFont(ofSize: 13, weight: .semibold)
            let subtitle = NSTextField(wrappingLabelWithString: description); subtitle.font = .systemFont(ofSize: 11); subtitle.textColor = .secondaryLabelColor; subtitle.preferredMaxLayoutWidth = 246
            let labels = NSStackView(views: [heading, subtitle]); labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 3
            status.font = .systemFont(ofSize: 11); status.preferredMaxLayoutWidth = 108
            let line = NSStackView(views: [labels, status, buttons]); line.spacing = 10; line.alignment = .centerY
            labels.widthAnchor.constraint(equalToConstant: 246).isActive = true
            status.widthAnchor.constraint(equalToConstant: 108).isActive = true
            buttons.widthAnchor.constraint(equalToConstant: 218).isActive = true
            line.heightAnchor.constraint(equalToConstant: 52).isActive = true
            stack.addArrangedSubview(line)
        }
        fileButton.target = self; fileButton.action = #selector(fileAction); fileButton.bezelStyle = .rounded
        row("Защищённые файлы", "Полный доступ к диску. Без него можно продолжать с доступными папками.", fileStatus, fileButton)
        let descriptions: [(DesktopPermissionStep, String, String)] = [
            (.accessibility, "Управление интерфейсом", "Кнопки, поля и окна приложений."),
            (.screen, "Изображение экрана", "Снимки для задач, где нужно видеть экран."),
            (.inputMonitoring, "Отслеживание ввода", "Проверка, что цель управления не изменилась."),
            (.automationFinder, "Файлы через Finder", "Действия в Finder по вашей задаче."),
            (.automationEvents, "Системные действия", "Действия через System Events по вашей задаче.")]
        for (index, value) in descriptions.enumerated() {
            let (step, name, description) = value
            let status = NSTextField(wrappingLabelWithString: "Не проверено"); statusLabels[step] = status
            let request = NSButton(title: "Запросить", target: self, action: #selector(stepAction(_:)))
            request.tag = index; request.bezelStyle = .rounded; requestButtons[step] = request
            let settings = NSButton(title: "Настройки", target: self, action: #selector(settingsAction(_:))); settings.tag = index; settings.bezelStyle = .rounded; settingsButtons[step] = settings
            let buttons = NSStackView(views: [request, settings]); buttons.spacing = 6; buttons.distribution = .fillEqually
            row(name, description, status, buttons)
        }
        detailLabel.font = .systemFont(ofSize: 12); detailLabel.textColor = .secondaryLabelColor; detailLabel.preferredMaxLayoutWidth = 592
        detailLabel.heightAnchor.constraint(equalToConstant: 44).isActive = true; stack.addArrangedSubview(detailLabel)
        restartButton.target = self; restartButton.action = #selector(restartAction); restartButton.bezelStyle = .rounded
        closeButton.target = self; closeButton.action = #selector(dismiss); closeButton.bezelStyle = .rounded; closeButton.keyEquivalent = "\u{1b}"
        let actions = NSStackView(views: [restartButton, NSView(), closeButton]); actions.spacing = 12; stack.addArrangedSubview(actions)
        for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24), stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20), stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20)])
    }
    func present() {
        dismissWork(); generation += 1; isPresenting = true; freshDisk = nil; visitedSettings = false; applying = false
        refresh(); checkFreshDisk()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isPresenting else { return }; self.refresh(); self.checkFreshDisk()
        }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.isPresenting else { return }; self.refresh(); self.checkFreshDisk()
        }; self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        if let window { presentWindow(window) }
    }
    func refresh() {
        guard isPresenting else { return }
        let native = diskProbe(), state = fileState
        switch state {
        case .available:
            fileStatus.stringValue = scopeEnabled() && native == .available ? "Включено" : "Нужно применить"
            fileStatus.textColor = scopeEnabled() && native == .available ? .systemGreen : .systemOrange
            fileButton.title = scopeEnabled() && native == .available ? "Настройки" : "Применить и перезапустить"
        case .denied:
            fileStatus.stringValue = freshTask != nil && freshDisk == nil ? "Проверяется…" : "Нет доступа"
            fileStatus.textColor = .secondaryLabelColor; fileButton.title = "Открыть настройки"
        case .unknown:
            fileStatus.stringValue = freshTask != nil ? "Проверяется…" : "Не удалось проверить"
            fileStatus.textColor = .secondaryLabelColor; fileButton.title = "Открыть настройки"
        }
        fileButton.isEnabled = !applying
        if applying { fileButton.title = "Проверяю…"; fileStatus.stringValue = "Проверяется…" }
        for step in DesktopPermissionStep.allCases {
            let granted = stepProbe(step)
            statusLabels[step]?.stringValue = granted ? "Включено" : "Не подтверждено"
            statusLabels[step]?.textColor = granted ? .systemGreen : .secondaryLabelColor
            requestButtons[step]?.isEnabled = !granted && !applying
            settingsButtons[step]?.isEnabled = !applying
        }
        restartButton.isEnabled = !applying && (visitedSettings || (state == .available && (!scopeEnabled() || native != .available)))
        detailLabel.stringValue = state == .available && (!scopeEnabled() || native != .available)
            ? "Доступ обнаружен. Нажмите «Применить и перезапустить», чтобы @@short@@ могла использовать этот доступ."
            : visitedSettings ? "Изменили разрешение в macOS, а статус остался прежним? Можно перезапустить @@acc@@ и проверить заново."
            : "Возвращайтесь сюда, когда нужна отдельная функция. Закрытие окна не запускает другие настройки."
    }
    func checkFreshDisk() {
        guard isPresenting, freshTask == nil else { return }
        let token = generation; let fetch = freshDiskProbe
        freshTask = Task { @MainActor [weak self] in
            guard self?.isPresenting == true, self?.generation == token, !Task.isCancelled else { return }
            let state = await fetch()
            guard let self, self.isPresenting, self.generation == token, !Task.isCancelled else { return }
            self.freshDisk = state; self.freshTask = nil; self.refresh()
        }
        refresh()
    }
    @objc func fileAction() {
        guard isPresenting, !applying else { return }
        if fileState == .available && (!scopeEnabled() || diskProbe() != .available) {
            visitedSettings = true; applying = true
            let token = generation; let fetch = freshDiskProbe
            freshTask?.cancel()
            freshTask = Task { @MainActor [weak self] in
                guard self?.isPresenting == true, self?.generation == token, !Task.isCancelled else { return }
                let state = await fetch()
                guard let self, self.isPresenting, self.generation == token, !Task.isCancelled else { return }
                self.freshDisk = state; self.freshTask = nil; self.applying = false
                guard state == .available else { self.refresh(); return }
                self.dismiss(); self.onRestart?(true)
            }
            refresh()
        } else { visitedSettings = true; openSettings("Privacy_AllFiles"); refresh() }
    }
    private func selected(_ sender: NSButton) -> DesktopPermissionStep? {
        let all = DesktopPermissionStep.allCases; return all.indices.contains(sender.tag) ? all[sender.tag] : nil
    }
    @objc func stepAction(_ sender: NSButton) {
        guard isPresenting, !applying, let step = selected(sender), !stepProbe(step) else { return }
        visitedSettings = true
        let token = generation; requestStep(step)
        guard isPresenting, generation == token else { return }; refresh()
    }
    @objc func settingsAction(_ sender: NSButton) {
        guard isPresenting, !applying, let step = selected(sender) else { return }
        visitedSettings = true; refresh()
        let pane: String
        switch step {
        case .accessibility: pane = "Privacy_Accessibility"
        case .screen: pane = "Privacy_ScreenCapture"
        case .inputMonitoring: pane = "Privacy_ListenEvent"
        case .automationFinder, .automationEvents: pane = "Privacy_Automation"
        }
        openSettings(pane)
    }
    @objc func restartAction() {
        guard isPresenting, restartButton.isEnabled else { return }
        // Unverified permission must not be promoted by a restart alone.
        dismiss(); onRestart?(false) // Only the explicit file Apply action may widen file scope.
    }
    private func dismissWork() {
        timer?.invalidate(); timer = nil; freshTask?.cancel(); freshTask = nil
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
    }
    @objc func dismiss() { isPresenting = false; generation += 1; dismissWork(); close() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { dismiss(); return false }
}


// Capability verification, not a control session. Screen verification discards one
// local pixel; no image is saved/sent and the pointer never moves.
enum DesktopPermissionStep: Hashable, CaseIterable {
    case accessibility, screen, inputMonitoring, automationFinder, automationEvents
    static func next(accessibility: Bool, screen: Bool, inputMonitoring: Bool = true,
                     finderAutomation: Bool = true, eventsAutomation: Bool = true) -> DesktopPermissionStep? {
        if !accessibility { return .accessibility }
        if !screen { return .screen }
        if !inputMonitoring { return .inputMonitoring }
        if !finderAutomation { return .automationFinder }
        if !eventsAutomation { return .automationEvents }
        return nil
    }
    var bundleID: String? {
        switch self {
        case .automationFinder: return "com.apple.finder"
        case .automationEvents: return "com.apple.systemevents"
        default: return nil
        }
    }
}

@MainActor final class ScreenCaptureReadiness {
    private(set) var ready = false
    private(set) var checking = false
    private(set) var lastFailure: String?
    private var task: Task<Void, Never>?
    private var nativeTaskID: Int?
    private var timeoutTask: Task<Void, Never>?
    private let timeoutNanoseconds: UInt64
    private var generation = 0
    private let probe: () -> Bool
    private let capture: () async throws -> Void
    init(probe: @escaping @MainActor () -> Bool, timeoutNanoseconds: UInt64 = 15_000_000_000,
         capture: @escaping () async throws -> Void) {
        self.probe = probe; self.capture = capture; self.timeoutNanoseconds = timeoutNanoseconds
    }
    func begin() {
        guard probe() else { invalidate(); return }
        guard !ready, !checking, task == nil else { return }
        generation += 1
        let attempt = generation
        nativeTaskID = attempt
        checking = true; lastFailure = nil
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == attempt { self.checking = false }
                if self.nativeTaskID == attempt {
                    self.timeoutTask?.cancel(); self.timeoutTask = nil
                    self.task = nil; self.nativeTaskID = nil
                }
            }
            guard !Task.isCancelled else { return }
            do {
                try await self.capture()
                guard !Task.isCancelled, self.generation == attempt, self.probe() else { return }
                self.ready = true
            } catch {
                guard !Task.isCancelled, self.generation == attempt else { return }
                self.ready = false; self.lastFailure = error.localizedDescription
            }
        }
        timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await Task.sleep(nanoseconds: self.timeoutNanoseconds) } catch { return }
            guard self.generation == attempt, self.checking else { return }
            self.cancelPending(); self.ready = false
            self.lastFailure = "macOS не завершила проверку доступа. Перезапустите приложение или настройте позже."
        }
    }
    func cancelPending() {
        generation += 1; task?.cancel(); timeoutTask?.cancel(); timeoutTask = nil; checking = false
    }
    func invalidate() { cancelPending(); ready = false }
    func currentReady() -> Bool {
        guard probe() else { invalidate(); return false }
        return ready
    }
}

@MainActor enum ScreenCaptureSetup {
    static let readiness = ScreenCaptureReadiness(probe: { ScreenPermissionStatus.shared.allowed }, capture: {
        guard #available(macOS 14.0, *) else {
            throw NSError(domain: "@@stem@@ScreenCapture", code: 14, userInfo: [NSLocalizedDescriptionKey: "Снимки экрана требуют macOS 14 или новее"])
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first else {
            throw NSError(domain: "@@stem@@ScreenCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не найден доступный экран"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = 1; configuration.height = 1
        configuration.showsCursor = false; configuration.capturesAudio = false
        _ = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
    })
    static var ready: Bool { readiness.currentReady() }
    static var checking: Bool { readiness.checking }
    static var lastFailure: String? { readiness.lastFailure }
    static func begin() { readiness.begin() }
    static func cancelPending() { readiness.cancelPending() }
}

@MainActor struct DesktopPermissionAccess {
    static func automation(_ bundleID: String, ask: Bool) -> Bool {
        // Apple Events cannot preflight an address with no running receiver.
        // Do not flood the system log with procNotFound on the refresh timer.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return false }
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        let status = bytes.withUnsafeBytes { AECreateDesc(DescType(typeApplicationBundleID), $0.baseAddress, $0.count, &target) }
        guard status == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask) == noErr
    }
    static func requestAutomation(_ bundleID: String) {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            _ = automation(bundleID, ask: true)
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        // Launch the target only on an explicit permission-button action, then
        // ask as @@name@@ itself. No AppleScript helper gets the consent.
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            guard app != nil, error == nil else { return }
            DispatchQueue.main.async { _ = automation(bundleID, ask: true) }
        }
    }
    static func check(_ step: DesktopPermissionStep) -> Bool {
        switch step {
        case .accessibility: return AXIsProcessTrusted()
        case .screen: return ScreenPermissionStatus.shared.allowed
        case .inputMonitoring: return CGPreflightListenEventAccess()
        case .automationFinder, .automationEvents: return automation(step.bundleID!, ask: false)
        }
    }
    static func request(_ step: DesktopPermissionStep) {
        // The macOS consent dialog offers its own settings navigation. Opening
        // the pane here as well races that modal and causes duplicate UI.
        switch step {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        case .screen:
            if !ScreenPermissionStatus.shared.allowed { _ = CGRequestScreenCaptureAccess() }
            ScreenPermissionStatus.shared.refresh(force: true)
            // Settings review never starts a capture; the requested feature checks its own access.
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        case .automationFinder, .automationEvents:
            requestAutomation(step.bundleID!)
        }
    }
    static func missing() -> DesktopPermissionStep? { DesktopPermissionStep.allCases.first { !check($0) } }
}
