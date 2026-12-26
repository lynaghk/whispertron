import Cocoa

enum FeedbackState {
  case recording
  case transcribing
  case message(String)
}

//@ Overlay that matches the system volume and brightness indicators.
@MainActor
final class FeedbackWindow {
  private let size: CGFloat = 200.0
  private let darkFg = NSColor(white: 0.8, alpha: 1)
  private let lightFg = NSColor(white: 0.2, alpha: 1)

  private let audioLevel: () async -> Float
  private let window: NSWindow
  private let imageView: NSImageView
  private let messageLabel: NSTextField
  private var audioLevelTimer: Timer?

  //@ While recording, the icon pulses with `audioLevel`, which ranges from 0 to 1.
  init(audioLevel: @escaping () async -> Float) {
    self.audioLevel = audioLevel

    let frame = NSRect(x: 0, y: 0, width: size, height: size)
    window = NSWindow(
      contentRect: frame,
      styleMask: [.borderless],
      backing: .buffered,
      defer: false)
    window.level = .floating
    window.isOpaque = false
    window.backgroundColor = NSColor.clear
    window.hasShadow = false
    window.ignoresMouseEvents = true

    imageView = NSImageView(frame: frame)
    imageView.imageAlignment = .alignCenter
    imageView.imageScaling = .scaleProportionallyDown

    messageLabel = NSTextField(wrappingLabelWithString: "")
    messageLabel.alignment = .center
    messageLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
    messageLabel.isSelectable = false
    messageLabel.preferredMaxLayoutWidth = size - 32
    messageLabel.translatesAutoresizingMaskIntoConstraints = false

    let visualEffectView = NSVisualEffectView(frame: frame)
    visualEffectView.material = .hudWindow
    visualEffectView.blendingMode = .behindWindow
    visualEffectView.state = .active
    visualEffectView.wantsLayer = true
    visualEffectView.layer?.cornerRadius = 15
    visualEffectView.layer?.masksToBounds = true
    visualEffectView.addSubview(imageView)
    visualEffectView.addSubview(messageLabel)
    NSLayoutConstraint.activate([
      messageLabel.centerYAnchor.constraint(equalTo: visualEffectView.centerYAnchor),
      messageLabel.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor, constant: 16),
      messageLabel.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor, constant: -16),
    ])
    window.contentView = visualEffectView
  }

  //@ Hides the window if `state` is nil.
  func show(_ state: FeedbackState?) {
    stopPulsing()
    guard let state = state else {
      window.orderOut(nil)
      return
    }

    if let screen = NSScreen.main {
      window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - (size / 2), y: 140.0))
    }

    messageLabel.stringValue = ""
    switch state {
    case .recording:
      setIcon("music.mic", description: "recording")
      startPulsing()
    case .transcribing:
      setIcon("pencil.and.outline", description: "transcribing")
    case .message(let message):
      imageView.image = nil
      messageLabel.stringValue = message
    }
    updateAppearance()
    window.makeKeyAndOrderFront(nil)
  }

  func updateAppearance() {
    let isDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let color = isDark ? darkFg : lightFg
    imageView.contentTintColor = color
    messageLabel.textColor = color
  }

  private func setIcon(_ symbolName: String, description: String) {
    let config = NSImage.SymbolConfiguration(pointSize: 80, weight: .medium)
    imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)?
      .withSymbolConfiguration(config)
  }

  private func startPulsing() {
    audioLevelTimer = Timer.scheduledTimer(withTimeInterval: 0.0333, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in await self?.pulse() }
    }
  }

  private func stopPulsing() {
    audioLevelTimer?.invalidate()
    audioLevelTimer = nil
    imageView.alphaValue = 1.0
  }

  private func pulse() async {
    let level = await audioLevel()
    //@ The level can arrive after pulsing stops.
    guard audioLevelTimer != nil else { return }
    let alpha = log2(1 + level * (64 - 1)) / log2(64)
    imageView.alphaValue = CGFloat(min(1.0, 0.3 + alpha))
  }
}
