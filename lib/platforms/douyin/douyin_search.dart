import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:pure_live/core/common/index.dart';
import 'package:pure_live/core/i18n/locale_helper.dart';
import 'package:pure_live/core/models/index.dart';
import 'package:pure_live/platforms/douyin/abogus.dart';
import 'package:pure_live/platforms/douyin/douyin_audience.dart';
import 'package:pure_live/platforms/douyin/douyin_login_cookie.dart';
import 'package:pure_live/platforms/douyin/douyin_request_params.dart';
import 'package:pure_live/platforms/douyin/douyin_site.dart';
import 'package:pure_live/platforms/douyin/douyin_utils.dart';
import 'package:pure_live/platforms/douyin/douyin_web_search.dart';
import 'package:pure_live/platforms/sites.dart';
import 'package:pure_live/services/settings/settings.dart';

/// Douyin refused the search until the user signs in.
class DouyinSearchLoginRequired implements Exception {
  const DouyinSearchLoginRequired();

  @override
  String toString() => i18n('douyin_search_login_required');
}

/// Douyin gated the search page behind a CAPTCHA / security verification step.
class DouyinSearchVerificationRequired implements Exception {
  const DouyinSearchVerificationRequired();

  @override
  String toString() => i18n('douyin_search_verification_required');
}

typedef DouyinWebSearchExecutor = Future<DouyinWebSearchResult> Function({
  required String keyword,
  required String type,
  required int page,
  required String cookie,
});

class DouyinSearch {
  static const String host = 'https://live.douyin.com';
  static const String userAgent = DouyinRequestParams.kDefaultUserAgent;

  static const Map<String, dynamic> defaultHeaders = {
    'User-Agent': userAgent,
    'Accept': 'application/json, text/plain, */*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
  };

  static String _cookie = '';
  static Future<String>? _cookieRequest;
  static String _configuredCookieSnapshot = '';

  /// Injectable hook for unit testing the headless WebView search flow.
  @visibleForTesting
  static DouyinWebSearchExecutor? webSearchExecutor;

  static bool get _canUseWebSearch => webSearchExecutor != null || DouyinWebSearch.isSupported;

  static String _readConfiguredCookieSafe() {
    try {
      return SettingsService.to.cookieManager.douyinCookie.v.trim();
    } catch (_) {
      return '';
    }
  }

  static void _logInfo(String message) {
    try {
      CoreLog.i(message);
    } catch (_) {}
  }

  static void _logWarn(String message) {
    try {
      CoreLog.w(message);
    } catch (_) {}
  }

  static Future<DouyinWebSearchResult> _runWebSearch({
    required String keyword,
    required String type,
    required int page,
  }) {
    final cookie = _readConfiguredCookieSafe();
    final executor = webSearchExecutor;
    if (executor != null) {
      return executor(keyword: keyword, type: type, page: page, cookie: cookie);
    }
    return DouyinWebSearch.search(keyword: keyword, type: type, page: page, cookie: cookie);
  }

  /// Parses rooms and anchors observed by [DouyinWebSearch] (both captured
  /// API responses and passive DOM fallback cards).
  @visibleForTesting
  static ({
    List<LiveRoom> rooms,
    List<LiveAnchorItem> anchors,
    List<LiveAnchorItem> authorAnchors,
    int framesCount,
    int? lastStatus,
    int rawDataCount,
    int rawUserCount,
    bool loginRequired,
    bool verificationRequired,
    String emptyDiag,
  }) parseWebSearchResult(DouyinWebSearchResult result, {String keyword = ''}) {
    final rooms = <LiveRoom>[];
    final anchors = <LiveAnchorItem>[];
    final authorAnchors = <LiveAnchorItem>[];
    final seenRooms = <String>{};
    final seenAnchors = <String>{};
    final seenAuthors = <String>{};
    int framesCount = 0;
    int? lastStatus;
    int rawDataCount = 0;
    int rawUserCount = 0;
    bool loginRequired = false;
    bool apiVerificationRequired = false;
    String emptyDiag = '';

    void addRoom(LiveRoom room) {
      if (room.roomId.isEmpty) return;
      if (seenRooms.add(room.roomId)) {
        rooms.add(room);
      }
    }

    void addAnchor(LiveAnchorItem anchor) {
      if (anchor.roomId.isEmpty || anchor.userName.isEmpty) return;
      if (seenAnchors.add(anchor.roomId)) {
        anchors.add(anchor);
      }
    }

    void addAuthorAnchor(LiveAnchorItem anchor) {
      if (anchor.roomId.isEmpty || anchor.userName.isEmpty) return;
      if (seenAuthors.add(anchor.roomId)) {
        authorAnchors.add(anchor);
      }
    }

    for (final capture in result.captures) {
      final frames = parseSearchResponseText(capture.text);
      framesCount += frames.length;
      for (final frame in frames) {
        final rawStatus = frame['status_code'];
        if (rawStatus is num) {
          lastStatus = rawStatus.toInt();
        }
        if (lastStatus == loginRequiredStatusCode) {
          loginRequired = true;
          continue;
        }
        if (frame['status_code'] != 0) continue;

        final data = frame['data'];
        if (data is List) {
          rawDataCount += data.length;
          for (final room in _extractSearchVideos(data)) {
            addRoom(room);
          }
          for (final item in data) {
            final itemMap = _asMap(item);
            if (itemMap == null) continue;
            final nestedUsers = itemMap['user_list'];
            if (nestedUsers is List) {
              rawUserCount += nestedUsers.length;
              for (final anchor in anchorsFromUserPayload(nestedUsers)) {
                addAnchor(anchor);
              }
            }
            if (itemMap['user_info'] is Map) {
              rawUserCount += 1;
              for (final anchor in anchorsFromUserPayload([itemMap])) {
                addAnchor(anchor);
              }
            }
            final awemeInfo = _asMap(itemMap['aweme_info']);
            final author = _asMap(awemeInfo?['author']);
            if (author != null) {
              for (final anchor in anchorsFromUserPayload([author])) {
                addAuthorAnchor(anchor);
              }
            }
          }
        }

        final userList = frame['user_list'];
        if (userList is List) {
          rawUserCount += userList.length;
          for (final anchor in anchorsFromUserPayload(userList)) {
            addAnchor(anchor);
          }
        }

        final nilInfo = _asMap(frame['search_nil_info']) ?? _asMap(frame['nil_info']);
        if (nilInfo != null) {
          final nilType = (nilInfo['search_nil_type'] ?? '').toString().toLowerCase();
          final nilItem = (nilInfo['search_nil_item'] ?? '').toString().toLowerCase();
          if (nilType.contains('verify') ||
              nilType.contains('captcha') ||
              nilItem.contains('verify') ||
              nilItem.contains('captcha')) {
            apiVerificationRequired = true;
          }
        }

        if (rawDataCount == 0 && rawUserCount == 0 && emptyDiag.isEmpty) {
          final keys = frame.keys.take(12).join(',');
          final msg = frame['status_msg']?.toString() ?? '';
          final qc = frame['qc']?.toString() ?? '';
          final nilStr = nilInfo != null ? 'nil=$nilInfo' : '';
          emptyDiag = 'keys=[$keys] msg="$msg" qc="$qc" $nilStr'.trim();
        }
      }
    }

    for (final anchor in anchorsFromRooms(rooms)) {
      addAnchor(anchor);
    }

    // Prioritize video authors whose nickname directly matches the keyword.
    if (authorAnchors.length > 1 && keyword.trim().isNotEmpty) {
      final lowerKw = keyword.trim().toLowerCase();
      final matched = <LiveAnchorItem>[];
      final rest = <LiveAnchorItem>[];
      for (final a in authorAnchors) {
        if (a.userName.toLowerCase().contains(lowerKw)) {
          matched.add(a);
        } else {
          rest.add(a);
        }
      }
      authorAnchors
        ..clear()
        ..addAll(matched)
        ..addAll(rest);
    }

    if (rooms.isEmpty && result.domCards.isNotEmpty) {
      for (final card in result.domCards) {
        final rid = _firstNonEmpty([card['web_rid'], card['room_id']]);
        final title = _firstNonEmpty([card['title'], card['nickname']]);
        final nick = _firstNonEmpty([card['nickname'], title]);
        if (rid.isEmpty || nick.isEmpty) continue;
        final avatar = _firstNonEmpty([card['avatar'], card['cover']]);
        final cover = _firstNonEmpty([card['cover'], avatar]);
        final room = LiveRoom(
          roomId: rid,
          title: title,
          cover: cover,
          nick: nick,
          avatar: avatar,
          platform: Sites.douyinSite,
          area: '',
          status: true,
          liveStatus: LiveStatus.live,
          link: 'https://live.douyin.com/$rid',
        );
        addRoom(room);
      }
      for (final anchor in anchorsFromRooms(rooms)) {
        addAnchor(anchor);
      }
    }

    return (
      rooms: rooms,
      anchors: anchors,
      authorAnchors: authorAnchors,
      framesCount: framesCount,
      lastStatus: lastStatus,
      rawDataCount: rawDataCount,
      rawUserCount: rawUserCount,
      loginRequired: loginRequired,
      verificationRequired: result.verificationRequired || apiVerificationRequired,
      emptyDiag: emptyDiag,
    );
  }

  static Future<String> _getCookie() async {
    // Read the setting before any cache: an anonymous cookie fetched earlier
    // must not hide an account the user has just signed in with.
    final configuredCookie = SettingsService.to.cookieManager.douyinCookie.v.trim();

    if (configuredCookie.isNotEmpty) {
      _configuredCookieSnapshot = configuredCookie;
      _cookie = configuredCookie;
      return _cookie;
    }

    // A user may clear or replace the account cookie while the process stays
    // alive. Do not keep searching with the old authenticated session.
    if (_configuredCookieSnapshot.isNotEmpty) {
      _configuredCookieSnapshot = '';
      _cookie = '';
    }

    if (_cookie.isNotEmpty) {
      return _cookie;
    }

    try {
      final cookie = await (_cookieRequest ??= _fetchCookie());
      _cookieRequest = null;

      if (cookie.isNotEmpty) {
        _cookie = cookie;
      }

      return _cookie;
    } catch (e) {
      _cookieRequest = null;
      CoreLog.error(e);
      return '';
    }
  }

  static Future<String> _fetchCookie() async {
    try {
      final response = await HttpClient.instance.get(
        host,
        queryParameters: const {'from_nav': '1'},
        header: defaultHeaders,
      );

      final setCookieValues = response.headers.map['set-cookie'] ?? const <String>[];

      final cookies = <String>[];

      for (final value in setCookieValues) {
        final cookie = value.split(';').first.trim();

        if (cookie.startsWith('ttwid=') || cookie.startsWith('UIFID_TEMP=')) {
          cookies.add(cookie);
        }
      }

      return cookies.join('; ');
    } catch (e) {
      CoreLog.error(e);
      return '';
    }
  }

  static Future<Map<String, dynamic>> _getHeaders(String keyword, {String type = 'live', String? cookie}) async {
    final resolvedCookie = cookie ?? await _getCookie();

    return {
      ...defaultHeaders,
      'Referer': 'https://www.douyin.com/search/${Uri.encodeComponent(keyword)}?source=switch_tab&type=$type',
      'Origin': 'https://www.douyin.com',
      'Sec-Ch-Ua': '"Chromium";v="134", "Not:A-Brand";v="24", "Google Chrome";v="134"',
      'Sec-Ch-Ua-Mobile': '?0',
      'Sec-Ch-Ua-Platform': '"Windows"',
      'Sec-Fetch-Dest': 'empty',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Site': 'same-origin',
      if (resolvedCookie.isNotEmpty) 'Cookie': resolvedCookie,
    };
  }

  /// Appends Douyin web search fingerprint parameters, `msToken` (reusing the
  /// session's real `msToken` from [cookie] when present), and a matching
  /// `a_bogus` signature. Unsigned search requests on `www.douyin.com` are
  /// silently shadow-emptied to `{"status_code":0,"data":[]}` even when signed in.
  @visibleForTesting
  static String buildSignedSearchUrl(
    String baseUrl,
    Map<String, String> params, {
    String cookie = '',
  }) {
    final cookieMap = parseDouyinCookieHeader(cookie);
    final msToken = (cookieMap['msToken'] ?? '').isNotEmpty
        ? cookieMap['msToken']!
        : DouyinUtils.getMSToken();

    final queryParams = <String, String>{
      ...params,
      'pc_client_type': '1',
      'version_code': '170400',
      'version_name': '17.4.0',
      'cookie_enabled': 'true',
      'screen_width': '1920',
      'screen_height': '1080',
      'browser_language': 'zh-CN',
      'browser_platform': 'Win32',
      'browser_name': 'Chrome',
      'browser_version': '134.0.0.0',
      'browser_online': 'true',
      'engine_name': 'Blink',
      'engine_version': '134.0.0.0',
      'os_name': 'Windows',
      'os_version': '10',
      'cpu_core_num': '8',
      'device_memory': '8',
      'platform': 'PC',
      'downlink': '10',
      'effective_type': '4g',
      'round_trip_time': '50',
      'msToken': msToken,
    };

    final query = Uri(queryParameters: queryParams).query;
    final signedQuery = ABogus(userAgent: userAgent).generateAbogus(query).first;
    return '$baseUrl?$signedQuery';
  }

  /// Decodes either a plain JSON object or Douyin's hex-length-prefixed
  /// streaming frames (`33d\r\n{...}\r\n0\r\n\r\n`) into a list of JSON maps.
  @visibleForTesting
  static List<Map<String, dynamic>> parseSearchResponseText(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const <Map<String, dynamic>>[];

    try {
      final decoded = jsonDecode(trimmed);
      final map = _asMap(decoded);
      if (map != null) return <Map<String, dynamic>>[map];
    } catch (_) {
      // Fall through to line/frame decoding for streaming responses.
    }

    final frames = <Map<String, dynamic>>[];
    for (final rawLine in trimmed.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty || !line.startsWith('{')) continue;
      try {
        final decoded = jsonDecode(line);
        final map = _asMap(decoded);
        if (map != null) frames.add(map);
      } catch (_) {}
    }
    return frames;
  }

  static Future<List<Map<String, dynamic>>> _getSignedSearchFrames(
    String baseUrl,
    Map<String, String> params, {
    required String keyword,
    String type = 'live',
  }) async {
    final cookie = await _getCookie();
    final headers = await _getHeaders(keyword, type: type, cookie: cookie);
    final url = buildSignedSearchUrl(baseUrl, params, cookie: cookie);
    final text = await HttpClient.instance.getText(url, header: headers);
    return parseSearchResponseText(text);
  }

  static String _firstNonEmpty(List<dynamic> values) {
    for (final value in values) {
      if (value == null) continue;

      final text = value.toString();

      if (text.isNotEmpty) {
        return text;
      }
    }

    return '';
  }

  static Map<String, dynamic>? _asMap(dynamic value) {
    if (value is Map<String, dynamic>) {
      return value;
    }

    if (value is Map) {
      return Map<String, dynamic>.from(value);
    }

    return null;
  }

  static dynamic _mapValue(dynamic value, String key) {
    final map = _asMap(value);
    return map?[key];
  }

  static Map<String, dynamic>? _parseRawLiveData(dynamic item) {
    final itemMap = _asMap(item);

    if (itemMap == null) {
      return null;
    }

    final candidates = <dynamic>[
      _mapValue(_mapValue(itemMap, 'lives'), 'rawdata'),
      _mapValue(_mapValue(itemMap, 'lives'), 'raw_data'),
      _mapValue(_mapValue(itemMap, 'live'), 'rawdata'),
      _mapValue(_mapValue(itemMap, 'live_info'), 'rawdata'),
      _mapValue(_mapValue(_mapValue(itemMap, 'aweme_info'), 'live_info'), 'rawdata'),
      _mapValue(_mapValue(itemMap, 'data'), 'rawdata'),
      itemMap['rawdata'],
      itemMap['lives'],
      itemMap['live'],
      itemMap['live_info'],
      _mapValue(_mapValue(itemMap, 'aweme_info'), 'live_info'),
      itemMap['aweme_info'],
      itemMap['data'],
      itemMap,
    ];

    for (final candidate in candidates) {
      if (candidate is String) {
        try {
          final decoded = jsonDecode(candidate);

          if (decoded is Map) {
            return Map<String, dynamic>.from(decoded);
          }
        } catch (_) {}
      } else {
        final map = _asMap(candidate);

        if (map != null) {
          return map;
        }
      }
    }

    return null;
  }

  static LiveRoom? _normalizeSearchItem(Map<String, dynamic>? raw, {Map<String, dynamic>? fallback}) {
    if (raw == null) {
      return null;
    }

    fallback ??= {};

    final room = _asMap(raw['room']) ?? {};
    final owner = _asMap(raw['owner']) ?? {};
    final roomOwner = _asMap(room['owner']) ?? {};

    final roomId = _firstNonEmpty([
      raw['id_str'],
      raw['room_id_str'],
      room['id_str'],
      room['id'],
      raw['room_id'],
      raw['roomId'],
    ]);

    if (roomId.isEmpty) {
      return null;
    }

    final webRid = _firstNonEmpty([owner['web_rid'], raw['web_rid'], roomOwner['web_rid'], fallback['web_rid']]);

    final nickname = _firstNonEmpty([owner['nickname'], raw['nickname'], roomOwner['nickname'], fallback['nickname']]);

    final title = _firstNonEmpty([raw['title'], room['title'], fallback['title'], nickname]);

    final cover = _asMap(raw['cover']);
    final roomCover = _asMap(room['cover']);
    final avatarLarge = _asMap(owner['avatar_large']);
    final avatarThumb = _asMap(owner['avatar_thumb']);

    final coverList = roomCover?['url_list'];
    final rawCoverList = cover?['url_list'];
    final avatarList = avatarLarge?['url_list'];
    final avatarThumbList = avatarThumb?['url_list'];

    String getFirstUrl(dynamic value) {
      if (value is List && value.isNotEmpty) {
        return value.first?.toString() ?? '';
      }

      return '';
    }

    final pic = _firstNonEmpty([
      getFirstUrl(avatarList),
      getFirstUrl(rawCoverList),
      getFirstUrl(coverList),
      raw['cover_url'],
      fallback['avatar'],
    ]);

    final roomOnline = douyinOnlineViewers(room);
    final onlineViewers = roomOnline.isNotEmpty ? roomOnline : douyinOnlineViewers(raw);
    final roomTotal = douyinTotalViewers(room);
    final totalViewers = roomTotal.isNotEmpty ? roomTotal : douyinTotalViewers(raw);
    final nativeAudience = totalViewers.isNotEmpty ? totalViewers : onlineViewers;

    String? tagText;

    final partitionRoadMap = room['partition_road_map'];

    if (partitionRoadMap is List && partitionRoadMap.isNotEmpty) {
      final firstPartition = _asMap(partitionRoadMap.first);

      tagText = firstPartition?['title']?.toString();
    }

    tagText = _firstNonEmpty([raw['video_feed_tag'], tagText, _mapValue(raw['partition'], 'title'), fallback['tag']]);

    final dynamic rawStatus = raw['status'] ?? room['status'];
    final status =
        (rawStatus is num ? rawStatus.toInt() : int.tryParse(rawStatus?.toString() ?? '') ?? 0) == 2;

    // Keep a deterministic identity. A millisecond timestamp produced invalid
    // room links, changed between refreshes and could collide for adjacent
    // results. The internal room id is a stable fallback when web_rid is absent.
    final realWebRid = webRid.isNotEmpty ? webRid : roomId;

    final avatar = _firstNonEmpty([getFirstUrl(avatarThumbList), getFirstUrl(avatarList), fallback['avatar']]);

    return LiveRoom(
      roomId: realWebRid,
      title: title,
      cover: pic,
      nick: nickname.isNotEmpty ? nickname : i18n('site_douyin'),
      avatar: avatar,
      platform: Sites.douyinSite,
      area: tagText,
      status: status,
      liveStatus: status ? LiveStatus.live : LiveStatus.offline,
      watching: nativeAudience,
      totalViewers: totalViewers,
      onlineViewers: onlineViewers,
      audienceMetricType: totalViewers.isNotEmpty ? AudienceMetricType.totalViewers : AudienceMetricType.onlineViewers,
      link: 'https://live.douyin.com/$realWebRid',
    );
  }

  static List<LiveRoom> _extractSearchVideos(dynamic payload) {
    if (payload is! List) {
      return [];
    }

    final result = <LiveRoom>[];
    final seen = <String>{};

    for (final item in payload) {
      final raw = _parseRawLiveData(item);

      final itemMap = _asMap(item) ?? {};
      final livesMap = _asMap(itemMap['lives']);
      final livesAuthor = _asMap(livesMap?['author']);
      final authorAvatarList = _asMap(livesAuthor?['avatar_thumb'])?['url_list'];
      final authorAvatar = authorAvatarList is List && authorAvatarList.isNotEmpty
          ? authorAvatarList.first?.toString() ?? ''
          : '';

      final room = _normalizeSearchItem(
        raw,
        fallback: {
          'nickname': _firstNonEmpty([itemMap['nickname'], livesAuthor?['nickname']]),
          'title': itemMap['title'] ?? itemMap['desc'],
          'tag': itemMap['search_keyword'],
          'web_rid': _firstNonEmpty([livesAuthor?['web_rid'], livesMap?['web_rid']]),
          'avatar': authorAvatar,
        },
      );

      if (room == null) {
        continue;
      }

      if (seen.contains(room.roomId)) {
        continue;
      }

      seen.add(room.roomId);
      result.add(room);
    }

    return result;
  }

  @visibleForTesting
  static List<LiveRoom> parseSearchPayloadForTesting(dynamic payload) => _extractSearchVideos(payload);

  /// Douyin answers anonymous searches with this code ("log in to continue").
  static const int loginRequiredStatusCode = 2483;

  static void _throwIfLoginRequired(dynamic result) {
    if (_mapValue(result, 'status_code') == loginRequiredStatusCode) {
      throw const DouyinSearchLoginRequired();
    }
  }

  /// One entry per streamer: a streamer can surface through several results,
  /// and rooms without a name cannot be told apart in the anchor grid.
  @visibleForTesting
  static List<LiveAnchorItem> anchorsFromRooms(Iterable<LiveRoom> rooms) {
    final seen = <String>{};
    return [
      for (final room in rooms)
        if (room.nick.isNotEmpty && seen.add(room.roomId))
          LiveAnchorItem(
            roomId: room.roomId,
            avatar: room.avatar,
            userName: room.nick,
            liveStatus: room.liveStatus == LiveStatus.live,
          ),
    ];
  }

  /// Extracts streamer entries from a Douyin user search (`user_list`) payload.
  ///
  /// Uses `web_rid` when available, falling back to an active `room_id` or the
  /// account's Douyin handle (`unique_id` / `short_id`), which `live.douyin.com`
  /// resolves directly as a `web_rid` even when the streamer is currently offline.
  @visibleForTesting
  static List<LiveAnchorItem> anchorsFromUserPayload(dynamic userList) {
    if (userList is! List) return const <LiveAnchorItem>[];
    final anchors = <LiveAnchorItem>[];
    final seen = <String>{};

    String firstUrl(dynamic img) {
      final map = _asMap(img);
      final list = map?['url_list'];
      if (list is List && list.isNotEmpty) {
        return list.first?.toString() ?? '';
      }
      return '';
    }

    for (final entry in userList) {
      final entryMap = _asMap(entry);
      if (entryMap == null) continue;
      final user = _asMap(entryMap['user_info']) ?? entryMap;
      final nickname = _firstNonEmpty([user['nickname']]);
      if (nickname.isEmpty) continue;

      Map<String, dynamic>? roomData;
      final rawRoomData = user['room_data'];
      if (rawRoomData is String && rawRoomData.trim().startsWith('{')) {
        try {
          roomData = _asMap(jsonDecode(rawRoomData));
        } catch (_) {}
      } else {
        roomData = _asMap(rawRoomData);
      }

      final roomOwner = _asMap(roomData?['owner']);
      final webRid = _firstNonEmpty([
        roomOwner?['web_rid'],
        roomData?['web_rid'],
        user['web_rid'],
      ]);
      final rawRoomId = _firstNonEmpty([
        roomData?['id_str'],
        user['room_id_str'],
        user['room_id'],
      ]);
      final validRoomId = (rawRoomId.isNotEmpty && rawRoomId != '0') ? rawRoomId : '';
      final rawHandle = _firstNonEmpty([
        user['unique_id'],
        user['short_id'],
      ]);
      final validHandle = (rawHandle.isNotEmpty && rawHandle != '0') ? rawHandle : '';
      final resolvedId = webRid.isNotEmpty
          ? webRid
          : (validRoomId.isNotEmpty ? validRoomId : validHandle);
      if (resolvedId.isEmpty || !seen.add(resolvedId)) continue;

      final dynamic rawStatus = roomData?['status'];
      final int statusCode = rawStatus is num ? rawStatus.toInt() : int.tryParse(rawStatus?.toString() ?? '') ?? 0;
      final bool isLive = statusCode == 2 || (statusCode == 0 && validRoomId.isNotEmpty);
      final avatar = _firstNonEmpty([
        firstUrl(user['avatar_thumb']),
        firstUrl(user['avatar_larger']),
        firstUrl(user['avatar_medium']),
        firstUrl(roomOwner?['avatar_thumb']),
      ]);

      anchors.add(
        LiveAnchorItem(
          roomId: resolvedId,
          avatar: avatar,
          userName: nickname,
          liveStatus: isLive,
        ),
      );
    }

    return anchors;
  }

  static String? _extractDirectRoomId(String keyword) {
    final trimmed = keyword.trim();
    if (RegExp(r'^\d{5,19}$').hasMatch(trimmed)) return trimmed;
    final match = RegExp(r'live\.douyin\.com/([A-Za-z0-9_.-]{2,40})').firstMatch(trimmed);
    return match?.group(1);
  }

  /// Streamers matching [keyword]. Combines direct room-id resolution, signed
  /// live search (`aweme_live`), user search (`aweme_user_web`), and general
  /// search (`general/search/single`).
  static Future<List<LiveAnchorItem>> searchAnchors(String keyword, {int page = 1, int pageSize = 30}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return [];

    final normalizedPage = page < 1 ? 1 : page;
    final normalizedPageSize = pageSize.clamp(1, 50).toInt();

    final directRoomId = normalizedPage == 1 ? _extractDirectRoomId(kw) : null;
    if (directRoomId != null) {
      try {
        final room = await DouyinSite().getRoomDetail(LiveRoom(roomId: directRoomId, platform: Sites.douyinSite));
        if (room.nick.isNotEmpty) {
          return <LiveAnchorItem>[
            LiveAnchorItem(
              roomId: room.roomId,
              avatar: room.avatar,
              userName: room.nick,
              liveStatus: room.liveStatus == LiveStatus.live,
            ),
          ];
        }
      } catch (e) {
        CoreLog.w('[douyin-search] direct room lookup failed for $directRoomId: $e');
      }
    }

    final merged = <LiveAnchorItem>[];
    final seen = <String>{};
    bool loginRequired = false;
    bool verificationRequired = false;
    bool webSearchHandled = false;

    void addAll(Iterable<LiveAnchorItem> items) {
      for (final item in items) {
        if (item.roomId.isEmpty || item.userName.isEmpty) continue;
        if (seen.add(item.roomId)) {
          merged.add(item);
        }
      }
    }

    if (_canUseWebSearch) {
      try {
        // Streamer ("主播") search queries Douyin's user search first so exact
        // accounts (both live and offline) surface at the top. If strict user
        // search returns empty (e.g. partial prefixes like "小孩曾"), fall back
        // to Douyin's general search which supports fuzzy matching and returns
        // embedded user cards, live rooms, and matching creator accounts.
        final userSw = Stopwatch()..start();
        final userRaw = await _runWebSearch(keyword: kw, type: 'user', page: normalizedPage);
        userSw.stop();
        final userParsed = parseWebSearchResult(userRaw, keyword: kw);
        _logInfo(
          '[douyin-search] webview(user) page=$normalizedPage ms=${userSw.elapsedMilliseconds} '
          'captures=${userRaw.captures.length} frames=${userParsed.framesCount} status=${userParsed.lastStatus} '
          'rawUsers=${userParsed.rawUserCount} rawData=${userParsed.rawDataCount} '
          'anchors=${userParsed.anchors.length} dom=${userRaw.domCards.length} '
          'verify=${userParsed.verificationRequired}'
          '${userParsed.emptyDiag.isNotEmpty ? ' ${userParsed.emptyDiag}' : ''}',
        );
        addAll(userParsed.anchors);
        if (userParsed.loginRequired) loginRequired = true;
        if (userParsed.verificationRequired) verificationRequired = true;
        webSearchHandled = true;

        if (normalizedPage == 1 && merged.isEmpty && !loginRequired && !verificationRequired) {
          final generalSw = Stopwatch()..start();
          final generalRaw = await _runWebSearch(keyword: kw, type: 'general', page: 1);
          generalSw.stop();
          final generalParsed = parseWebSearchResult(generalRaw, keyword: kw);
          _logInfo(
            '[douyin-search] webview(general) fallback ms=${generalSw.elapsedMilliseconds} '
            'captures=${generalRaw.captures.length} frames=${generalParsed.framesCount} status=${generalParsed.lastStatus} '
            'rawData=${generalParsed.rawDataCount} rawUsers=${generalParsed.rawUserCount} '
            'rooms=${generalParsed.rooms.length} anchors=${generalParsed.anchors.length} '
            'authors=${generalParsed.authorAnchors.length} dom=${generalRaw.domCards.length} '
            'verify=${generalParsed.verificationRequired}'
            '${generalParsed.emptyDiag.isNotEmpty ? ' ${generalParsed.emptyDiag}' : ''}',
          );
          addAll(generalParsed.anchors);
          addAll(generalParsed.authorAnchors);
          if (generalParsed.loginRequired) loginRequired = true;
          if (generalParsed.verificationRequired) verificationRequired = true;
        }
      } catch (e) {
        _logWarn('[douyin-search] webview searchAnchors error, falling back to HTTP: $e');
      }
    }

    if (!webSearchHandled) {
      try {
        addAll(anchorsFromRooms(await _searchByLiveApi(kw, normalizedPage, normalizedPageSize)));
      } on DouyinSearchLoginRequired {
        loginRequired = true;
      } catch (e) {
        CoreLog.error(e);
      }

      try {
        addAll(await _searchAnchorsByUserApi(kw, normalizedPage, normalizedPageSize));
      } on DouyinSearchLoginRequired {
        loginRequired = true;
      } catch (e) {
        CoreLog.error(e);
      }

      if (merged.isEmpty) {
        try {
          final general = await _searchByGeneralApiFull(kw, normalizedPage, normalizedPageSize);
          addAll(anchorsFromRooms(general.rooms));
          addAll(general.anchors);
        } on DouyinSearchLoginRequired {
          loginRequired = true;
        } catch (e) {
          CoreLog.error(e);
        }
      }
    }

    if (merged.isEmpty && loginRequired) {
      throw const DouyinSearchLoginRequired();
    }
    if (merged.isEmpty && verificationRequired) {
      throw const DouyinSearchVerificationRequired();
    }

    // Keep live streamers ahead of offline ones while preserving search order.
    final live = <LiveAnchorItem>[];
    final offline = <LiveAnchorItem>[];
    for (final item in merged) {
      if (item.liveStatus) {
        live.add(item);
      } else {
        offline.add(item);
      }
    }
    return <LiveAnchorItem>[...live, ...offline];
  }

  static Future<List<LiveRoom>> _searchByLiveApi(String keyword, int page, int pageSize) async {
    final count = pageSize.clamp(1, 50).toInt();
    final offset = count * (page - 1);

    final params = <String, String>{
      'device_platform': 'webapp',
      'aid': '6383',
      'channel': 'channel_pc_web',
      'search_channel': 'aweme_live',
      'search_source': 'switch_tab',
      'query_correct_type': '1',
      'need_filter_settings': '1',
      'list_type': 'single',
      'keyword': keyword,
      'offset': offset.toString(),
      'count': count.toString(),
    };

    final frames = await _getSignedSearchFrames(
      'https://www.douyin.com/aweme/v1/web/live/search/',
      params,
      keyword: keyword,
      type: 'live',
    );

    final rooms = <LiveRoom>[];
    int? lastStatus;
    for (final frame in frames) {
      _throwIfLoginRequired(frame);
      lastStatus = frame['status_code'] is num ? (frame['status_code'] as num).toInt() : lastStatus;
      if (frame['status_code'] != 0) continue;
      rooms.addAll(_extractSearchVideos(frame['data']));
    }
    CoreLog.i('[douyin-search] live/search frames=${frames.length} status=$lastStatus rooms=${rooms.length}');
    return rooms;
  }

  static Future<List<LiveAnchorItem>> _searchAnchorsByUserApi(String keyword, int page, int pageSize) async {
    final count = pageSize.clamp(1, 50).toInt();
    final offset = count * (page - 1);

    final params = <String, String>{
      'device_platform': 'webapp',
      'aid': '6383',
      'channel': 'channel_pc_web',
      'search_channel': 'aweme_user_web',
      'search_source': 'switch_tab',
      'query_correct_type': '1',
      'is_filter_search': '0',
      'from_group_id': '',
      'keyword': keyword,
      'offset': offset.toString(),
      'count': count.toString(),
    };

    final frames = await _getSignedSearchFrames(
      'https://www.douyin.com/aweme/v1/web/discover/search/',
      params,
      keyword: keyword,
      type: 'user',
    );

    final anchors = <LiveAnchorItem>[];
    int? lastStatus;
    for (final frame in frames) {
      _throwIfLoginRequired(frame);
      lastStatus = frame['status_code'] is num ? (frame['status_code'] as num).toInt() : lastStatus;
      if (frame['status_code'] != 0) continue;
      anchors.addAll(anchorsFromUserPayload(frame['user_list']));
    }
    CoreLog.i('[douyin-search] discover/search(user) frames=${frames.length} status=$lastStatus anchors=${anchors.length}');
    return anchors;
  }

  static Future<({List<LiveRoom> rooms, List<LiveAnchorItem> anchors})> _searchByGeneralApiFull(
    String keyword,
    int page,
    int pageSize,
  ) async {
    final count = pageSize.clamp(1, 50).toInt();
    final offset = count * (page - 1);

    final params = <String, String>{
      'device_platform': 'webapp',
      'aid': '6383',
      'channel': 'channel_pc_web',
      'search_channel': 'aweme_live',
      'search_source': 'switch_tab',
      'query_correct_type': '1',
      'is_filter_search': '0',
      'keyword': keyword,
      'offset': offset.toString(),
      'count': count.toString(),
    };

    final frames = await _getSignedSearchFrames(
      'https://www.douyin.com/aweme/v1/web/general/search/single/',
      params,
      keyword: keyword,
      type: 'live',
    );

    final rooms = <LiveRoom>[];
    final anchors = <LiveAnchorItem>[];
    int? lastStatus;
    for (final frame in frames) {
      _throwIfLoginRequired(frame);
      lastStatus = frame['status_code'] is num ? (frame['status_code'] as num).toInt() : lastStatus;
      if (frame['status_code'] != 0) continue;
      final data = frame['data'];
      rooms.addAll(_extractSearchVideos(data));
      if (data is List) {
        for (final item in data) {
          final itemMap = _asMap(item);
          if (itemMap == null) continue;
          anchors.addAll(anchorsFromUserPayload(itemMap['user_list']));
        }
      }
      anchors.addAll(anchorsFromUserPayload(frame['user_list']));
    }
    CoreLog.i(
      '[douyin-search] general/search/single frames=${frames.length} status=$lastStatus '
      'rooms=${rooms.length} anchors=${anchors.length}',
    );
    return (rooms: rooms, anchors: anchors);
  }

  static Future<List<LiveRoom>> _searchByGeneralApi(String keyword, int page, int pageSize) async {
    final result = await _searchByGeneralApiFull(keyword, page, pageSize);
    return result.rooms;
  }

  static Future<List<LiveRoom>> _searchByPartition(String keyword, int page, int pageSize) async {
    final headers = await _getHeaders(keyword);

    final result = await HttpClient.instance.getJson(
      'https://live.douyin.com/webcast/web/partition/search/',
      queryParameters: {'keyword': keyword, 'aid': '6383'},
      header: headers,
    );

    final data = _asMap(result['data']);

    final partitions = data?['SearchResult'];

    if (partitions is! List || partitions.isEmpty) {
      return [];
    }

    final merged = <LiveRoom>[];
    final seen = <String>{};

    for (var i = 0; i < partitions.length && i < 3; i++) {
      final partitionItem = _asMap(partitions[i]);

      if (partitionItem == null) {
        continue;
      }

      final partition = _asMap(partitionItem['partition']);

      if (partition == null) {
        continue;
      }

      final partitionId = partition['id_str']?.toString();
      final partitionType = partition['type'];

      if (partitionId == null || partitionId.isEmpty || partitionType == null) {
        continue;
      }

      try {
        final rooms = await _getPartitionRooms(partitionId, partitionType.toString(), page: page, pageSize: pageSize);

        for (final room in rooms) {
          if (seen.contains(room.roomId)) {
            continue;
          }

          seen.add(room.roomId);

          if (room.area.isEmpty) {
            merged.add(room.copyWith(area: partition['title']?.toString() ?? keyword));
          } else {
            merged.add(room);
          }

          if (merged.length >= pageSize) {
            return merged;
          }
        }
      } catch (e) {
        CoreLog.error(e);
      }
    }

    return merged;
  }

  static Future<List<LiveRoom>> _getPartitionRooms(
    String partition,
    String partitionType, {
    required int page,
    required int pageSize,
  }) async {
    final count = pageSize.clamp(1, 50).toInt();
    final params = {
      'aid': '6383',
      'app_name': 'douyin_web',
      'live_id': '1',
      'device_platform': 'web',
      'language': 'zh-CN',
      'browser_language': 'zh-CN',
      'browser_platform': 'Win32',
      'browser_name': 'Chrome',
      'browser_version': '120.0.0.0',
      'partition': partition,
      'partition_type': partitionType,
      'count': count.toString(),
      'offset': ((page - 1) * count).toString(),
      'cookie_enabled': 'true',
      'screen_width': '1920',
      'screen_height': '1080',
    };

    final headers = await _getHeaders('');

    final urls = [
      'https://live.douyin.com/webcast/web/partition/detail/room/v2/',
      'https://webcast.amemv.com/webcast/web/partition/detail/room/v2/',
    ];

    for (final url in urls) {
      try {
        final result = await HttpClient.instance.getJson(url, queryParameters: params, header: headers);

        if (result['status_code'] != 0) {
          continue;
        }

        final data = _asMap(result['data']);
        final list = data?['data'];

        if (list is! List || list.isEmpty) {
          continue;
        }

        final rooms = <LiveRoom>[];

        for (final item in list) {
          final itemMap = _asMap(item);

          if (itemMap == null) {
            continue;
          }

          final room = _asMap(itemMap['room']);

          if (room == null) {
            continue;
          }

          final owner = _asMap(room['owner']) ?? {};
          final cover = _asMap(room['cover']) ?? {};
          final avatar = _asMap(owner['avatar_thumb']) ?? {};
          final coverList = cover['url_list'];
          final avatarList = avatar['url_list'];

          final coverUrl = coverList is List && coverList.isNotEmpty ? coverList.first.toString() : '';

          final avatarUrl = avatarList is List && avatarList.isNotEmpty ? avatarList.first.toString() : '';

          final webRid = _firstNonEmpty([itemMap['web_rid'], owner['web_rid']]);

          final roomId = room['id_str']?.toString();

          if (roomId == null || roomId.isEmpty) {
            continue;
          }

          final rid = webRid.isNotEmpty ? webRid : roomId;

          final totalViewers = douyinTotalViewers(room);
          final onlineViewers = douyinOnlineViewers(room);
          final nativeAudience = totalViewers.isNotEmpty ? totalViewers : onlineViewers;

          rooms.add(
            LiveRoom(
              roomId: rid,
              title: room['title']?.toString() ?? '',
              cover: coverUrl,
              nick: owner['nickname']?.toString() ?? '',
              avatar: avatarUrl,
              platform: Sites.douyinSite,
              area: itemMap['tag_name']?.toString() ?? '',
              status: true,
              liveStatus: LiveStatus.live,
              watching: nativeAudience,
              totalViewers: totalViewers,
              onlineViewers: onlineViewers,
              audienceMetricType: totalViewers.isNotEmpty
                  ? AudienceMetricType.totalViewers
                  : AudienceMetricType.onlineViewers,
              link: 'https://live.douyin.com/$rid',
            ),
          );
        }

        return rooms;
      } catch (e) {
        CoreLog.error(e);
      }
    }

    return [];
  }

  static Future<List<LiveRoom>> search(String keyword, {int page = 1, int pageSize = 30}) async {
    final kw = keyword.trim();
    final normalizedPage = page < 1 ? 1 : page;
    final normalizedPageSize = pageSize.clamp(1, 50).toInt();

    if (kw.isEmpty) {
      return [];
    }

    final directRoomId = normalizedPage == 1 ? _extractDirectRoomId(kw) : null;
    if (directRoomId != null) {
      try {
        final room = await DouyinSite().getRoomDetail(LiveRoom(roomId: directRoomId, platform: Sites.douyinSite));
        if (room.nick.isNotEmpty) {
          return <LiveRoom>[room];
        }
      } catch (e) {
        CoreLog.w('[douyin-search] direct room lookup failed for $directRoomId: $e');
      }
    }

    bool webSearchHandled = false;
    bool loginRequired = false;
    bool verificationRequired = false;

    if (_canUseWebSearch) {
      try {
        final liveRaw = await _runWebSearch(keyword: kw, type: 'live', page: normalizedPage);
        final parsed = parseWebSearchResult(liveRaw);
        _logInfo(
          '[douyin-search] webview(rooms) page=$normalizedPage captures=${liveRaw.captures.length} '
          'frames=${parsed.framesCount} status=${parsed.lastStatus} '
          'rawData=${parsed.rawDataCount} rooms=${parsed.rooms.length} '
          'dom=${liveRaw.domCards.length} verify=${parsed.verificationRequired}',
        );
        if (parsed.rooms.isNotEmpty) {
          return parsed.rooms;
        }
        loginRequired = parsed.loginRequired;
        verificationRequired = parsed.verificationRequired;
        webSearchHandled = true;
      } catch (e) {
        _logWarn('[douyin-search] webview searchRooms error, falling back to HTTP: $e');
      }
    }

    try {
      if (!webSearchHandled) {
        try {
          final result = await _searchByLiveApi(kw, normalizedPage, normalizedPageSize);
          if (result.isNotEmpty) {
            return result;
          }
        } on DouyinSearchLoginRequired {
          loginRequired = true;
        } catch (e) {
          CoreLog.error(e);
        }

        try {
          final result = await _searchByGeneralApi(kw, normalizedPage, normalizedPageSize);
          if (result.isNotEmpty) {
            return result;
          }
        } on DouyinSearchLoginRequired {
          loginRequired = true;
        } catch (e) {
          CoreLog.error(e);
        }
      }

      final partitionRooms = await _searchByPartition(kw, normalizedPage, normalizedPageSize);
      if (partitionRooms.isNotEmpty) {
        return partitionRooms;
      }
    } catch (e) {
      CoreLog.error(e);
    }

    if (loginRequired) {
      throw const DouyinSearchLoginRequired();
    }
    if (verificationRequired) {
      throw const DouyinSearchVerificationRequired();
    }
    return [];
  }
}
