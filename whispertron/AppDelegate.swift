import AVFoundation
import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation
import HotKey
import SwiftUI
import os

enum FeedbackState {
  case recording
  case transcribing
}

extension NSColor {
  convenience init(hex: String) {
    let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    var int: UInt64 = 0
    Scanner(string: hex).scanHexInt64(&int)
    let a, r, g, b: UInt64
    switch hex.count {
    case 3: // RGB (12-bit)
      (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
    case 6: // RGB (24-bit)
      (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
    case 8: // ARGB (32-bit)
      (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
    default:
      (a, r, g, b) = (1, 1, 1, 0)
    }
    
    self.init(
      red: CGFloat(r) / 255,
      green: CGFloat(g) / 255,
      blue: CGFloat(b) / 255,
      alpha: CGFloat(a) / 255
    )
  }
  
  static var isDarkMode: Bool {
    return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
  }
}

private enum RecorderCommand {
  case start
  case stop
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, HotkeyRecorderDelegate {
  private var statusItem: NSStatusItem!
  private var recorder: Recorder?
  private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "AppDelegate")
  private let standbyImage: NSImage = {
    let image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: "Standby")!
    image.isTemplate = true
    return image
  }()
  private let recordingImage: NSImage = {
    let image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: "Standby")!
    image.isTemplate = true
    return image
    // let config = NSImage.SymbolConfiguration(hierarchicalColor: NSColor(red: 0xFF/255.0, green: 0xA9/255.0, blue: 0x15/255.0, alpha: 1.0))
    // let image = NSImage(systemSymbolName: "ear.fill", accessibilityDescription: "Recording")!
    // return image.withSymbolConfiguration(config) ?? image
  }()
  private var hotKey: HotKey?
  
  private let windowSize: CGFloat = 200.0
  private let darkFg = NSColor(hex: "CCCCCC")
  private let lightFg = NSColor(hex: "333333")

  private var feedbackWindow: NSWindow?
  private var feedbackImageView: NSImageView?
  private var lastTranscript = ""
  //@ True from hotkey press until release, interruption, or start failure.
  private var isRecording = false
  private var pendingTranscriptions = 0
  private let recorderCommands = AsyncStream.makeStream(of: RecorderCommand.self)
  //@ A nil element is a recording that failed to start.
  private let finishedRecordings = AsyncStream.makeStream(of: Recording?.self)
  private let MinimumTranscriptionDuration = 1.0
  private var audioLevelTimer: Timer?
  private var settingsWindow: NSWindow?
  private var hotkeyRecorderView: HotkeyRecorderView?
  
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
  func applicationDidFinishLaunching(_ aNotification: Notification) {
    
    DistributedNotificationCenter.default.addObserver(
      self,
      selector: #selector(appearanceChanged),
      name: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
      object: nil
    )

    // Initialize hotkey from saved preferences or default
    let initialHotkey = savedHotkey ?? HotkeyRecorderView.Hotkey(keyCode: 4, modifiers: [.control, .shift]) // Default Ctrl+Shift+H
    updateGlobalHotkey(initialHotkey)

    // Configure audio session
    configureAudioSession()

    setupFeedbackWindow()

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    statusItem.button?.image = standbyImage
    setupMenus()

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

  private func configureAudioSession() {
    // On macOS, we rely on AVAudioEngine to handle device changes,
    // which is implemented in Recorder.swift
    logger.info("Audio session configuration for macOS")
  }

  // Translated from espanso's injectString function
  func insertStringAtCursor(_ string: String) {
    logger.debug("insertStringAtCursor: \(string)")

    let udelay = UInt32(1000)

    DispatchQueue.main.async {
      let buffer = Array(string.utf16)

      // Because of a bug ( or undocumented limit ) of the CGEventKeyboardSetUnicodeString method
      // the string gets truncated after 20 characters, so we need to send multiple events.
      var i = 0
      let chunkSize = 20
      while i < buffer.count {
        let currentChunkSize = min(chunkSize, buffer.count - i)
        let offsetBuffer = Array(buffer[i..<(i + currentChunkSize)])

        if let e = CGEvent(keyboardEventSource: nil, virtualKey: 0x31, keyDown: true) {
          e.keyboardSetUnicodeString(stringLength: currentChunkSize, unicodeString: offsetBuffer)
          e.post(tap: .cghidEventTap)
        }

        usleep(udelay)

        i += currentChunkSize
      }
    }
  }

  func setupFeedbackWindow() {
    feedbackWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: windowSize, height: windowSize),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false)

    feedbackWindow?.level = .floating
    feedbackWindow?.isOpaque = false
    feedbackWindow?.backgroundColor = NSColor.clear
    feedbackWindow?.hasShadow = false
    feedbackWindow?.ignoresMouseEvents = true
    
    // Create visual effect view for blur and transparency
    let visualEffectView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: windowSize, height: windowSize))
    visualEffectView.material = .hudWindow
    visualEffectView.blendingMode = .behindWindow
    visualEffectView.state = .active
    visualEffectView.wantsLayer = true
    visualEffectView.layer?.cornerRadius = 15
    visualEffectView.layer?.masksToBounds = true
    
    feedbackImageView = NSImageView(frame: NSRect(x: 0, y: 0, width: windowSize, height: windowSize))
    feedbackImageView?.imageAlignment = .alignCenter
    feedbackImageView?.imageScaling = .scaleProportionallyDown

    visualEffectView.addSubview(feedbackImageView!)
    feedbackWindow?.contentView = visualEffectView
  }

  func showFeedback(_ state: FeedbackState?) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if let state = state {
        if let screen = NSScreen.main {
          let screenFrame = screen.visibleFrame
          let centerX = screenFrame.midX - (windowSize / 2)
          let centerY: CGFloat = 140.0
          self.feedbackWindow?.setFrameOrigin(NSPoint(x: centerX, y: centerY))
        }

        let iconName = state == .recording ? "music.mic" : "pencil.and.outline"
        let accessibilityDescription = state == .recording ? "recording" : "transcribing"
        let image = NSImage(systemSymbolName: iconName, accessibilityDescription: accessibilityDescription)
        let config = NSImage.SymbolConfiguration(pointSize: 80, weight: .medium)
        let coloredImage = image?.withSymbolConfiguration(config)
        
        self.feedbackImageView?.image = coloredImage
        updateFeedbackWindowAppearance()
        
        // Start pulsing for recording state
        if state == .recording {
          self.startAudioLevelPulsing()
        } else {
          self.stopAudioLevelPulsing()
        }
        
        self.feedbackWindow?.makeKeyAndOrderFront(nil)
      } else {
        self.stopAudioLevelPulsing()
        self.feedbackWindow?.orderOut(nil)
      }
    }
  }

  private func startAudioLevelPulsing() {
    stopAudioLevelPulsing()
    audioLevelTimer = Timer.scheduledTimer(withTimeInterval: 0.0333, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self = self, let recorder = self.recorder else { return }
        let audioLevel = await recorder.getAudioLevel()
        //@ The level can arrive after pulsing stops.
        guard self.audioLevelTimer != nil else { return }
        var alpha = log2(1 + audioLevel * (64 - 1)) / log2(64)
        alpha = min(1.0, 0.3 + alpha)
        self.feedbackImageView?.alphaValue = CGFloat(alpha)
      }
    }
  }

  private func stopAudioLevelPulsing() {
    audioLevelTimer?.invalidate()
    audioLevelTimer = nil
    feedbackImageView?.alphaValue = 1.0
  }

  //TODO: make this menu a microphone input selector?
  func setupMenus() {
    let menu = NSMenu()

    let about = NSMenuItem(title: "About", action: #selector(openAbout), keyEquivalent: "")
    menu.addItem(about)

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

  @objc func openAbout() {
    if let url = URL(string: "https://www.github.com/lynaghk/whispertron") {
      NSWorkspace.shared.open(url)
    }
  }
  
  @objc func showSettings() {
    if settingsWindow == nil {
      createSettingsWindow()
    }
    
    settingsWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
  
  private func createSettingsWindow() {
    let windowWidth: CGFloat = 400
    let windowHeight: CGFloat = 180
    
    settingsWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false)
    
    settingsWindow?.title = "Whispertron Settings"
    settingsWindow?.center()
    settingsWindow?.isReleasedWhenClosed = false
    settingsWindow?.delegate = self
    
    // Create content view
    let contentView = NSView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
    
    // Hotkey configuration section
    let titleLabel = NSTextField(labelWithString: "Recording Hotkey:")
    titleLabel.frame = NSRect(x: 20, y: windowHeight - 60, width: 120, height: 20)
    contentView.addSubview(titleLabel)
    
    // Create and configure hotkey recorder view
    hotkeyRecorderView = HotkeyRecorderView(frame: NSRect(x: 150, y: windowHeight - 62, width: 200, height: 24))
    hotkeyRecorderView?.delegate = self
    
    // Set initial hotkey to match current saved hotkey
    let currentHotkey = savedHotkey ?? HotkeyRecorderView.Hotkey(keyCode: 4, modifiers: [.control, .shift])
    hotkeyRecorderView?.setHotkey(currentHotkey)
    
    contentView.addSubview(hotkeyRecorderView!)
    
    // Close button
    let closeButton = NSButton(frame: NSRect(x: windowWidth - 80, y: 20, width: 60, height: 32))
    closeButton.title = "Close"
    closeButton.bezelStyle = .rounded
    closeButton.target = self
    closeButton.action = #selector(closeSettings)
    contentView.addSubview(closeButton)
    
    settingsWindow?.contentView = contentView
  }
  
  @objc func closeSettings() {
    settingsWindow?.close()
  }

  func windowWillClose(_ notification: Notification) {
    hotkeyRecorderView?.cancelRecording()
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
    statusItem.button?.image = recordingImage
    statusItem.button?.appearsDisabled = false
    statusItem.button?.cell?.isHighlighted = true
    updateFeedback()
    recorderCommands.continuation.yield(.start)
  }

  private func finishRecording() {
    guard isRecording else { return }
    isRecording = false
    pendingTranscriptions += 1
    statusItem.button?.image = standbyImage
    statusItem.button?.cell?.isHighlighted = false
    updateFeedback()
    recorderCommands.continuation.yield(.stop)
  }

  private func updateFeedback() {
    if isRecording {
      showFeedback(.recording)
    } else if pendingTranscriptions > 0 {
      showFeedback(.transcribing)
    } else {
      showFeedback(nil)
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
      self?.updateFeedbackWindowAppearance()
    }
  }
  
  private func updateFeedbackWindowAppearance() {
    // guard let visualEffectView = feedbackWindow?.contentView as? NSVisualEffectView else { return }
    // Visual effect view automatically adapts to system appearance
    // visualEffectView.material = .hudWindow
    feedbackImageView?.contentTintColor = NSColor.isDarkMode ? darkFg : lightFg
  }
  
  // MARK: - Hotkey Management
  
  private func updateGlobalHotkey(_ recordedHotkey: HotkeyRecorderView.Hotkey) {
    // Remove the current hotkey
    hotKey = nil
    
    // Convert NSEvent.ModifierFlags to HotKey.ModifierFlags
    var modifiers: NSEvent.ModifierFlags = []
    if recordedHotkey.modifiers.contains(.command) { modifiers.insert(.command) }
    if recordedHotkey.modifiers.contains(.control) { modifiers.insert(.control) }
    if recordedHotkey.modifiers.contains(.option) { modifiers.insert(.option) }
    if recordedHotkey.modifiers.contains(.shift) { modifiers.insert(.shift) }
    
    // Use HotKey library's built-in conversion
    guard let key = Key(carbonKeyCode: recordedHotkey.keyCode) else {
      logger.error("Unable to convert keyCode \(recordedHotkey.keyCode) to HotKey.Key")
      return
    }
    
    // Create new hotkey
    let newHotKey = HotKey(key: key, modifiers: modifiers)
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
  
  private func enableGlobalHotkey() {
    // Re-enable with current hotkey from UI
    if let currentHotkey = hotkeyRecorderView?.getHotkey() {
      updateGlobalHotkey(currentHotkey)
    }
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
    enableGlobalHotkey()
  }
}
