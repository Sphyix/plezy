import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:watch_call/src/audio_route.dart';
import 'package:watch_call/src/call_controller.dart';
import 'package:watch_call/src/config.dart';
import 'package:watch_call/src/peer_link.dart';
import 'package:watch_call/src/signaling.dart';

import 'audio_route_test.dart' show airPods, airPodsMic, macMic, macSpeakers;
import 'fakes.dart';

const onAirPods = AudioDevices(inputs: [airPodsMic, macMic], output: airPods);
const onSpeakers = AudioDevices(inputs: [macMic], output: macSpeakers);

class Person {
  Person(FakeServer server, String name, {Duration goneGrace = const Duration(milliseconds: 300), String key = 'key'}) {
    controller = CallController(
      config: WatchCallConfig(server: server.uri, accessKey: key),
      media: media,
      audio: audio,
      createPeerConnection: (configuration) async {
        final connection = FakePeerConnection(configuration);
        connections.add(connection);
        return connection;
      },
      retryDelay: const Duration(milliseconds: 20),
      goneGrace: goneGrace,
    )..setRoom(CallRoom(key: 'ABC234', name: name));
    addTearDown(controller.dispose);
  }

  final media = FakeMedia();
  final audio = FakeAudio(onAirPods);
  final connections = <FakePeerConnection>[];
  late final CallController controller;

  FakePeerConnection get connection => connections.last;
  CallPeer get other => controller.participants.single;
}

Future<void> until(bool Function() condition, [String? reason]) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting${reason == null ? '' : ' for $reason'}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 80));

void main() {
  late FakeServer server;

  setUp(() async {
    FakePeerConnection.blocked = false;
    server = FakeServer();
    await server.start();
    addTearDown(server.stop);
  });

  Future<(Person, Person)> inCall() async {
    final anna = Person(server, 'Anna');
    final ben = Person(server, 'Ben');
    await until(() => [anna, ben].every((p) => p.controller.status == SignalingStatus.connected));
    await anna.controller.join();
    await until(() => ben.controller.caller != null, 'the call to show');
    await ben.controller.join();
    await until(
      () => [anna, ben].every(
        (p) =>
            p.controller.participants.length == 1 && p.other.status == LinkStatus.connected && p.other.stream != null,
      ),
      'both to connect',
    );
    return (anna, ben);
  }

  test('without a server the call is unavailable', () async {
    final controller = CallController(config: null, media: FakeMedia(), audio: FakeAudio(onAirPods))
      ..setRoom(const CallRoom(key: 'ABC234', name: 'Anna'));
    addTearDown(controller.dispose);
    expect(controller.isAvailable, isFalse);
    await controller.join();
    expect(controller.inCall, isFalse);
  });

  test('two people connect, each sending on both lines, with TURN', () async {
    final (anna, ben) = await inCall();
    expect(ben.other.name, 'Anna');
    for (final person in [anna, ben]) {
      expect(person.connections, hasLength(1));
      expect(person.connection.sent('audio'), same(person.media.microphones.single.track));
      expect(person.connection.sent('video'), isNull);
      expect(person.connection.candidates, hasLength(1));
      expect((person.connection.configuration['iceServers'] as List).single['urls'], ['turn:turn.test']);
      expect(person.connection.lines.last.sender.parameters.encodings!.single.maxBitrate, 1500000);
    }
    expect(anna.connection.offers + ben.connection.offers, 1);
  });

  test('on AirPods the call opens their microphone, with the system’s voice processing', () async {
    final anna = Person(server, 'Anna');
    await until(() => anna.controller.status == SignalingStatus.connected);
    anna.audio.beforeOpen = () async => expect(anna.controller.inCall, isFalse, reason: 'nothing is sent yet');
    await anna.controller.join();
    expect(anna.controller.error, isNull);
    final (route, track) = anna.audio.opened.single;
    expect(route.headphones, isFalse);
    expect(route.microphone?.uid, 'pods-in');
    expect(track, same(anna.media.microphones.single.track));
  });

  test('taking the AirPods out moves the call to the Mac’s devices, muted still', () async {
    final (anna, _) = await inCall();
    anna.controller.setMic(false);
    anna.audio.change(onSpeakers);
    await until(() => anna.audio.opened.length == 2, 'the audio to switch');
    expect([for (final (route, _) in anna.audio.opened) route.output?.uid], ['pods-out', 'mac-out']);
    final microphone = anna.media.microphones.single;
    expect(anna.audio.opened.last.$2, same(microphone.track));
    expect(anna.connection.sent('audio'), same(microphone.track));
    expect(microphone.track.enabled, isFalse);
    expect(anna.connection.offers + anna.connection.restarts, lessThanOrEqualTo(1));

    anna.audio.change(onSpeakers); // Nothing the call uses changed.
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(anna.audio.opened, hasLength(2));
  });

  test('a failed switch says so, and the next one recovers', () async {
    final (anna, _) = await inCall();
    anna.audio.beforeOpen = () async => throw 'engine_failed';
    anna.controller.setMicrophone('mac-mic');
    await until(() => anna.controller.error != null, 'the failure to show');
    expect(anna.controller.inCall, isTrue);
    expect(anna.controller.audioRoute, isNull);

    anna.audio.beforeOpen = null;
    anna.audio.change(anna.audio.current);
    await until(() => anna.controller.audioRoute != null, 'the audio to come back');
    expect(anna.controller.audioRoute!.microphone?.uid, 'mac-mic');
    expect(anna.controller.error, isNull);
  });

  test('audio that didn’t start with the connection is started again', () async {
    final anna = Person(server, 'Anna')..audio.running = false;
    final ben = Person(server, 'Ben');
    await until(() => [anna, ben].every((p) => p.controller.status == SignalingStatus.connected));
    await anna.controller.join();
    await ben.controller.join();
    await until(() => anna.audio.running, 'the audio to start');
    expect(anna.audio.opened, hasLength(2));
    expect(ben.audio.opened, hasLength(1));
  });

  test('audio that something else stops during the call is started again', () async {
    final (anna, _) = await inCall();
    anna.audio.running = false;
    anna.audio.change(anna.audio.current);
    await until(() => anna.audio.running, 'the audio to come back');
    expect(anna.audio.opened, hasLength(2));
    expect(anna.audio.opened.last.$1, anna.audio.opened.first.$1);
    expect(anna.controller.error, isNull);
  });

  test('a microphone that doesn’t open is replaced by the system’s, and the user is told', () async {
    final (anna, _) = await inCall();
    anna.audio.opensChoice = false;
    anna.controller.setMicrophone('mac-mic');
    await until(() => anna.controller.error != null, 'the message to show');
    expect(anna.controller.error, contains('the system’s'));
    expect(anna.controller.inCall, isTrue);
  });

  test('audio that doesn’t start leaves no call and no open microphone', () async {
    final anna = Person(server, 'Anna');
    await until(() => anna.controller.status == SignalingStatus.connected);
    anna.audio.beforeOpen = () async => throw 'engine_failed';
    await anna.controller.join();
    expect(anna.controller.inCall, isFalse);
    expect(anna.controller.error, isNotNull);
    expect((anna.media.microphones.single.stream as FakeStream).disposed, isTrue);
  });

  test('the camera turns on and off without negotiating again', () async {
    final (anna, ben) = await inCall();
    await anna.controller.setCamera(true);
    await until(() => anna.connection.sent('video') != null && ben.other.cameraOn);
    expect(anna.controller.localStream, isNotNull);
    await anna.controller.setCamera(false);
    await until(() => anna.connection.sent('video') == null && !ben.other.cameraOn);
    expect((anna.media.cameras.single.stream as FakeStream).disposed, isTrue);
    expect(anna.connection.offers + ben.connection.offers, 1);
  });

  test('the camera flips where there are two, on the same track, and starts at the front', () async {
    final (anna, ben) = await inCall();
    await ben.controller.setCamera(true);
    expect(ben.controller.canFlipCamera, isFalse);

    anna.media.hasTwoCameras = true;
    expect(anna.controller.canFlipCamera, isFalse, reason: 'the camera is off');
    await anna.controller.setCamera(true);
    expect((anna.controller.canFlipCamera, anna.controller.frontCamera), (true, true));
    final track = anna.connection.sent('video');
    await anna.controller.flipCamera();
    expect(anna.controller.frontCamera, isFalse);
    expect(anna.connection.sent('video'), same(track));
    await anna.controller.setCamera(false);
    await anna.controller.setCamera(true);
    expect(anna.controller.frontCamera, isTrue);
  });

  test('muting shows on the other side', () async {
    final (anna, ben) = await inCall();
    anna.controller.setMic(false);
    expect(anna.media.microphones.single.track.enabled, isFalse);
    await until(() => !ben.other.micOn);
  });

  test('hanging up releases everything, and doesn’t ring at who hung up', () async {
    final (anna, ben) = await inCall();
    await anna.controller.leave();
    expect((anna.media.microphones.single.stream as FakeStream).disposed, isTrue);
    expect(anna.audio.closed, 1);
    expect(anna.connection.closed, isTrue);
    expect(anna.controller.caller, isNull);
    await until(() => ben.controller.participants.isEmpty);
    expect(ben.connection.closed, isTrue);
    expect(ben.controller.inCall, isTrue);
  });

  test('coming back makes a fresh connection on both sides', () async {
    final (anna, ben) = await inCall();
    await anna.controller.leave();
    await anna.controller.join();
    await until(() => ben.connections.length == 2 && ben.controller.participants.isNotEmpty);
    await until(() => ben.other.status == LinkStatus.connected && anna.other.status == LinkStatus.connected);
    expect(ben.connections.first.closed, isTrue);
  });

  test('the call survives losing the signalling server', () async {
    final (anna, ben) = await inCall();
    final connects = server.connects;
    await server.dropAll();
    await until(() => server.connects >= connects + 2, 'both to reconnect');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    for (final person in [anna, ben]) {
      expect(person.connections, hasLength(1));
      expect(person.connection.closed, isFalse);
      expect(person.other.status, LinkStatus.connected);
    }
  });

  test('someone whose app went away leaves the call after the grace period', () async {
    final (anna, ben) = await inCall();
    ben.controller.setRoom(null);
    await until(() => anna.controller.participants.isEmpty);
    expect(anna.connection.closed, isTrue);
  });

  test('a dropped connection negotiates again, whichever side notices', () async {
    final (anna, ben) = await inCall();
    for (final person in [anna, ben]) {
      int restarts() => anna.connection.restarts + ben.connection.restarts;
      final before = restarts();
      final statuses = <LinkStatus>[];
      void record() => statuses.add(person.other.status);
      person.controller.addListener(record);
      person.connection.emit(RTCPeerConnectionState.RTCPeerConnectionStateFailed);
      await until(() => restarts() > before && person.other.status == LinkStatus.connected, 'the restart');
      expect(restarts(), before + 1);
      expect(statuses, [LinkStatus.reconnecting, LinkStatus.connected]);
      person.controller.removeListener(record);
      // Restarts closer together than this count as one.
      await Future<void>.delayed(const Duration(seconds: 4));
    }
  });

  test('a refused microphone explains itself and leaves no call behind', () async {
    final anna = Person(server, 'Anna');
    await until(() => anna.controller.status == SignalingStatus.connected);
    anna.media.beforeMicrophone = () async => throw 'NotAllowedError';
    await anna.controller.join();
    expect(anna.controller.inCall, isFalse);
    expect(anna.controller.isJoining, isFalse);
    expect(anna.controller.error, contains('microphone'));
  });

  test('leaving while the microphone opens closes it again', () async {
    final anna = Person(server, 'Anna');
    await until(() => anna.controller.status == SignalingStatus.connected);
    final gate = Completer<void>();
    anna.media.beforeMicrophone = () => gate.future;
    final joining = anna.controller.join();
    await settle();
    await anna.controller.leave();
    gate.complete();
    await joining;
    expect(anna.controller.inCall, isFalse);
    expect((anna.media.microphones.single.stream as FakeStream).disposed, isTrue);
  });

  test('a wrong key is reported once instead of retried forever', () async {
    server.refuseWith = 4401;
    final anna = Person(server, 'Anna');
    await until(() => anna.controller.status == SignalingStatus.unauthorized);
    await settle();
    expect(server.connects, 1);
    expect(anna.controller.error, isNotNull);
  });

  test('the server never sees the room code', () {
    final config = WatchCallConfig.parse('https://call.example.com/', 'key')!;
    final uri = config.roomUri('ABC234', 'peer');
    expect(uri.toString(), matches(r'^wss://call\.example\.com/v1/rooms/[A-Za-z0-9_-]{43}\?peer=peer$'));
    expect(uri.toString(), isNot(contains('ABC234')));
    expect(uri, isNot(WatchCallConfig.parse('https://call.example.com', 'other')!.roomUri('ABC234', 'peer')));
    expect(WatchCallConfig.parse('', 'key'), isNull);
    expect(WatchCallConfig.parse('https://call.example.com', ' '), isNull);
  });
}
