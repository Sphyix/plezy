import AVFoundation
import CoreAudio
import FlutterMacOS
import WebRTC
import flutter_webrtc

/// The parts of a call's audio that flutter_webrtc doesn't expose: the
/// system's audio devices, and whether macOS's voice processing runs.
public final class WatchCallPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let watched: [AudioObjectPropertySelector] = [
    kAudioHardwarePropertyDevices,
    kAudioHardwarePropertyDefaultInputDevice,
    kAudioHardwarePropertyDefaultOutputDevice,
  ]

  /// Changes to the audio engine wait for the hardware, which can take a
  /// second with Bluetooth, so they stay off the main thread.
  private let engineQueue = DispatchQueue(label: "watch_call.audio-engine", qos: .userInitiated)
  /// Used on [engineQueue] only: the chosen microphone, the device that joins
  /// it with the output, and what to start again after a failed switch.
  private var microphone: String?
  private var combined: AudioObjectID?
  private let selection = MicrophoneSelection()
  private var resumePlayout = false
  private var resumeRecording = false

  private var events: FlutterEventSink?
  private var listener: AudioObjectPropertyListenerBlock?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = WatchCallPlugin()
    registrar.addMethodCallDelegate(
      plugin, channel: FlutterMethodChannel(name: "watch_call/audio", binaryMessenger: registrar.messenger))
    FlutterEventChannel(name: "watch_call/audio_changes", binaryMessenger: registrar.messenger)
      .setStreamHandler(plugin)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "devices":
      result(AudioHardware.describeDevices())
    case "open":
      open(call.arguments, result: result)
    case "close":
      close(result: result)
    case "isRunning":
      isRunning(result: result)
    case "describe":
      describe(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private var audioModule: RTCAudioDeviceModule? {
    FlutterWebRTCPlugin.sharedSingleton()?.peerConnectionFactory?.audioDeviceModule
  }

  private func open(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let arguments = arguments as? [String: Any], let trackId = arguments["track"] as? String,
      let module = audioModule,
      let track = FlutterWebRTCPlugin.sharedSingleton()?.localTracks?[trackId] as? LocalAudioTrack
    else {
      result(FlutterError(code: "no_engine", message: "WebRTC has no such microphone track", details: nil))
      return
    }
    let voiceProcessing = arguments["voiceProcessing"] as? Bool ?? true
    let microphone = arguments["microphone"] as? String
    let start = arguments["start"] as? Bool ?? false
    engineQueue.async { [self] in
      var opened = false
      var usesChoice = true
      let engine = CallEngine(module: module, track: track.audioTrack)
      // While macOS still announces the last change, the engine sometimes stops
      // right after its start or drops the microphone. The next try finds the
      // devices settled.
      func attempt(_ microphone: String?) {
        for _ in 0..<2 where !opened {
          opened = switchEngine(engine, voiceProcessing: voiceProcessing, microphone: microphone, start: start)
        }
      }
      if let microphone, microphone != AudioHardware.defaultInputUID() {
        attempt(microphone)
        usesChoice = opened
      }
      attempt(nil)
      if !opened { stop(module) }
      DispatchQueue.main.async {
        result(
          opened
            ? usesChoice : FlutterError(code: "engine_failed", message: "The audio engine didn’t start", details: nil))
      }
    }
  }

  private struct CallEngine {
    let module: RTCAudioDeviceModule
    let track: RTCAudioTrack
  }

  /// Sets the engine up from nothing. A change to a running one can fail
  /// halfway, and WebRTC then goes on as if the engine it lost still ran.
  /// A nil [microphone] follows the system's.
  private func switchEngine(_ engine: CallEngine, voiceProcessing: Bool, microphone: String?, start: Bool) -> Bool {
    let module = engine.module
    // What WebRTC started, it expects to find running again.
    resumePlayout = resumePlayout || start || module.isPlaying
    resumeRecording = resumeRecording || start || module.isRecording
    stop(module)

    // As little as macOS allows; it can't be turned off altogether.
    module.isAdvancedDuckingEnabled = false
    module.duckingLevel = .min
    guard module.setPlatformVoiceProcessingAllowed(voiceProcessing) == 0 else { return false }
    // Allowing voice processing again doesn't turn it on: the options do.
    let mode: RTCAudioProcessingMode = voiceProcessing ? .platform : .software
    let processing = RTCAudioProcessingComponentOptions(enabled: true, mode: mode)
    let options = RTCAudioProcessingOptions(
      echoCancellationOptions: processing, noiseSuppressionOptions: processing, autoGainControlOptions: processing,
      highPassFilterOptions: RTCAudioProcessingComponentOptions(enabled: true, mode: .automatic))
    engine.track.setAudioProcessingOptions(options)

    if let microphone {
      guard let device = selectable(microphone, voiceProcessing: voiceProcessing) else { return false }
      selection.select(device, voiceProcessing: voiceProcessing, on: module)
    }
    // Puts the input in the engine from the start, where the choice of
    // microphone goes. It opens only when WebRTC starts recording.
    guard module.setRecordingAlwaysPreparedMode(true, audioProcessingOptions: options) == 0 else { return false }
    if resumePlayout { guard module.initPlayout() == 0, module.startPlayout() == 0 else { return false } }
    if resumeRecording {
      guard module.initAndStartRecording(audioProcessingOptions: options) == 0 else { return false }
    }
    if resumePlayout || resumeRecording {
      Thread.sleep(forTimeInterval: 0.2)
      guard module.isEngineRunning, selection.isInUse else { return false }
    }
    (resumePlayout, resumeRecording) = (false, false)
    self.microphone = microphone
    return true
  }

  /// Stops the engine and forgets the microphone.
  private func stop(_ module: RTCAudioDeviceModule) {
    module.stopRecording()
    module.stopPlayout()
    module.setRecordingAlwaysPreparedMode(false)
    selection.clear()
    if let combined { AudioHardwareDestroyAggregateDevice(combined) }
    combined = nil
    microphone = nil
  }

  private func close(result: @escaping FlutterResult) {
    guard let module = audioModule else {
      result(nil)
      return
    }
    engineQueue.async { [self] in
      stop(module)
      (resumePlayout, resumeRecording) = (false, false)
      DispatchQueue.main.async { result(nil) }
    }
  }

  /// The device to give the engine for a [microphone]. Without voice
  /// processing the engine records and plays through one unit, which takes
  /// only a device that does both: the microphone joined with the output.
  private func selectable(_ microphone: String, voiceProcessing: Bool) -> AudioObjectID? {
    if voiceProcessing { return AudioHardware.device(microphone) }
    guard let output = AudioHardware.defaultOutputUID() else { return nil }
    combined = AudioHardware.combine(output: output, microphone: microphone)
    return combined
  }

  private func isRunning(result: @escaping FlutterResult) {
    let module = audioModule
    engineQueue.async { [self] in
      let running = module.map { $0.isRecording && $0.isEngineRunning && selection.isInUse } ?? false
      DispatchQueue.main.async { result(running) }
    }
  }

  private func describe(result: @escaping FlutterResult) {
    guard let module = audioModule else {
      result(nil)
      return
    }
    engineQueue.async { [self] in
      let processing = module.platformAudioProcessingState
      let text = [
        "input=\(AudioHardware.name(microphone ?? AudioHardware.defaultInputUID()) ?? "none")",
        "combined=\(combined != nil)",
        "inUse=\(selection.isInUse)",
        "output=\(AudioHardware.name(AudioHardware.defaultOutputUID()) ?? "none")",
        "systemVoiceProcessing=\(processing.isVoiceProcessingEnabledActive)",
        "ducking=\(module.duckingLevel.rawValue)",
        "microphoneRunning=\(AudioHardware.isRunning(microphone ?? AudioHardware.defaultInputUID()))",
        "recording=\(module.isRecording)",
        "running=\(module.isEngineRunning)",
      ].joined(separator: " ")
      DispatchQueue.main.async { result(text) }
    }
  }

  // MARK: - Device changes

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    stopListening()
    self.events = events
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.events?(nil) }
    for selector in Self.watched {
      var address = AudioHardware.address(selector)
      AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }
    self.listener = listener
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopListening()
    return nil
  }

  private func stopListening() {
    events = nil
    guard let listener else { return }
    for selector in Self.watched {
      var address = AudioHardware.address(selector)
      AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }
    self.listener = nil
  }
}

/// Gives WebRTC's audio engine a microphone as it is made. WebRTC's own way
/// refuses virtual and joined devices, and is ignored or fails for others.
private final class MicrophoneSelection: NSObject, RTCAudioDeviceModuleDelegate {
  /// WebRTC asks on a thread of its own.
  private let lock = NSLock()
  private var device: AudioObjectID?
  private var voiceProcessing = false
  private weak var engine: AVAudioEngine?
  /// flutter_webrtc's own, which only wants to hear of device changes.
  private weak var previous: RTCAudioDeviceModuleDelegate?

  func select(_ device: AudioObjectID, voiceProcessing: Bool, on module: RTCAudioDeviceModule) {
    lock.withLock { (self.device, self.voiceProcessing) = (device, voiceProcessing) }
    if let observer = module.observer, observer !== self { previous = observer }
    module.observer = self
  }

  func clear() {
    lock.withLock { device = nil }
  }

  /// Whether the engine still has the device it was given: it can go back to
  /// the system's without a word. True if it was given none.
  var isInUse: Bool {
    let (device, engine) = lock.withLock { (self.device, self.engine) }
    guard let device else { return true }
    guard let unit = engine?.inputNode.audioUnit else { return false }
    var current = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioUnitGetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 1, &current, &size)
    if status != noErr || current != device {
      NSLog("watch_call: the engine uses device %d instead of %d (%d)", current, device, status)
    }
    return status == noErr && current == device
  }

  /// Anything but 0 makes WebRTC give up on the engine.
  private func apply(to engine: AVAudioEngine, voiceProcessing: Bool) -> Int {
    let (device, wanted) = lock.withLock { (self.device, self.voiceProcessing) }
    guard var device, wanted == voiceProcessing else { return 0 }
    _ = engine.outputNode
    guard let unit = engine.inputNode.audioUnit else { return -1 }
    let status = AudioUnitSetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 1, &device,
      UInt32(MemoryLayout<AudioObjectID>.size))
    let channels = engine.inputNode.inputFormat(forBus: 0).channelCount
    if status == noErr, channels > 0 { return 0 }
    NSLog("watch_call: the engine refused the microphone: %d, %d channels", status, channels)
    return status == noErr ? -1 : Int(status)
  }

  /// Before anything is connected, so that the engine takes on its format.
  func audioDeviceModule(_ module: RTCAudioDeviceModule, didCreateEngine engine: AVAudioEngine) -> Int {
    lock.withLock { self.engine = engine }
    return apply(to: engine, voiceProcessing: false)
  }

  /// Turning voice processing on replaces the unit, so its choice comes last.
  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, willStartEngine engine: AVAudioEngine, isPlayoutEnabled: Bool,
    isRecordingEnabled: Bool
  ) -> Int {
    isRecordingEnabled ? apply(to: engine, voiceProcessing: true) : 0
  }

  func audioDeviceModuleDidUpdateDevices(_ module: RTCAudioDeviceModule) {
    previous?.audioDeviceModuleDidUpdateDevices(module)
  }

  // The rest of the protocol, which has no use here.

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, didReceiveSpeechActivityEvent speechActivityEvent: RTCSpeechActivityEvent
  ) {}

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, willEnableEngine engine: AVAudioEngine, isPlayoutEnabled: Bool,
    isRecordingEnabled: Bool, isVoiceProcessingEnabled: Bool
  ) -> Int { 0 }

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, didStopEngine engine: AVAudioEngine, isPlayoutEnabled: Bool,
    isRecordingEnabled: Bool
  ) -> Int { 0 }

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, didDisableEngine engine: AVAudioEngine, isPlayoutEnabled: Bool,
    isRecordingEnabled: Bool
  ) -> Int { 0 }

  func audioDeviceModule(_ module: RTCAudioDeviceModule, willReleaseEngine engine: AVAudioEngine) -> Int { 0 }

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, engine: AVAudioEngine, configureInputFromSource source: AVAudioNode?,
    toDestination destination: AVAudioNode, format: AVAudioFormat, context: [AnyHashable: Any]
  ) -> Int { 0 }

  func audioDeviceModule(
    _ module: RTCAudioDeviceModule, engine: AVAudioEngine, configureOutputFromSource source: AVAudioNode,
    toDestination destination: AVAudioNode?, format: AVAudioFormat, context: [AnyHashable: Any]
  ) -> Int { 0 }
}

/// Reads the system's audio devices from Core Audio.
enum AudioHardware {
  static func address(
    _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  static func describeDevices() -> [String: Any] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let defaultInput = number(system, kAudioHardwarePropertyDefaultInputDevice)
    let output = number(system, kAudioHardwarePropertyDefaultOutputDevice)
    var described: [String: Any] = [
      "inputs": deviceIDs().filter(isMicrophone).compactMap { describe($0, isDefault: $0 == defaultInput) }
    ]
    if let output, output != kAudioObjectUnknown {
      described["output"] = describe(output, isDefault: true)
      // 'hdpn' where the jack shares a device with the speakers. Where it has
      // a device of its own, the name says so.
      described["outputIsHeadphoneJack"] =
        number(output, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput) == 0x6864_706E
    }
    return described
  }

  static func defaultInputUID() -> String? { uid(of: kAudioHardwarePropertyDefaultInputDevice) }
  static func defaultOutputUID() -> String? { uid(of: kAudioHardwarePropertyDefaultOutputDevice) }

  private static func uid(of selector: AudioObjectPropertySelector) -> String? {
    number(AudioObjectID(kAudioObjectSystemObject), selector).flatMap { string($0, kAudioDevicePropertyDeviceUID) }
  }

  static func device(_ uid: String) -> AudioObjectID? {
    deviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
  }

  /// Whether this or any other app has the device open.
  static func isRunning(_ uid: String?) -> Bool {
    uid.flatMap(device).flatMap { number($0, kAudioDevicePropertyDeviceIsRunningSomewhere) } == 1
  }

  static func name(_ uid: String?) -> String? {
    uid.flatMap(device).flatMap { string($0, kAudioObjectPropertyName) }
  }

  /// Joins an output and a microphone in a device only this process sees. The
  /// microphone comes first: the engine finds no channels the other way round.
  static func combine(output: String, microphone: String) -> AudioObjectID? {
    let description: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Plezy call",
      kAudioAggregateDeviceUIDKey: "watch_call.\(UUID().uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceMainSubDeviceKey: output,
      kAudioAggregateDeviceSubDeviceListKey: [
        [kAudioSubDeviceUIDKey: microphone, kAudioSubDeviceDriftCompensationKey: true],
        [kAudioSubDeviceUIDKey: output],
      ],
    ]
    var device = AudioObjectID(kAudioObjectUnknown)
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
    guard status == noErr, device != kAudioObjectUnknown else { return nil }
    // Its streams show up a moment later.
    for _ in 0..<40 where !(hasStreams(device, input: true) && hasStreams(device, input: false)) {
      Thread.sleep(forTimeInterval: 0.025)
    }
    return device
  }

  private static func describe(_ device: AudioObjectID, isDefault: Bool) -> [String: Any]? {
    guard let uid = string(device, kAudioDevicePropertyDeviceUID) else { return nil }
    return [
      "uid": uid,
      "name": string(device, kAudioObjectPropertyName) ?? uid,
      "transport": transport(device),
      "isDefault": isDefault,
    ]
  }

  private static func transport(_ device: AudioObjectID) -> String {
    switch number(device, kAudioDevicePropertyTransportType) {
    case kAudioDeviceTransportTypeBuiltIn: return "builtIn"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
    case kAudioDeviceTransportTypeUSB: return "usb"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
    case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
      return "continuity"
    case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: return "virtual"
    default: return "other"
    }
  }

  /// Aggregates include the private ones audio engines make for themselves.
  private static func isMicrophone(_ device: AudioObjectID) -> Bool {
    hasStreams(device, input: true)
      && number(device, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAggregate
  }

  private static func hasStreams(_ device: AudioObjectID, input: Bool) -> Bool {
    var streams = address(
      kAudioDevicePropertyStreams, scope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr && size > 0
  }

  private static func deviceIDs() -> [AudioObjectID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var devices = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &devices, 0, nil, &size, &ids) == noErr else { return [] }
    // A device can go away between the two calls.
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
  }

  private static func number(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> UInt32? {
    var property = address(selector, scope: scope)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr ? value : nil
  }

  private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var property = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
    return value?.takeRetainedValue() as String?
  }
}
