import Cocoa
import HotKey
import os

private enum RecorderCommand {
  case start
  case stop
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, HotkeyRecorderDelegate {
  private var statusItem: NSStatusItem!
  private var recorder: Recorder?
  private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "AppDelegate")
  private var hotKey: HotKey?
  
  private lazy var feedbackWindow = makeFeedbackWindow()
  private var lastTranscript = ""
  //@ True from hotkey press until release, interruption, or start failure.
  private var isRecording = false
  private var pendingTranscriptions = 0
  private let recorderCommands = AsyncStream.makeStream(of: RecorderCommand.self)
  //@ A nil element is a recording that failed to start.
  private let finishedRecordings = AsyncStream.makeStream(of: Recording?.self)
  private let MinimumTranscriptionDuration = 1.0
  private lazy var settingsWindow = SettingsWindow(hotkey: currentHotkey, hotkeyDelegate: self)
  
  // Hotkey persistence
  private var savedHotkey: HotkeyRecorderView.Hotkey? {
    get {
      guard let keyCodeNumber = UserDefaults.standard.object(forKey: "hotkeyKeyCode") as? NSNumber,
            let modifiersNumber = UserDefaults.standard.object(forKey: "hotkeyModifiers") as? NSNumber else {
        return nil
      }
      let keyCode = keyCodeNumber.uint32Value
      let modifiers = NSEvent.ModifierFlags(rawValue: modifiersNumber.uintValue)
      return HotkeyRecorderView.Hotkey(keyCode: keyCode, modifiers: modifiers)
    }
    set {
      if let hotkey = newValue {
        UserDefaults.standard.set(NSNumber(value: hotkey.keyCode), forKey: "hotkeyKeyCode")
        UserDefaults.standard.set(NSNumber(value: hotkey.modifiers.rawValue), forKey: "hotkeyModifiers")
      } else {
        UserDefaults.standard.removeObject(forKey: "hotkeyKeyCode")
        UserDefaults.standard.removeObject(forKey: "hotkeyModifiers")
      }
    }
  }

  private var currentHotkey: HotkeyRecorderView.Hotkey {
    savedHotkey ?? .default
  }

  func applicationDidFinishLaunching(_ aNotification: Notification) {
    DistributedNotificationCenter.default.addObserver(
      self,
      selector: #selector(appearanceChanged),
      name: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
      object: nil
    )

    updateGlobalHotkey(currentHotkey)

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: "Whispertron")
    image?.isTemplate = true
    statusItem.button?.image = image
    setupMenus()

    if !requestAccessibilityPermission() {
      logger.error("Accessibility permission not granted, so text cannot be inserted")
    }

    guard
      let modelPath = Bundle.main.url(
        forResource: "model", withExtension: "bin", subdirectory: "models")?.path
    else {
      logger.error("Could not find the model file")
      return
    }

    Task {
      do {
        //@ Load off the main thread: macOS can take minutes to prepare a CoreML model on first use.
        let whisperContext = try await Task.detached {
          try WhisperContext.createContext(path: modelPath)
        }.value
        let recorder = try await Recorder(whisperContext: whisperContext) { [weak self] in
          Task { @MainActor [weak self] in self?.finishRecording() }
        }
        self.recorder = recorder
        logger.info("Whisper context and recorder created successfully")
        Task { await self.runRecorderCommands(recorder) }
        Task { await self.runTranscriptions(recorder) }
      } catch {
        logger.error("Error creating Whisper context: \(error.localizedDescription)")
      }
    }
  }

  //TODO: make this menu a microphone input selector?
  func setupMenus() {
    let menu = NSMenu()

    let about = NSMenuItem(title: "About Whispertron", action: #selector(openAbout), keyEquivalent: "")
    menu.addItem(about)

    //@ An item without an action is disabled.
    menu.addItem(NSMenuItem(title: buildDescription(), action: nil, keyEquivalent: ""))

    menu.addItem(NSMenuItem.separator())

    let standby = NSMenuItem(title: "Standby", action: #selector(didTapStandby), keyEquivalent: "1")
    menu.addItem(standby)

    let recording = NSMenuItem(
      title: "Recording", action: #selector(didTapRecording), keyEquivalent: "2")
    menu.addItem(recording)

    menu.addItem(NSMenuItem.separator())
    
    let settings = NSMenuItem(title: "Settings...", action: #selector(showSettings), keyEquivalent: ",")
    menu.addItem(settings)

    menu.addItem(NSMenuItem.separator())

    menu.addItem(
      NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

    statusItem.menu = menu
  }

  private func buildDescription() -> String {
    //@ Only build.sh sets this value, so it is empty in builds from the Xcode app.
    guard
      let build = Bundle.main.object(forInfoDictionaryKey: "WhispertronBuild") as? String,
      !build.isEmpty
    else { return "Development build" }
    return build
  }

  @objc func openAbout() {
    if let url = URL(string: "https://www.github.com/lynaghk/whispertron") {
      NSWorkspace.shared.open(url)
    }
  }
  
  @objc func showSettings() {
    settingsWindow.show()
  }

  @objc func didTapStandby() {
    logger.debug("didTapStandby")
    finishRecording()
  }

  @objc func didTapRecording() {
    logger.debug("didTapRecording")
    guard !isRecording else { return }
    guard recorder != nil else {
      logger.error("Recorder is not ready")
      NSSound.beep()
      return
    }

    isRecording = true
    statusItem.button?.appearsDisabled = false
    statusItem.button?.cell?.isHighlighted = true
    updateFeedback()
    recorderCommands.continuation.yield(.start)
  }

  private func finishRecording() {
    guard isRecording else { return }
    isRecording = false
    pendingTranscriptions += 1
    statusItem.button?.cell?.isHighlighted = false
    updateFeedback()
    recorderCommands.continuation.yield(.stop)
  }

  private func makeFeedbackWindow() -> FeedbackWindow {
    FeedbackWindow { [weak self] in
      guard let recorder = self?.recorder else { return 0 }
      return await recorder.getAudioLevel()
    }
  }

  private func updateFeedback() {
    if isRecording {
      feedbackWindow.show(.recording)
    } else if pendingTranscriptions > 0 {
      feedbackWindow.show(.transcribing)
    } else {
      feedbackWindow.show(nil)
    }
  }

  //@ Runs commands one at a time, so a stop always follows its start.
  private func runRecorderCommands(_ recorder: Recorder) async {
    for await command in recorderCommands.stream {
      switch command {
      case .start:
        do {
          try await recorder.startRecording()
        } catch {
          logger.error("Error starting recording: \(String(describing: error))")
          finishRecording()
        }
      case .stop:
        finishedRecordings.continuation.yield(await recorder.stopRecording())
      }
    }
  }

  //@ Transcribes in recording order, independently of any recording in progress.
  private func runTranscriptions(_ recorder: Recorder) async {
    for await recording in finishedRecordings.stream {
      await handleFinishedRecording(recording, recorder)
      pendingTranscriptions -= 1
      updateFeedback()
    }
  }

  private func handleFinishedRecording(_ recording: Recording?, _ recorder: Recorder) async {
    guard let recording = recording else {
      NSSound.beep()
      return
    }

    if recording.duration > MinimumTranscriptionDuration {
      lastTranscript = await recorder.transcribe(recording.samples)
      insertStringAtCursor(lastTranscript)
    } else if recording.samples.isEmpty && recording.elapsed > MinimumTranscriptionDuration {
      logger.error("The microphone delivered no audio")
      NSSound.beep()
    } else {
      //@ A short tap copies the last transcript.
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(lastTranscript, forType: .string)
    }
  }

  @objc func appearanceChanged() {
    DispatchQueue.main.async { [weak self] in
      self?.feedbackWindow.updateAppearance()
    }
  }

  // MARK: - Hotkey Management
  
  private func updateGlobalHotkey(_ recordedHotkey: HotkeyRecorderView.Hotkey) {
    // Remove the current hotkey
    hotKey = nil
    
    // Use HotKey library's built-in conversion
    guard let key = Key(carbonKeyCode: recordedHotkey.keyCode) else {
      logger.error("Unable to convert keyCode \(recordedHotkey.keyCode) to HotKey.Key")
      return
    }
    
    // Create new hotkey
    let newHotKey = HotKey(key: key, modifiers: recordedHotkey.modifiers)
    newHotKey.keyDownHandler = { [weak self] in
      self?.didTapRecording()
    }
    newHotKey.keyUpHandler = { [weak self] in
      self?.didTapStandby()
    }
    
    hotKey = newHotKey
    logger.info("Updated global hotkey to: \(recordedHotkey.displayString)")
  }
  
  private func disableGlobalHotkey() {
    hotKey = nil
    logger.info("Global hotkey disabled during recording")
  }

  // MARK: - HotkeyRecorderDelegate
  
  func hotkeyRecorder(_ recorder: HotkeyRecorderView, didRecord hotkey: HotkeyRecorderView.Hotkey) {
    logger.info("UI recorded hotkey: \(hotkey.displayString)")
    savedHotkey = hotkey // Save to UserDefaults
    updateGlobalHotkey(hotkey)
  }
  
  func hotkeyRecorderDidCancelRecording(_ recorder: HotkeyRecorderView) {
    logger.info("Hotkey recording cancelled")
  }
  
  func hotkeyRecorderDidStartRecording(_ recorder: HotkeyRecorderView) {
    logger.info("Hotkey recording started - disabling global hotkey")
    disableGlobalHotkey()
  }
  
  func hotkeyRecorderDidStopRecording(_ recorder: HotkeyRecorderView) {
    logger.info("Hotkey recording stopped - re-enabling global hotkey")
    updateGlobalHotkey(currentHotkey)
  }
}
