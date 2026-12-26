import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Shows the video of [stream]. Its sound plays with or without this.
class StreamView extends StatefulWidget {
  const StreamView({super.key, required this.stream, this.mirror = false});

  final MediaStream stream;
  final bool mirror;

  @override
  State<StreamView> createState() => _StreamViewState();
}

class _StreamViewState extends State<StreamView> {
  final _renderer = RTCVideoRenderer();
  late final Future<void> _ready = _renderer.initialize();
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    unawaited(_show());
  }

  @override
  void didUpdateWidget(StreamView old) {
    super.didUpdateWidget(old);
    if (old.stream.id != widget.stream.id) unawaited(_show());
  }

  Future<void> _show() async {
    await _ready;
    if (!mounted) return;
    _renderer.srcObject = widget.stream;
    setState(() => _shown = true);
  }

  @override
  void dispose() {
    unawaited(_release());
    super.dispose();
  }

  Future<void> _release() async {
    await _ready;
    _renderer.srcObject = null;
    await _renderer.dispose();
  }

  @override
  Widget build(BuildContext context) => _shown
      ? RTCVideoView(
          _renderer,
          mirror: widget.mirror,
          objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
          filterQuality: FilterQuality.medium,
        )
      : const ColoredBox(color: Colors.black);
}
