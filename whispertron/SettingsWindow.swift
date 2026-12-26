import Cocoa

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
  private let window: NSWindow
  private let hotkeyRecorderView: HotkeyRecorderView

  init(hotkey: HotkeyRecorderView.Hotkey, hotkeyDelegate: HotkeyRecorderDelegate) {
    let width: CGFloat = 400
    let height: CGFloat = 180

    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false)
    hotkeyRecorderView = HotkeyRecorderView(
      frame: NSRect(x: 150, y: height - 62, width: 200, height: 24))
    super.init()

    window.title = "Whispertron Settings"
    window.center()
    window.isReleasedWhenClosed = false
    window.delegate = self

    let titleLabel = NSTextField(labelWithString: "Recording Hotkey:")
    titleLabel.frame = NSRect(x: 20, y: height - 60, width: 120, height: 20)

    hotkeyRecorderView.delegate = hotkeyDelegate
    hotkeyRecorderView.setHotkey(hotkey)

    let closeButton = NSButton(frame: NSRect(x: width - 80, y: 20, width: 60, height: 32))
    closeButton.title = "Close"
    closeButton.bezelStyle = .rounded
    closeButton.target = self
    closeButton.action = #selector(closeWindow)

    let contentView = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    contentView.addSubview(titleLabel)
    contentView.addSubview(hotkeyRecorderView)
    contentView.addSubview(closeButton)
    window.contentView = contentView
  }

  func show() {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func closeWindow() {
    window.close()
  }

  func windowWillClose(_ notification: Notification) {
    hotkeyRecorderView.cancelRecording()
  }
}
