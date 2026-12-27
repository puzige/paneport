import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let windows = [NSColor.systemTeal, NSColor.systemOrange].enumerated().map { (i, c) -> NSWindow in
  let w = NSWindow(
    contentRect: NSRect(x: 60, y: 130, width: 620, height: 380),
    styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
  w.title = "Isolation check " + String(i)
  w.backgroundColor = c
  w.orderBack(nil)
  return w
}
var tick = 0
let ticker = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
  tick += 1
  for (i, w) in windows.enumerated() {
    w.title = "Isolation check " + String(i) + " - " + String(tick)
  }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 12) { NSApp.terminate(nil) }
app.run()
