import AppKit

// Explicit AppKit entrypoint keeps idle memory minimal and avoids hidden SwiftUI App scene overhead.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
