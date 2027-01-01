import 'dart:async';
import 'dart:io';

import 'package:dpad/dpad.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/iptv/data/database.dart' as db;
import 'package:pure_live/modules/live/iptv/pages/iptv_page.dart';
import 'package:pure_live/modules/live/playback/models/live_play_args.dart';

db.Provider source(String id) => db.Provider(
  id: id,
  name: id,
  type: 'm3u',
  sortOrder: 0,
  enabled: true,
  createdAt: DateTime(2026),
  isAutoUpdate: false,
);

db.Channel channel(String name, String? group, {int order = 0, bool hidden = false}) => db.Channel(
  id: name,
  name: name,
  providerId: 'Home',
  groupTitle: group,
  streamUrl: 'udp://239.1.2.3:8000',
  streamType: 'live',
  httpHeadersJson: '{"User-Agent":"test"}',
  favorite: false,
  hidden: hidden,
  sortOrder: order,
  isAutoUpdate: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final dir = Directory.systemTemp.createTempSync('iptv_test');
    Hive.init(dir.path);
    await HivePrefUtil.init();
    final container = ProviderContainer();
    SettingsService.to.init(container);
    container.listen(fontSettingsControllerProvider, (_, _) {});
    container.listen(iptvSettingsControllerProvider, (_, _) {});
    container.listen(favoriteRoomControllerProvider, (_, _) {});
    addTearDown(() async {
      container.dispose();
      await Hive.close();
      dir.deleteSync(recursive: true);
    });
  });

  test('IPTV follows Hot by default, respects custom order and stays hidden across backup restore', () {
    final container = ProviderContainer.test();
    final menu = container.listen(sideMenuListProvider, (_, _) {});
    final app = container.read(appSettingsControllerProvider.notifier);
    expect(menu.read()[2].index, TvMenuType.iptv.value);
    app.toggleMenuVisibility('iptv', false);
    expect(menu.read().map((e) => e.index), [0, 1, 2, 3, 4, 5, 6]);
    app.importFromJson({
      'savedMenuIds': ['history', 'hot', 'favorite'],
    });
    expect(menu.read().map((e) => e.index), [6, 1, 7, 0]);
    app.moveMenuTo('iptv', 0);
    expect(menu.read().first.title, 'IPTV');
    app.toggleMenuVisibility('iptv', false);
    final backup = app.toJson();
    app.toggleMenuVisibility('iptv', true);
    expect(menu.read().last.title, 'IPTV');
    app.importFromJson(backup);
    expect(menu.read().map((e) => e.index), [6, 1, 0]);
  });

  test('only enabled sources and their visible channels in playlist order are shown', () async {
    final store = db.AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(store.close);
    await store.upsertProvider(source('Home').toCompanion(false));
    await store.upsertProvider(source('Hidden').toCompanion(false).copyWith(enabled: const Value(false)));
    await store.upsertChannels([
      channel('Second', 'News', order: 2).toCompanion(false),
      channel('Hidden', null, hidden: true).toCompanion(false),
      channel('First', 'Sports', order: 1).toCompanion(false),
    ]);
    expect((await store.watchEnabledProviders().first).map((e) => e.id), ['Home']);
    expect((await store.watchVisibleChannels('Home').first).map((e) => e.name), ['First', 'Second']);
    expect(await store.watchVisibleChannels('Hidden').first, isEmpty);
  });

  testWidgets('empty, import, group selection, playback queue and source deletion', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sources = StreamController<List<db.Provider>>();
    addTearDown(sources.close);
    LivePlayArgs? played;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: IptvPage()),
        ),
        for (final path in [AppRoutes.kIptv, AppRoutes.kIptvImport])
          GoRoute(
            path: path,
            builder: (_, _) => Scaffold(body: Text(path)),
          ),
        GoRoute(
          path: AppRoutes.kLivePlay,
          builder: (_, state) {
            played = state.extra! as LivePlayArgs;
            return const SizedBox();
          },
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          iptvSourcesProvider.overrideWith((ref) => sources.stream),
          iptvChannelsProvider.overrideWith(
            (ref, id) => Stream.value(switch (id) {
              'Home' => [
                channel('One', 'News'),
                channel('Two', ' Sports '),
                channel('Three', 'Sports'),
                channel('Four', null),
              ],
              'Other' => [channel('Five', 'News')],
              _ => <db.Channel>[],
            }),
          ),
        ],
        child: ScreenUtilPlusInit(
          designSize: TvTextScale.designSize,
          autoRebuild: false,
          child: MaterialApp.router(routerConfig: router, builder: Dpad.wrap()),
        ),
      ),
    );
    sources.add([]);
    await tester.pumpAndSettle();
    expect(find.text(i18n('iptv_load_hot')), findsOneWidget);
    for (final (title, path) in [('iptv_settings', AppRoutes.kIptv), ('iptv_import_source', AppRoutes.kIptvImport)]) {
      await tester.tap(find.text(i18n(title)));
      await tester.pumpAndSettle();
      expect(find.text(path), findsOneWidget);
      router.pop();
      await tester.pumpAndSettle();
    }
    sources.add([source('Home'), source('Other')]);
    await tester.pumpAndSettle();
    expect(find.text('Four'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String?>('Sports')));
    await tester.pumpAndSettle();
    expect(find.text('One'), findsNothing);
    expect(find.text('003'), findsOneWidget);
    await tester.tap(find.text('Three'));
    await tester.pumpAndSettle();
    expect(played?.playlist.map((room) => room.title), ['Two', 'Three']);
    expect(played?.roomId, 'Three');
    expect(played?.room?.data, 'udp://239.1.2.3:8000');
    expect(played?.room?.httpHeaders['user-agent'], 'test');
    router.pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Other'));
    await tester.pumpAndSettle();
    expect(find.text('Five'), findsOneWidget);
    sources.add([source('Home')]);
    await tester.pumpAndSettle();
    expect(find.text('Five'), findsNothing);
    expect(find.text('One'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
