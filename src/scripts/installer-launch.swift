import AppKit
import Darwin

// Runs ONLY as the logged-in desktop user, not as Installer/root. No TCC,
// credentials, login-item edits, AppleScript or synthetic input in this helper.
guard getuid() != 0, CommandLine.arguments.count == 4 else { exit(2) }
let url = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let version = CommandLine.arguments[2], build = CommandLine.arguments[3]
guard let bundle = Bundle(url: url),
      bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
      bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String == build,
      let executable = bundle.executableURL else { exit(3) }
let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = false
// A browser wake/login item may have launched the freshly installed app.
// Reuse that exact URL instead of forcing a second GUI/Keychain request.
configuration.createsNewApplicationInstance = false
configuration.promptsUserIfNeeded = false
configuration.addsToRecentItems = false
var finished = false, result: Int32 = 1
NSWorkspace.shared.openApplication(at: url, configuration: configuration) { running, error in
    guard error == nil, let running, running.executableURL?.standardizedFileURL == executable.standardizedFileURL else {
        finished = true; return
    }
    // LaunchServices acceptance alone is not a live-process check.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        if !running.isTerminated {
            print("Started @@name@@ \(version) (build \(build)), PID \(running.processIdentifier)")
            result = 0
        }
        finished = true
    }
}
let deadline = Date().addingTimeInterval(20)
while !finished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
exit(result)
