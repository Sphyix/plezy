import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:watch_call/src/audio_route.dart';
import 'package:watch_call/src/call_media.dart';

/// The signalling server's behaviour (server/src/index.js), in memory. It
/// speaks to real sockets on the loopback interface.
class FakeServer {
  late final HttpServer _http;
  final _clients = <String, _Client>{};
  int connects = 0;

  /// Every message clients sent, by type.
  final received = <Map<String, dynamic>>[];
  int? refuseWith;

  /// Holds signals back while set, as if they were lost.
  bool dropSignals = false;

  Uri get uri => Uri.parse('http://127.0.0.1:${_http.port}');

  Future<void> start() async {
    _http = await HttpServer.bind('127.0.0.1', 0);
    _http.listen((request) async {
      final id = request.uri.queryParameters['peer']!;
      final socket = await WebSocketTransformer.upgrade(request);
      connects++;
      if (refuseWith case final code?) {
        await socket.close(code);
        return;
      }
      final client = _Client(id, request.uri.path, socket);
      _clients[id] = client;
      socket.listen(
        (raw) => _onMessage(client, jsonDecode(raw as String) as Map<String, dynamic>),
        onDone: () {
          if (!identical(_clients[id], client)) return;
          _clients.remove(id);
          _broadcast(client, {'t': 'left', 'id': id});
        },
      );
    });
  }

  void _onMessage(_Client from, Map<String, dynamic> message) {
    received.add(message);
    switch (message['t']) {
      case 'hello':
        from.peer = {'id': from.id, 'name': message['name'], 'state': message['state']};
        from.send({
          't': 'welcome',
          'peers': [
            for (final other in _clients.values)
              if (other != from && other.room == from.room && other.peer != null) other.peer,
          ],
        });
        _broadcast(from, {'t': 'peer', 'peer': from.peer});
      case 'state':
        from.peer = {...from.peer!, 'state': message['state']};
        _broadcast(from, {'t': 'peer', 'peer': from.peer});
      case 'signal':
        if (!dropSignals) _clients[message['to']]?.send({'t': 'signal', 'from': from.id, 'data': message['data']});
      case 'ice':
        from.send({
          't': 'ice',
          'iceServers': [
            {
              'urls': ['turn:turn.test'],
              'username': 'u',
              'credential': 'c',
            },
          ],
        });
    }
  }

  void _broadcast(_Client from, Map<String, dynamic> message) {
    for (final client in _clients.values) {
      if (client != from && client.room == from.room && client.peer != null) client.send(message);
    }
  }

  /// Drops every connection, as a network change does.
  Future<void> dropAll() async {
    for (final client in _clients.values.toList()) {
      await client.socket.close(3000);
    }
  }

  Future<void> stop() => _http.close(force: true);
}

class _Client {
  _Client(this.id, this.room, this.socket);

  final String id;
  final String room;
  final WebSocket socket;
  Map<String, dynamic>? peer;

  void send(Map<String, dynamic> message) {
    try {
      socket.add(jsonEncode(message));
    } on StateError {
      // Closing already.
    }
  }
}

class FakeTrack extends StrictFake implements MediaStreamTrack {
  FakeTrack(this.id, this.kind);

  @override
  final String id;
  @override
  final String kind;
  @override
  bool enabled = true;
}

class FakeStream extends StrictFake implements MediaStream {
  FakeStream(this.id, [this.tracks = const []]);

  @override
  final String id;
  final List<MediaStreamTrack> tracks;
  bool disposed = false;

  @override
  Future<void> dispose() async => disposed = true;
}

class FakeMedia implements CallMedia {
  final microphones = <Capture>[];
  final cameras = <Capture>[];
  final volumes = <double>[];

  /// Runs before the microphone opens; throw to refuse it.
  Future<void> Function()? beforeMicrophone;

  @override
  Future<MediaStream> createStream() async => FakeStream('stream');

  @override
  Future<Capture> openMicrophone() async {
    await beforeMicrophone?.call();
    final track = FakeTrack('mic-${microphones.length}', 'audio');
    final capture = Capture(FakeStream('mic-stream', [track]), track);
    microphones.add(capture);
    return capture;
  }

  @override
  Future<Capture> openCamera() async {
    final track = FakeTrack('cam-${cameras.length}', 'video');
    final capture = Capture(FakeStream('cam-stream', [track]), track);
    cameras.add(capture);
    return capture;
  }

  bool hasTwoCameras = false;
  bool front = true;

  @override
  Future<bool> canFlipCamera() async => hasTwoCameras;

  @override
  Future<bool> flipCamera(MediaStreamTrack camera) async => front = !front;

  @override
  Future<void> setVolume(MediaStreamTrack remoteAudio, double volume) async => volumes.add(volume);
}

class FakeAudio implements CallAudio {
  FakeAudio(this.current);

  AudioDevices current;

  /// The routes opened, with the track each was opened for.
  final opened = <(AudioRoute, MediaStreamTrack)>[];
  int closed = 0;

  /// Runs before the audio opens; throw to fail it.
  Future<void> Function()? beforeOpen;

  /// Whether the microphone asked for opens, rather than the system's.
  bool opensChoice = true;

  /// False for an engine WebRTC failed to start.
  bool running = true;
  final _changes = StreamController<void>.broadcast();

  void change(AudioDevices devices) {
    current = devices;
    _changes.add(null);
  }

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<String?> describe() async => null;

  @override
  Future<AudioDevices> devices() async => current;

  @override
  Future<bool> isRunning() async => running;

  @override
  Future<bool> open(AudioRoute route, MediaStreamTrack microphone, {bool start = false}) async {
    await beforeOpen?.call();
    if (start) running = true;
    opened.add((route, microphone));
    return opensChoice;
  }

  @override
  Future<void> close() async => closed++;
}

/// Follows the WebRTC state machine closely enough to catch descriptions out
/// of order, and connects once both sides have each other's.
class FakePeerConnection extends StrictFake implements RTCPeerConnection {
  FakePeerConnection(this.configuration);

  final Map<String, dynamic> configuration;
  final lines = <FakeTransceiver>[];
  final candidates = <RTCIceCandidate>[];
  int offers = 0;
  int restarts = 0;
  bool closed = false;
  bool hasRemote = false;
  String signaling = 'stable';

  /// Set to keep the connection from establishing.
  static bool blocked = false;

  @override
  void Function(RTCIceCandidate candidate)? onIceCandidate;
  @override
  void Function(RTCPeerConnectionState state)? onConnectionState;
  @override
  void Function(RTCTrackEvent event)? onTrack;

  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    final transceiver = FakeTransceiver(kind == RTCRtpMediaType.RTCRtpMediaTypeAudio ? 'audio' : 'video');
    lines.add(transceiver);
    return transceiver;
  }

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async => lines;

  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic> constraints = const {}]) async {
    offers++;
    if (constraints['iceRestart'] == true) restarts++;
    return RTCSessionDescription('offer', 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic> constraints = const {}]) async {
    if (signaling != 'have-remote-offer') throw StateError('answer in $signaling');
    return RTCSessionDescription('answer', 'answer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    signaling = description.type == 'offer' ? 'have-local-offer' : 'stable';
    onIceCandidate?.call(RTCIceCandidate('candidate-of-${description.type}', '0', 0));
    if (description.type == 'answer') _connect();
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    if (description.type == 'answer') {
      if (signaling != 'have-local-offer') throw StateError('remote answer in $signaling');
      signaling = 'stable';
    } else {
      if (signaling == 'have-local-offer') throw StateError('glare');
      signaling = 'have-remote-offer';
      if (lines.isEmpty) lines.addAll([FakeTransceiver('audio'), FakeTransceiver('video')]);
    }
    if (!hasRemote) {
      hasRemote = true;
      final stream = FakeStream('remote');
      for (final kind in ['audio', 'video']) {
        onTrack?.call(RTCTrackEvent(streams: [stream], track: FakeTrack('remote-$kind', kind)));
      }
    }
    if (description.type == 'answer') _connect();
  }

  void _connect() {
    if (!blocked) emit(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
  }

  void emit(RTCPeerConnectionState state) => scheduleMicrotask(() => onConnectionState?.call(state));

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    if (!hasRemote) throw StateError('candidate before the remote description');
    candidates.add(candidate);
  }

  @override
  Future<void> setConfiguration(Map<String, dynamic> configuration) async {}

  @override
  Future<void> close() async => closed = true;

  @override
  Future<void> dispose() async => closed = true;

  MediaStreamTrack? sent(String kind) => lines.firstWhere((t) => t.kind == kind).sender.track;
}

class FakeTransceiver extends StrictFake implements RTCRtpTransceiver {
  FakeTransceiver(this.kind) : receiver = FakeReceiver(kind);

  final String kind;
  @override
  final FakeSender sender = FakeSender();
  @override
  final FakeReceiver receiver;
  TransceiverDirection? direction;

  @override
  Future<void> setDirection(TransceiverDirection direction) async => this.direction = direction;
}

class FakeReceiver extends StrictFake implements RTCRtpReceiver {
  FakeReceiver(String kind) : track = FakeTrack('receiver-$kind', kind);

  @override
  final MediaStreamTrack track;
}

class FakeSender extends StrictFake implements RTCRtpSender {
  @override
  MediaStreamTrack? track;
  List<MediaStream>? streams;
  @override
  RTCRtpParameters parameters = RTCRtpParameters(encodings: [RTCRtpEncoding()]);

  @override
  Future<void> replaceTrack(MediaStreamTrack? track) async => this.track = track;

  @override
  Future<void> setStreams(List<MediaStream> streams) async => this.streams = streams;

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    this.parameters = parameters;
    return true;
  }
}

/// Fails on anything a fake doesn't implement.
class StrictFake {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
