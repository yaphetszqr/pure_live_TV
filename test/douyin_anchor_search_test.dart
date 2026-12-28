import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/models/index.dart';
import 'package:pure_live/platforms/douyin/douyin_search.dart';
import 'package:pure_live/platforms/douyin/douyin_web_search.dart';

void main() {
  LiveRoom room(String id, String nick, {LiveStatus status = LiveStatus.live}) =>
      LiveRoom(roomId: id, nick: nick, avatar: 'a$id', liveStatus: status);

  test('maps a room onto its streamer', () {
    final anchors = DouyinSearch.anchorsFromRooms([room('1', 'alice')]);
    expect(anchors.single.roomId, '1');
    expect(anchors.single.userName, 'alice');
    expect(anchors.single.avatar, 'a1');
    expect(anchors.single.liveStatus, isTrue);
  });

  test('keeps one entry per room', () {
    expect(DouyinSearch.anchorsFromRooms([room('1', 'alice'), room('1', 'alice'), room('2', 'bob')]).length, 2);
  });

  test('drops rooms without a streamer name', () {
    expect(DouyinSearch.anchorsFromRooms([room('1', '')]), isEmpty);
  });

  test('reports a room that is not live', () {
    expect(DouyinSearch.anchorsFromRooms([room('1', 'alice', status: LiveStatus.offline)]).single.liveStatus, isFalse);
  });

  test('buildSignedSearchUrl appends a_bogus and preserves cookie msToken', () {
    final url = DouyinSearch.buildSignedSearchUrl(
      'https://www.douyin.com/aweme/v1/web/live/search/',
      {'keyword': '王者', 'aid': '6383'},
      cookie: 'sessionid=s1; msToken=real_session_ms_token_xyz; ttwid=t1',
    );
    final uri = Uri.parse(url);
    expect(uri.queryParameters['msToken'], 'real_session_ms_token_xyz');
    expect(uri.queryParameters['a_bogus'], isNotNull);
    expect(uri.queryParameters['a_bogus']!.length, greaterThan(20));
    expect(uri.queryParameters['browser_version'], '134.0.0.0');
  });

  test('parseSearchResponseText decodes both plain JSON and chunk-framed streams', () {
    final single = DouyinSearch.parseSearchResponseText('{"status_code":0,"data":[{"id":1}]}');
    expect(single.length, 1);
    expect(single.first['status_code'], 0);

    final chunked = DouyinSearch.parseSearchResponseText(
      '33d\r\n{"status_code":0,"data":[{"id":1}]}\r\n1f\r\n{"status_code":0,"data":[{"id":2}]}\r\n0\r\n\r\n',
    );
    expect(chunked.length, 2);
    expect((chunked[0]['data'] as List).first['id'], 1);
    expect((chunked[1]['data'] as List).first['id'], 2);
  });

  test('anchorsFromUserPayload extracts live and offline streamers including unique_id/short_id', () {
    final anchors = DouyinSearch.anchorsFromUserPayload([
      {
        'user_info': {
          'nickname': '在播主播',
          'avatar_thumb': {
            'url_list': ['https://img.test/live.jpg'],
          },
          'room_id_str': '7456789012345678901',
          'room_data': jsonEncode({
            'id_str': '7456789012345678901',
            'status': 2,
            'owner': {'web_rid': '56941340704', 'nickname': '在播主播'},
          }),
        },
      },
      {
        'user_info': {
          'nickname': '未开播但有房间号',
          'web_rid': '12345678',
          'room_id_str': '0',
          'room_data': jsonEncode({'status': 4, 'web_rid': '12345678'}),
          'avatar_thumb': {
            'url_list': ['https://img.test/off.jpg'],
          },
        },
      },
      {
        // Offline streamer identified by Douyin unique_id handle.
        'user_info': {
          'nickname': '小孩曾卓君',
          'unique_id': 'xiaohaizzj',
          'short_id': '99887766',
          'room_id_str': '0',
          'avatar_thumb': {
            'url_list': ['https://img.test/xh.jpg'],
          },
        },
      },
      {
        // Offline streamer without custom unique_id falls back to short_id.
        'user_info': {
          'nickname': '短号主播',
          'unique_id': '',
          'short_id': '44556677',
          'room_id_str': '0',
        },
      },
      {
        // Entry with no openable id at all -> skipped.
        'user_info': {
          'nickname': '无ID用户',
          'room_id_str': '0',
        },
      },
    ]);

    expect(anchors.length, 4);
    expect(anchors[0].roomId, '56941340704');
    expect(anchors[0].userName, '在播主播');
    expect(anchors[0].liveStatus, isTrue);
    expect(anchors[0].avatar, 'https://img.test/live.jpg');

    expect(anchors[1].roomId, '12345678');
    expect(anchors[1].userName, '未开播但有房间号');
    expect(anchors[1].liveStatus, isFalse);

    expect(anchors[2].roomId, 'xiaohaizzj');
    expect(anchors[2].userName, '小孩曾卓君');
    expect(anchors[2].liveStatus, isFalse);
    expect(anchors[2].avatar, 'https://img.test/xh.jpg');

    expect(anchors[3].roomId, '44556677');
    expect(anchors[3].userName, '短号主播');
    expect(anchors[3].liveStatus, isFalse);
  });

  test('parseSearchPayloadForTesting reads lives.author fallback and nested room.status', () {
    final rooms = DouyinSearch.parseSearchPayloadForTesting([
      {
        'type': 1,
        'lives': {
          'author': {
            'nickname': '主播A',
            'web_rid': '88990011',
            'avatar_thumb': {
              'url_list': ['https://img.test/a.jpg'],
            },
          },
          'rawdata': jsonEncode({
            'room': {
              'id_str': '7456789012345678901',
              'title': '巅峰赛冲分',
              'status': 2,
            },
          }),
        },
      },
    ]);

    expect(rooms.length, 1);
    expect(rooms.single.roomId, '88990011');
    expect(rooms.single.nick, '主播A');
    expect(rooms.single.title, '巅峰赛冲分');
    expect(rooms.single.status, isTrue);
    expect(rooms.single.avatar, 'https://img.test/a.jpg');
  });

  group('DouyinWebSearch helpers & integration', () {
    tearDown(() {
      DouyinSearch.webSearchExecutor = null;
    });

    test('identifies search API URLs and blocks live media streams', () {
      expect(DouyinWebSearch.isSearchCaptureUrl('https://www.douyin.com/aweme/v1/web/live/search/?keyword=a'), isTrue);
      expect(
        DouyinWebSearch.isSearchCaptureUrl('https://www.douyin.com/aweme/v1/web/discover/search/?keyword=a'),
        isTrue,
      );
      expect(DouyinWebSearch.isSearchCaptureUrl('https://www.douyin.com/aweme/v1/web/aweme/detail/'), isFalse);

      expect(DouyinWebSearch.shouldBlockMediaRequest(Uri.parse('https://pull-flv-l26.douyincdn.com/stage/s.flv')), isTrue);
      expect(DouyinWebSearch.shouldBlockMediaRequest(Uri.parse('https://example.com/live/index.m3u8')), isTrue);
      expect(
        DouyinWebSearch.shouldBlockMediaRequest(Uri.parse('https://www.douyin.com/aweme/v1/web/live/search/?a=1')),
        isFalse,
      );
    });

    test('detects verification / captcha gates without false positives', () {
      expect(
        DouyinWebSearch.isVerificationGate(
          url: 'https://verify.snssdk.com/verifycenter',
          title: '验证',
          bodyText: '',
        ),
        isTrue,
      );
      expect(
        DouyinWebSearch.isVerificationGate(
          url: 'https://www.douyin.com/search/test?type=live',
          title: '搜索',
          bodyText: '请完成下列验证后继续',
        ),
        isTrue,
      );
      expect(
        DouyinWebSearch.isVerificationGate(
          url: 'https://www.douyin.com/search/test?type=live',
          title: '小孩 - 抖音搜索',
          bodyText: '综合 视频 用户 直播',
        ),
        isFalse,
      );
    });

    test('searchAnchors queries webview user search first and sorts live before offline', () async {
      final calls = <String>[];
      DouyinSearch.webSearchExecutor = ({
        required String keyword,
        required String type,
        required int page,
        required String cookie,
      }) async {
        calls.add('$type:$page:$keyword');
        return DouyinWebSearchResult(
          captures: [
            DouyinWebCapture(
              kind: 'xhr',
              url: 'https://www.douyin.com/aweme/v1/web/discover/search/?keyword=$keyword',
              status: 200,
              text: jsonEncode({
                'status_code': 0,
                'user_list': [
                  {
                    'user_info': {
                      'nickname': '小孩曾卓君',
                      'unique_id': 'xiaohai_handle',
                      'room_id_str': '0',
                      'avatar_thumb': {
                        'url_list': ['https://img.test/off.jpg'],
                      },
                    },
                  },
                  {
                    'user_info': {
                      'nickname': '在线主播',
                      'room_id_str': '7456789012345678901',
                      'room_data': jsonEncode({
                        'id_str': '7456789012345678901',
                        'status': 2,
                        'owner': {'web_rid': '100001', 'nickname': '在线主播'},
                      }),
                    },
                  },
                ],
              }),
            ),
          ],
        );
      };

      final anchors = await DouyinSearch.searchAnchors('小孩曾卓君');
      expect(calls, ['user:1:小孩曾卓君']);
      expect(anchors.length, 2);
      expect(anchors[0].roomId, '100001');
      expect(anchors[0].userName, '在线主播');
      expect(anchors[0].liveStatus, isTrue);
      expect(anchors[1].roomId, 'xiaohai_handle');
      expect(anchors[1].userName, '小孩曾卓君');
      expect(anchors[1].liveStatus, isFalse);
    });

    test('searchAnchors falls back to webview general search when user search returns empty', () async {
      final calls = <String>[];
      DouyinSearch.webSearchExecutor = ({
        required String keyword,
        required String type,
        required int page,
        required String cookie,
      }) async {
        calls.add('$type:$page:$keyword');
        if (type == 'user') {
          return DouyinWebSearchResult(
            captures: [
              DouyinWebCapture(
                kind: 'xhr',
                url: 'https://www.douyin.com/aweme/v1/web/discover/search/?keyword=$keyword',
                status: 200,
                text: jsonEncode({'status_code': 0, 'user_list': []}),
              ),
            ],
          );
        }
        return DouyinWebSearchResult(
          captures: [
            DouyinWebCapture(
              kind: 'fetch',
              url: 'https://www.douyin.com/aweme/v1/web/general/search/stream/?keyword=$keyword',
              status: 200,
              text:
                  '2a\r\n'
                  '${jsonEncode({
                    'status_code': 0,
                    'data': [
                      {
                        'aweme_info': {
                          'author': {
                            'nickname': '其他路人',
                            'unique_id': 'other_user',
                            'room_id_str': '0',
                          },
                        },
                      },
                      {
                        'aweme_info': {
                          'author': {
                            'nickname': '小孩曾卓君',
                            'unique_id': 'xiaohaizzj',
                            'room_id_str': '0',
                            'avatar_thumb': {
                              'url_list': ['https://img.test/xh.jpg'],
                            },
                          },
                        },
                      },
                    ],
                  })}\r\n0\r\n\r\n',
            ),
          ],
        );
      };

      final anchors = await DouyinSearch.searchAnchors('小孩曾');
      expect(calls, ['user:1:小孩曾', 'general:1:小孩曾']);
      expect(anchors.length, 2);
      // Author whose nickname directly contains the keyword is ranked first.
      expect(anchors[0].roomId, 'xiaohaizzj');
      expect(anchors[0].userName, '小孩曾卓君');
      expect(anchors[0].avatar, 'https://img.test/xh.jpg');
      expect(anchors[1].roomId, 'other_user');
    });

    test('parseWebSearchResult falls back to DOM live cards when API capture is empty', () {
      final parsed = DouyinSearch.parseWebSearchResult(
        const DouyinWebSearchResult(
          domCards: [
            {
              'web_rid': '99887766',
              'title': '街霸6排位赛',
              'nickname': '小孩曾卓君',
              'cover': 'https://img.test/cover.jpg',
              'avatar': 'https://img.test/avatar.jpg',
            },
          ],
        ),
      );
      expect(parsed.rooms.length, 1);
      expect(parsed.rooms.single.roomId, '99887766');
      expect(parsed.rooms.single.nick, '小孩曾卓君');
      expect(parsed.anchors.length, 1);
      expect(parsed.anchors.single.roomId, '99887766');
    });

    test('searchAnchors propagates loginRequired and verificationRequired cleanly', () async {
      DouyinSearch.webSearchExecutor = ({
        required String keyword,
        required String type,
        required int page,
        required String cookie,
      }) async => DouyinWebSearchResult(
        captures: [
          DouyinWebCapture(
            kind: 'fetch',
            url: 'https://www.douyin.com/aweme/v1/web/live/search/',
            status: 200,
            text: jsonEncode({'status_code': 2483, 'status_msg': '请先登录'}),
          ),
        ],
      );
      await expectLater(DouyinSearch.searchAnchors('小孩'), throwsA(isA<DouyinSearchLoginRequired>()));

      DouyinSearch.webSearchExecutor = ({
        required String keyword,
        required String type,
        required int page,
        required String cookie,
      }) async => const DouyinWebSearchResult(verificationRequired: true);
      await expectLater(DouyinSearch.searchAnchors('小孩'), throwsA(isA<DouyinSearchVerificationRequired>()));

      // Douyin JSON search_nil_info verify_check must stop immediately without
      // issuing a redundant fallback request.
      final verifyCalls = <String>[];
      DouyinSearch.webSearchExecutor = ({
        required String keyword,
        required String type,
        required int page,
        required String cookie,
      }) async {
        verifyCalls.add(type);
        return DouyinWebSearchResult(
          captures: [
            DouyinWebCapture(
              kind: 'xhr',
              url: 'https://www.douyin.com/aweme/v1/web/discover/search/',
              status: 200,
              text: jsonEncode({
                'status_code': 0,
                'user_list': [],
                'search_nil_info': {
                  'search_nil_type': 'verify_check',
                  'search_nil_item': 'verify_check',
                },
              }),
            ),
          ],
        );
      };
      await expectLater(DouyinSearch.searchAnchors('小孩曾'), throwsA(isA<DouyinSearchVerificationRequired>()));
      expect(verifyCalls, ['user']);
    });
  });
}
