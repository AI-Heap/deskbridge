import AppKit
import Foundation
func expect(_ value: Bool, _ message: String) { if !value { fatalError(message) } }
let app = NSApplication.shared; app.setActivationPolicy(.accessory)
Task { @MainActor in
let root = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let suite = "@@namespace@@.@@lower@@.permission-integration." + UUID().uuidString
let prefs = UserDefaults(suiteName: suite)!
var disk: DiskAccessState = .denied, relaunches = 0, systemActions = 0
let panel = PermissionsWindowController(diskProbe: { disk }, freshDiskProbe: { disk }, stepProbe: { _ in false }, requestStep: { _ in systemActions += 1 }, openSettings: { _ in systemActions += 1 }, presentWindow: { _ in })
let delegate = AppDelegate(configPath: nil)
delegate.permissionPreferences = prefs; delegate.permissionRestart = { relaunches += 1 }
delegate.makePermissions = { panel }
let config = AgentConfig(device_id: "fixture", token: "fixture-not-a-credential", endpoints: ["https://fixture.invalid"], workspace: root.path, allowed_roots: [root.path], tunnel_hosts: ["localhost"], state_dir: root.appendingPathComponent("state").path)
let existing = try AgentEngine(config: config) { _ in }
delegate.engine = existing
// Run the actual menu handler, panel close and application start method.
delegate.showPermissions(); panel.closeButton.performClick(nil); delegate.start()
expect(delegate.engine === existing, "Closing settings must retain the one existing connection")
expect(delegate.activationWindow == nil && !panel.isPresenting, "Close cannot open activation or another permission window")
expect(relaunches == 0 && systemActions == 0 && prefs.object(forKey: "wholeDiskApproved") == nil, "Close cannot grant scope, request rights or restart")
    @MainActor func settle(_ condition: @escaping () -> Bool) async {
        for _ in 0..<100 { if condition() { return }; await Task.yield() }
        expect(condition(), "Integration callback did not settle")
    }
    disk = .available; delegate.showPermissions(); panel.restartAction()
    expect(relaunches == 1 && prefs.object(forKey: "wholeDiskApproved") == nil, "Generic restart cannot enable Full Disk Access")
    delegate.showPermissions(); disk = .available
    await settle { panel.fileState == .available }
    panel.fileAction(); await settle { relaunches == 2 }
    expect(prefs.bool(forKey: "wholeDiskApproved"), "Verified explicit Apply must persist the choice before a controlled restart")
    expect(delegate.engine === existing && delegate.activationWindow == nil && !panel.isPresenting, "Apply schedules a restart instead of constructing a second engine or wizard")
    delegate.showPermissions(); panel.dismiss(); await Task.yield()
    expect(relaunches == 2 && systemActions == 0, "A later close cannot repeat Apply")
    prefs.removePersistentDomain(forName: suite)
    print("Production AppDelegate menu -> close/apply -> preferences/restart checks passed; no real grants, config, Keychain or network used")
    exit(0)
}
RunLoop.main.run()
