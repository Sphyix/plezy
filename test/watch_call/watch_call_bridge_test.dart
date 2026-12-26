import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/watch_call/watch_call_bridge.dart';
import 'package:plezy/watch_together/providers/watch_together_provider.dart';
import 'package:provider/provider.dart';
import 'package:watch_call/watch_call.dart';

import '../test_helpers/watch_room_harness.dart';

/// Records the rooms Plezy puts the call in.
class _RecordingCall extends CallController {
  _RecordingCall() : super(config: null);

  final rooms = <CallRoom?>[];

  @override
  void setRoom(CallRoom? room) {
    if (rooms.isEmpty || rooms.last != room) rooms.add(room);
    super.setRoom(room);
  }
}

void main() {
  testWidgets('the call follows Watch Together in and out of the room', (tester) async {
    final world = WatchRoomHarness(tester);
    final host = world.host();
    final guest = world.guest();
    final call = _RecordingCall();
    await tester.pumpWidget(
      ChangeNotifierProvider<WatchTogetherProvider>.value(
        value: host,
        child: MultiProvider(
          providers: [watchCallProvider(create: () => call)],
          child: const MaterialApp(
            home: Stack(children: [Positioned.fill(child: WatchCallOverlay())]),
          ),
        ),
      ),
    );
    expect(call.rooms, [null]);

    await world.together(host, [guest]);
    await tester.pump();
    expect(call.rooms, [null, CallRoom(key: '${host.relayScope}:${host.roomCode}', name: 'Anna')]);
    // Both sides must meet in the same room.
    expect(callRoomOf(guest)!.key, call.rooms.last!.key);

    host.leave();
    await world.until(() => call.rooms.last == null, 'the call left the room');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await world.close();
  });

  testWidgets('without the provider the button is nothing', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: WatchCallButton()));
    expect(find.byType(IconButton), findsNothing);
  });
}
