import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'call_media.dart';

typedef PeerConnectionFactory = Future<RTCPeerConnection> Function(Map<String, dynamic> configuration);

enum LinkStatus { connecting, connected, reconnecting }

/// What this user sends to everyone in the call.
class LocalMedia {
  MediaStream? stream;
  Capture? microphone;
  Capture? camera;
}

/// The direct connection to one other person.
///
/// Only the [offerer] ever makes offers, so the two sides never negotiate at
/// cross purposes; the other side asks it to `restart` instead. Both always
/// negotiate one audio and one video line, so turning a camera on or off
/// swaps the track without negotiating again.
class PeerLink {
  PeerLink({
    required this.offerer,
    required this.local,
    required this.iceServers,
    required this.send,
    required this.onChanged,
    required this.createPeerConnection,
    this.connectTimeout = const Duration(seconds: 12),
    this.disconnectGrace = const Duration(seconds: 4),
  });

  static const _videoBitrate = 1500000;
  static const _videoFrameRate = 30;

  final bool offerer;
  final LocalMedia local;
  final Future<List<Map<String, dynamic>>> Function() iceServers;
  final void Function(Map<String, dynamic> data) send;
  final VoidCallback onChanged;
  final PeerConnectionFactory createPeerConnection;
  final Duration connectTimeout;
  final Duration disconnectGrace;

  RTCPeerConnection? _pc;
  RTCRtpSender? _audioSender;
  RTCRtpSender? _videoSender;

  /// The offer the current description belongs to. An answer or candidate for
  /// an earlier one arrives too late to be of use.
  int _round = 0;
  bool _remoteSet = false;
  final _earlyCandidates = <RTCIceCandidate>[];

  Future<void> _queue = Future.value();
  Timer? _watchdog;
  bool _closed = false;

  LinkStatus status = LinkStatus.connecting;
  MediaStream? remoteStream;
  MediaStreamTrack? remoteAudio;

  void start() => _run(() async {
    await _create();
    if (offerer) await _offer();
    _watch(connectTimeout);
  });

  Future<void> _create() async {
    final pc = await createPeerConnection({
      'iceServers': await iceServers(),
      'sdpSemantics': 'unified-plan',
      'bundlePolicy': 'max-bundle',
    });
    if (_closed) {
      await pc.dispose();
      return;
    }
    _pc = pc;
    pc.onIceCandidate = (candidate) {
      if (candidate.candidate?.isNotEmpty ?? false) send({'candidate': candidate.toMap(), 'round': _round});
    };
    pc.onConnectionState = _onConnectionState;
    pc.onTrack = (event) {
      if (_closed) return;
      if (event.track.kind == 'audio') remoteAudio = event.track;
      if (event.streams.isNotEmpty) remoteStream = event.streams.first;
      onChanged();
    };
    if (offerer) {
      final init = RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv, streams: [?local.stream]);
      _audioSender = (await pc.addTransceiver(kind: RTCRtpMediaType.RTCRtpMediaTypeAudio, init: init)).sender;
      _videoSender = (await pc.addTransceiver(kind: RTCRtpMediaType.RTCRtpMediaTypeVideo, init: init)).sender;
      await _attachLocalTracks();
    }
  }

  Future<void> _offer() async {
    final pc = _pc;
    if (pc == null) return;
    final restart = _round > 0;
    _round++;
    _remoteSet = false;
    _earlyCandidates.clear();
    final offer = await pc.createOffer({if (restart) 'iceRestart': true});
    await pc.setLocalDescription(offer);
    send({'offer': offer.sdp, 'round': _round});
  }

  void handleSignal(Map<String, dynamic> data) => _run(() async {
    final pc = _pc;
    if (pc == null) return;
    final round = data['round'];
    if (data['restart'] == true) {
      if (offerer) await _restart();
    } else if (data['offer'] case final String sdp when !offerer) {
      _round = round as int;
      _remoteSet = false;
      _earlyCandidates.removeWhere((candidate) => _earlyRounds[candidate] != _round);
      await pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
      await _adoptTransceivers(pc);
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      send({'answer': answer.sdp, 'round': _round});
      await _onNegotiated(pc);
    } else if (data['answer'] case final String sdp when offerer && round == _round && !_remoteSet) {
      await pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
      await _onNegotiated(pc);
    } else if (data['candidate'] case final Map<String, dynamic> map) {
      final candidate = RTCIceCandidate(
        map['candidate'] as String?,
        map['sdpMid'] as String?,
        map['sdpMLineIndex'] as int?,
      );
      if (_remoteSet && round == _round) {
        await pc.addCandidate(candidate);
      } else if (round is int && round >= _round) {
        _earlyRounds[candidate] = round;
        _earlyCandidates.add(candidate);
      }
    }
  });

  final _earlyRounds = Expando<int>();

  /// The answering side sends on the lines the offer brought.
  Future<void> _adoptTransceivers(RTCPeerConnection pc) async {
    if (_audioSender != null) return;
    for (final transceiver in await pc.getTransceivers()) {
      await transceiver.setDirection(TransceiverDirection.SendRecv);
      if (transceiver.receiver.track?.kind == 'audio') {
        _audioSender = transceiver.sender;
      } else {
        _videoSender = transceiver.sender;
      }
      if (local.stream case final stream?) await transceiver.sender.setStreams([stream]);
    }
    await _attachLocalTracks();
  }

  Future<void> _onNegotiated(RTCPeerConnection pc) async {
    _remoteSet = true;
    for (final candidate in _earlyCandidates.toList()) {
      if (_earlyRounds[candidate] == _round) await pc.addCandidate(candidate);
    }
    _earlyCandidates.clear();
    await _limitVideo();
  }

  /// Keeps the camera from taking the bandwidth the movie needs.
  Future<void> _limitVideo() async {
    final sender = _videoSender;
    if (sender == null) return;
    try {
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) return;
      encodings.first
        ..maxBitrate = _videoBitrate
        ..maxFramerate = _videoFrameRate;
      await sender.setParameters(parameters);
    } catch (error) {
      debugPrint('watch_call: could not limit the video bitrate: $error');
    }
  }

  /// Sends whatever [local] holds now.
  void updateTracks() => _run(_attachLocalTracks);

  Future<void> _attachLocalTracks() async {
    await _audioSender?.replaceTrack(local.microphone?.track);
    await _videoSender?.replaceTrack(local.camera?.track);
  }

  void _onConnectionState(RTCPeerConnectionState state) {
    if (_closed) return;
    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        _watchdog?.cancel();
        _setStatus(LinkStatus.connected);
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        // Often recovers by itself within a second or two.
        _setStatus(LinkStatus.reconnecting);
        _watch(disconnectGrace);
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        _setStatus(LinkStatus.reconnecting);
        _watch(Duration.zero);
      default:
        break;
    }
  }

  /// Negotiates again unless connected by [after], and keeps trying.
  void _watch(Duration after) {
    _watchdog?.cancel();
    if (_closed) return;
    _watchdog = Timer(after, () {
      if (_closed || status == LinkStatus.connected) return;
      if (offerer) {
        _run(_restart);
      } else {
        send({'restart': true});
      }
      _watch(connectTimeout);
    });
  }

  DateTime? _lastRestart;

  Future<void> _restart() async {
    // Both sides notice a drop, so requests come in pairs.
    final now = DateTime.now();
    if (_lastRestart case final last? when now.difference(last) < disconnectGrace) return;
    _lastRestart = now;
    final pc = _pc;
    if (pc == null) return;
    try {
      // The TURN credentials may have expired since the call began.
      await pc.setConfiguration({'iceServers': await iceServers(), 'sdpSemantics': 'unified-plan'});
    } catch (error) {
      debugPrint('watch_call: kept the old ICE servers: $error');
    }
    await _offer();
  }

  void _setStatus(LinkStatus next) {
    if (status == next) return;
    status = next;
    onChanged();
  }

  /// One step at a time: descriptions and tracks must not interleave.
  void _run(Future<void> Function() step) {
    _queue = _queue.then((_) async {
      if (_closed) return;
      try {
        await step();
      } catch (error, stackTrace) {
        // The watchdog negotiates again if this left the link unconnected.
        debugPrint('watch_call: link step failed: $error\n$stackTrace');
      }
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _watchdog?.cancel();
    final pc = _pc;
    _pc = null;
    if (pc == null) return;
    pc
      ..onIceCandidate = null
      ..onConnectionState = null
      ..onTrack = null;
    try {
      await pc.close();
      await pc.dispose();
    } catch (error) {
      debugPrint('watch_call: closing a link failed: $error');
    }
  }
}
