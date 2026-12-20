import AppKit
import Darwin

// A separate Dock launcher: never rewrite the browser's signed bundle or user profile.
guard let path = Bundle.main.object(forInfoDictionaryKey: "@@stem@@BrowserPath") as? String,
      let identifier = Bundle.main.object(forInfoDictionaryKey: "@@stem@@BrowserIdentifier") as? String,
      let target = Bundle(url: URL(fileURLWithPath: path)), target.bundleIdentifier == identifier else { exit(2) }
let browserURL = URL(fileURLWithPath: path).standardizedFileURL
let flags = ["--silent-debugger-extension-api"]
if CommandLine.arguments.contains("--describe") {
    print("Browser: \(browserURL.path)\nArguments on cold launch: \(flags.joined(separator: " "))\nAlready running: reuse; no forced restart")
    exit(0)
}
let existing = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    .first { $0.bundleURL?.standardizedFileURL == browserURL && !$0.isTerminated }
if let existing {
    // Launch arguments cannot be inserted into an already-running process.
    existing.activate(options: []); exit(0)
}
let config = NSWorkspace.OpenConfiguration()
config.arguments = flags
config.activates = true
var finished = false, result: Int32 = 1
NSWorkspace.shared.openApplication(at: browserURL, configuration: config) { app, error in
    if error == nil, let app, app.bundleURL?.standardizedFileURL == browserURL { result=0 }
    finished=true
}
let deadline=Date().addingTimeInterval(20)
while !finished && Date()<deadline { RunLoop.main.run(until:Date().addingTimeInterval(0.05)) }
exit(result)
