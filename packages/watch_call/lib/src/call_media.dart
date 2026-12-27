import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// An open microphone or camera.
class Capture {
  const Capture(this.stream, this.track);

  final MediaStream stream;
  final MediaStreamTrack track;

  /// Releases the device, which turns the system's recording light off.
  Future<void> close() async {
    try {
      await stream.dispose();
    } catch (error) {
      debugPrint('watch_call: could not release a device: $error');
    }
  }
}

/// Opens the microphone and the camera.
class CallMedia {
  const CallMedia();

  /// Holds no track: it names the audio and video as belonging together.
  Future<MediaStream> createStream() => createLocalMediaStream('watch-call');

  /// [CallAudio] chooses the device: WebRTC's own choice fails unseen.
  Future<Capture> openMicrophone() async {
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true, 'autoGainControl': true},
      'video': false,
    });
    return Capture(stream, stream.getAudioTracks().first);
  }

  static final _isPhone = Platform.isIOS || Platform.isAndroid;

  /// The front camera on a phone, which has one on each side.
  Future<Capture> openCamera() async {
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': false,
      'video': {
        if (_isPhone) 'facingMode': 'user',
        'mandatory': {'minWidth': '1280', 'minHeight': '720', 'minFrameRate': '30'},
      },
    });
    return Capture(stream, stream.getVideoTracks().first);
  }

  /// Whether there is a camera on the other side to turn to. Computers have
  /// theirs all on one side.
  Future<bool> canFlipCamera() async => _isPhone && (await Helper.cameras).length > 1;

  /// Turns an open camera to the other side; true if that is the front.
  Future<bool> flipCamera(MediaStreamTrack camera) => Helper.switchCamera(camera).timeout(const Duration(seconds: 5));

  Future<void> setVolume(MediaStreamTrack remoteAudio, double volume) => Helper.setVolume(volume, remoteAudio);
}
