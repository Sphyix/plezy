import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'audio_route.dart';
import 'call_media.dart';
import 'config.dart';
import 'peer_link.dart';
import 'signaling.dart';

/// The Watch Together room a call belongs to.
@immutable
class CallRoom {
  const CallRoom({required this.key, required this.name});

  /// The same for everyone in the room, and for no other room.
  final String key;

  /// This user's name, as the others see it.
  final String name;

  @override
  bool operator ==(Object other) => other is CallRoom && other.key == key && other.name == name;

  @override
  int get hashCode => Object.hash(key, name);
}

/// Someone else in the room.
class CallPeer {
  CallPeer._(this.info);

  PeerInfo info;
  PeerLink? _link;
  String? _linkCall;
  Timer? _goneTimer;

  String get id => info.id;
  String get name => info.name;
  bool get inCall => info.state.call != null;
  bool get micOn => info.state.mic;
  bool get cameraOn => info.state.cam;
  LinkStatus get status => _link?.status ?? LinkStatus.connecting;

  /// Their audio and video while both are in the call.
  MediaStream? get stream => _link?.remoteStream;
}

/// The call of the room the user is in: who is there, and this user's part.
///
/// It stays connected to the signalling server for as long as [setRoom] names
/// a room, so that it can tell when somebody else starts a call. Microphone
/// and camera open only on [join].
class CallController extends ChangeNotifier {
  CallController({
    required this._config,
    this._media = const CallMedia(),
    CallAudio? audio,
    this._connector,
    PeerConnectionFactory? createPeerConnection,
    this.retryDelay = const Duration(seconds: 1),
    this.goneGrace = const Duration(seconds: 15),
  }) : _audio = audio ?? CallAudio(),
       _createPeerConnection = createPeerConnection ?? createPeerConnectionNatively;

  static Future<RTCPeerConnection> createPeerConnectionNatively(Map<String, dynamic> configuration) =>
      createPeerConnection(configuration);

  final WatchCallConfig? _config;
  final CallMedia _media;
  final CallAudio _audio;
  final SocketConnector? _connector;
  final PeerConnectionFactory _createPeerConnection;
  final Duration retryDelay;

  /// How long someone whose signalling dropped keeps their place in the call.
  final Duration goneGrace;

  CallRoom? _room;
  SignalingClient? _signaling;
  final _peers = <String, CallPeer>{};
  final _local = LocalMedia();
  StreamSubscription<void>? _audioChanges;
  Timer? _audioChangeDebounce;

  String? _callId;
  bool _joining = false;
  bool _micOn = true;
  bool _cameraOn = false;
  bool _cameraBusy = false;
  bool _canFlipCamera = false;
  bool _frontCamera = true;
  double _volume = 1;
  CallAudioMode _audioMode = CallAudioMode.automatic;
  String? _microphoneUid;
  AudioRoute? _route;
  List<AudioDevice> _microphones = const [];
  final _dismissed = <String>{};
  String? _error;
  bool _disposed = false;

  /// Bumped by every join and leave: a step that finds another number after
  /// an await belongs to a call that is over.
  int _generation = 0;

  // ---------------------------------------------------------------------------
  // State

  /// A room is set and this build has a call server.
  bool get isAvailable => _signaling != null;
  SignalingStatus get status => _signaling?.status ?? SignalingStatus.closed;
  bool get inCall => _callId != null;
  bool get isJoining => _joining;
  bool get micOn => _micOn;
  bool get cameraOn => _cameraOn;
  bool get cameraBusy => _cameraBusy;

  /// The camera is on, and there is another on the other side of the device.
  bool get canFlipCamera => _cameraOn && _canFlipCamera;

  /// The camera faces the user, who then expects to see a mirror image.
  bool get frontCamera => _frontCamera;

  /// How loud the others are, 0 to 2; the movie has its own volume.
  double get volume => _volume;
  CallAudioMode get audioMode => _audioMode;

  /// What the call runs with, once it has chosen.
  AudioRoute? get audioRoute => _route;
  List<AudioDevice> get microphones => _microphones;

  /// The microphone the user picked, or null for the automatic choice.
  String? get microphoneUid => _microphoneUid;

  /// This user's camera, for the preview.
  MediaStream? get localStream => _local.camera?.stream;

  /// The last thing that went wrong, for the user to read.
  String? get error => _error;

  List<CallPeer> get participants => [..._peers.values.where((peer) => peer.inCall)];

  /// Somebody in a call this user hasn't joined or waved off.
  CallPeer? get caller =>
      inCall || _joining ? null : participants.where((p) => !_dismissed.contains(p.info.state.call)).firstOrNull;

  // ---------------------------------------------------------------------------
  // The room

  /// Follows the user into [room], or out of any with null. A call ends with
  /// its room.
  void setRoom(CallRoom? room) {
    if (_disposed || room == _room) return;
    final sameKey = room != null && room.key == _room?.key;
    _room = room;
    if (sameKey) return; // The new name goes out with the next hello.
    unawaited(leave());
    _signaling?.close();
    _signaling = null;
    for (final peer in _peers.values) {
      _dropLink(peer);
      peer._goneTimer?.cancel();
    }
    _peers.clear();
    _dismissed.clear();
    _error = null;
    final config = _config;
    if (room != null && config != null) {
      _signaling = SignalingClient(
        config: config,
        roomKey: room.key,
        peerId: _randomId(),
        hello: () => (name: _room?.name ?? '', state: _state),
        onStatus: (status) {
          if (status == SignalingStatus.unauthorized) _error = 'The call server refused this build’s key.';
          notifyListeners();
        },
        onPeers: _onPeers,
        onPeer: _onPeer,
        onLeft: _onLeft,
        onSignal: _onSignal,
        connector: _connector,
        retryDelay: retryDelay,
      )..open();
    }
    // Rooms change while widgets build.
    scheduleMicrotask(notifyListeners);
  }

  static String _randomId() {
    final random = Random.secure();
    return base64Url.encode([for (var i = 0; i < 16; i++) random.nextInt(256)]).replaceAll('=', '');
  }

  PeerState get _state => PeerState(call: _callId, mic: _callId != null && _micOn, cam: _callId != null && _cameraOn);

  void _announce() {
    _signaling?.sendState(_state);
    notifyListeners();
  }

  void _onPeers(List<PeerInfo> infos) {
    final present = {for (final info in infos) info.id};
    for (final id in _peers.keys.toList()) {
      if (!present.contains(id)) _onLeft(id);
    }
    infos.forEach(_updatePeer);
    notifyListeners();
  }

  void _onPeer(PeerInfo info) {
    _updatePeer(info);
    notifyListeners();
  }

  void _updatePeer(PeerInfo info) {
    final peer = _peers.putIfAbsent(info.id, () => CallPeer._(info))..info = info;
    peer._goneTimer?.cancel();
    peer._goneTimer = null;
    _syncLink(peer);
  }

  /// Their signalling ended. Audio and video don't depend on it, so a call
  /// goes on while they reconnect.
  void _onLeft(String id) {
    final peer = _peers[id];
    if (peer == null) return;
    if (peer._link == null) {
      _peers.remove(id);
    } else {
      peer._goneTimer ??= Timer(goneGrace, () {
        _peers.remove(id);
        _dropLink(peer);
        notifyListeners();
      });
    }
    notifyListeners();
  }

  /// A link exists exactly while both are in the call.
  void _syncLink(CallPeer peer) {
    final mine = _callId;
    final theirs = peer.info.state.call;
    final signaling = _signaling;
    if (mine == null || theirs == null || signaling == null) {
      _dropLink(peer);
      return;
    }
    if (peer._link != null && peer._linkCall == '$mine/$theirs') return;
    _dropLink(peer);
    var connected = false;
    late final PeerLink link;
    link = PeerLink(
      offerer: signaling.peerId.compareTo(peer.id) > 0,
      local: _local,
      iceServers: signaling.iceServers,
      send: (data) => signaling.sendSignal(peer.id, {...data, 'from': mine, 'to': theirs}),
      onChanged: () {
        if (!identical(peer._link, link)) return;
        if (link.remoteAudio case final audio?) unawaited(_media.setVolume(audio, _volume));
        if (!connected && link.status == LinkStatus.connected) unawaited(_checkAudio());
        connected = link.status == LinkStatus.connected;
        notifyListeners();
      },
      createPeerConnection: _createPeerConnection,
    );
    peer
      .._link = link
      .._linkCall = '$mine/$theirs';
    link.start();
  }

  void _dropLink(CallPeer peer) {
    final link = peer._link;
    peer
      .._link = null
      .._linkCall = null;
    if (link != null) unawaited(link.close());
  }

  void _onSignal(String from, Map<String, dynamic> data) {
    final peer = _peers[from];
    // Leftovers of an earlier call must not reach this one's link.
    if (peer == null || peer._linkCall != '${data['to']}/${data['from']}') return;
    peer._link?.handleSignal(data);
  }

  // ---------------------------------------------------------------------------
  // This user's part

  /// Opens the microphone, and the camera with [camera], and joins the call,
  /// or starts it.
  Future<void> join({bool camera = false}) async {
    if (!isAvailable || inCall || _joining) return;
    final generation = ++_generation;
    _joining = true;
    _error = null;
    _micOn = true;
    notifyListeners();
    try {
      final stream = await _media.createStream();
      final microphone = await _media.openMicrophone();
      Future<bool> over() async {
        if (generation == _generation) return false;
        await microphone.close();
        await stream.dispose();
        return true;
      }

      final route = await _chooseRoute();
      if (await over()) return;
      final bool asChosen;
      try {
        asChosen = await _audio.open(route, microphone.track);
      } catch (_) {
        await microphone.close();
        await stream.dispose();
        rethrow;
      }
      if (await over()) return;
      if (!asChosen) _error = _otherMicrophone;
      _route = route;
      _local
        ..stream = stream
        ..microphone = microphone;
      _callId = _randomId();
      _audioChanges = _audio.changes.listen((_) => _onAudioChange());
    } catch (error) {
      debugPrint('watch_call: could not open the microphone: $error');
      if (generation == _generation) {
        _error = 'Plezy can’t use the microphone. Allow it in the system’s privacy settings.';
      }
    } finally {
      if (generation == _generation) _joining = false;
    }
    if (generation != _generation) return;
    if (!inCall) return notifyListeners();
    _announce();
    _peers.values.forEach(_syncLink);
    unawaited(_logAudio());
    if (camera) await setCamera(true);
  }

  Future<void> leave() async {
    if (!inCall && !_joining) return;
    _generation++;
    _joining = false;
    _callId = null;
    _cameraOn = false;
    _cameraBusy = false;
    _route = null;
    _audioChangeDebounce?.cancel();
    unawaited(_audioChanges?.cancel());
    _audioChanges = null;
    // Hanging up on a call that goes on without this user isn't a new call.
    _dismissed.addAll([for (final peer in participants) ?peer.info.state.call]);
    _peers.values.forEach(_dropLink);
    // Asked for before any await, so that it can't end a call joined next.
    unawaited(_audio.close().catchError((Object error) => debugPrint('watch_call: could not stop the audio: $error')));
    final (microphone, camera, stream) = (_local.microphone, _local.camera, _local.stream);
    _local
      ..microphone = null
      ..camera = null
      ..stream = null;
    _announce();
    await microphone?.close();
    await camera?.close();
    await stream?.dispose();
  }

  /// Ignores the call [caller] is in.
  void dismissCaller() {
    if (caller?.info.state.call case final call?) _dismissed.add(call);
    notifyListeners();
  }

  void setMic(bool on) {
    if (!inCall || on == _micOn) return;
    _micOn = on;
    _local.microphone?.track.enabled = on;
    _announce();
  }

  Future<void> setCamera(bool on) async {
    if (!inCall || _cameraBusy || on == _cameraOn) return;
    final generation = _generation;
    _cameraBusy = true;
    _error = null;
    notifyListeners();
    try {
      if (on) {
        final camera = await _media.openCamera();
        final canFlip = await _media.canFlipCamera().catchError((_) => false);
        if (generation != _generation) return await camera.close();
        _local.camera = camera;
        _frontCamera = true;
        _canFlipCamera = canFlip;
      } else {
        final camera = _local.camera;
        _local.camera = null;
        await camera?.close();
      }
      if (generation != _generation) return;
      _cameraOn = on;
      _updateTracks();
    } catch (error) {
      debugPrint('watch_call: could not switch the camera: $error');
      if (generation == _generation) {
        _error = 'Plezy can’t use the camera. Allow it in the system’s privacy settings.';
      }
    } finally {
      if (generation == _generation) {
        _cameraBusy = false;
        _announce();
      }
    }
  }

  /// Turns to the camera on the other side of the device.
  Future<void> flipCamera() async {
    final camera = _local.camera;
    if (!inCall || _cameraBusy || !canFlipCamera || camera == null) return;
    final generation = _generation;
    _cameraBusy = true;
    notifyListeners();
    try {
      final front = await _media.flipCamera(camera.track);
      if (generation == _generation) _frontCamera = front;
    } catch (error) {
      debugPrint('watch_call: could not flip the camera: $error');
      if (generation == _generation) _error = 'The other camera didn’t open. Turn the camera off and on again.';
    } finally {
      if (generation == _generation) {
        _cameraBusy = false;
        notifyListeners();
      }
    }
  }

  void setVolume(double volume) {
    _volume = volume.clamp(0, 2).toDouble();
    for (final peer in _peers.values) {
      if (peer._link?.remoteAudio case final audio?) unawaited(_media.setVolume(audio, _volume));
    }
    notifyListeners();
  }

  void setAudioMode(CallAudioMode mode) {
    if (mode == _audioMode) return;
    _audioMode = mode;
    notifyListeners();
    _requestRoute();
  }

  /// Picks a microphone, or the automatic choice with null.
  void setMicrophone(String? uid) {
    if (uid == _microphoneUid) return;
    _microphoneUid = uid;
    notifyListeners();
    _requestRoute();
  }

  void clearError() {
    _error = null;
    notifyListeners();
  }

  void _updateTracks() {
    for (final peer in _peers.values) {
      peer._link?.updateTracks();
    }
  }

  // ---------------------------------------------------------------------------
  // Audio devices

  Future<AudioRoute> _chooseRoute() async {
    final devices = await _audio.devices();
    _microphones = devices.inputs;
    return AudioRoute.choose(devices, mode: _audioMode, microphoneUid: _microphoneUid);
  }

  /// Connecting a headset fires several changes within a moment.
  void _onAudioChange() {
    _audioChangeDebounce?.cancel();
    _audioChangeDebounce = Timer(const Duration(milliseconds: 700), _requestRoute);
  }

  Future<void> _rerouting = Future.value();

  void _requestRoute() => _rerouting = _rerouting.then((_) => _reroute());

  /// Moves a running call to the route the devices and choices ask for now.
  Future<void> _reroute() async {
    if (!inCall) return;
    final generation = _generation;
    try {
      final route = await _chooseRoute();
      if (generation != _generation) return;
      final start = participants.any((peer) => peer.status == LinkStatus.connected);
      final stopped = start && !await _audio.isRunning();
      if (generation != _generation) return;
      if (route == _route && !stopped) return notifyListeners();
      final microphone = _local.microphone;
      if (microphone == null) return;
      final asChosen = await _audio.open(route, microphone.track, start: start);
      if (generation != _generation) return;
      _route = route;
      _error = asChosen ? null : _otherMicrophone;
      unawaited(_logAudio());
    } catch (error) {
      debugPrint('watch_call: could not switch the microphone: $error');
      if (generation != _generation) return;
      _route = null; // The next change tries again even if nothing else moved.
      _error = 'The microphone stopped. Choose another one in the call settings.';
    }
    notifyListeners();
  }

  /// WebRTC starts the engine once two people connect, and keeps quiet if that
  /// fails: the call would go on with nobody hearing this user.
  Future<void> _checkAudio() async {
    final generation = _generation;
    await Future<void>.delayed(const Duration(seconds: 1));
    if (generation != _generation || !inCall) return;
    try {
      if (await _audio.isRunning()) return;
    } catch (_) {}
    if (generation != _generation) return;
    debugPrint('watch_call: the audio engine is not running; starting it again');
    _route = null;
    _requestRoute();
  }

  static const _otherMicrophone = 'That microphone didn’t open, so the call uses the system’s.';

  Future<void> _logAudio() async {
    try {
      if (await _audio.describe() case final text?) debugPrint('watch_call: audio $text');
    } catch (_) {}
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    setRoom(null);
    _disposed = true;
    super.dispose();
  }
}
