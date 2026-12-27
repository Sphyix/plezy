import AVFoundation
import Flutter
import WebRTC
import flutter_webrtc

/// Keeps a call's audio alive next to a player. An app has one audio session,
/// and a player that opens sets it to playback only, which ends the call's
/// microphone; one that closes switches it off.
public final class WatchCallPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  /// Changes to the audio engine wait for the hardware.
  private let engineQueue = DispatchQueue(label: "watch_call.audio-engine", qos: .userInitiated)
  /// Used on [engineQueue] only: whether the engine ran since it was opened.
  private var hasRun = false

  private var events: FlutterEventSink?
  private var watch: DispatchSourceTimer?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = WatchCallPlugin()
    registrar.addMethodCallDelegate(
      plugin, channel: FlutterMethodChannel(name: "watch_call/audio", binaryMessenger: registrar.messenger()))
    FlutterEventChannel(name: "watch_call/audio_changes", binaryMessenger: registrar.messenger())
      .setStreamHandler(plugin)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "start":
      start(result: result)
    case "isRunning":
      engineQueue.async { [self] in
        let running = isRunning
        DispatchQueue.main.async { result(running) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private var audioModule: RTCAudioDeviceModule? {
    FlutterWebRTCPlugin.sharedSingleton()?.peerConnectionFactory?.audioDeviceModule
  }

  private var isRunning: Bool {
    guard let module = audioModule, AVAudioSession.sharedInstance().category == .playAndRecord else { return false }
    return module.isRecording && module.isEngineRunning
  }

  /// Starts the engine from nothing, in the session as it is set up now.
  private func start(result: @escaping FlutterResult) {
    let module = audioModule
    engineQueue.async { [self] in
      var started = false
      if let module {
        module.stopRecording()
        module.stopPlayout()
        try? AVAudioSession.sharedInstance().setActive(true)
        started =
          module.initPlayout() == 0 && module.startPlayout() == 0 && module.initAndStartRecording() == 0
          && module.isEngineRunning
      }
      DispatchQueue.main.async {
        result(
          started ? nil : FlutterError(code: "engine_failed", message: "The audio engine didn’t start", details: nil))
      }
    }
  }

  // MARK: - Losing the audio

  /// Listened to for as long as a call lasts. Switching the session off is
  /// announced to nobody, so this looks, and repeats itself until the audio is
  /// back: a player takes it more than once while it opens.
  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    stopWatching()
    self.events = events
    let watch = DispatchSource.makeTimerSource(queue: engineQueue)
    watch.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
    watch.setEventHandler { [weak self] in
      guard let self else { return }
      if isRunning {
        hasRun = true
      } else if hasRun {
        DispatchQueue.main.async { self.events?(nil) }
      }
    }
    watch.resume()
    self.watch = watch
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopWatching()
    return nil
  }

  private func stopWatching() {
    events = nil
    watch?.cancel()
    watch = nil
    engineQueue.async { [self] in hasRun = false }
  }
}
