import AVFoundation
import AppKit
import CoreAudio
import Foundation
import os
import whisper

private let whisperSampleRate = Double(WHISPER_SAMPLE_RATE)
private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "Recorder")

enum RecorderError: Error {
  case microphonePermissionDenied
  case noInputDevice
  case inputDeviceChanged
  case unsupportedInputFormat
}

struct Recording {
  //@ 16 kHz mono
  let samples: [Float]
  //@ Wall-clock time, which exceeds `duration` when the microphone delivers no audio.
  let elapsed: TimeInterval

  var duration: TimeInterval { Double(samples.count) / whisperSampleRate }
}

actor Recorder {
  private struct ActiveRecording {
    let startedAt = Date()
    //@ Audio from captures that were replaced during this recording.
    var samples: [Float] = []
  }

  private let whisperContext: WhisperContext
  private let onInterrupted: @Sendable () -> Void
  //@ Reused between recordings until the input device changes.
  private var capture: AudioCapture?
  private var activeRecording: ActiveRecording?
  private var wakeObserver: NSObjectProtocol?

  //@ `onInterrupted` fires when the microphone is lost during a recording.
  //@ The caller must then call `stopRecording` to get the audio captured so far.
  init(whisperContext: WhisperContext, onInterrupted: @escaping @Sendable () -> Void) async throws {
    self.whisperContext = whisperContext
    self.onInterrupted = onInterrupted

    guard await requestMicrophonePermission() else {
      throw RecorderError.microphonePermissionDenied
    }

    observeWake()
  }

  deinit {
    if let wakeObserver = wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
  }

  func startRecording() throws {
    guard activeRecording == nil else { return }
    try startCapture()
    activeRecording = ActiveRecording()
    logger.info("Started recording")
  }

  //@ Returns nil if no recording is active.
  func stopRecording() -> Recording? {
    guard let recording = activeRecording else { return nil }
    activeRecording = nil

    let captured = capture?.stop() ?? []
    if captured.isEmpty {
      //@ The engine may be broken, so the next recording gets a new one.
      capture = nil
    }

    let result = Recording(
      samples: recording.samples + captured,
      elapsed: Date().timeIntervalSince(recording.startedAt))
    logger.info("Stopped recording: \(result.duration) s of audio in \(result.elapsed) s")
    return result
  }

  func getAudioLevel() -> Float {
    capture?.level ?? 0
  }

  //@ Calls must not overlap: the whisper context holds the result of only the latest run.
  func transcribe(_ samples: [Float]) async -> String {
    await whisperContext.fullTranscribe(samples: samples)
    return await whisperContext.getTranscription().trimmingCharacters(in: .whitespaces)
  }

  private func startCapture() throws {
    guard let device = InputDevice.systemDefault() else {
      capture = nil
      throw RecorderError.noInputDevice
    }

    //@ An idle engine does not reliably report device changes, so compare devices here.
    if let existing = capture, existing.device == device {
      do {
        try existing.start()
        return
      } catch {
        logger.error("Could not restart audio engine, rebuilding: \(error.localizedDescription)")
      }
    }

    capture = nil
    logger.info("Creating audio engine for device \(device.id) at \(device.sampleRate) Hz")
    let newCapture = AudioCapture(device: device) { [weak self] source in
      guard let self = self else { return }
      Task { await self.captureInvalidated(source) }
    }
    try newCapture.start()
    capture = newCapture
  }

  //@ Bluetooth microphones change format just after they start.
  //@ Recording therefore continues if the device is the same, and is interrupted otherwise.
  private func captureInvalidated(_ source: AudioCapture) {
    guard source === capture else { return }
    logger.info("Audio configuration changed")
    capture = nil

    guard activeRecording != nil else { return }
    activeRecording?.samples += source.stop()

    do {
      guard InputDevice.systemDefault()?.id == source.device.id else {
        throw RecorderError.inputDeviceChanged
      }
      try startCapture()
    } catch {
      logger.error("Recording interrupted: \(String(describing: error))")
      onInterrupted()
    }
  }

  private func observeWake() {
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      guard let self = self else { return }
      Task { await self.handleWake() }
    }
  }

  private func handleWake() {
    if let capture = capture {
      captureInvalidated(capture)
    }
  }
}

func requestMicrophonePermission() async -> Bool {
  await withCheckedContinuation { continuation in
    AVCaptureDevice.requestAccess(for: .audio) { granted in
      continuation.resume(returning: granted)
    }
  }
}

//@ An audio engine for the input device that was the default at creation.
//@ `start` and `stop` must be called serially; `lock` guards the state shared with the audio thread.
private final class AudioCapture: @unchecked Sendable {
  let device: InputDevice

  private let engine = AVAudioEngine()
  private var configurationObserver: NSObjectProtocol?
  private let lock = NSLock()
  private var samples: [Float] = []
  private var currentLevel: Float = 0

  //@ The engine must not be released inside `onConfigurationChange`, which runs on an engine thread.
  init(device: InputDevice, onConfigurationChange: @escaping @Sendable (AudioCapture) -> Void) {
    self.device = device
    configurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      guard let self = self else { return }
      onConfigurationChange(self)
    }
  }

  deinit {
    if let configurationObserver = configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
    }
  }

  //@ Scaled RMS of the latest buffer, from 0 to 1.
  var level: Float {
    lock.lock()
    defer { lock.unlock() }
    return currentLevel
  }

  func start() throws {
    let input = engine.inputNode
    let format = input.inputFormat(forBus: 0)
    //@ installTap raises an uncatchable exception for an empty format.
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw RecorderError.noInputDevice
    }
    let resampler = try Resampler(inputSampleRate: format.sampleRate)

    _ = takeSamples()
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
      let raw = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
      self?.append(resampler.resample(raw), level: audioLevel(raw))
    }

    engine.prepare()
    do {
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      throw error
    }
  }

  //@ Returns the audio captured since `start`.
  func stop() -> [Float] {
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    return takeSamples()
  }

  private func append(_ newSamples: [Float], level: Float) {
    lock.lock()
    defer { lock.unlock() }
    samples.append(contentsOf: newSamples)
    currentLevel = level
  }

  private func takeSamples() -> [Float] {
    lock.lock()
    defer { lock.unlock() }
    let taken = samples
    samples = []
    currentLevel = 0
    return taken
  }
}

private func audioLevel(_ samples: [Float]) -> Float {
  let sumOfSquares = samples.reduce(0) { $0 + $1 * $1 }
  let rms = sqrt(sumOfSquares / Float(samples.count))
  return min(rms * 10, 1.0)
}

//@ Converts a stream of mono chunks to the whisper sample rate.
private final class Resampler {
  //@ Nil when the input already has the whisper sample rate.
  private let converter: AVAudioConverter?

  init(inputSampleRate: Double) throws {
    if inputSampleRate == whisperSampleRate {
      converter = nil
      return
    }
    guard
      let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: inputSampleRate, channels: 1,
        interleaved: false),
      let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: whisperSampleRate, channels: 1,
        interleaved: false),
      let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
    else {
      throw RecorderError.unsupportedInputFormat
    }
    self.converter = converter
  }

  func resample(_ samples: [Float]) -> [Float] {
    guard let converter = converter else { return samples }

    let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
    //@ Slack for samples that the converter held back from earlier chunks.
    let outputCapacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
    guard
      let inputBuffer = AVAudioPCMBuffer(
        pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
      let outputBuffer = AVAudioPCMBuffer(
        pcmFormat: converter.outputFormat, frameCapacity: outputCapacity),
      let inputChannel = inputBuffer.floatChannelData?[0],
      let outputChannel = outputBuffer.floatChannelData?[0]
    else { return [] }

    inputBuffer.frameLength = inputBuffer.frameCapacity
    inputChannel.update(from: samples, count: samples.count)

    //@ The converter can ask for input more than once per call; supply each chunk only once.
    //@ `convert` runs the block synchronously, so the unsynchronized flag is safe.
    nonisolated(unsafe) var supplied = false
    var error: NSError?
    let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
      if supplied {
        outStatus.pointee = .noDataNow
        return nil
      }
      supplied = true
      outStatus.pointee = .haveData
      return inputBuffer
    }

    guard status != .error else {
      logger.error("Conversion failed: \(error?.localizedDescription ?? "Unknown error")")
      return []
    }
    return Array(UnsafeBufferPointer(start: outputChannel, count: Int(outputBuffer.frameLength)))
  }
}

private struct InputDevice: Equatable {
  let id: AudioDeviceID
  let sampleRate: Double

  static func systemDefault() -> InputDevice? {
    var id = AudioDeviceID(kAudioObjectUnknown)
    guard
      readProperty(
        kAudioHardwarePropertyDefaultInputDevice,
        of: AudioObjectID(kAudioObjectSystemObject), into: &id),
      id != AudioDeviceID(kAudioObjectUnknown)
    else { return nil }

    var sampleRate = Float64(0)
    guard readProperty(kAudioDevicePropertyNominalSampleRate, of: id, into: &sampleRate) else {
      return nil
    }
    return InputDevice(id: id, sampleRate: sampleRate)
  }

  private static func readProperty<T>(
    _ selector: AudioObjectPropertySelector, of object: AudioObjectID, into value: inout T
  ) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: 0)  //@ The main element; its named constant needs macOS 12.
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
  }
}
