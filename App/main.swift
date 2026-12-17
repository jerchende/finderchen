import AppKit
import FinderchenUI

StartMark.write("main")
// Our own subclass: a second ⌘Q while the app waits to quit must not quit at once.
let app = FinderchenApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
