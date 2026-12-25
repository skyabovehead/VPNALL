import AppKit

// Единственный параметр: --demo, начать в демо-режиме, даже если vpn-guard установлен.
let delegate = AppDelegate(forceDemo: CommandLine.arguments.contains("--demo"))
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
