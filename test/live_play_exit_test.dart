import 'package:flutter_test/flutter_test.dart';
import 'package:media_core/core/player_core_state.dart';
import 'package:pure_live/app/router/observers/wallpaper_route_observer.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/playback/controllers/live_play_controller.dart';
import 'package:pure_live/modules/live/playback/models/live_play_args.dart';
import 'package:pure_live/modules/live/playback/pages/live_play_page.dart';
import 'package:pure_live/modules/live/playback/states/live_play_state.dart';

class _FakeRoom extends LivePlayController {
  int beginExitCalls = 0;
  int cancelExitCalls = 0;

  @override
  LivePlayState build(LivePlayArgs args) =>
      const LivePlayState(playerState: PlayerCoreState.idle, hasStartedPlayback: true, showRoomInfo: true);

  @override
  List<LiveRoom> get channelRooms => args.playlist;

  @override
  void beginExit() {
    beginExitCalls++;
    super.beginExit();
  }

  @override
  void cancelExit() {
    cancelExitCalls++;
    super.cancelExit();
  }
}

void main() {
  const rooms = [LiveRoom(platform: 'iptv', roomId: 'one'), LiveRoom(platform: 'iptv', roomId: 'two')];
  final channels = [for (final room in rooms) LivePlayArgs.fromRoom(room, playlist: rooms)];

  Future<({GoRouter router, ProviderContainer container})> pumpApp(
    WidgetTester tester, {
    List<NavigatorObserver> observers = const <NavigatorObserver>[],
  }) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final router = GoRouter(
      observers: observers,
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('Home')),
        ),
        $livePlayRoute,
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          for (final channel in channels) livePlayControllerProvider(channel).overrideWith(_FakeRoom.new),
          danmakuSettingsControllerProvider.overrideWithValue(const DanmakuSettingsModel(hideDanmaku: true)),
        ],
        child: ScreenUtilPlusInit(
          designSize: const Size(1920, 1080),
          autoRebuild: false,
          child: MaterialApp.router(routerConfig: router),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(find.text('Home')));
    return (router: router, container: container);
  }

  testWidgets('only leaving fullscreen live playback shrinks the room toward the bottom left', (tester) async {
    await pumpApp(tester);

    final room = find.byType(LivePlayPage);
    double opacity() => tester
        .widget<FadeTransition>(find.ancestor(of: room, matching: find.byType(FadeTransition)).first)
        .opacity
        .value;
    double scale() => tester
        .widget<ScaleTransition>(find.ancestor(of: room, matching: find.byType(ScaleTransition)).first)
        .scale
        .value;

    LivePlayRoute(channels.first).push(tester.element(find.text('Home')));
    await tester.pumpAndSettle();
    final route = ModalRoute.of(tester.element(room))!;
    expect(route.settings.name, AppRoutes.kLivePlayName);
    expect(route.transitionDuration, Duration.zero);
    expect(route.reverseTransitionDuration, const Duration(milliseconds: 500));
    expect(opacity(), 1);
    expect(scale(), 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(tester.widget<LivePlayPage>(room).args, channels.last);
    expect(ModalRoute.of(tester.element(room)), same(route));
    expect(opacity(), 1);
    expect(scale(), 1);

    // The first Back only dismisses room info.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(route.isCurrent, isTrue);
    expect(opacity(), 1);
    expect(scale(), 1);

    // A queued switch would fire 60 ms into the exit and replace Home.
    final bounds = tester.getRect(room);
    void expectFrame(double fraction) {
      expect(scale(), closeTo(fraction, 0.001));
      expect(tester.getBottomLeft(room), offsetMoreOrLessEquals(bounds.bottomLeft));
      expect(
        tester.getTopRight(room),
        offsetMoreOrLessEquals(Offset.lerp(bounds.bottomLeft, bounds.topRight, fraction)!),
      );
    }

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 240));
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Home'), findsOneWidget);
    expect(opacity(), 1);
    expectFrame(0.8);

    await tester.pump(const Duration(milliseconds: 150));
    expect(opacity(), 1);
    expectFrame(0.5);

    await tester.pump(const Duration(milliseconds: 150));
    expect(opacity(), closeTo(1, 0.00001));
    expectFrame(0.2);

    await tester.pump(const Duration(milliseconds: 50));
    expect(opacity(), inExclusiveRange(0.0, 1.0));
    expectFrame(0.1);

    await tester.pump(const Duration(milliseconds: 50));
    expect(route.animation!.value, 0);
    expect(opacity(), 0);
    await tester.pumpAndSettle();
    expect(room, findsNothing);
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('channel keys arriving on the pop frame cannot replace Home during exit', (tester) async {
    await pumpApp(tester);

    LivePlayRoute(channels.first).push(tester.element(find.text('Home')));
    await tester.pumpAndSettle();

    // First Back dismisses room info; second Back starts popping.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.binding.handlePopRoute();
    // Send a channel switch key before the next frame strips route focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);

    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Home'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.byType(LivePlayPage), findsNothing);
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('re-entering the same room mid-exit cancels exit and keeps wallpaper suspended', (tester) async {
    final wallpaperStates = <bool>[];
    final observer = WallpaperRouteObserver(onSync: wallpaperStates.add);
    final (:container, router: _) = await pumpApp(tester, observers: [observer]);

    LivePlayRoute(channels.first).push(tester.element(find.text('Home')));
    await tester.pumpAndSettle();
    expect(wallpaperStates, [true]);

    final roomController = container.read(livePlayControllerProvider(channels.first).notifier) as _FakeRoom;

    // Dismiss room info and begin popping.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));

    expect(roomController.beginExitCalls, 1);
    // Wallpaper stays suspended while the outgoing room is still shrinking.
    expect(wallpaperStates, [true]);

    // Re-enter the exact same room before the 500 ms exit completes.
    LivePlayRoute(channels.first).push(tester.element(find.text('Home')));
    await tester.pump();
    expect(roomController.cancelExitCalls, greaterThanOrEqualTo(2));

    // Let the outgoing route finish unmounting; the new room remains active
    // and wallpaper must stay suspended without flickering.
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(LivePlayPage), findsOneWidget);
    expect(wallpaperStates, [true]);

    // Leaving the re-entered room restores the wallpaper once its exit finishes.
    await tester.binding.handlePopRoute(); // dismisses room info restored by cancelExit
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(wallpaperStates, [true]);

    await tester.pumpAndSettle();
    expect(find.byType(LivePlayPage), findsNothing);
    expect(wallpaperStates, [true, false]);

    // Flush the 5 s overlay auto-hide timer armed by cancelExit/showRoomInfo if still pending.
    await tester.pump(const Duration(seconds: 6));
  });
}
