import 'package:flutter_test/flutter_test.dart';
import 'package:watch_call/src/audio_route.dart';

const macMic = AudioDevice(uid: 'mac-mic', name: 'MacBook Pro Microphone', transport: 'builtIn');
const airPodsMic = AudioDevice(uid: 'pods-in', name: 'AirPods Pro', transport: 'bluetooth', isDefault: true);
const airPods = AudioDevice(uid: 'pods-out', name: 'AirPods Pro', transport: 'bluetooth');
const macSpeakers = AudioDevice(uid: 'mac-out', name: 'MacBook Pro Speakers', transport: 'builtIn');

void main() {
  test('AirPods: their own microphone, and always the system’s voice processing', () {
    const devices = AudioDevices(inputs: [airPodsMic, macMic], output: airPods);
    for (final mode in CallAudioMode.values) {
      final route = AudioRoute.choose(devices, mode: mode);
      expect(route.headphones, isFalse, reason: mode.name);
      expect(route.bluetooth, isTrue);
      expect(route.microphone?.uid, 'pods-in');
    }
    expect(AudioRoute.choose(devices, microphoneUid: 'mac-mic').headphones, isFalse);
  });

  test('speakers cancel echo, and the default microphone stays', () {
    const usb = AudioDevice(uid: 'usb', name: 'Yeti', transport: 'usb', isDefault: true);
    final route = AudioRoute.choose(const AudioDevices(inputs: [macMic, usb], output: macSpeakers));
    expect(route.headphones, isFalse);
    expect(route.microphone?.uid, 'usb');
  });

  test('wired headphones, by the jack or by name', () {
    expect(
      AudioRoute.outputIsHeadphones(const AudioDevices(inputs: [], output: macSpeakers, outputIsHeadphoneJack: true)),
      isTrue,
    );
    const jack = AudioDevice(uid: 'jack', name: 'External Headphones', transport: 'builtIn');
    expect(AudioRoute.outputIsHeadphones(const AudioDevices(inputs: [], output: jack)), isTrue);
    final route = AudioRoute.choose(const AudioDevices(inputs: [macMic], output: jack));
    expect((route.headphones, route.bluetooth), (true, false));
  });

  test('a display’s speakers and an unknown output count as speakers', () {
    const display = AudioDevice(uid: 'd', name: 'Studio Display Speakers', transport: 'usb');
    expect(AudioRoute.outputIsHeadphones(const AudioDevices(inputs: [], output: display)), isFalse);
    expect(AudioRoute.outputIsHeadphones(const AudioDevices(inputs: [])), isFalse);
  });

  test('the user’s choices win, until the chosen microphone is gone', () {
    const devices = AudioDevices(inputs: [airPodsMic, macMic], output: airPods);
    final chosen = AudioRoute.choose(devices, mode: CallAudioMode.speakers, microphoneUid: 'mac-mic');
    expect(chosen.headphones, isFalse);
    expect(chosen.microphone?.uid, 'mac-mic');
    expect(AudioRoute.choose(devices, microphoneUid: 'unplugged').microphone?.uid, 'pods-in');
  });

  test('without a default microphone the choice is left to the system', () {
    expect(AudioRoute.choose(const AudioDevices(inputs: [macMic], output: airPods)).microphone, isNull);
  });
}
