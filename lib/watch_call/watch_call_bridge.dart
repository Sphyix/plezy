import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:watch_call/watch_call.dart';

import '../utils/platform_detector.dart';
import '../watch_together/providers/watch_together_provider.dart';

/// Everything Plezy knows about calls. The feature itself lives in
/// `packages/watch_call`, which knows nothing about Plezy.

/// Keeps the call in the same room as Watch Together. Goes below
/// [WatchTogetherProvider].
ChangeNotifierProxyProvider<WatchTogetherProvider, CallController> watchCallProvider({
  CallController Function()? create,
}) => ChangeNotifierProxyProvider<WatchTogetherProvider, CallController>(
  create: (_) => create?.call() ?? CallController(config: _supportsCalls ? WatchCallConfig.fromEnvironment() : null),
  update: (_, party, call) => call!..setRoom(callRoomOf(party)),
);

bool get _supportsCalls => PlatformDetector.isDesktopOS() || (Platform.isIOS && !PlatformDetector.isAppleTV());

/// The room to call in, or null outside one. A room code is only unique on its
/// relay.
CallRoom? callRoomOf(WatchTogetherProvider party) {
  final code = party.roomCode;
  if (code == null) return null;
  final name = party.participants.where((p) => p.peerId == party.myPeerId).firstOrNull?.name;
  return CallRoom(key: '${party.relayScope}:$code', name: name ?? '');
}

/// The call button, or nothing where calls aren't available.
class WatchCallButton extends StatelessWidget {
  const WatchCallButton({super.key, this.color, this.padding = EdgeInsets.zero});

  final Color? color;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final call = context.read<CallController?>();
    if (call == null) return const SizedBox.shrink();
    return CallButton(controller: call, color: color, padding: padding);
  }
}

/// The call itself, above every screen.
class WatchCallOverlay extends StatelessWidget {
  const WatchCallOverlay({super.key});

  @override
  Widget build(BuildContext context) => CallOverlay(controller: context.read<CallController>());
}
