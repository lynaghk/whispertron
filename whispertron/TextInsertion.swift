import Cocoa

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
