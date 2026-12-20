import AppKit
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}
let fm = FileManager.default
let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
try fm.createDirectory(at: directory, withIntermediateDirectories: true)

// Saved consent must never substitute for a current permission check.
expect(!PermissionLaunchPolicy.canStartWithWholeDisk(consent: false, state: .available), "First use requires consent")
expect(!PermissionLaunchPolicy.canStartWithWholeDisk(consent: true, state: .denied), "Revoked grant must prevent full-disk scope")
expect(!PermissionLaunchPolicy.canStartWithWholeDisk(consent: true, state: .unknown), "Unknown cannot enable full-disk scope")
expect(PermissionLaunchPolicy.canStartWithWholeDisk(consent: true, state: .available), "Valid saved grant skips onboarding")

// Probe errors must not claim Full Disk Access. These are only local test files;
// this check deliberately does not touch the actual privacy database.
let probeFile = directory.appendingPathComponent("probe.txt")
try Data("fixture".utf8).write(to: probeFile)
expect(DiskAccess.check(path: probeFile.path) == .available, "Readable probe")
expect(DiskAccess.check(path: directory.appendingPathComponent("missing").path) == .unknown, "Missing probe is unknown")
expect(DiskAccess.check(paths: [directory.appendingPathComponent("missing-first").path, probeFile.path]) == .available, "Missing target cannot mask an accessible protected fallback")
expect(DiskAccess.check(paths: [directory.appendingPathComponent("missing-one").path, directory.appendingPathComponent("missing-two").path]) == .unknown, "All missing targets cannot claim permission")
expect(DiskAccess.check(path: directory.path) == .unknown, "A readable directory is not a file-access grant")
let probeLink = directory.appendingPathComponent("probe-link")
if fm.fileExists(atPath: probeLink.path) { try fm.removeItem(at: probeLink) }
try fm.createSymbolicLink(at: probeLink, withDestinationURL: probeFile)
expect(DiskAccess.check(paths: [probeLink.path, probeFile.path]) == .unknown, "An unsafe probe failure cannot fall through into a positive grant")


let suite = "@@namespace@@.@@lower@@.fixture.wake." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
expect(BrowserWakePolicy.allowed(defaults), "Crash/disconnect may reconnect before an explicit Quit")
BrowserWakePolicy.setSuppressed(true, defaults: defaults)
expect(!BrowserWakePolicy.allowed(UserDefaults(suiteName: suite)!), "Quit fence survives another process/defaults instance")
BrowserWakePolicy.setSuppressed(false, defaults: defaults)
expect(BrowserWakePolicy.allowed(defaults), "Explicit GUI launch resumes browser wake")
defaults.removePersistentDomain(forName: suite)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var currentDisk: DiskAccessState = .denied
var requests: [DesktopPermissionStep] = [], openedPanes: [String] = []
var restartChoices: [Bool] = []
let controller = PermissionsWindowController(diskProbe: { currentDisk }, freshDiskProbe: { currentDisk }, stepProbe: { _ in false }, requestStep: { requests.append($0) }, openSettings: { openedPanes.append($0) }, presentWindow: { _ in })
controller.onRestart = { restartChoices.append($0) }
controller.present()
expect(controller.isPresenting && controller.isPolling && controller.hasActivationObserver, "Explicit presentation starts one bounded review")
controller.fileAction()
expect(openedPanes == ["Privacy_AllFiles"], "Only the explicitly chosen Settings pane opens")
let request = NSButton(); request.tag = 0; controller.stepAction(request)
expect(requests == [.accessibility], "Only the selected capability requests permission")
let originalSize = controller.window!.contentView!.bounds.size
for state in [DiskAccessState.unknown, .available, .denied] {
    currentDisk = state; controller.refresh()
    expect(controller.window!.contentView!.bounds.size == originalSize, "Status changes cannot resize or jump the panel")
}
controller.closeButton.performClick(nil)
expect(!controller.isPresenting && !controller.isPolling && !controller.hasActivationObserver, "Close cancels all review ownership immediately")
let closedText = controller.fileStatus.stringValue
currentDisk = .available; controller.refresh(); controller.fileAction(); controller.stepAction(request); controller.restartAction()
expect(controller.fileStatus.stringValue == closedText && requests.count == 1 && openedPanes.count == 1 && restartChoices.isEmpty, "Closed review cannot request, restart, connect or advance")

// Render only the panel's off-screen view, without capturing the user's screen.
for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
    controller.present(); controller.window?.appearance = NSAppearance(named: appearance)
    guard let view = controller.window?.contentView else { fatalError("No permissions panel") }
    view.layoutSubtreeIfNeeded()
    expect(view.bounds.width == 640 && view.bounds.height == 610, "Review has a fixed usable size")
    for child in view.subviews { expect(view.bounds.contains(child.frame), "Permissions content must not be clipped") }
    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        controller.window!.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill(); view.bounds.fill()
            view.displayIgnoringOpacity(view.bounds, in: context)
            NSGraphicsContext.restoreGraphicsState()
        }
        try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("permissions-\(name).png"))
    }
    controller.dismiss()
}
var generalRestarts: [Bool] = []
let generic = PermissionsWindowController(diskProbe: { .available }, freshDiskProbe: { .available }, stepProbe: { _ in false }, requestStep: { _ in }, openSettings: { _ in }, presentWindow: { _ in })
generic.onRestart = { generalRestarts.append($0) }; generic.present(); generic.restartAction()
expect(generalRestarts == [false], "Generic restart must never consent to wider file scope")
let missing = PermissionsWindowController(diskProbe: { .denied }, freshDiskProbe: { .denied }, stepProbe: { _ in false }, requestStep: { _ in }, openSettings: { _ in }, presentWindow: { _ in })
missing.present(); let screenSettings = NSButton(); screenSettings.tag = 1; missing.settingsAction(screenSettings)
expect(missing.restartButton.isEnabled, "Any permission can expose restart recovery, not just Full Disk Access")
missing.dismiss()
print("Selected requests, stable panel layout and no-actions-after-close checks passed")

// A system-wide grant must really cover '/', while limited configurations
// continue rejecting siblings and symlink escapes.
let limited = directory.appendingPathComponent("limited")
let outside = directory.appendingPathComponent("outside")
try fm.createDirectory(at: limited, withIntermediateDirectories: true)
try fm.createDirectory(at: outside, withIntermediateDirectories: true)
let link = limited.appendingPathComponent("escape")
if !fm.fileExists(atPath: link.path) { try fm.createSymbolicLink(at: link, withDestinationURL: outside) }
var config = AgentConfig(device_id: "fixture", token: "local-test", endpoints: ["https://example.invalid"], workspace: limited.path, allowed_roots: [limited.path], tunnel_hosts: ["localhost"], state_dir: directory.path)
_ = try config.checkedPath("child.txt")
for path in [outside.path, limited.path + "-sibling", link.appendingPathComponent("child.txt").path] {
    do { _ = try config.checkedPath(path); fatalError("Limited scope escaped: \(path)") }
    catch is AgentError { }
}
config.allowed_roots = ["/"]
let configFile = directory.appendingPathComponent("fixture-config.json")
try JSONEncoder().encode(config).write(to: configFile)
let loaded = try AgentConfig.load(configFile.path)
let resolvedOutside = try loaded.checkedPath(outside.path)
expect(resolvedOutside.path == outside.path, "Root scope must accept normal absolute paths")
print("Permission launch policy, race-safe UI gating, off-screen layout, and file-scope checks passed")

// No system API is called: continuations model native work that can finish even
// after cancellation, including revoke/retry races in the screen setup.
@MainActor final class SuspendedCaptureFixture {
    var pending: [CheckedContinuation<Void, Error>] = []
    func capture() async throws {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
}
Task { @MainActor in
    @MainActor final class DeferredDisk {
        var values: [CheckedContinuation<DiskAccessState, Never>] = []
        func read() async -> DiskAccessState { await withCheckedContinuation { values.append($0) } }
    }
    @MainActor func spin(_ predicate: @escaping () -> Bool) async {
        for _ in 0..<100 { if predicate() { return }; await Task.yield() }
        expect(predicate(), "Permission task did not settle")
    }
    let deferred = DeferredDisk(); var applies: [Bool] = []
    let panel = PermissionsWindowController(diskProbe: { .denied }, freshDiskProbe: { await deferred.read() }, stepProbe: { _ in false }, requestStep: { _ in fatalError("Unexpected request") }, openSettings: { _ in }, presentWindow: { _ in })
    panel.onRestart = { applies.append($0) }
    panel.present(); await spin { deferred.values.count == 1 }
    panel.dismiss(); let afterClose = panel.fileStatus.stringValue
    deferred.values.removeFirst().resume(returning: .available)
    for _ in 0..<10 { await Task.yield() }
    expect(panel.fileStatus.stringValue == afterClose && applies.isEmpty, "Late grant cannot reopen or modify a closed review")
    panel.present(); await spin { deferred.values.count == 1 }
    deferred.values.removeFirst().resume(returning: .available)
    await spin { panel.fileState == .available }
    expect(panel.fileButton.title == "Применить и перезапустить", "Fresh grant with stale process exposes apply/restart, not another wizard")
    panel.fileAction(); await spin { deferred.values.count == 1 }
    deferred.values.removeFirst().resume(returning: .denied)
    await spin { panel.fileState == .denied }
    expect(applies.isEmpty && panel.isPresenting, "Grant revoked before apply cannot enable full scope")
    panel.checkFreshDisk(); await spin { deferred.values.count == 1 }
    deferred.values.removeFirst().resume(returning: .available); await spin { panel.fileState == .available }
    panel.fileAction(); await spin { deferred.values.count == 1 }
    deferred.values.removeFirst().resume(returning: .available); await spin { applies == [true] }
    expect(!panel.isPresenting && !panel.isPolling, "Verified apply dismisses once and requests a single controlled restart")
    panel.present(); await spin { deferred.values.count == 1 }
    deferred.values.removeFirst().resume(returning: .available); await spin { panel.fileState == .available }
    panel.fileAction(); await spin { deferred.values.count == 1 }
    expect(!panel.fileButton.isEnabled, "Applying is a visible single-flight action")
    panel.closeButton.performClick(nil); deferred.values.removeFirst().resume(returning: .available)
    for _ in 0..<10 { await Task.yield() }
    expect(applies == [true] && !panel.isPresenting, "Cancel during Apply must suppress a later restart and scope change")
    print("Settings-return, stale-process, close-before-response, revoke-before-apply and verified-apply cases passed")
    @MainActor func settleFresh(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 { if condition() { return }; await Task.yield() }
        expect(condition(), "Fresh preflight fixture did not settle")
    }
    var helperGrant: Bool? = true
    var helperReads = 0
    let fresh = ScreenPermissionStatus(native: { false }, fetch: { helperReads += 1; return helperGrant })
    expect(!fresh.allowed, "Stale denied preflight is not silently assumed granted")
    await settleFresh { helperReads == 1 && fresh.allowed }
    helperGrant = false; fresh.refresh(force: true)
    await settleFresh { helperReads == 2 && !fresh.allowed }
    helperGrant = nil; fresh.refresh(force: true)
    await settleFresh { helperReads == 3 && !fresh.allowed }
    print("Fresh-process permission refresh, revocation and unknown checks passed")
    var permitted = true
    let capture = SuspendedCaptureFixture()
    let readiness = ScreenCaptureReadiness(probe: { permitted }, capture: { try await capture.capture() })
    @MainActor func settle(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 { if condition() { return }; await Task.yield() }
        let settled = condition()
        expect(settled, "Asynchronous fixture did not settle")
    }
    readiness.begin()
    await settle { capture.pending.count == 1 }
    readiness.begin()
    expect(readiness.checking && capture.pending.count == 1, "Repeated request must not duplicate an in-flight capture")
    readiness.cancelPending()
    readiness.begin()
    expect(capture.pending.count == 1, "A cancelled native request must settle before another is dispatched")
    capture.pending[0].resume()
    for _ in 0..<5 { await Task.yield() }
    expect(!readiness.ready && !readiness.checking, "Late native completion after Later must not fabricate readiness")
    readiness.begin()
    await settle { capture.pending.count == 2 }
    capture.pending[1].resume(throwing: NSError(domain: "Fixture", code: 1))
    await settle { !readiness.checking }
    expect(!readiness.ready && readiness.lastFailure != nil, "Failed screen probe must be retryable, not stuck checking")
    readiness.begin()
    await settle { capture.pending.count == 3 }
    permitted = false
    capture.pending[2].resume()
    await settle { !readiness.checking }
    expect(!readiness.ready, "Revocation while awaiting native capture must not mark ready")
    permitted = true
    readiness.begin()
    await settle { capture.pending.count == 4 }
    capture.pending[3].resume()
    await settle { readiness.ready && !readiness.checking }
    readiness.cancelPending()
    expect(readiness.currentReady(), "Closing a completed wizard must preserve actual readiness")
    permitted = false
    expect(!readiness.currentReady(), "A revoked screen grant must invalidate cached readiness")
    print("Screen readiness cancellation, late completion, failure retry and revocation checks passed; native capture mocked")
    let hungCapture = SuspendedCaptureFixture()
    let hung = ScreenCaptureReadiness(probe: { true }, timeoutNanoseconds: 3_000_000, capture: { try await hungCapture.capture() })
    hung.begin(); await settle { hungCapture.pending.count == 1 }
    try? await Task.sleep(nanoseconds: 10_000_000)
    expect(!hung.checking && hung.lastFailure != nil, "Hung native permission check must release UI and offer restart/retry")
    hung.begin()
    expect(hungCapture.pending.count == 1, "Timeout cannot overlap an unsettled native check")
    hungCapture.pending[0].resume()
    for _ in 0..<5 { await Task.yield() }
    expect(!hung.ready, "Timed-out native response cannot later grant readiness")
    print("Hung native request timeout, no duplicate dispatch and late completion checks passed")
    exit(0)
}
RunLoop.main.run()
