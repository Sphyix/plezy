import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../call_controller.dart';
import '../signaling.dart';

/// Starts, joins or leaves the room's call. Takes no space while there is
/// nothing to call.
class CallButton extends StatelessWidget {
  const CallButton({super.key, required this.controller, this.color, this.padding = EdgeInsets.zero});

  final CallController controller;
  final Color? color;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      if (!controller.isAvailable) return const SizedBox.shrink();
      final active = controller.inCall || controller.isJoining;
      final reachable = controller.status == SignalingStatus.connected;
      final label = active
          ? 'Leave call'
          : !reachable
          ? 'Connecting to the call server…'
          : controller.participants.isEmpty
          ? 'Start call'
          : 'Join call';
      return Padding(
        padding: padding,
        child: IconButton(
          tooltip: label,
          color: active ? Colors.redAccent : color,
          onPressed: active
              ? () => unawaited(controller.leave())
              : reachable
              ? () => unawaited(controller.join())
              : null,
          icon: Icon(active ? Symbols.call_end_rounded : Symbols.call_rounded, fill: 1),
        ),
      );
    },
  );
}
