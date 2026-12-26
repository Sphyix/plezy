import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'config.dart';

/// What a peer tells the others about itself.
@immutable
class PeerState {
  const PeerState({this.call, this.mic = false, this.cam = false});

  PeerState.fromJson(Map<String, dynamic> json)
    : call = json['call'] as String?,
      mic = json['mic'] == true,
      cam = json['cam'] == true;

  /// Names one stay in the call, so that leaving and coming back quickly
  /// reads as a new one. Null while only in the room.
  final String? call;
  final bool mic;
  final bool cam;

  Map<String, dynamic> toJson() => {'call': call, 'mic': mic, 'cam': cam};
}

@immutable
class PeerInfo {
  const PeerInfo({required this.id, required this.name, required this.state});

  PeerInfo.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      state = PeerState.fromJson(json['state'] as Map<String, dynamic>);

  final String id;
  final String name;
  final PeerState state;
}

enum SignalingStatus {
  connecting,
  connected,

  /// The server refused the access key; retrying won't help.
  unauthorized,

  /// The room has as many people as the server allows.
  full,
  closed,
}

typedef SocketConnector = Future<WebSocket> Function(Uri uri, Map<String, String> headers);

Future<WebSocket> _connect(Uri uri, Map<String, String> headers) =>
    WebSocket.connect(uri.toString(), headers: headers).timeout(const Duration(seconds: 10));

/// The connection to the signalling server for one room. Reconnects by itself
/// until [close], and introduces itself again each time.
class SignalingClient {
  SignalingClient({
    required this.config,
    required this.roomKey,
    required this.peerId,
    required this.hello,
    required this.onStatus,
    required this.onPeers,
    required this.onPeer,
    required this.onLeft,
    required this.onSignal,
    SocketConnector? connector,
    this.retryDelay = const Duration(seconds: 1),
  }) : _connector = connector ?? _connect;

  static const _maxRetryDelay = Duration(seconds: 15);

  final WatchCallConfig config;
  final String roomKey;
  final String peerId;

  /// The name and state to introduce this peer with, read at each connect.
  final ({String name, PeerState state}) Function() hello;
  final void Function(SignalingStatus status) onStatus;

  /// Everyone else in the room, after each connect.
  final void Function(List<PeerInfo> peers) onPeers;

  /// Someone joined or changed state.
  final void Function(PeerInfo peer) onPeer;
  final void Function(String peerId) onLeft;
  final void Function(String peerId, Map<String, dynamic> data) onSignal;
  final SocketConnector _connector;
  final Duration retryDelay;

  WebSocket? _socket;
  Timer? _retry;
  int _failures = 0;
  bool _closed = false;
  SignalingStatus _status = SignalingStatus.closed;
  Completer<List<Map<String, dynamic>>>? _ice;

  SignalingStatus get status => _status;

  void open() => unawaited(_open());

  Future<void> _open() async {
    if (_closed) return;
    _setStatus(SignalingStatus.connecting);
    final WebSocket socket;
    try {
      socket = await _connector(config.roomUri(roomKey, peerId), {'Authorization': 'Bearer ${config.accessKey}'});
    } catch (error) {
      debugPrint('watch_call: signalling connect failed: ${error.runtimeType}');
      _scheduleRetry();
      return;
    }
    if (_closed) {
      unawaited(socket.close());
      return;
    }
    _socket = socket;
    // Finds a dead connection (sleep, a network change) within half a minute.
    socket.pingInterval = const Duration(seconds: 15);
    socket.listen(
      (raw) {
        if (identical(_socket, socket)) _onMessage(raw);
      },
      onDone: () => _onDone(socket),
      onError: (Object _) {},
    );
    final me = hello();
    _send({'t': 'hello', 'name': me.name, 'state': me.state.toJson()});
  }

  void _onDone(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    if (_closed) return;
    switch (socket.closeCode) {
      case 4401:
        _setStatus(SignalingStatus.unauthorized);
      case 4403:
        // Someone may leave, so this one keeps trying, slowly.
        _failures = 10;
        _scheduleRetry();
        _setStatus(SignalingStatus.full);
      default:
        _scheduleRetry();
    }
  }

  void _scheduleRetry() {
    if (_closed) return;
    _setStatus(SignalingStatus.connecting);
    final delay = retryDelay * pow(2, min(_failures++, 10)).toInt();
    _retry?.cancel();
    _retry = Timer(delay > _maxRetryDelay ? _maxRetryDelay : delay, _open);
  }

  void _onMessage(Object? raw) {
    if (raw is! String) return;
    try {
      final message = jsonDecode(raw) as Map<String, dynamic>;
      switch (message['t']) {
        case 'welcome':
          _failures = 0;
          _setStatus(SignalingStatus.connected);
          onPeers([for (final peer in message['peers'] as List) PeerInfo.fromJson(peer as Map<String, dynamic>)]);
        case 'peer':
          onPeer(PeerInfo.fromJson(message['peer'] as Map<String, dynamic>));
        case 'left':
          onLeft(message['id'] as String);
        case 'signal':
          onSignal(message['from'] as String, message['data'] as Map<String, dynamic>);
        case 'ice':
          final servers = [for (final server in message['iceServers'] as List) (server as Map).cast<String, dynamic>()];
          _ice?.complete(servers);
          _ice = null;
      }
    } catch (error) {
      debugPrint('watch_call: ignored a malformed message: ${error.runtimeType}');
    }
  }

  void sendState(PeerState state) => _send({'t': 'state', 'state': state.toJson()});

  void sendSignal(String to, Map<String, dynamic> data) => _send({'t': 'signal', 'to': to, 'data': data});

  /// Fresh STUN and TURN servers; STUN alone when the server doesn't answer.
  Future<List<Map<String, dynamic>>> iceServers() async {
    final pending = _ice ??= Completer();
    _send({'t': 'ice'});
    try {
      return await pending.future.timeout(const Duration(seconds: 6));
    } on TimeoutException {
      if (identical(_ice, pending)) _ice = null;
      return const [
        {
          'urls': ['stun:stun.cloudflare.com:3478'],
        },
      ];
    }
  }

  /// Dropped while disconnected: the hello after a reconnect carries the
  /// state, and a peer link that isn't connected negotiates again by itself.
  void _send(Map<String, dynamic> message) => _socket?.add(jsonEncode(message));

  void _setStatus(SignalingStatus status) {
    if (_status == status) return;
    _status = status;
    onStatus(status);
  }

  void close() {
    _closed = true;
    _retry?.cancel();
    unawaited(_socket?.close(WebSocketStatus.normalClosure));
    _socket = null;
    _status = SignalingStatus.closed;
  }
}
