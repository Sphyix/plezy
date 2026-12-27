import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStream;
import 'package:material_symbols_icons/symbols.dart';

import '../audio_route.dart';
import '../call_controller.dart';
import '../peer_link.dart';
import 'stream_view.dart';

const _surface = Color(0xF01C1C1E);
const _raised = Color(0xFF2C2C2E);
const _radius = BorderRadius.all(Radius.circular(16));
const _margin = 16.0;

/// The call, floating above the whole app: the others' video in a panel that
/// drags to any corner, and a notice when somebody starts a call.
///
/// Nothing in it takes keyboard focus, so the player's shortcuts keep working.
class CallOverlay extends StatefulWidget {
  const CallOverlay({super.key, required this.controller, this.topInset = 56, this.bottomInset = 104});

  final CallController controller;

  /// Space the panel leaves at the top and bottom for the player's controls.
  final double topInset;
  final double bottomInset;

  @override
  State<CallOverlay> createState() => _CallOverlayState();
}

class _CallOverlayState extends State<CallOverlay> {
  Alignment _corner = Alignment.topRight;

  /// The panel's offset from its corner during a drag.
  Offset _drag = Offset.zero;
  bool _dragging = false;

  /// Snaps to the corner nearest to where the drag was heading.
  void _onDragEnd(DragEndDetails details, Size area) {
    final overlay = context.findRenderObject()! as RenderBox;
    final target = overlay.globalToLocal(details.globalPosition) + details.velocity.pixelsPerSecond * 0.15;
    setState(() {
      _corner = Alignment(target.dx < area.width / 2 ? -1 : 1, target.dy < area.height / 2 ? -1 : 1);
      _drag = Offset.zero;
      _dragging = false;
    });
  }

  @override
  Widget build(BuildContext context) => ExcludeFocus(
    child: ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final controller = widget.controller;
        final caller = controller.caller;
        final showPanel = controller.inCall || controller.isJoining;
        if (!showPanel && caller == null && controller.error == null) return const SizedBox.shrink();
        return Theme(
          data: ThemeData(brightness: Brightness.dark, colorSchemeSeed: Colors.blueGrey, useMaterial3: true),
          child: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final area = constraints.biggest;
                return Stack(
                  children: [
                    if (showPanel)
                      AnimatedAlign(
                        alignment: _corner,
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOutCubic,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(_margin, widget.topInset, _margin, widget.bottomInset),
                          child: AnimatedContainer(
                            duration: _dragging ? Duration.zero : const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            transform: Matrix4.translationValues(_drag.dx, _drag.dy, 0),
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onPanStart: (_) => setState(() => _dragging = true),
                              onPanUpdate: (details) => setState(() => _drag += details.delta),
                              onPanCancel: () => setState(() {
                                _drag = Offset.zero;
                                _dragging = false;
                              }),
                              onPanEnd: (details) => _onDragEnd(details, area),
                              child: CallPanel(
                                controller: controller,
                                maxWidth: area.width - 2 * _margin,
                                maxHeight: area.height - widget.topInset - widget.bottomInset,
                              ),
                            ),
                          ),
                        ),
                      )
                    else
                      Align(
                        alignment: Alignment.topCenter,
                        child: Padding(
                          padding: EdgeInsets.only(top: widget.topInset, left: _margin, right: _margin),
                          child: caller != null
                              ? _CallerNotice(controller: controller, caller: caller)
                              : _ErrorNotice(controller: controller),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        );
      },
    ),
  );
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text, required this.actions});

  final IconData icon;
  final String text;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Material(
    color: _surface,
    elevation: 8,
    borderRadius: _radius,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 20, fill: 1),
          const SizedBox(width: 12),
          Flexible(child: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 12),
          ...actions,
        ],
      ),
    ),
  );
}

class _CallerNotice extends StatelessWidget {
  const _CallerNotice({required this.controller, required this.caller});

  final CallController controller;
  final CallPeer caller;

  @override
  Widget build(BuildContext context) => _Notice(
    icon: Symbols.call_rounded,
    text: '${_nameOf(caller)} is in a call',
    actions: [
      _RoundButton(
        icon: Symbols.call_rounded,
        label: 'Join',
        color: Colors.green,
        onPressed: () => unawaited(controller.join()),
      ),
      _RoundButton(
        icon: Symbols.videocam_rounded,
        label: 'Join with camera',
        color: Colors.green,
        onPressed: () => unawaited(controller.join(camera: true)),
      ),
      _RoundButton(icon: Symbols.close_rounded, label: 'Not now', onPressed: controller.dismissCaller),
    ],
  );
}

class _ErrorNotice extends StatelessWidget {
  const _ErrorNotice({required this.controller});

  final CallController controller;

  @override
  Widget build(BuildContext context) => _Notice(
    icon: Symbols.error_rounded,
    text: controller.error!,
    actions: [_RoundButton(icon: Symbols.close_rounded, label: 'Close', onPressed: controller.clearError)],
  );
}

/// The running call: videos, or names while no camera is on, with the
/// controls under them while the pointer is over it. On a touch screen a tap
/// hides them and brings them back.
class CallPanel extends StatefulWidget {
  const CallPanel({super.key, required this.controller, required this.maxWidth, required this.maxHeight});

  final CallController controller;
  final double maxWidth;
  final double maxHeight;

  @override
  State<CallPanel> createState() => _CallPanelState();
}

class _CallPanelState extends State<CallPanel> {
  static const _widths = [260.0, 380.0, 560.0];

  int _size = 0;
  bool _hovered = false;
  bool _tappedAway = false;
  bool _settingsOpen = false;

  static bool get _touch => switch (defaultTargetPlatform) {
    TargetPlatform.iOS || TargetPlatform.android => true,
    _ => false,
  };

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final participants = controller.participants;
    final preview = controller.cameraOn ? controller.localStream : null;
    final anyVideo = preview != null || participants.any((p) => p.cameraOn && p.stream != null);
    // Alone, the user is waiting or has something to set up.
    final showControls =
        _hovered || (_touch && !_tappedAway) || _settingsOpen || participants.isEmpty || controller.error != null;
    final width = anyVideo ? _widths[_size] : _widths.first;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: _touch ? () => setState(() => _tappedAway = !_tappedAway) : null,
        child: Material(
          color: _surface,
          elevation: 8,
          borderRadius: _radius,
          clipBehavior: Clip.antiAlias,
          child: AnimatedSize(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: width.clamp(0, widget.maxWidth.clamp(0, double.infinity)).toDouble(),
                maxHeight: widget.maxHeight.clamp(0, double.infinity).toDouble(),
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (participants.isEmpty) _Waiting(controller: controller, preview: preview),
                    for (final (index, peer) in participants.indexed)
                      if (anyVideo)
                        _VideoTile(
                          peer: peer,
                          preview: index == 0 ? preview : null,
                          mirrorPreview: controller.frontCamera,
                        )
                      else
                        _VoiceTile(peer: peer),
                    if (controller.error case final error?)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Text(error, style: const TextStyle(color: Colors.orangeAccent, fontSize: 12)),
                      ),
                    if (showControls)
                      _Controls(
                        controller: controller,
                        settingsOpen: _settingsOpen,
                        onToggleSettings: () => setState(() => _settingsOpen = !_settingsOpen),
                        onResize: anyVideo ? () => setState(() => _size = (_size + 1) % _widths.length) : null,
                      ),
                    if (_settingsOpen) _Settings(controller: controller),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Waiting extends StatelessWidget {
  const _Waiting({required this.controller, required this.preview});

  final CallController controller;
  final MediaStream? preview;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (preview case final preview?)
        AspectRatio(
          aspectRatio: 16 / 9,
          child: StreamView(stream: preview, mirror: controller.frontCamera),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Text(
          controller.isJoining ? 'Opening the microphone…' : 'Waiting for others to join the call…',
          style: const TextStyle(color: Colors.white70, fontSize: 13),
        ),
      ),
    ],
  );
}

class _VoiceTile extends StatelessWidget {
  const _VoiceTile({required this.peer});

  final CallPeer peer;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    child: Row(
      children: [
        _Avatar(peer: peer, size: 32),
        const SizedBox(width: 12),
        Expanded(child: _PeerLabel(peer: peer)),
      ],
    ),
  );
}

class _VideoTile extends StatelessWidget {
  const _VideoTile({required this.peer, required this.preview, required this.mirrorPreview});

  final CallPeer peer;

  /// This user's own camera, in the corner.
  final MediaStream? preview;
  final bool mirrorPreview;

  @override
  Widget build(BuildContext context) {
    final stream = peer.cameraOn ? peer.stream : null;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (stream != null)
            StreamView(stream: stream)
          else
            ColoredBox(
              color: _raised,
              child: Center(child: _Avatar(peer: peer, size: 56)),
            ),
          if (preview case final preview?)
            Align(
              alignment: Alignment.bottomRight,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: FractionallySizedBox(
                  widthFactor: 0.28,
                  heightFactor: 0.28,
                  child: ClipRRect(
                    borderRadius: const BorderRadius.all(Radius.circular(8)),
                    child: StreamView(stream: preview, mirror: mirrorPreview),
                  ),
                ),
              ),
            ),
          Align(
            alignment: Alignment.bottomLeft,
            child: Container(
              margin: const EdgeInsets.all(8),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              constraints: const BoxConstraints(maxWidth: 170),
              decoration: const BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.all(Radius.circular(8)),
              ),
              child: _PeerLabel(peer: peer, compact: true),
            ),
          ),
        ],
      ),
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.peer, required this.size});

  final CallPeer peer;
  final double size;

  @override
  Widget build(BuildContext context) => CircleAvatar(
    radius: size / 2,
    backgroundColor: Colors.blueGrey,
    child: Text(
      _nameOf(peer).characters.first.toUpperCase(),
      style: TextStyle(color: Colors.white, fontSize: size * 0.42, fontWeight: FontWeight.w600),
    ),
  );
}

class _PeerLabel extends StatelessWidget {
  const _PeerLabel({required this.peer, this.compact = false});

  final CallPeer peer;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final status = switch (peer.status) {
      LinkStatus.connecting => 'connecting…',
      LinkStatus.reconnecting => 'reconnecting…',
      LinkStatus.connected => null,
    };
    return Row(
      mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
      children: [
        Flexible(
          child: Text(
            [_nameOf(peer), ?status].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: Colors.white, fontSize: compact ? 12 : 14),
          ),
        ),
        if (!peer.micOn) ...[
          const SizedBox(width: 6),
          Icon(
            Symbols.mic_off_rounded,
            size: compact ? 14 : 18,
            fill: 1,
            color: Colors.redAccent,
            semanticLabel: 'muted',
          ),
        ],
      ],
    );
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.controller,
    required this.settingsOpen,
    required this.onToggleSettings,
    required this.onResize,
  });

  final CallController controller;
  final bool settingsOpen;
  final VoidCallback onToggleSettings;
  final VoidCallback? onResize;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(8),
    // A phone's bigger buttons don't fit in one row of the small panel.
    child: Wrap(
      alignment: WrapAlignment.center,
      children: [
        _RoundButton(
          icon: controller.micOn ? Symbols.mic_rounded : Symbols.mic_off_rounded,
          label: controller.micOn ? 'Mute' : 'Unmute',
          color: controller.micOn ? null : Colors.redAccent,
          onPressed: controller.inCall ? () => controller.setMic(!controller.micOn) : null,
        ),
        _RoundButton(
          icon: controller.cameraOn ? Symbols.videocam_rounded : Symbols.videocam_off_rounded,
          label: controller.cameraOn ? 'Turn camera off' : 'Turn camera on',
          onPressed: controller.inCall && !controller.cameraBusy
              ? () => unawaited(controller.setCamera(!controller.cameraOn))
              : null,
        ),
        if (controller.canFlipCamera)
          _RoundButton(
            icon: Symbols.flip_camera_ios_rounded,
            label: 'Flip camera',
            onPressed: controller.cameraBusy ? null : () => unawaited(controller.flipCamera()),
          ),
        _RoundButton(
          icon: Symbols.tune_rounded,
          label: 'Call settings',
          color: settingsOpen ? Colors.blueGrey : null,
          onPressed: onToggleSettings,
        ),
        if (onResize != null)
          _RoundButton(icon: Symbols.aspect_ratio_rounded, label: 'Change size', onPressed: onResize),
        _RoundButton(
          icon: Symbols.call_end_rounded,
          label: 'Leave call',
          color: Colors.red,
          onPressed: () => unawaited(controller.leave()),
        ),
      ],
    ),
  );
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({required this.icon, required this.label, required this.onPressed, this.color});

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 3),
    child: IconButton(
      tooltip: label,
      onPressed: onPressed,
      iconSize: 20,
      style: IconButton.styleFrom(backgroundColor: color ?? _raised, foregroundColor: Colors.white),
      icon: Icon(icon, fill: 1),
    ),
  );
}

/// Expands inside the panel: a menu would be a route, and cover the player.
class _Settings extends StatelessWidget {
  const _Settings({required this.controller});

  final CallController controller;

  @override
  Widget build(BuildContext context) {
    final route = controller.audioRoute;
    final automaticMode = switch (route?.headphones) {
      true when controller.audioMode == CallAudioMode.automatic => 'Automatic (headphones)',
      false when controller.audioMode == CallAudioMode.automatic => 'Automatic (speakers)',
      _ => 'Automatic',
    };
    final automaticMicrophone = controller.microphoneUid == null && route?.microphone != null
        ? 'Automatic (${route!.microphone!.name})'
        : 'Automatic';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Heading('Call volume'),
          Slider(value: controller.volume, max: 2, onChanged: controller.setVolume),
          if (!(route?.bluetooth ?? false)) ...[
            const _Heading('I’m listening on'),
            for (final (mode, label) in [
              (CallAudioMode.automatic, automaticMode),
              (CallAudioMode.headphones, 'Headphones'),
              (CallAudioMode.speakers, 'Speakers (cancels echo)'),
            ])
              _Choice(label: label, selected: controller.audioMode == mode, onTap: () => controller.setAudioMode(mode)),
          ],
          if (controller.microphones.isNotEmpty) ...[
            const _Heading('Microphone'),
            _Choice(
              label: automaticMicrophone,
              selected: controller.microphoneUid == null,
              onTap: () => controller.setMicrophone(null),
            ),
            for (final device in controller.microphones)
              _Choice(
                label: device.name,
                selected: controller.microphoneUid == device.uid,
                onTap: () => controller.setMicrophone(device.uid),
              ),
          ],
        ],
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
    child: Text(text, style: const TextStyle(color: Colors.white60, fontSize: 12)),
  );
}

class _Choice extends StatelessWidget {
  const _Choice({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
            ),
            if (selected) const Icon(Symbols.check_rounded, size: 16),
          ],
        ),
      ),
    ),
  );
}

String _nameOf(CallPeer peer) => peer.name.trim().isEmpty ? 'Guest' : peer.name.trim();
