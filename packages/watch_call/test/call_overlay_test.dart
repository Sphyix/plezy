import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_call/src/signaling.dart';
import 'package:watch_call/src/audio_route.dart';
import 'package:watch_call/watch_call.dart';

import 'call_controller_test.dart' show onAirPods;
import 'fakes.dart';

/// A controller that shows whatever a test puts in it.
class ShownController extends CallController {
  ShownController() : super(config: null, media: FakeMedia(), audio: FakeAudio(onAirPods));

  bool available = true;
  bool joined = false;
  AudioRoute? route;
  bool twoCameras = false;
  int joins = 0;

  @override
  AudioRoute? get audioRoute => route;
  @override
  bool get canFlipCamera => twoCameras;
  @override
  bool get isAvailable => available;
  @override
  SignalingStatus get status => SignalingStatus.connected;
  @override
  bool get inCall => joined;
  @override
  Future<void> join({bool camera = false}) async {
    joins++;
    joined = true;
    notifyListeners();
  }

  @override
  Future<void> leave() async {
    joined = false;
    notifyListeners();
  }
}

void main() {
  late ShownController controller;
  late int playerTaps;

  Future<void> pump(WidgetTester tester) async {
    controller = ShownController();
    addTearDown(controller.dispose);
    playerTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: [
            GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => playerTaps++),
            Align(
              alignment: Alignment.topLeft,
              child: Material(child: CallButton(controller: controller)),
            ),
            Positioned.fill(child: CallOverlay(controller: controller)),
          ],
        ),
      ),
    );
  }

  testWidgets('leaves the player its taps outside a call and around the panel', (tester) async {
    await pump(tester);
    await tester.tapAt(const Offset(400, 300));
    expect(playerTaps, 1);
    await tester.tap(find.byTooltip('Start call'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Waiting for others'), findsOneWidget);
    await tester.tapAt(const Offset(100, 500));
    expect(playerTaps, 2);
    await tester.tap(find.textContaining('Waiting for others'));
    expect(playerTaps, 2);
  });

  testWidgets('the panel drags to another corner, and its settings open in place', (tester) async {
    await pump(tester);
    await controller.join();
    await tester.pumpAndSettle();
    final waiting = find.textContaining('Waiting for others');
    expect(tester.getCenter(waiting).dx, greaterThan(400));
    await tester.drag(waiting, const Offset(-400, 300));
    await tester.pumpAndSettle();
    expect(tester.getCenter(waiting).dx, lessThan(400));
    expect(tester.getCenter(waiting).dy, greaterThan(300));

    await tester.tap(find.byTooltip('Call settings'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Headphones'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Headphones'));
    await tester.pumpAndSettle();
    expect(controller.audioMode, CallAudioMode.headphones);
    expect(tester.takeException(), isNull);
  });

  testWidgets('with AirPods there is no mode to choose', (tester) async {
    await pump(tester);
    controller.route = AudioRoute.choose(onAirPods);
    await controller.join();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Call settings'));
    await tester.pumpAndSettle();
    expect(find.text('Call volume'), findsOneWidget);
    expect(find.text('Headphones'), findsNothing);
  });

  testWidgets('the flip button shows only with a second camera, and the controls still fit', (tester) async {
    await pump(tester);
    await controller.join();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Flip camera'), findsNothing);
    controller.twoCameras = true;
    controller.clearError();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Flip camera'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('nothing in the call takes keyboard focus from the player', (tester) async {
    await pump(tester);
    await controller.join();
    await tester.pumpAndSettle();
    final focused = FocusManager.instance.primaryFocus;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byTooltip('Mute')));
    await tester.tap(find.byTooltip('Mute'));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, same(focused));
  });

  testWidgets('no button without a call server', (tester) async {
    await pump(tester);
    controller.available = false;
    controller.clearError();
    await tester.pump();
    expect(find.byType(IconButton), findsNothing);
  });
}
