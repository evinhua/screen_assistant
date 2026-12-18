import AppKit

guard CommandLine.arguments.count == 3, ["auto", "restart", "stop"].contains(CommandLine.arguments[2]) else { exit(2) }
let path = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().path
let executable = path + "/Contents/MacOS/ScreenAssistant"
let mode = CommandLine.arguments[2]
let modified = try? URL(fileURLWithPath: executable).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
let force = mode != "auto"
let copies = NSRunningApplication.runningApplications(withBundleIdentifier: "local.screenassistant.reader")
    .filter { $0.bundleURL?.resolvingSymlinksInPath().path == path ||
              $0.executableURL?.resolvingSymlinksInPath().path == executable }

// Reading the bundle version from a running app can return the replacement
// plist on disk. Compare process start time to the installed binary instead.
var current: NSRunningApplication?
for app in copies where !app.isTerminated {
    if !force, let modified, let launched = app.launchDate, launched >= modified {
        current = app
        continue
    }
    fputs("Closing previous Screen Assistant (PID \(app.processIdentifier))…\n", stderr)
    app.terminate()
    let deadline = Date().addingTimeInterval(5)
    while !app.isTerminated && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    if !app.isTerminated {
        fputs("Quit Screen Assistant from its book menu and run the launcher again.\n", stderr)
        exit(1)
    }
}
if let current, !current.isTerminated { print(current.processIdentifier) }
if mode == "stop" {
    if copies.isEmpty && NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") == nil {
        fputs("Cannot access this Mac's desktop session to stop Screen Assistant.\n", stderr)
        exit(1)
    }
    print(copies.isEmpty ? "No running copy found for this project." : "Screen Assistant stopped.")
}
