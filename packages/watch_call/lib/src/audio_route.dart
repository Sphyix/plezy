import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// How the call keeps the speakers' sound out of the microphone.
enum CallAudioMode {
  /// Headphones or speakers, by the devices in use.
  automatic,

  /// Nothing reaches the microphone, so the voice is cleaned up by WebRTC
  /// alone and macOS leaves the movie untouched. Not with Bluetooth.
  headphones,

  /// macOS's voice processing removes from the microphone what the speakers
  /// play, the movie included. The system lowers the movie a little meanwhile.
  speakers,
}

@immutable
class AudioDevice {
  const AudioDevice({required this.uid, required this.name, required this.transport, this.isDefault = false});

  AudioDevice.fromMap(Map<Object?, Object?> map)
    : uid = map['uid'] as String,
      name = map['name'] as String,
      transport = map['transport'] as String,
      isDefault = map['isDefault'] == true;

  final String uid;
  final String name;

  /// `builtIn`, `bluetooth`, `usb`, `display`, `continuity`, `virtual` or `other`.
  final String transport;
  final bool isDefault;
}

@immutable
class AudioDevices {
  const AudioDevices({required this.inputs, this.output, this.outputIsHeadphoneJack = false});

  AudioDevices.fromMap(Map<Object?, Object?> map)
    : inputs = [for (final device in map['inputs'] as List) AudioDevice.fromMap(device as Map)],
      output = map['output'] == null ? null : AudioDevice.fromMap(map['output'] as Map),
      outputIsHeadphoneJack = map['outputIsHeadphoneJack'] == true;

  final List<AudioDevice> inputs;

  /// The default output, which both the movie and the call play on.
  final AudioDevice? output;
  final bool outputIsHeadphoneJack;
}

/// What a call uses, given the devices and the user's choices.
@immutable
class AudioRoute {
  const AudioRoute({required this.headphones, this.microphone, this.output});

  factory AudioRoute.choose(
    AudioDevices devices, {
    CallAudioMode mode = CallAudioMode.automatic,
    String? microphoneUid,
  }) {
    final (microphone, output) = (_microphone(devices, microphoneUid), devices.output);
    return AudioRoute(
      headphones:
          !_isBluetooth(microphone, output) &&
          switch (mode) {
            CallAudioMode.headphones => true,
            CallAudioMode.speakers => false,
            CallAudioMode.automatic => outputIsHeadphones(devices),
          },
      microphone: microphone,
      output: output,
    );
  }

  final bool headphones;

  /// Null leaves it to the system.
  final AudioDevice? microphone;

  /// A new output needs the engine set up again, whatever it is.
  final AudioDevice? output;

  /// The mode makes no difference with Bluetooth, which always gets the
  /// system's voice processing: a headset changes its sound format as a call
  /// starts, WebRTC restarts the engine for that, and without voice
  /// processing the microphone often records nothing from then on.
  bool get bluetooth => _isBluetooth(microphone, output);

  static bool _isBluetooth(AudioDevice? microphone, AudioDevice? output) =>
      microphone?.transport == 'bluetooth' || output?.transport == 'bluetooth';

  static final _headphoneName = RegExp('head(phone|set)|earphone|ear ?buds|air ?pods', caseSensitive: false);

  /// Anything unknown counts as speakers, where a wrong guess costs a slightly
  /// quieter movie instead of an echo.
  static bool outputIsHeadphones(AudioDevices devices) {
    final output = devices.output;
    if (output == null) return false;
    return devices.outputIsHeadphoneJack || _headphoneName.hasMatch(output.name);
  }

  /// The user's choice, else the system's.
  static AudioDevice? _microphone(AudioDevices devices, String? chosenUid) =>
      devices.inputs.where((d) => d.uid == chosenUid).firstOrNull ??
      devices.inputs.where((d) => d.isDefault).firstOrNull;

  @override
  bool operator ==(Object other) =>
      other is AudioRoute &&
      other.headphones == headphones &&
      other.microphone?.uid == microphone?.uid &&
      other.output?.uid == output?.uid;

  @override
  int get hashCode => Object.hash(headphones, microphone?.uid, output?.uid);
}

/// The system's audio devices and its voice processing.
abstract class CallAudio {
  factory CallAudio() => switch (Platform.operatingSystem) {
    'macos' => _MacCallAudio(),
    'ios' => const _PhoneCallAudio(),
    _ => const _PlainCallAudio(),
  };

  Future<AudioDevices> devices();

  /// Fires when a device comes or goes, a default changes or the audio stops.
  Stream<void> get changes;

  /// Sets the audio engine up for [route], in a call or before one, with
  /// [microphone] as the track being sent. False if the route's microphone
  /// didn't open and the system's is used instead; throws if none did.
  ///
  /// Must finish before the track is sent, or WebRTC turns the system's voice
  /// processing on by itself and the movie drops in volume. WebRTC then
  /// starts the engine when it connects; [start] doesn't leave that to it.
  Future<bool> open(AudioRoute route, MediaStreamTrack microphone, {bool start = false});

  /// Whether the microphone is really being recorded.
  Future<bool> isRunning();

  /// Lets go of the microphone.
  Future<void> close();

  /// What the audio engine actually runs with, for the log.
  Future<String?> describe();
}

class _MacCallAudio implements CallAudio {
  static const _methods = MethodChannel('watch_call/audio');
  static const _events = EventChannel('watch_call/audio_changes');

  @override
  Future<AudioDevices> devices() async =>
      AudioDevices.fromMap(await _methods.invokeMethod<Map<Object?, Object?>>('devices') ?? const {'inputs': []});

  @override
  late final Stream<void> changes = _events.receiveBroadcastStream();

  @override
  Future<bool> isRunning() async => await _methods.invokeMethod<bool>('isRunning') ?? false;

  @override
  Future<bool> open(AudioRoute route, MediaStreamTrack microphone, {bool start = false}) async =>
      await _methods.invokeMethod<bool>('open', {
        'track': microphone.id,
        'voiceProcessing': !route.headphones,
        'microphone': route.microphone?.uid,
        'start': start,
      }) ??
      true;

  @override
  Future<void> close() => _methods.invokeMethod<void>('close');

  @override
  Future<String?> describe() => _methods.invokeMethod<String>('describe');
}

/// iOS picks the devices and cancels the echo itself, once it is told that the
/// app is in a call.
class _PhoneCallAudio extends _PlainCallAudio {
  const _PhoneCallAudio();

  static const _methods = MethodChannel('watch_call/audio');
  static const _events = EventChannel('watch_call/audio_changes');

  /// Fires when the player took the audio away.
  @override
  Stream<void> get changes => _events.receiveBroadcastStream();

  @override
  Future<bool> isRunning() async => await _methods.invokeMethod<bool>('isRunning') ?? false;

  @override
  Future<bool> open(AudioRoute route, MediaStreamTrack microphone, {bool start = false}) async {
    await Helper.setAppleAudioConfiguration(
      AppleAudioConfiguration(
        appleAudioCategory: AppleAudioCategory.playAndRecord,
        // The loudspeaker instead of the earpiece, unless a headset is there.
        appleAudioCategoryOptions: {AppleAudioCategoryOption.allowBluetooth, AppleAudioCategoryOption.defaultToSpeaker},
        appleAudioMode: AppleAudioMode.videoChat,
      ),
    );
    if (start) await _methods.invokeMethod<void>('start');
    return true;
  }

  /// Back to how Plezy sets it up for playing.
  @override
  Future<void> close() => Helper.setAppleAudioConfiguration(
    AppleAudioConfiguration(
      appleAudioCategory: AppleAudioCategory.playback,
      appleAudioCategoryOptions: {},
      appleAudioMode: AppleAudioMode.default_,
    ),
  );
}

/// Platforms without a native side yet: WebRTC's defaults.
class _PlainCallAudio implements CallAudio {
  const _PlainCallAudio();

  @override
  Future<AudioDevices> devices() async => const AudioDevices(inputs: []);

  @override
  Stream<void> get changes => const Stream.empty();

  @override
  Future<bool> open(AudioRoute route, MediaStreamTrack microphone, {bool start = false}) async => true;

  @override
  Future<bool> isRunning() async => true;

  @override
  Future<void> close() async {}

  @override
  Future<String?> describe() async => null;
}
