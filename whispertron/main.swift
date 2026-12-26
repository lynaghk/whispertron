import Cocoa

let app = NSApplication.shared
//@ Top-level code runs on the main thread, but the compiler does not infer that.
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
