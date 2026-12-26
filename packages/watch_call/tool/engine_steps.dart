// Drives the audio engine step by step, for finding out why it stops. Silent:
// it plays nothing, and only the level of the microphone is printed.
//
//   open -n --env CHECK_STEPS="vp=1,open=uid,measure,close,vp=0,open=uid,measure" …
import 'package:flutter_webrtc/flutter_webrtc.dart';
// ignore: implementation_imports
import 'package:flutter_webrtc/src/native_logs_listener.dart';
// Comes with flutter_webrtc, whose log listener asks for it.
// ignore: depend_on_referenced_packages
import 'package:logger/logger.dart';
import 'package:watch_call/src/audio_route.dart';
import 'package:watch_call/src/call_media.dart';

typedef Log = void Function(String text);

/// Prints what the audio engine says about itself.
void logEngine(Log log) {
  final clock = Stopwatch()..start();
  NativeLogsListener.instance.setLogger(
    Logger(
      filter: ProductionFilter(),
      printer: _Plain(),
      output: _Lines((line) {
        final interesting =
            line.contains('AudioEngineDevice::') && !line.contains('format sampleRate') && !line.contains('DeviceName');
        if (interesting) log('engine ${clock.elapsedMilliseconds} ${line.substring(line.indexOf('::') + 2).trim()}');
      }),
    ),
    'info',
  );
}

class _Plain extends LogPrinter {
  @override
  List<String> log(LogEvent event) => ['${event.message}'];
}

class _Lines extends LogOutput {
  _Lines(this.onLine);

  final void Function(String line) onLine;

  @override
  void output(OutputEvent event) => event.lines.forEach(onLine);
}

/// A call from this process to itself with one microphone:
///
/// * `vp=0` or `vp=1`: whether macOS's voice processing may run
/// * `open=uid` (the microphone a call would pick), `open=default` or
///   `open=none` (no choice made): opens the microphone and sends it
/// * `detach`: stops sending; `close`: also closes the microphone
/// * `hangup`: ends the connections, and the next `open` starts new ones
/// * `wait=ms`, and `measure`
Future<void> runSteps(String steps, Log log, Future<String> Function(RTCPeerConnection, num) level) async {
  final audio = CallAudio();
  RTCPeerConnection? sender, receiver;
  RTCRtpSender? line;
  Capture? microphone;

  Future<void> connect() async {
    final (a, b) = (await createPeerConnection({}), await createPeerConnection({}));
    a.onIceCandidate = b.addCandidate;
    b.onIceCandidate = a.addCandidate;
    line = (await a.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv),
    )).sender;
    final offer = await a.createOffer();
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(offer);
    final answer = await b.createAnswer();
    await b.setLocalDescription(answer);
    await a.setRemoteDescription(answer);
    b.onTrack = null;
    for (final receiver in await b.getReceivers()) {
      if (receiver.track case final track?) await Helper.setVolume(0, track);
    }
    (sender, receiver) = (a, b);
  }

  for (final step in steps.split(',')) {
    final [name, ...rest] = step.trim().split('=');
    final value = rest.firstOrNull ?? '';
    log('>>> $step');
    try {
      switch (name) {
        case 'vp':
          await audio.setSystemVoiceProcessing(value == '1');
        case 'open':
          final uid = switch (value) {
            'uid' => AudioRoute.choose(await audio.devices()).microphone?.uid,
            'default' => 'default',
            _ => null,
          };
          microphone = await const CallMedia().openMicrophone(uid);
          if (sender == null) await connect();
          await line?.replaceTrack(microphone.track);
        case 'detach':
          await line?.replaceTrack(null);
        case 'close':
          await line?.replaceTrack(null);
          await microphone?.close();
        case 'hangup':
          await sender?.close();
          await receiver?.close();
          sender = receiver = line = null;
        case 'wait':
          await Future<void>.delayed(Duration(milliseconds: int.parse(value)));
        case 'measure':
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          final heard = sender == null ? 'no call' : await level(sender!, 1.5);
          log('measure: $heard; ${await audio.describe()}');
        default:
          log('no such step');
      }
    } catch (error) {
      log('step failed: $error');
    }
  }
  await microphone?.close();
  await sender?.close();
  await receiver?.close();
}
