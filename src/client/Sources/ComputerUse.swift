import AppKit
import ApplicationServices
import ScreenCaptureKit

// Fresh-process preflight avoids the stale per-process screen-permission cache
// after the owner changes Settings and chooses Later instead of relaunching.
// The helper is this same signed executable: no script/Terminal gets the grant.
@MainActor final class ScreenPermissionStatus {
    static let shared = ScreenPermissionStatus()
    private var fresh: Bool?
    private var checkedAt = Date.distantPast
    private var pending = false
    private let native: () -> Bool
    private let fetch: () async -> Bool?
    init(native: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
         fetch: @escaping () async -> Bool? = { await ScreenPermissionStatus.freshScreenPermission() }) {
        self.native = native; self.fetch = fetch
    }
    var allowed: Bool {
        refresh()
        // An expired helper result is never used to authorize a new capture.
        if Date().timeIntervalSince(checkedAt) < 3, let fresh { return fresh }
        return checkedAt == .distantPast ? native() : false
    }
    func refresh(force: Bool = false) {
        guard !pending, force || Date().timeIntervalSince(checkedAt) >= 2 else { return }
        pending = true
        Task { @MainActor in
            let result = await fetch()
            self.fresh = result; self.checkedAt = Date(); self.pending = false
        }
    }
    func refreshAndWait() async {
        refresh(force: true)
        for _ in 0..<125 {
            if !pending || Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    // Run on a background thread, with a strict bound and no GUI/Keychain/login
    // initialization. A missing/malformed result stays unknown, not granted.
    nonisolated static func freshScreenPermission() async -> Bool? {
        guard Bundle.main.bundleURL.pathExtension == "app", let executable = Bundle.main.executableURL else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process(), output = Pipe()
                process.executableURL = executable
                process.arguments = ["--screen-permission-status"]
                process.standardOutput = output; process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { continuation.resume(returning: nil); return }
                let deadline = Date().addingTimeInterval(2)
                while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                    continuation.resume(returning: nil); return
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                guard process.terminationStatus == 0, data.count <= 16,
                      let text = String(data: data, encoding: .utf8) else {
                    continuation.resume(returning: nil); return
                }
                switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "granted": continuation.resume(returning: true)
                case "denied": continuation.resume(returning: false)
                default: continuation.resume(returning: nil)
                }
            }
        }
    }
}

@MainActor protocol DesktopDriver: AnyObject {
    var accessibility: Bool { get }
    var screenCapture: Bool { get }
    var independentMouseAvailable: Bool { get }
    var stopHandler: (() -> Void)? { get set }
    func observationTarget() throws -> [String: Any]
    func pointer() -> CGPoint
    func focusedPoint() -> CGPoint?
    func presentPointer(_ point: CGPoint)
    func cancelInput()
    func move(_ point: CGPoint, dragging: Bool) throws
    func mouse(_ point: CGPoint, down: Bool, right: Bool, count: Int) throws
    func type(_ text: String) throws
    func key(_ key: String) throws
    func scroll(_ lines: Int32) throws
    func focus(_ app: String) throws
    func bind(_ app: String, windowID: Int64?) throws
    func inspect(_ app: String?, limit: Int) throws -> [String: Any]
    func pointForRef(_ ref: String) throws -> CGPoint
    func pressRef(_ ref: String) throws
    func capture(_ display: CGDirectDisplayID, width: Int) async throws -> [String: Any]
}
@MainActor extension DesktopDriver {
    func bind(_ app: String, windowID: Int64?) throws {
        guard windowID == nil else { throw AgentError.message("Драйвер не поддерживает точную привязку окна") }
        try focus(app)
    }
    func observationTarget() throws -> [String: Any] { throw AgentError.message("Драйвер не предоставляет точное окно") }
    func cancelInput() {}
    var independentMouseAvailable: Bool { false }
}

@MainActor protocol CursorPresentation: AnyObject {
    func setStopHandler(_ handler: @escaping () -> Void)
    func show()
    func place(_ point: CGPoint, activity: String)
    func pulse()
    func hide()
}

@MainActor extension CursorPresentation {
    func setStopHandler(_ handler: @escaping () -> Void) {}
}

// Process-addressed input never posts at a global event tap. A window-local
// coordinate setter is required by AppKit; absent private API fails closed.
@MainActor final class ProcessTargetInput {
    struct WindowTarget {
        let application: NSRunningApplication
        let number: Int64
        let bounds: CGRect
        let element: AXUIElement
    }
    struct PressedMouse {
        let target: WindowTarget
        let right: Bool
        let count: Int
    }
    typealias WindowLocationSetter = @convention(c) (CGEvent, CGPoint) -> Void
    static let marker: Int64 = 0x5241495341
    static let windowLocationSetter: WindowLocationSetter? = {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(address, to: WindowLocationSetter.self)
    }()
    // Exact WindowServer identity. Optional private read-only bridge: refuse
    // when unavailable rather than guessing by title or decorative bounds.
    typealias AXWindowNumberReader = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> Int32
    static let axWindowNumberReader: AXWindowNumberReader? = {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(address, to: AXWindowNumberReader.self)
    }()
    private func windowNumber(_ element: AXUIElement) throws -> Int64 {
        guard let reader = Self.axWindowNumberReader else { throw AgentError.message("Точная привязка AX-окна недоступна в этой версии macOS") }
        var number: UInt32 = 0
        guard reader(element, &number) == 0, number > 0 else { throw AgentError.message("Не удалось прочитать точный номер AX-окна") }
        return Int64(number)
    }
    private(set) var application: NSRunningApplication?
    private var pressed: PressedMouse?
    private var explicitWindow: Int64?
    private var eventNumber: Int64 = 0
    private var previousPoint: CGPoint?
    private var lastPoint = CGPoint.zero
    private(set) var observationRequired = false
    func invalidateObservation() { release(); observationRequired = true }
    func didObserve() { observationRequired = false }
    func requireObservation() throws {
        guard !observationRequired else { throw AgentError.message("Интерфейс изменён пользователем. Прочитайте его заново перед вводом.") }
    }
    func requireObservedApplication(allowInactive: Bool = false) throws -> NSRunningApplication {
        try requireObservation()
        return try requireApplication(allowInactive: allowInactive)
    }
    var independentMouseAvailable: Bool { Self.windowLocationSetter != nil }
    func pin(_ application: NSRunningApplication) {
        release()
        self.application = application
        explicitWindow = nil
        observationRequired = false
        previousPoint = nil
    }
    func pin(_ application: NSRunningApplication, windowID: Int64) throws {
        pin(application)
        explicitWindow = windowID
        do { _ = try window(observing: true) }
        catch { clear(); throw error }
    }
    func requireApplication(allowInactive: Bool = false) throws -> NSRunningApplication {
        guard let application, !application.isTerminated else { throw AgentError.message("Целевое приложение закрыто. Начните новую сессию.") }
        guard allowInactive || application.isActive else { throw AgentError.message("Целевое приложение больше не активно. Вернитесь к нему и прочитайте интерфейс заново.") }
        guard AXIsProcessTrusted() else { throw AgentError.message("Отозван доступ к управлению интерфейсом") }
        return application
    }
    private func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }
    private func bounds(_ element: AXUIElement) throws -> CGRect {
        guard let position = value(element, kAXPositionAttribute), let size = value(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { throw AgentError.message("Не удалось прочитать границы целевого окна") }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &dimensions), dimensions.width > 0, dimensions.height > 0 else { throw AgentError.message("Некорректные границы целевого окна") }
        return CGRect(origin: point, size: dimensions)
    }
    func window(at point: CGPoint? = nil, observing: Bool = false) throws -> WindowTarget {
        let application = try (observing ? requireApplication(allowInactive: true) : requireObservedApplication(allowInactive: true))
        let root = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 2)
        let element: AXUIElement
        if let number = explicitWindow {
            let matches = (value(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter { item in
                var pid: pid_t = 0
                return AXUIElementGetPid(item, &pid) == .success && pid == application.processIdentifier && (try? windowNumber(item)) == number
            }
            guard matches.count == 1 else { throw AgentError.message("Точное AX-окно не определено однозначно") }
            element = matches[0]
        } else {
            guard let raw = value(root, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw AgentError.message("Укажите точное окно целевого приложения") }
            element = raw as! AXUIElement
        }
        let frame = try bounds(element)
        if let point, !frame.contains(point) { throw AgentError.message("Координаты вне целевого окна. Прочитайте интерфейс заново.") }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let exactNumber = try windowNumber(element)
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == application.processIdentifier,
              explicitWindow == nil || explicitWindow == exactNumber else { throw AgentError.message("Принадлежность AX-окна изменилась") }
        let candidates = windows.filter { entry in
            (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner &&
            (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
            (entry[kCGWindowNumber as String] as? NSNumber)?.int64Value == exactNumber
        }
        guard candidates.count == 1 else { throw AgentError.message("Точное окно закрыто или недоступно") }
        return WindowTarget(application: application, number: exactNumber, bounds: frame, element: element)
    }
    private func check(_ target: WindowTarget, point: CGPoint) throws {
        let application = try requireApplication()
        guard application.processIdentifier == target.application.processIdentifier,
              try bounds(target.element) == target.bounds,
              target.bounds.contains(point) else { throw AgentError.message("Целевое окно изменилось. Перетаскивание остановлено.") }
        let current = try window(at: point)
        guard current.number == target.number else { throw AgentError.message("Активное окно изменилось. Перетаскивание остановлено.") }
    }
    private func address(_ event: CGEvent, to target: WindowTarget, point: CGPoint) throws {
        guard let setter = Self.windowLocationSetter else { throw AgentError.message("Независимый мышиный ввод недоступен в этой версии macOS. Системный курсор не используется.") }
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.application.processIdentifier))
        // Native NSEvent.windowNumber is separate from public hit-test fields.
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: target.number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: target.number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: target.number)
        event.location = point
        setter(event, CGPoint(x: point.x-target.bounds.minX, y: point.y-target.bounds.minY))
    }
    private func post(_ event: CGEvent, to target: WindowTarget) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.postToPid(target.application.processIdentifier)
    }
    private func mouseEvent(_ point: CGPoint, type: CGEventType, right: Bool, count: Int, target: WindowTarget) throws {
        let releasing = type == .leftMouseUp || type == .rightMouseUp
        guard releasing || target.application.isActive else { throw AgentError.message("Координатный ввод в фоновое приложение не проверен; используйте AX-ref. Активации и HID fallback нет.") }
        guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left) else { throw AgentError.message("Не удалось создать независимое мышиное событие") }
        try address(event, to: target, point: point)
        eventNumber += 1
        event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        let moving = type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged
        let from = moving ? (previousPoint ?? point) : point
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x-from.x).rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y-from.y).rounded()))
        let pressing = type == .leftMouseDown || type == .rightMouseDown || type == .leftMouseDragged || type == .rightMouseDragged
        event.setDoubleValueField(.mouseEventPressure, value: pressing ? 1 : 0)
        event.flags = .maskNonCoalesced
        post(event, to: target)
        previousPoint = point; lastPoint = point
    }
    func mouse(_ point: CGPoint, down: Bool, right: Bool, count: Int) throws {
        if down {
            guard pressed == nil else { throw AgentError.message("Кнопка независимой мыши уже нажата") }
            let target = try window(at: point)
            try mouseEvent(point, type: right ? .rightMouseDown : .leftMouseDown, right: right, count: count, target: target)
            pressed = PressedMouse(target: target, right: right, count: count)
        } else if let pressed {
            // Release the captured recipient, never whichever window is now active.
            defer { self.pressed = nil }
            if !pressed.target.application.isTerminated {
                try mouseEvent(point, type: pressed.right ? .rightMouseUp : .leftMouseUp, right: pressed.right, count: pressed.count, target: pressed.target)
            }
        }
    }
    func hover(_ point: CGPoint) throws {
        let target = try window()
        // The presentation can cross desktop space, but addressed hover is
        // submitted only inside the pinned window, never to another app.
        if target.application.isActive && target.bounds.contains(point) {
            try mouseEvent(point, type: .mouseMoved, right: false, count: 0, target: target)
        }
    }
    func drag(_ point: CGPoint) throws {
        guard let pressed else { throw AgentError.message("Перетаскивание без нажатой кнопки") }
        try check(pressed.target, point: point)
        try mouseEvent(point, type: pressed.right ? .rightMouseDragged : .leftMouseDragged, right: pressed.right, count: pressed.count, target: pressed.target)
    }
    func release() {
        guard pressed != nil else { return }
        try? mouse(lastPoint, down: false, right: false, count: 1)
    }
    func clear() { release(); application = nil; explicitWindow = nil; previousPoint = nil; observationRequired = false }
    private func keyboard(_ characters: String, keyCode: CGKeyCode, flags: NSEvent.ModifierFlags) throws {
        let target = try window()
        guard target.application.isActive else { throw AgentError.message("Клавиатурный ввод в фоновое приложение не проверен; активации и fallback нет") }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let native = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(target.number), context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode), let event = native.cgEvent else { throw AgentError.message("Не удалось создать адресное клавиатурное событие") }
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.application.processIdentifier))
            // Bridging NSEvent to CGEvent can discard explicit characters and
            // modifier flags. Set both on the submitted event, independent of
            // the owner's currently selected keyboard layout.
            event.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            let units = Array(characters.utf16)
            units.withUnsafeBufferPointer { buffer in
                event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!)
            }
            post(event, to: target)
        }
    }
    func type(_ text: String) throws {
        for characters in NativeDesktopDriver.textChunks(text) {
            _ = try requireApplication()
            let string = characters.withUnsafeBufferPointer { String(utf16CodeUnits: $0.baseAddress!, count: $0.count) }
            try keyboard(string, keyCode: 0, flags: [])
        }
    }
    func key(_ key: String) throws {
        let parts = key.lowercased().split(separator: "+").map(String.init)
        let codes: [String: CGKeyCode] = ["enter":36,"return":36,"tab":48,"escape":53,"esc":53,"backspace":51,"delete":117,"space":49,"left":123,"right":124,"up":126,"down":125,"home":115,"end":119,"pageup":116,"pagedown":121,"a":0,"b":11,"c":8,"d":2,"e":14,"f":3,"g":5,"h":4,"i":34,"j":38,"k":40,"l":37,"m":46,"n":45,"o":31,"p":35,"q":12,"r":15,"s":1,"t":17,"u":32,"v":9,"w":13,"x":7,"y":16,"z":6,"0":29,"1":18,"2":19,"3":20,"4":21,"5":23,"6":22,"7":26,"8":28,"9":25]
        guard let last = parts.last, let code = codes[last] else { throw AgentError.message("Неизвестная клавиша") }
        var flags: NSEvent.ModifierFlags = []
        for part in parts.dropLast() {
            switch part {
            case "cmd", "command": flags.insert(.command)
            case "ctrl", "control": flags.insert(.control)
            case "alt", "option": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default: throw AgentError.message("Неизвестный модификатор")
            }
        }
        let special: [String:String] = ["enter":"\r","return":"\r","tab":"\t","escape":"\u{1b}","esc":"\u{1b}","space":" ","backspace":"\u{7f}","delete":"\u{f728}","left":"\u{f702}","right":"\u{f703}","up":"\u{f700}","down":"\u{f701}","home":"\u{f729}","end":"\u{f72b}","pageup":"\u{f72c}","pagedown":"\u{f72d}"]
        try keyboard(special[last] ?? (flags.contains(.shift) ? last.uppercased() : last), keyCode: code, flags: flags)
    }
    func scroll(_ lines: Int32, at point: CGPoint) throws {
        let target = try window(at: point)
        guard target.application.isActive else { throw AgentError.message("Фоновая прокрутка не проверена; активации и fallback нет") }
        guard let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { throw AgentError.message("Не удалось создать адресную прокрутку") }
        try address(event, to: target, point: point)
        post(event, to: target)
    }
}

@MainActor final class NativeDesktopDriver: DesktopDriver {
    static let marker: Int64 = 0x5241495341
    var accessibility: Bool { AXIsProcessTrusted() }
    var screenCapture: Bool { ScreenPermissionStatus.shared.allowed }
    var independentMouseAvailable: Bool { input.independentMouseAvailable }
    private let input = ProcessTargetInput()
    private var refs: [String: AXUIElement] = [:]
    private var refsWindow: AXUIElement?
    private var monitor: Any?
    private var deactivation: NSObjectProtocol?
    // These observers invalidate stale targets only, never cancel/hide the session.
    var stopHandler: (() -> Void)? {
        didSet {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if let deactivation { NSWorkspace.shared.notificationCenter.removeObserver(deactivation); self.deactivation = nil }
            if stopHandler != nil {
                deactivation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                    guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    let pid = application.processIdentifier
                    Task { @MainActor [weak self] in
                        if pid == self?.input.application?.processIdentifier { self?.invalidateObservation() }
                    }
                }
                monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
                    if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.marker { self?.invalidateObservation() }
                }
            }
        }
    }
    private func invalidateObservation() {
        input.invalidateObservation(); refs.removeAll(); refsWindow = nil
    }

    private var virtualPosition = CGPoint(x: CGDisplayBounds(CGMainDisplayID()).midX, y: CGDisplayBounds(CGMainDisplayID()).midY)
    func observationTarget() throws -> [String: Any] {
        let target = try input.window(observing: true)
        return ["pid": Int(target.application.processIdentifier), "window_id": target.number,
                "process_start": target.application.launchDate?.timeIntervalSince1970 ?? 0]
    }
    func pointer() -> CGPoint { virtualPosition }
    // Presentation-only: keyboard focus must not generate hover/click/HID input.
    func presentPointer(_ point: CGPoint) { virtualPosition = point }
    func focusedPoint() -> CGPoint? {
        guard let target = try? input.requireApplication() else { return nil }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let raw = value(root, kAXFocusedUIElementAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID(),
              let windowRaw = value(root, kAXFocusedWindowAttribute), CFGetTypeID(windowRaw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement, window = windowRaw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == target.processIdentifier,
              let role = value(element, kAXRoleAttribute) as? String,
              !["AXApplication", "AXWindow", "AXGroup", "AXWebArea"].contains(role) else { return nil }
        func rectangle(_ item: AXUIElement) -> CGRect? {
            guard let pv = value(item, kAXPositionAttribute), let sv = value(item, kAXSizeAttribute),
                  CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(pv as! AXValue, .cgPoint, &origin), AXValueGetValue(sv as! AXValue, .cgSize, &size),
                  origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: origin, size: size)
        }
        guard let rect = rectangle(element), let windowRect = rectangle(window) else { return nil }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        guard windowRect.contains(point), NSScreen.screens.contains(where: { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayBounds(number.uint32Value).contains(point)
        }) else { return nil }
        return point
    }
    func cancelInput() { input.clear(); refs.removeAll(); refsWindow = nil }
    func move(_ point: CGPoint, dragging: Bool) throws {
        if dragging { try input.drag(point) } else { try input.hover(point) }
        virtualPosition = point
    }
    func mouse(_ point: CGPoint, down: Bool, right: Bool, count: Int) throws {
        try input.mouse(point, down: down, right: right, count: count)
        virtualPosition = point
    }
    static func textChunks(_ text: String) -> [[UniChar]] {
        let characters = Array(text.utf16)
        var result: [[UniChar]] = [], offset = 0
        while offset < characters.count {
            var end = min(offset+16, characters.count)
            if end < characters.count && (0xD800...0xDBFF).contains(characters[end-1]) { end -= 1 }
            result.append(Array(characters[offset..<end])); offset = end
        }
        return result
    }
    func type(_ text: String) throws { try input.type(text) }
    func key(_ key: String) throws { try input.key(key) }
    func scroll(_ lines: Int32) throws { try input.scroll(lines, at: virtualPosition) }
    private func app(_ name: String?) throws -> NSRunningApplication {
        if let name, !name.isEmpty {
            if name.hasPrefix("pid:"), let pid = Int32(name.dropFirst(4)), pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated { return app }
            if let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame || $0.bundleIdentifier == name }) { return app }
            throw AgentError.message("Приложение не запущено: \(name)")
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { throw AgentError.message("Нет активного приложения") }
        return app
    }
    func focus(_ name: String) throws {
        let target = try app(name)
        input.pin(target)
        // Binding is not activation. Missing background operations fail closed.
    }
    func bind(_ name: String, windowID: Int64?) throws {
        let target = try app(name)
        if let windowID { try input.pin(target, windowID: windowID) }
        else { input.pin(target) }
    }
    private func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    func inspect(_ name: String?, limit: Int) throws -> [String: Any] {
        let pinned = try input.requireApplication(allowInactive: true)
        let target = try name.map { try app($0) } ?? pinned
        guard target.processIdentifier == pinned.processIdentifier else { throw AgentError.message("Инспекция ограничена приложением текущей сессии") }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 2)
        let snapshot = String(UUID().uuidString.prefix(8)).lowercased()
        refs.removeAll(); var count = 0
        func read(_ element: AXUIElement, depth: Int) -> [String: Any] {
            guard depth < 10, count < limit else { return ["truncated":true] }
            count += 1
            let role = value(element, kAXRoleAttribute) as? String ?? "AXUnknown"
            var node: [String: Any] = ["role":role]
            for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
                if let text = value(element, key) as? String, !text.isEmpty { node[key == kAXTitleAttribute ? "title" : "description"] = String(text.prefix(240)) }
            }
            let subrole = value(element, kAXSubroleAttribute) as? String
            if role != "AXSecureTextField", subrole != "AXSecureTextField", let text = value(element, kAXValueAttribute) as? String, !text.isEmpty { node["value"] = String(text.prefix(300)) }
            var actions: CFArray?
            if AXUIElementCopyActionNames(element, &actions) == .success, let names = actions as? [String], !names.isEmpty {
                let ref = "@\(snapshot):e\(count)"; refs[ref] = element
                node["ref"] = ref; node["actions"] = names
            }
            if let children = value(element, kAXChildrenAttribute) as? [AXUIElement], !children.isEmpty {
                node["children"] = children.prefix(max(0, limit-count)).map { read($0, depth:depth+1) }
            }
            return node
        }
        let element = try input.window(observing: true).element
        refsWindow = element
        let tree = read(element,depth:0)
        input.didObserve()
        return ["app":target.localizedName ?? "", "pid":target.processIdentifier, "snapshot":snapshot, "window_identity":String(CFHash(element)), "tree":tree, "truncated":count >= limit]
    }
    func pointForRef(_ ref: String) throws -> CGPoint {
        let pinned = try input.requireObservedApplication(allowInactive: true)
        if let refsWindow {
            let current = try input.window(observing: true).element
            guard CFEqual(refsWindow, current) else { throw AgentError.message("Активное окно изменилось. Прочитайте интерфейс заново.") }
        }
        guard let element = refs[ref] else { throw AgentError.message("Элемент устарел. Прочитайте интерфейс заново.") }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pinned.processIdentifier else { throw AgentError.message("Элемент относится к другому приложению") }
        guard let pv = value(element,kAXPositionAttribute), let sv = value(element,kAXSizeAttribute), CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { throw AgentError.message("Элемент устарел. Прочитайте интерфейс заново.") }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &point), AXValueGetValue(sv as! AXValue, .cgSize, &size) else { throw AgentError.message("Нет координат элемента") }
        return CGPoint(x:point.x+size.width/2, y:point.y+size.height/2)
    }
    func pressRef(_ ref: String) throws {
        let pinned = try input.requireObservedApplication(allowInactive: true)
        if let refsWindow {
            let current = try input.window(observing: true).element
            guard CFEqual(refsWindow, current) else { throw AgentError.message("Активное окно изменилось. Прочитайте интерфейс заново.") }
        }
        guard let element = refs[ref] else { throw AgentError.message("Элемент устарел. Прочитайте интерфейс заново.") }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pinned.processIdentifier else { throw AgentError.message("Элемент относится к другому приложению") }
        guard AXUIElementPerformAction(element,kAXPressAction as CFString) == .success else { throw AgentError.message("Элемент изменился или не поддерживает нажатие. Прочитайте интерфейс заново.") }
    }
    func capture(_ displayID: CGDirectDisplayID, width: Int) async throws -> [String: Any] {
        guard #available(macOS 14.0, *) else { throw AgentError.message("Снимки экрана требуют macOS 14 или новее") }
        let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw AgentError.message("Экран не найден") }
        let excluded = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display:display,excludingApplications:excluded,exceptingWindows:[])
        let bounds = CGDisplayBounds(displayID), config = SCStreamConfiguration()
        config.width = width; config.height = max(1,Int(Double(width)*bounds.height/bounds.width)); config.showsCursor = false; config.capturesAudio = false
        let image = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
        guard let data = NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[.compressionFactor:0.65]) else { throw AgentError.message("Не удалось подготовить снимок") }
        return ["image_base64":data.base64EncodedString(), "mime_type":"image/jpeg", "image_width":image.width, "image_height":image.height,
                "display":displayID, "logical_bounds":["x":bounds.minX,"y":bounds.minY,"width":bounds.width,"height":bounds.height], "discard_after_ack":true]
    }
}

// AppKit-space geometry. Clamp the panel/label, never the pointer's true tip.
struct CursorBadgeLayout {
    let frame: NSRect
    let tip: NSPoint
    let labelFrame: NSRect
    let labelOnLeft: Bool
    static let panelSize = NSSize(width: 240, height: 96)
    static let labelSize = NSSize(width: 76, height: 22)
    static func make(point: NSPoint, screen: NSRect) -> Self {
        func clamp(_ n: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(n, low), max(low, high)) }
        let size = NSSize(width: min(panelSize.width, screen.width), height: min(panelSize.height, screen.height))
        let frame = NSRect(x: clamp(point.x-26, screen.minX, screen.maxX-size.width),
                           y: clamp(point.y-68, screen.minY, screen.maxY-size.height), width: size.width, height: size.height)
        let left = point.x+17+labelSize.width > screen.maxX-4
        let labelX = clamp(left ? point.x-17-labelSize.width : point.x+17, screen.minX+4, screen.maxX-labelSize.width-4)
        let labelY = clamp(point.y-37, screen.minY+4, screen.maxY-labelSize.height-4)
        return Self(frame: frame, tip: NSPoint(x: point.x-frame.minX, y: point.y-frame.minY),
                    labelFrame: NSRect(x: labelX-frame.minX, y: labelY-frame.minY, width: labelSize.width, height: labelSize.height), labelOnLeft: left)
    }
}

@MainActor final class CursorBadgeView: NSView {
    var activity = "жду"
    var pulseAt: TimeInterval = 0
    var tip = NSPoint(x: 26, y: 68)
    var labelFrame = NSRect(x: 43, y: 31, width: CursorBadgeLayout.labelSize.width, height: CursorBadgeLayout.labelSize.height)
    // Compact rounded arrow and spring-motion direction inspired by Magic UI's
    // Smooth Cursor. Native vector drawing; never hides or warps NSCursor.
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let accent = NSColor(calibratedRed:0.30, green:0.66, blue:1.0, alpha:1)
        let origin = tip
        let elapsed = Date.timeIntervalSinceReferenceDate - pulseAt
        if elapsed >= 0 && elapsed < 0.38 {
            let progress = elapsed / 0.38, radius = 7 + 16 * progress
            accent.withAlphaComponent(CGFloat((1-progress)*0.45)).setStroke()
            let ring = NSBezierPath(ovalIn:NSRect(x:origin.x-radius,y:origin.y-radius,width:radius*2,height:radius*2))
            ring.lineWidth=1.1; ring.stroke()
        }
        context.saveGState(); context.translateBy(x:origin.x,y:origin.y);context.rotate(by:0.30)
        let arrow=NSBezierPath()
        arrow.move(to:NSPoint(x:0,y:0))
        arrow.curve(to:NSPoint(x:1.8,y:-1.4),controlPoint1:NSPoint(x:0.7,y:0.5),controlPoint2:NSPoint(x:1.3,y:-0.4))
        arrow.line(to:NSPoint(x:12.8,y:-26))
        arrow.curve(to:NSPoint(x:11.2,y:-27.6),controlPoint1:NSPoint(x:13.5,y:-27.6),controlPoint2:NSPoint(x:12.6,y:-28.2))
        arrow.line(to:NSPoint(x:1.1,y:-23.6))
        arrow.curve(to:NSPoint(x:-0.5,y:-23.6),controlPoint1:NSPoint(x:0.5,y:-23.3),controlPoint2:NSPoint(x:0.1,y:-23.3))
        arrow.line(to:NSPoint(x:-10.9,y:-27.6))
        arrow.curve(to:NSPoint(x:-12.4,y:-25.9),controlPoint1:NSPoint(x:-12.4,y:-28.2),controlPoint2:NSPoint(x:-13.1,y:-27.6))
        arrow.line(to:NSPoint(x:-1.6,y:-1.5))
        arrow.curve(to:NSPoint(x:0,y:0),controlPoint1:NSPoint(x:-1.1,y:-0.3),controlPoint2:NSPoint(x:-0.6,y:0.4));arrow.close()
        let shadow=NSShadow();shadow.shadowColor=NSColor.black.withAlphaComponent(0.20);shadow.shadowBlurRadius=5;shadow.shadowOffset=NSSize(width:0,height:-2)
        NSGraphicsContext.saveGraphicsState();shadow.set()
        NSColor.white.setFill();arrow.fill();NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors:[NSColor.white,NSColor(calibratedRed:0.76,green:0.89,blue:1,alpha:1)])?.draw(in:arrow,angle:-80)
        NSColor(calibratedWhite:0.12,alpha:0.8).setStroke();arrow.lineWidth=0.85;arrow.stroke()
        context.restoreGState()
        let labelRect=labelFrame
        let label=NSBezierPath(roundedRect:labelRect,xRadius:11,yRadius:11)
        NSGraphicsContext.saveGraphicsState()
        let labelShadow=NSShadow();labelShadow.shadowColor=NSColor.black.withAlphaComponent(0.14);labelShadow.shadowBlurRadius=5;labelShadow.shadowOffset=NSSize(width:0,height:-1);labelShadow.set()
        NSColor(calibratedWhite:0.10,alpha:0.93).setFill();label.fill();NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.18).setStroke();label.lineWidth=0.5;label.stroke()
        accent.setFill();NSBezierPath(ovalIn:NSRect(x:labelRect.minX+10,y:labelRect.minY+9,width:4,height:4)).fill()
        ((activity == "думаю" ? "Думаю" : "@@short@@") as NSString).draw(in:NSRect(x:labelRect.minX+24,y:labelRect.minY+4,width:44,height:15),withAttributes:[.font:NSFont.systemFont(ofSize:10.5,weight:.medium),.foregroundColor:NSColor.white.withAlphaComponent(0.95)])
        if (activity == "жду" || activity == "думаю") && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let phase=Date.timeIntervalSinceReferenceDate*110
            let arc=NSBezierPath();arc.appendArc(withCenter:NSPoint(x:labelRect.minX+12,y:labelRect.minY+11),radius:4,startAngle:phase,endAngle:phase+95)
            accent.withAlphaComponent(0.75).setStroke();arc.lineWidth=0.8;arc.stroke()
        }
    }
}
@MainActor final class AgentCursorOverlay: CursorPresentation {
    private var panel: NSPanel?
    private var badge: CursorBadgeView?
    private var timer: Timer?
    private let chrome = ControlSessionChrome()
    private var onStop: (() -> Void)?
    func setStopHandler(_ handler: @escaping () -> Void) { onStop=handler }
    func show() {
        guard panel == nil else { return }
        let panel=NSPanel(contentRect:NSRect(origin:.zero,size:CursorBadgeLayout.panelSize),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isOpaque=false;panel.backgroundColor = .clear;panel.hasShadow=false;panel.ignoresMouseEvents=true
        panel.level = .screenSaver;panel.collectionBehavior=[.canJoinAllSpaces,.stationary,.fullScreenAuxiliary]
        panel.hidesOnDeactivate=false;panel.isReleasedWhenClosed=false;panel.sharingType = .none
        let badge=CursorBadgeView(frame:NSRect(origin:.zero,size:CursorBadgeLayout.panelSize));panel.contentView=badge
        self.panel=panel;self.badge=badge
        chrome.show { [weak self] in self?.onStop?() }
        timer=Timer.scheduledTimer(withTimeInterval:1.0/30,repeats:true) { [weak badge] _ in badge?.needsDisplay=true }
        panel.orderFrontRegardless()
    }
    func place(_ point: CGPoint, activity: String) {
        badge?.activity=activity
        chrome.update(activity:activity)
        let screen=NSScreen.screens.first { screen in
            guard let number=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else{return false}
            return CGDisplayBounds(number.uint32Value).contains(point)
        } ?? NSScreen.main
        if let screen,let number=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let bounds=CGDisplayBounds(number.uint32Value)
            let appKitPoint=NSPoint(x:screen.frame.minX+point.x-bounds.minX,y:screen.frame.minY+bounds.maxY-point.y)
            let layout=CursorBadgeLayout.make(point:appKitPoint,screen:screen.frame)
            badge?.tip=layout.tip; badge?.labelFrame=layout.labelFrame
            panel?.setFrame(layout.frame,display:false)
        }
        badge?.needsDisplay=true
    }
    func pulse() {badge?.pulseAt=Date.timeIntervalSinceReferenceDate;badge?.needsDisplay=true}
    func hide() {chrome.hide();timer?.invalidate();timer=nil;panel?.close();panel=nil;badge=nil}
}

@MainActor final class ComputerUseController {
    static let shared = ComputerUseController(driver:NativeDesktopDriver(),overlay:AgentCursorOverlay())
    let driver: DesktopDriver
    let overlay: CursorPresentation
    var guiAvailable = false
    var onPermissionsNeeded: ((String) -> Void)?
    var onStateChanged: ((Bool) -> Void)?
    var clock: () -> Date = {Date()}
    private(set) var sessionID: String?
    enum Scope:String {case desktop,browser}
    private(set) var scope:Scope?
    private var lastAction=Date(), started=Date()
    private var watchdog: Timer?
    private var batchDeadline: TimeInterval?
    private var busy=false
    private let observations = ComputerObservationCache()
    private var cua: CuaDriverRuntime?
    private var cuaTarget: [String: Any]?
    private var browserAuthorities: [String: () -> Void] = [:]
    var browserAuthorityCount:Int {browserAuthorities.count}
    func addBrowserAuthority(_ id:String, stop:@escaping () -> Void) throws {
        guard guiAvailable, sessionID == nil, !busy, browserAuthorities.count < 4 else {throw AgentError.message("browser_authority_limit_or_desktop_active")}
        browserAuthorities[id]=stop;onStateChanged?(true)
    }
    func removeBrowserAuthority(_ id:String) {browserAuthorities.removeValue(forKey:id);onStateChanged?(sessionID != nil || !browserAuthorities.isEmpty)}
    private var ownedWork: [UUID: () -> Void] = [:]
    private(set) var activity = "завершено"
    private var idleTimeout: TimeInterval = 600
    private func present(_ value: String) {
        activity=value; if scope == .desktop {overlay.place(driver.pointer(),activity:value)}
    }
    init(driver:DesktopDriver,overlay:CursorPresentation) {
        self.driver=driver;self.overlay=overlay
        overlay.setStopHandler { [weak self] in self?.stop() }
    }
    func registerOwnedWork(session: String, cancel: @escaping () -> Void) throws -> UUID {
        try check(session)
        guard ownedWork.isEmpty else {throw AgentError.message("Видимая сессия уже выполняет локальную задачу")}
        let id=UUID();ownedWork[id]=cancel;present("читаю браузер");return id
    }
    func releaseOwnedWork(_ id:UUID) {ownedWork.removeValue(forKey:id)}
    func checkOwnedWork(session:String) throws {try check(session)}
    func stop() {
        let browsers=browserAuthorities;browserAuthorities.removeAll()
        for cancel in browsers.values {cancel()}
        let children=ownedWork;ownedWork.removeAll()
        for cancel in children.values {cancel()}
        if scope == .desktop {driver.cancelInput()}
        cua?.close(); cua = nil; cuaTarget = nil
        observations.clear()
        activity="завершено";sessionID=nil;scope=nil;driver.stopHandler=nil;watchdog?.invalidate();watchdog=nil
        overlay.hide();onStateChanged?(false)
    }
    func expireIfNeeded() {if sessionID != nil && ((scope == .desktop && !driver.accessibility) || clock().timeIntervalSince(lastAction)>idleTimeout || clock().timeIntervalSince(started)>1800) {stop()}}
    private func check(_ id:String) throws {
        expireIfNeeded()
        guard sessionID == id else {throw AgentError.message("Сессия управления завершена. Начните новую.")}
        guard scope != .desktop || driver.accessibility else {stop();throw AgentError.message("Отозван доступ к управлению интерфейсом")}
        if let deadline = batchDeadline, ProcessInfo.processInfo.systemUptime >= deadline {
            throw AgentError.message("Срок цепочки истёк")
        }
        lastAction=clock()
    }
    // Browser authority is internal-only, never a public computer_start flag.
    // It cannot create desktop presentation or authorize desktop input/capture.
    func startBrowser(app:String,reason:String) throws -> [String:Any] {
        try startSession(scope:.browser,app:app,reason:reason)
    }
    private func startSession(scope mode:Scope,app:String,reason:String,windowID:Int64? = nil) throws -> [String:Any] {
        guard guiAvailable else {throw AgentError.message("Нужно запущенное приложение @@name@@")}
        guard sessionID == nil && browserAuthorities.isEmpty && !busy else {throw AgentError.message("Сессия уже активна или завершается")}
        if mode == .desktop {
            guard driver.accessibility else {onPermissionsNeeded?("accessibility");throw AgentError.message("Разрешите управление интерфейсом в настройках macOS")}
            try driver.bind(app, windowID:windowID)
        }
        let id=UUID().uuidString;sessionID=id;scope=mode;started=clock();lastAction=clock();idleTimeout=600
        if mode == .desktop {driver.stopHandler={ [weak self] in self?.stop() };overlay.show()}
        present(mode == .browser ? "управляю браузером":"думаю")
        watchdog=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in Task { @MainActor in self?.expireIfNeeded() }}
        onStateChanged?(true)
        return ["session":id,"scope":mode.rawValue,"screen_overlay":mode == .desktop,"stop_control":mode == .browser ? "extension_and_agent_menu":"button","idle_timeout_seconds":600,"max_session_seconds":1800,"activity":activity,"purpose":String(reason.prefix(200)),"screen_capture":mode == .desktop && driver.screenCapture,"independent_mouse":mode == .desktop && driver.independentMouseAvailable,"physical_cursor_control":false]
    }
    static func interpolated(_ from:CGPoint,_ to:CGPoint,_ progress:Double) -> CGPoint {
        // MIT, Cua AI 2026: cua-cursor-motion/src/ease.rs min_jerk, pinned
        // d9b030a10d4b2e95e627bde6c2066af4383f9afb. Pure presentation math:
        // keep our duration/Stop/UI; never use Cua overlay or physical cursor.
        let t=min(1,max(0,progress)),e=t*t*t*(10-15*t+6*t*t)
        return CGPoint(x:from.x+(to.x-from.x)*e,y:from.y+(to.y-from.y)*e)
    }
    private func point(_ p:[String:Any], x:String="x",y:String="y") throws -> CGPoint {
        guard let px=p[x] as? Double,let py=p[y] as? Double,px.isFinite,py.isFinite else {throw AgentError.message("Нужны координаты x и y")}
        var point=CGPoint(x:px,y:py)
        if let imageWidth=p["image_width"] as? Double,imageWidth>0 {
            let bounds=CGDisplayBounds((p["display"] as? NSNumber)?.uint32Value ?? CGMainDisplayID())
            point=CGPoint(x:bounds.minX+px*bounds.width/imageWidth,y:bounds.minY+py*bounds.width/imageWidth)
        }
        var count:UInt32=0;CGGetActiveDisplayList(0,nil,&count)
        var displays=[CGDirectDisplayID](repeating:0,count:Int(count));CGGetActiveDisplayList(count,&displays,&count)
        guard displays.contains(where:{CGDisplayBounds($0).contains(point)}) else {throw AgentError.message("Координаты вне экранов")}
        return point
    }
    private func move(_ target:CGPoint,id:String,dragging:Bool=false) async throws {
        let from=driver.pointer(),distance=hypot(target.x-from.x,target.y-from.y)
        let duration=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.01 : min(0.4,max(0.12,distance/2400))
        let steps=max(1,Int(duration*60))
        for step in 1...steps {
            try check(id);let point=Self.interpolated(from,target,Double(step)/Double(steps))
            try driver.move(point,dragging:dragging);present("двигаюсь")
            try await Task.sleep(nanoseconds:UInt64(duration/Double(steps)*1_000_000_000))
        }
    }
    private func followKeyboardFocus(id: String) async throws {
        try check(id)
        guard let target=driver.focusedPoint() else { return }
        let from=driver.pointer()
        guard hypot(target.x-from.x,target.y-from.y)>1 else { return }
        let duration=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.01 : 0.18
        let steps=max(1,Int(duration*60))
        for step in 1...steps {
            try check(id)
            driver.presentPointer(Self.interpolated(from,target,Double(step)/Double(steps)))
            present("клавиатурный фокус")
            try await Task.sleep(nanoseconds:UInt64(duration/Double(steps)*1_000_000_000))
        }
        try check(id)
    }
    func execute(_ payload:[String:Any]) async throws -> [String:Any] {
        let op=payload["op"] as? String ?? ""
        if op == "computer_status" {
            expireIfNeeded()
            let point=driver.pointer()
            return ["active":sessionID != nil || !browserAuthorities.isEmpty,"browser_sessions":Array(browserAuthorities.keys),"session":sessionID ?? "","scope":scope?.rawValue ?? (browserAuthorities.isEmpty ? "none":"browser"),"screen_overlay":sessionID != nil && scope == .desktop,"accessibility":driver.accessibility,"screen_capture":driver.screenCapture,"independent_mouse":driver.independentMouseAvailable,"physical_cursor_control":false,"activity":activity,"idle_timeout_seconds":idleTimeout,"presentation_point":["x":point.x,"y":point.y]]
        }
        guard guiAvailable else {throw AgentError.message("Управление экраном доступно только в запущенном приложении @@name@@")}
        if op == "computer_start" {
            guard payload["alternatives_checked"] as? Bool == true,let reason=payload["reason"] as? String,!reason.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {throw AgentError.message("Сначала оцените терминал/API/текстовый интерфейс и укажите причину computer-use")}
            guard payload["engine"] == nil || payload["engine"] as? String == "native" else {
                throw AgentError.message("Cua-ввод не включён до проверки фокуса и остановки на Mac")
            }
            let windowID: Int64?
            if let value = payload["window_id"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.int64Value > 0, number.doubleValue == Double(number.int64Value) else { throw AgentError.message("Некорректный window_id") }
                windowID = number.int64Value
            } else { windowID = nil }
            return try startSession(scope:.desktop,app:payload["app"] as? String ?? "",reason:reason,windowID:windowID)
        }
        guard let id=payload["session"] as? String else {throw AgentError.message("Нужен идентификатор сессии управления")}
        if op == "computer_stop" {
            if let cancel=browserAuthorities[id] {cancel();return ["stopped":true]}
            guard sessionID == id else {throw AgentError.message("Сессия управления завершена")}
            stop();return ["stopped":true]
        }
        try check(id)
        guard !busy, ownedWork.isEmpty || op == "computer_think" else {throw AgentError.message("Предыдущее действие ещё выполняется")}
        if op == "computer_think" {
            let seconds=payload["seconds"] as? Double ?? 600
            guard seconds.isFinite, seconds>=1, seconds<=1800 else {throw AgentError.message("Пауза должна быть от 1 до 1800 секунд")}
            idleTimeout=seconds;present("думаю")
            return ["session":id,"activity":activity,"idle_timeout_seconds":idleTimeout,
                    "remaining_session_seconds":max(0,1800-clock().timeIntervalSince(started))]
        }
        guard scope == .desktop else {throw AgentError.message("Браузерная сессия не разрешает ввод или захват экрана")}
        busy=true;defer{busy=false;if sessionID == id {lastAction=clock();present("думаю")}}
        if op == "computer_run_steps" {
            let plan = try ComputerStepPlan(payload)
            batchDeadline = ProcessInfo.processInfo.systemUptime + plan.timeout
            defer { batchDeadline = nil }
            return await plan.run(check: { try self.check(id) }) { step in
                var body = step
                body["op"] = "computer_" + (body.removeValue(forKey: "action") as! String)
                body["session"] = id
                return try await self.performAction(body, id: id)
            }
        }
        return try await performAction(payload, id: id)
    }
    // Called only under execute's single busy lease (including each batch step).
    private func performAction(_ payload:[String:Any], id:String) async throws -> [String:Any] {
        try Task.checkCancellation(); try check(id)
        let op = payload["op"] as? String ?? ""
        switch op {
        case "computer_cua_observe":
            // Target comes from the pinned native process/window, not remote args.
            // Cua reads only: its generic background input can temporarily take focus.
            let target = try driver.observationTarget()
            if let old = cuaTarget {
                guard NSDictionary(dictionary: old).isEqual(to: target) else {
                    throw AgentError.message("Окно Cua изменилось; начните новую сессию")
                }
            }
            if cua == nil {
                guard let directory = Bundle.main.privateFrameworksURL else { throw AgentError.message("Нет встроенного Cua Driver") }
                cua = try CuaDriverRuntime(path: directory.appendingPathComponent("libcua_driver_sdk.dylib").path, sessionLabel: id + "-cua")
                cuaTarget = target
            }
            var arguments: [String: Any] = ["pid": target["pid"]!, "window_id": target["window_id"]!,
                "include_screenshot": false, "include_accessibility_tree": true, "tree_format": "markdown",
                "max_elements": min(300,max(20,payload["limit"] as? Int ?? 160)), "max_depth": 10, "timeout_ms": 1000]
            if let since = payload["since"] as? String { arguments["since"] = since }
            present("читаю интерфейс")
            let result = try await cua!.call("get_window_state", arguments: arguments)
            try check(id)
            let current = try driver.observationTarget()
            guard NSDictionary(dictionary: target).isEqual(to: current) else { throw AgentError.message("Окно изменилось во время наблюдения") }
            return result
        case "computer_observe":
            let since = payload["since"] as? String
            try observations.validateBase(since)
            let snapshot = try driver.inspect(payload["app"] as? String, limit:min(300,max(20,payload["limit"] as? Int ?? 160)))
            return try observations.observe(snapshot, since: since)
        case "computer_inspect":
            present("читаю интерфейс")
            return try driver.inspect(payload["app"] as? String,limit:min(300,max(20,payload["limit"] as? Int ?? 160)))
        case "computer_screenshot":
            guard driver.screenCapture else {throw AgentError.message("Нет доступа к снимкам экрана. Текстовое управление интерфейсом остаётся доступным.")}
            present("смотрю")
            let result=try await driver.capture((payload["display"] as? NSNumber)?.uint32Value ?? CGMainDisplayID(),width:min(1600,max(640,payload["width"] as? Int ?? 1280)))
            try check(id);return result
        case "computer_move": try await move(point(payload),id:id)
        case "computer_click":
            let target:CGPoint
            if let ref=payload["ref"] as? String {target=try driver.pointForRef(ref)} else {target=try point(payload)}
            try await move(target,id:id);try check(id);present("нажимаю");overlay.pulse()
            if let ref=payload["ref"] as? String {try driver.pressRef(ref)} else {
                let right=payload["button"] as? String == "right",clicks=min(2,max(1,payload["count"] as? Int ?? 1))
                for index in 1...clicks {
                    try check(id);try driver.mouse(target,down:true,right:right,count:index)
                    do {try await Task.sleep(nanoseconds:70_000_000)} catch {try? driver.mouse(target,down:false,right:right,count:index);throw error}
                    try driver.mouse(target,down:false,right:right,count:index)
                }
            }
        case "computer_drag":
            let start=try point(payload);try await move(start,id:id);try check(id)
            try driver.mouse(start,down:true,right:false,count:1)
            defer{try? driver.mouse(driver.pointer(),down:false,right:false,count:1)}
            try await move(point(payload,x:"to_x",y:"to_y"),id:id,dragging:true)
        case "computer_type":
            guard let text=payload["text"] as? String,text.utf16.count<=8192 else {throw AgentError.message("Слишком длинный текст")}
            try await followKeyboardFocus(id:id)
            present("печатаю");try driver.type(text)
        case "computer_key":
            present("нажимаю");try driver.key(payload["key"] as? String ?? "")
            // Posted key events settle asynchronously; query the actual AX focus,
            // never infer a target or synthesize a click just for the animation.
            try await Task.sleep(nanoseconds:80_000_000)
            try await followKeyboardFocus(id:id)
        case "computer_scroll":present("прокручиваю");try driver.scroll(Int32(min(100,max(-100,payload["lines"] as? Int ?? -3))))
        case "computer_wait":
            present("жду")
            let seconds=min(30,max(0,payload["seconds"] as? Double ?? 1))
            let until=clock().addingTimeInterval(seconds)
            while clock()<until {try check(id);try await Task.sleep(nanoseconds:100_000_000)}
        default:throw AgentError.message("Неизвестное действие computer-use")
        }
        try check(id);return ["done":true,"session":id]
    }
}
