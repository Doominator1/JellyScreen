import Cocoa

let app = NSApplication.shared
app.setActivationPolicy(.accessory)      // menu-bar app: no Dock icon
let controller = AppController()
app.delegate = controller
app.run()
