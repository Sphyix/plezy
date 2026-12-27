// Calls itself on one Mac and measures what the microphone sends in each
// audio mode, while a sound plays the way a film would.
import 'dart:async';
import 'dart:io';
import 'dart:math' hide log;
import 'dart:math' as math show log;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:watch_call/src/audio_route.dart';
import 'package:watch_call/src/call_controller.dart';
import 'package:watch_call/src/config.dart';
import 'package:watch_call/src/peer_link.dart';

import '../test/fakes.dart' show FakeServer;
import 'engine_steps.dart';

final lines = ValueNotifier<List<String>>([]);
void log(String text) {
  stdout.writeln('CHECK $text');
  if (!text.startsWith('engine ')) lines.value = [...lines.value, text];
}

final instruction = ValueNotifier<String>('Press Start. Allow the microphone if macOS asks.');
final running = ValueNotifier<bool>(false);

/// Set with CHECK_AUTOSTART=silent: a film without sound, and only the
/// automatic mode, for running it over and over.
final silent = Platform.environment['CHECK_AUTOSTART'] == 'silent';

/// Six notes a second at -20 dBFS: like a film, never steady enough for noise
/// suppression to take it for noise.
Future<File> writeFilm(int seconds) async {
  const rate = 48000;
  final samples = Int16List(rate * seconds);
  final random = Random(1);
  var tone = 300.0;
  for (var i = 0; i < samples.length; i++) {
    if (i % (rate ~/ 6) == 0) tone = 200 + random.nextDouble() * 1800;
    final fade = min(1.0, (i % (rate ~/ 6)) / 400);
    samples[i] =
        (32767 * (silent ? 0 : 0.1) * fade * (sin(2 * pi * tone * i / rate) + 0.5 * sin(4 * pi * tone * i / rate)))
            .round();
  }
  final header = ByteData(44);
  void ascii(int at, String s) => [for (var i = 0; i < 4; i++) header.setUint8(at + i, s.codeUnitAt(i))];
  ascii(0, 'RIFF');
  header.setUint32(4, 36 + samples.lengthInBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, samples.lengthInBytes, Endian.little);
  final file = File('${Directory.systemTemp.path}/watch_call_film.wav');
  await file.writeAsBytes([...header.buffer.asUint8List(), ...samples.buffer.asUint8List()]);
  return file;
}

Future<Process> play(File file) => Process.start(Platform.isMacOS ? '/usr/bin/afplay' : 'paplay', [file.path]);
Future<void> seconds(num s) => Future.delayed(Duration(milliseconds: (s * 1000).round()));

final sending = <RTCPeerConnection>[];

/// What Anna's microphone sends, after echo cancellation: (energy, seconds).
Future<(double, double)> heard(RTCPeerConnection connection) async {
  for (final report in await connection.getStats()) {
    if (report.type == 'media-source' && report.values['kind'] == 'audio') {
      return (
        (report.values['totalAudioEnergy'] as num?)?.toDouble() ?? 0,
        (report.values['totalSamplesDuration'] as num?)?.toDouble() ?? 0,
      );
    }
  }
  return (0.0, 0.0);
}

Future<String> levelDuring(num duration, [RTCPeerConnection? on]) async {
  final connection = on ?? sending.last;
  final (e0, t0) = await heard(connection);
  await seconds(duration);
  final (e1, t1) = await heard(connection);
  if (t1 <= t0) return 'no audio arrived';
  final mean = (e1 - e0) / (t1 - t0);
  return mean <= 0 ? 'silence' : '${(10 * math.log(mean) / ln10).toStringAsFixed(1)} dBFS';
}

Future<void> check() async {
  running.value = true;
  final server = FakeServer();
  await server.start();
  final audio = CallAudio();
  final film = await writeFilm(30);
  final config = WatchCallConfig(server: server.uri, accessKey: 'local');
  final ben = CallController(config: config);
  final anna = CallController(
    config: config,
    createPeerConnection: (c) async {
      final connection = await createPeerConnection(c);
      sending.add(connection);
      return connection;
    },
  );
  Process? player;
  try {
    final devices = await audio.devices();
    log('output: ${devices.output?.name} (${devices.output?.transport}) jack=${devices.outputIsHeadphoneJack}');
    for (final d in devices.inputs) {
      log('input: ${d.name} (${d.transport})${d.isDefault ? ' default' : ''}');
    }
    log(
      'automatic picks: ${AudioRoute.choose(devices).headphones ? 'headphones' : 'speakers'}, '
      'mic ${AudioRoute.choose(devices).microphone?.name}',
    );

    instruction.value = 'Listen: the notes must not get quieter or duller when the call starts.';
    player = await play(film);
    await seconds(5);
    anna.setRoom(const CallRoom(key: 'check', name: 'Anna'));
    ben.setRoom(const CallRoom(key: 'check', name: 'Ben'));
    // Silent: on speakers the user's own voice would come back.
    anna.setVolume(0);
    ben.setVolume(0);
    await seconds(1);
    log('call starts');
    await anna.join();
    await ben.join();
    if (anna.error != null) return log('FAILED: ${anna.error}');
    for (var i = 0; ben.participants.isEmpty || ben.participants.first.status != LinkStatus.connected; i++) {
      if (i > 100) return log('FAILED: the call did not connect');
      await seconds(0.1);
    }
    await seconds(8);
    player.kill();

    for (final mode in silent || anna.audioRoute!.bluetooth ? [CallAudioMode.automatic] : CallAudioMode.values) {
      anna.setAudioMode(mode);
      instruction.value = '${mode.name}: please stay quiet.';
      await seconds(4);
      log('--- ${mode.name}: mic ${anna.audioRoute?.microphone?.name}, headphones=${anna.audioRoute?.headphones}');
      final engine = await audio.describe() ?? '';
      log('${mode.name} engine: $engine');
      if (anna.error != null) log('FAILED: ${mode.name}: ${anna.error}');
      if (!engine.contains('running=true')) {
        log('FAILED: ${mode.name}: the audio engine is not running');
        continue;
      }
      final quiet = await levelDuring(3);
      log('${mode.name} quiet room: $quiet');
      // Even a quiet room makes a real microphone move a little.
      if (!quiet.endsWith('dBFS')) log('FAILED: ${mode.name}: the microphone records nothing');
      player = await play(film);
      await seconds(3);
      log('${mode.name} film playing: ${await levelDuring(5)}');
      instruction.value = '${mode.name}: now count aloud, normally, over the notes.';
      await seconds(1);
      log('${mode.name} talking over film: ${await levelDuring(6)}');
      player.kill();
    }
    log('DONE');
  } catch (error, stack) {
    log('FAILED: $error');
    stderr.writeln(stack);
  } finally {
    player?.kill();
    anna.dispose();
    ben.dispose();
    await server.stop();
    instruction.value = 'Finished. Press Start to run it again, for example with AirPods in or out.';
    running.value = false;
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  logEngine(log);
  final environment = Platform.environment;
  if (environment['CHECK_STEPS'] case final steps?) {
    unawaited(runSteps(steps, log, (connection, time) => levelDuring(time, connection)).then((_) => exit(0)));
  } else if (environment.containsKey('CHECK_AUTOSTART')) {
    unawaited(check().then((_) => exit(0)));
  }
  runApp(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ValueListenableBuilder(
                valueListenable: instruction,
                builder: (_, text, _) => Text(text, style: const TextStyle(fontSize: 26)),
              ),
              const SizedBox(height: 16),
              ValueListenableBuilder(
                valueListenable: running,
                builder: (_, busy, _) =>
                    FilledButton(onPressed: busy ? null : () => unawaited(check()), child: const Text('Start')),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: SingleChildScrollView(
                  reverse: true,
                  child: ValueListenableBuilder(valueListenable: lines, builder: (_, all, _) => Text(all.join('\n'))),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
