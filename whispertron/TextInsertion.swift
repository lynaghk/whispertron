import ApplicationServices
import Cocoa

//@ Returns whether the app may send key events to other apps.
//@ If it may not, macOS shows a prompt that links to the Accessibility settings.
func requestAccessibilityPermission() -> Bool {
  let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
  return AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
}

//@ Types into the focused app via synthetic key events.
//@ Translated from espanso's injectString function.
@MainActor
func insertStringAtCursor(_ string: String) {
  let buffer = Array(string.utf16)

  //@ CGEventKeyboardSetUnicodeString truncates strings after 20 characters, so send several events.
  let chunkSize = 20
  for start in stride(from: 0, to: buffer.count, by: chunkSize) {
    let chunk = Array(buffer[start..<min(start + chunkSize, buffer.count)])

    if let event = CGEvent(keyboardEventSource: nil, virtualKey: 0x31, keyDown: true) {
      event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
      event.post(tap: .cghidEventTap)
    }

    usleep(1000)
  }
}
