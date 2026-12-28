import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:pure_live/core/utils/hive_pref_util.dart';
import 'package:pure_live/features/settings/pages/douyin_qr_login_page.dart';
import 'package:pure_live/platforms/douyin/douyin_login_cookie.dart';
import 'package:pure_live/platforms/douyin/douyin_site.dart';
import 'package:pure_live/services/settings/settings.dart';

void main() {
  test('anonymous cookies are not a login', () {
    expect(douyinLoginCookie({'ttwid': 'a', 'msToken': 'b'}), isNull);
  });

  test('an empty session cookie is not a login', () {
    expect(douyinLoginCookie({'sessionid': '', 'ttwid': 'a'}), isNull);
  });

  test('a session cookie yields the whole cookie header', () {
    expect(douyinLoginCookie({'ttwid': 'a', 'sessionid': 'b'}), 'ttwid=a; sessionid=b');
  });

  test('sessionid_ss alone counts as a login', () {
    expect(douyinLoginCookie({'sessionid_ss': 'b'}), 'sessionid_ss=b');
  });

  test('blank cookies are left out', () {
    expect(douyinLoginCookie({'sessionid': 'b', 'empty': ''}), 'sessionid=b');
  });

  test('mergeDouyinLoginCookies combines www and live cookies preferring live values', () {
    final merged = mergeDouyinLoginCookies([
      {'ttwid': 'www-ttwid', 'sessionid': 'sess-123', 'odin_tt': 'odin-1'},
      {'ttwid': 'live-ttwid', 'msToken': 'live-ms', '__ac_nonce': 'nonce-1'},
    ]);
    expect(merged, isNotNull);
    final parsed = parseDouyinCookieHeader(merged!);
    expect(parsed['sessionid'], 'sess-123');
    expect(parsed['odin_tt'], 'odin-1');
    expect(parsed['ttwid'], 'live-ttwid');
    expect(parsed['msToken'], 'live-ms');
    expect(parsed['__ac_nonce'], 'nonce-1');
  });

  test('hasDouyinSessionCookie distinguishes guest ttwid from signed-in session', () {
    expect(hasDouyinSessionCookie(''), isFalse);
    expect(hasDouyinSessionCookie('ttwid=anon; msToken=xyz'), isFalse);
    expect(hasDouyinSessionCookie('ttwid=anon; sessionid=abc123'), isTrue);
    expect(hasDouyinSessionCookie('sessionid_ss=def456'), isTrue);
  });

  test('parseDouyinUserInfo rejects 20003 unauthenticated payload and parses valid user', () {
    expect(
      parseDouyinUserInfo({
        'status_code': 20003,
        'data': {'message': "User doesn't login", 'prompts': '请登录后进入直播间'},
      }),
      isNull,
    );

    final user = parseDouyinUserInfo({
      'status_code': 0,
      'data': {'nickname': '测试用户', 'id_str': '123456', 'display_id': 'douyin_id'},
    });
    expect(user, isNotNull);
    expect(user!.nickname, '测试用户');
    expect(user.uid, '123456');
    expect(user.displayId, 'douyin_id');
  });

  test('decodeDouyinQrDataUrl decodes valid image data URLs and rejects invalid ones', () {
    final sample = base64Encode(<int>[0x89, 0x50, 0x4E, 0x47]);
    final decoded = decodeDouyinQrDataUrl('data:image/png;base64,$sample');
    expect(decoded, equals(<int>[0x89, 0x50, 0x4E, 0x47]));

    expect(decodeDouyinQrDataUrl(null), isNull);
    expect(decodeDouyinQrDataUrl('https://example.com/qr.png'), isNull);
    expect(decodeDouyinQrDataUrl('data:text/plain;base64,$sample'), isNull);
    expect(decodeDouyinQrDataUrl('data:image/png;base64,!!!invalid!!!'), isNull);
  });

  test('DouyinSite.getRequestHeaders immediately adopts new account cookie over cached anonymous cookie', () async {
    final Directory dir = Directory.systemTemp.createTempSync('pure_live_douyin_cookie_test');
    Hive.init(dir.path);
    await HivePrefUtil.init();
    final container = ProviderContainer();
    SettingsService.to.init(container);
    addTearDown(() async {
      DouyinSite.invalidateCookieCache();
      container.dispose();
    });

    DouyinSite.invalidateCookieCache();
    // Simulate a cached anonymous cookie populated before the user signed in.
    DouyinSite.cookie = 'ttwid=anon_cached';

    SettingsService.to.cookieManager.setDouyinCookie('ttwid=live_real; sessionid=real_sess');
    final headersAfterLogin = await DouyinSite().getRequestHeaders();
    expect(headersAfterLogin['cookie'], 'ttwid=live_real; sessionid=real_sess');

    // Clearing the account cookie drops the authenticated session from cache.
    SettingsService.to.cookieManager.setDouyinCookie('');
    DouyinSite.invalidateCookieCache();
    DouyinSite.cookie = 'ttwid=anon_again';
    final headersAfterClear = await DouyinSite().getRequestHeaders();
    expect(headersAfterClear['cookie'], 'ttwid=anon_again');
  });
}
