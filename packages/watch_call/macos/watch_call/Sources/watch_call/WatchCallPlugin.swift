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
    case "setSystemVoiceProcessing":
      setSystemVoiceProcessing(call.arguments as? Bool ?? true, result: result)
    case "describe":
      describe(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private var audioModule: RTCAudioDeviceModule? {
    FlutterWebRTCPlugin.sharedSingleton()?.peerConnectionFactory?.audioDeviceModule
  }

  private func setSystemVoiceProcessing(_ enabled: Bool, result: @escaping FlutterResult) {
    guard let module = audioModule else {
      result(FlutterError(code: "no_engine", message: "WebRTC is not initialized", details: nil))
      return
    }
    engineQueue.async {
      if enabled {
        // As little as macOS allows; it can't be turned off altogether.
        module.isAdvancedDuckingEnabled = false
        module.duckingLevel = .min
      }
      let status = module.setPlatformVoiceProcessingAllowed(enabled)
      DispatchQueue.main.async {
        result(
          status == 0
            ? nil
            : FlutterError(code: "engine_failed", message: "The audio engine answered \(status)", details: nil))
      }
    }
  }

  private func describe(result: @escaping FlutterResult) {
    guard let module = audioModule else {
      result(nil)
      return
    }
    engineQueue.async {
      let processing = module.platformAudioProcessingState
      let text = [
        "input=\(Self.deviceName(module, "inputDevice"))",
        "output=\(Self.deviceName(module, "outputDevice"))",
        "systemVoiceProcessing=\(processing.isVoiceProcessingEnabledActive)",
        "ducking=\(module.duckingLevel.rawValue)",
        "running=\(module.isEngineRunning)",
      ].joined(separator: " ")
      DispatchQueue.main.async { result(text) }
    }
  }

  /// The headers promise a device, but the getter answers nil without one.
  private static func deviceName(_ module: RTCAudioDeviceModule, _ key: String) -> String {
    (module.value(forKey: key) as? RTCIODevice)?.name ?? "none"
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
    var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr, size > 0 else { return false }
    return number(device, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAggregate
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
