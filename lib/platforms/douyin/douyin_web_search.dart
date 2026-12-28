import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:pure_live/core/common/index.dart';
import 'package:pure_live/platforms/douyin/douyin_login_cookie.dart';
import 'package:pure_live/platforms/douyin/douyin_request_params.dart';

/// One raw API response passively observed from Douyin's own search page
/// inside [DouyinWebSearch].
class DouyinWebCapture {
  const DouyinWebCapture({
    required this.kind,
    required this.url,
    required this.status,
    required this.text,
  });

  final String kind;
  final String url;
  final int status;
  final String text;
}

/// Output of one headless WebView search pass on `www.douyin.com/search/...`.
class DouyinWebSearchResult {
  const DouyinWebSearchResult({
    this.captures = const <DouyinWebCapture>[],
    this.domCards = const <Map<String, dynamic>>[],
    this.verificationRequired = false,
    this.pageUrl = '',
  });

  final List<DouyinWebCapture> captures;
  final List<Map<String, dynamic>> domCards;
  final bool verificationRequired;
  final String pageUrl;
}

/// Executes Douyin web search inside a real [HeadlessInAppWebView] so Douyin's
/// own frontend security scripts (`bdms` / `bd-ticket-guard` / `uifid`) and
/// browser TLS fingerprint run natively, while passively reading the search
/// responses returned to the page.
class DouyinWebSearch {
  DouyinWebSearch._();

  static const Size _viewportSize = Size(1920, 1080);
  static const Duration _pageLoadTimeout = Duration(seconds: 18);
  static const Duration _nextPageTimeout = Duration(seconds: 6);
  static const Duration _postLoadGrace = Duration(seconds: 6);
  static const Duration _pollInterval = Duration(milliseconds: 400);
  static const Duration _idleDisposeDelay = Duration(seconds: 60);

  static const Set<String> _sessionCookieNames = <String>{
    'sessionid',
    'sessionid_ss',
    'sid_tt',
    'uid_tt',
  };

  static final WebUri _wwwOrigin = WebUri('https://www.douyin.com/');

  static Future<void> _queueTail = Future<void>.value();
  static HeadlessInAppWebView? _webView;
  static InAppWebViewController? _controller;
  static Timer? _idleTimer;
  static bool _pageLoaded = false;
  static DateTime? _pageLoadedAt;
  static String _activeKeyword = '';
  static String _activeType = '';
  static String? _lastSyncedCookie;
  static int _latestSearchToken = 0;

  /// Headless WebView is available on mobile/desktop Flutter targets (not unit
  /// tests running on Linux VM or Flutter Web).
  static bool get isSupported =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS || Platform.isMacOS || Platform.isWindows);

  /// Document-start observer that passively records Douyin's own `fetch`/`XHR`
  /// search responses and silences auto-playing live previews.
  @visibleForTesting
  static const String kCaptureUserScript = r'''
(function() {
  if (window.__plDouyinSearchHooked) return;
  window.__plDouyinSearchHooked = true;
  window.__plDouyinSearchCaptures = [];
  window.__plDouyinSeenPaths = [];
  window.__plDouyinPendingTargets = 0;

  function extractUrl(input) {
    if (!input) return '';
    if (typeof input === 'string') return input;
    if (typeof input.url === 'string') return input.url;
    try { return String(input); } catch (_) { return ''; }
  }

  function notePath(url) {
    try {
      var u = new URL(url, window.location.origin);
      var p = u.pathname || '';
      if ((p.indexOf('/aweme/') !== -1 || p.indexOf('/webcast/') !== -1 || p.indexOf('search') !== -1) &&
          window.__plDouyinSeenPaths.indexOf(p) === -1 &&
          window.__plDouyinSeenPaths.length < 20) {
        window.__plDouyinSeenPaths.push(p);
      }
    } catch (_) {}
  }

  function isTargetUrl(url) {
    if (!url || typeof url !== 'string') return false;
    return url.indexOf('/aweme/v1/web/live/search') !== -1 ||
           url.indexOf('/aweme/v1/web/discover/search') !== -1 ||
           url.indexOf('/aweme/v1/web/general/search') !== -1 ||
           url.indexOf('/aweme/v1/web/search/') !== -1 ||
           url.indexOf('/webcast/search') !== -1;
  }

  function record(kind, url, status, text) {
    try {
      if (typeof text !== 'string' || text.length === 0) return;
      if (window.__plDouyinSearchCaptures.length >= 24) {
        window.__plDouyinSearchCaptures.shift();
      }
      window.__plDouyinSearchCaptures.push({
        kind: kind,
        url: String(url || ''),
        status: Number(status || 0),
        text: text
      });
    } catch (_) {}
  }

  try {
    var origFetch = window.fetch;
    if (typeof origFetch === 'function') {
      window.fetch = function(input, init) {
        var url = extractUrl(input);
        notePath(url);
        var promise = origFetch.apply(this, arguments);
        if (isTargetUrl(url) && promise && typeof promise.then === 'function') {
          window.__plDouyinPendingTargets = (window.__plDouyinPendingTargets || 0) + 1;
          var done = false;
          function finish() {
            if (done) return;
            done = true;
            window.__plDouyinPendingTargets = Math.max(0, (window.__plDouyinPendingTargets || 1) - 1);
          }
          promise.then(function(res) {
            try {
              var cloned = res.clone();
              cloned.text().then(function(t) {
                record('fetch', res.url || url, res.status, t);
                finish();
              }).catch(finish);
            } catch (_) {
              finish();
            }
          }).catch(finish);
        }
        return promise;
      };
    }
  } catch (_) {}

  try {
    var origOpen = XMLHttpRequest.prototype.open;
    var origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function(method, url) {
      this.__plUrl = extractUrl(url);
      notePath(this.__plUrl);
      return origOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function() {
      var self = this;
      if (isTargetUrl(self.__plUrl)) {
        window.__plDouyinPendingTargets = (window.__plDouyinPendingTargets || 0) + 1;
        var done = false;
        function finish() {
          if (done) return;
          done = true;
          window.__plDouyinPendingTargets = Math.max(0, (window.__plDouyinPendingTargets || 1) - 1);
        }
        self.addEventListener('load', function() {
          try {
            var rt = self.responseType;
            var text = '';
            if (!rt || rt === 'text') {
              text = self.responseText || '';
            } else if (rt === 'json' && self.response != null) {
              text = JSON.stringify(self.response);
            } else if (rt === 'arraybuffer' && self.response) {
              text = new TextDecoder('utf-8').decode(new Uint8Array(self.response));
            }
            record('xhr', self.responseURL || self.__plUrl, self.status, text);
          } catch (_) {}
          finish();
        });
        self.addEventListener('error', finish);
        self.addEventListener('abort', finish);
        self.addEventListener('timeout', finish);
      }
      return origSend.apply(this, arguments);
    };
  } catch (_) {}

  try {
    if (typeof HTMLMediaElement !== 'undefined' && HTMLMediaElement.prototype) {
      HTMLMediaElement.prototype.play = function() {
        try { this.muted = true; this.pause(); } catch (_) {}
        return Promise.resolve();
      };
    }
  } catch (_) {}
})();
''';

  static const String _kDrainStateScript = r'''
(function() {
  try {
    var list = Array.isArray(window.__plDouyinSearchCaptures)
      ? window.__plDouyinSearchCaptures.splice(0, window.__plDouyinSearchCaptures.length)
      : [];
    var paths = Array.isArray(window.__plDouyinSeenPaths)
      ? window.__plDouyinSeenPaths.slice(0, 20)
      : [];
    var url = String(window.location && window.location.href ? window.location.href : '');
    var title = String(document.title || '');
    var bodyText = '';
    try {
      bodyText = String((document.body && document.body.innerText) || '').slice(0, 800);
    } catch (_) {}
    return JSON.stringify({
      captures: list,
      paths: paths,
      hooked: !!window.__plDouyinSearchHooked,
      pending: Number(window.__plDouyinPendingTargets || 0),
      url: url,
      title: title,
      bodyText: bodyText,
      readyState: String(document.readyState || '')
    });
  } catch (e) {
    return JSON.stringify({ captures: [], paths: [], hooked: false, pending: 0, url: '', title: '', bodyText: '', readyState: '' });
  }
})();
''';

  static const String _kScrollNextPageScript = r'''
(function() {
  try {
    window.scrollTo(0, document.body.scrollHeight || 99999);
    var scrollables = document.querySelectorAll('div, main, section');
    for (var i = 0; i < scrollables.length; i++) {
      var el = scrollables[i];
      if (el.scrollHeight > el.clientHeight + 200 && el.clientHeight > 300) {
        el.scrollTop = el.scrollHeight;
      }
    }
  } catch (_) {}
  return true;
})();
''';

  /// Fallback passive DOM extractor in case Douyin renders live search cards
  /// via SSR without emitting a client-side `fetch`/`XHR` call.
  static const String _kExtractDomCardsScript = r'''
(function() {
  try {
    var anchors = document.querySelectorAll('a[href*="live.douyin.com/"]');
    var seen = Object.create(null);
    var out = [];
    for (var i = 0; i < anchors.length; i++) {
      var a = anchors[i];
      var href = String(a.getAttribute('href') || a.href || '');
      var m = href.match(/live\.douyin\.com\/(\d{5,19})/);
      if (!m) continue;
      var rid = m[1];
      if (seen[rid]) continue;
      seen[rid] = true;

      var card = a;
      for (var up = 0; up < 4 && card && card.parentElement; up++) {
        var textLen = (card.innerText || '').trim().length;
        if (textLen >= 4 && card.querySelectorAll('a[href*="live.douyin.com/"]').length <= 2) {
          break;
        }
        card = card.parentElement;
      }
      var lines = String((card && card.innerText) || (a && a.innerText) || '')
        .split(/\r?\n/)
        .map(function(s) { return s.trim(); })
        .filter(function(s) { return s.length > 0 && s !== '直播中'; });
      var imgs = card ? card.querySelectorAll('img') : [];
      var cover = '';
      var avatar = '';
      for (var j = 0; j < imgs.length; j++) {
        var src = imgs[j].getAttribute('src') || imgs[j].src || imgs[j].currentSrc || '';
        if (!src || src.indexOf('data:') === 0) continue;
        if (src.indexOf('//') === 0) src = 'https:' + src;
        if (!cover) {
          cover = src;
        } else if (!avatar) {
          avatar = src;
        }
      }
      if (!avatar) avatar = cover;
      if (!cover) cover = avatar;
      var title = lines.length > 0 ? lines[0].replace(/^@+/, '').trim() : '';
      var nickname = (lines.length > 1 ? lines[lines.length - 1] : title).replace(/^@+/, '').trim();
      out.push({
        web_rid: rid,
        title: title,
        nickname: nickname,
        cover: cover,
        avatar: avatar,
        live: true
      });
    }
    return JSON.stringify(out);
  } catch (_) {
    return '[]';
  }
})();
''';

  @visibleForTesting
  static bool isSearchCaptureUrl(String url) {
    return url.contains('/aweme/v1/web/live/search') ||
        url.contains('/aweme/v1/web/discover/search') ||
        url.contains('/aweme/v1/web/general/search') ||
        url.contains('/aweme/v1/web/search/') ||
        url.contains('/webcast/search');
  }

  /// Blocks live stream media and pull CDN requests inside the headless search
  /// WebView so live previews never play video/audio or waste TV bandwidth.
  @visibleForTesting
  static bool shouldBlockMediaRequest(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host.startsWith('pull-flv') ||
        host.startsWith('pull-hls') ||
        host.startsWith('pull-f3') ||
        host.startsWith('pull-l3') ||
        host.startsWith('pull-hs') ||
        host.startsWith('pull-cmaf') ||
        host.startsWith('pull-q') ||
        host.startsWith('pull-o')) {
      return true;
    }
    final path = uri.path.toLowerCase();
    return path.endsWith('.flv') ||
        path.endsWith('.m3u8') ||
        path.endsWith('.ts') ||
        path.endsWith('.mp4') ||
        path.endsWith('.m4s') ||
        path.endsWith('.webm') ||
        path.endsWith('.aac');
  }

  @visibleForTesting
  static bool isVerificationGate({
    required String url,
    required String title,
    required String bodyText,
  }) {
    final lowerUrl = url.toLowerCase();
    if (lowerUrl.contains('verifycenter') || lowerUrl.contains('captcha')) {
      return true;
    }
    final lowerTitle = title.toLowerCase();
    if (title.contains('验证码') || title.contains('安全验证') || lowerTitle.contains('captcha')) {
      return true;
    }
    return bodyText.contains('请完成下列验证') ||
        bodyText.contains('拖动下方滑块') ||
        bodyText.contains('滑动拼图');
  }

  @visibleForTesting
  static List<DouyinWebCapture> parseCapturePayloadList(dynamic raw) {
    if (raw is! List) return const <DouyinWebCapture>[];
    final out = <DouyinWebCapture>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final url = entry['url']?.toString() ?? '';
      final text = entry['text']?.toString() ?? '';
      if (text.isEmpty || (url.isNotEmpty && !isSearchCaptureUrl(url))) continue;
      final rawStatus = entry['status'];
      final status = rawStatus is num ? rawStatus.toInt() : int.tryParse(rawStatus?.toString() ?? '') ?? 0;
      out.add(
        DouyinWebCapture(
          kind: entry['kind']?.toString() ?? 'unknown',
          url: url,
          status: status,
          text: text,
        ),
      );
    }
    return out;
  }

  static bool _matchesExpectedType(DouyinWebCapture capture, String type) {
    if (type == 'user') {
      return capture.url.contains('/aweme/v1/web/discover/search') ||
          capture.url.contains('/aweme/v1/web/general/search') ||
          capture.url.contains('/aweme/v1/web/search/');
    }
    if (type == 'general') {
      return capture.url.contains('/aweme/v1/web/general/search') ||
          capture.url.contains('/aweme/v1/web/discover/search') ||
          capture.url.contains('/aweme/v1/web/search/');
    }
    return capture.url.contains('/aweme/v1/web/live/search') ||
        capture.url.contains('/aweme/v1/web/general/search') ||
        capture.url.contains('/aweme/v1/web/search/') ||
        capture.url.contains('/webcast/search');
  }

  /// Runs a serialized Douyin web search pass in the warm headless WebView.
  /// Newer `page == 1` searches automatically supersede stale queued or
  /// in-flight page-1 searches so rapid keyword edits never pile up.
  static Future<DouyinWebSearchResult> search({
    required String keyword,
    required String type,
    int page = 1,
    String cookie = '',
  }) async {
    final int? token = page == 1 ? ++_latestSearchToken : null;
    final predecessor = _queueTail;
    final release = Completer<void>();
    _queueTail = release.future;
    try {
      await predecessor;
      if (token != null && token != _latestSearchToken) {
        return const DouyinWebSearchResult();
      }
      return await _searchExclusive(
        keyword: keyword,
        type: type,
        page: page,
        cookie: cookie,
        token: token,
      );
    } finally {
      release.complete();
    }
  }

  static Future<DouyinWebSearchResult> _searchExclusive({
    required String keyword,
    required String type,
    required int page,
    required String cookie,
    required int? token,
  }) async {
    _resetIdleTimer();

    try {
      await _syncCookies(cookie);
      final controller = await _ensureWebView();

      if (token != null && token != _latestSearchToken) {
        return const DouyinWebSearchResult();
      }

      if (page > 1) {
        if (_activeKeyword != keyword || _activeType != type) {
          return const DouyinWebSearchResult();
        }
        await _drainState(controller);
        await controller.evaluateJavascript(source: _kScrollNextPageScript);
        return await _collectCaptures(
          controller,
          type: type,
          timeout: _nextPageTimeout,
          allowDomFallback: false,
          token: null,
        );
      }

      _pageLoaded = false;
      _pageLoadedAt = null;
      _activeKeyword = keyword;
      _activeType = type;

      try {
        await controller.evaluateJavascript(source: 'window.__plDouyinSearchCaptures = [];');
      } catch (_) {}

      final targetUrl = WebUri(
        'https://www.douyin.com/search/${Uri.encodeComponent(keyword)}?source=switch_tab&type=$type',
      );
      await controller.loadUrl(urlRequest: URLRequest(url: targetUrl));

      return await _collectCaptures(
        controller,
        type: type,
        timeout: _pageLoadTimeout,
        allowDomFallback: true,
        token: token,
      );
    } catch (e) {
      CoreLog.w('[douyin-search] webview($type) failed: $e');
      await dispose();
      rethrow;
    } finally {
      _resetIdleTimer();
    }
  }

  static Future<DouyinWebSearchResult> _collectCaptures(
    InAppWebViewController controller, {
    required String type,
    required Duration timeout,
    required bool allowDomFallback,
    required int? token,
  }) async {
    final sw = Stopwatch()..start();
    final deadline = DateTime.now().add(timeout);
    final captures = <DouyinWebCapture>[];
    String lastUrl = '';
    String lastTitle = '';
    String lastReady = '';
    bool lastHooked = false;
    List<String> lastPaths = const <String>[];
    String lastBodySample = '';

    while (DateTime.now().isBefore(deadline)) {
      if (token != null && token != _latestSearchToken) {
        CoreLog.i('[douyin-search] webview($type) superseded after ${sw.elapsedMilliseconds}ms');
        return const DouyinWebSearchResult();
      }
      final state = await _drainState(controller);
      if (state.url.isNotEmpty) lastUrl = state.url;
      lastTitle = state.title;
      lastReady = state.readyState;
      lastHooked = state.hooked;
      if (state.paths.isNotEmpty) lastPaths = state.paths;
      if (state.bodySample.isNotEmpty) lastBodySample = state.bodySample;
      if (state.captures.isNotEmpty) {
        captures.addAll(state.captures);
      }

      if (state.verificationRequired) {
        CoreLog.w('[douyin-search] webview($type) blocked by verification gate url=${state.url}');
        return DouyinWebSearchResult(
          captures: captures,
          verificationRequired: true,
          pageUrl: lastUrl,
        );
      }

      if (captures.any((c) => _matchesExpectedType(c, type))) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final trailing = await _drainState(controller);
        if (trailing.captures.isNotEmpty) {
          captures.addAll(trailing.captures);
        }
        final paths = captures.map((c) => Uri.tryParse(c.url)?.path ?? c.url).toList(growable: false);
        CoreLog.i('[douyin-search] webview($type) hit in ${sw.elapsedMilliseconds}ms paths=$paths');
        return DouyinWebSearchResult(captures: captures, pageUrl: lastUrl);
      }

      // Only apply the post-load grace window once the real Douyin document is
      // completely loaded and no target search request is currently in flight.
      if (allowDomFallback &&
          _pageLoaded &&
          _pageLoadedAt != null &&
          lastReady == 'complete' &&
          state.pending == 0 &&
          (lastTitle.isNotEmpty || lastBodySample.isNotEmpty) &&
          DateTime.now().difference(_pageLoadedAt!) >= _postLoadGrace) {
        break;
      }

      await Future<void>.delayed(_pollInterval);
    }

    // Drain once more in case a target capture landed right at the deadline.
    final finalDrain = await _drainState(controller);
    if (finalDrain.captures.isNotEmpty) {
      captures.addAll(finalDrain.captures);
    }

    final domCards = (allowDomFallback && captures.isEmpty)
        ? await _extractDomCards(controller)
        : const <Map<String, dynamic>>[];
    if (captures.isEmpty) {
      CoreLog.i(
        '[douyin-search] webview($type) diag url=$lastUrl title="$lastTitle" ready=$lastReady '
        'hooked=$lastHooked loaded=$_pageLoaded paths=$lastPaths body="${lastBodySample.replaceAll(RegExp(r'\s+'), ' ')}"',
      );
    }
    return DouyinWebSearchResult(
      captures: captures,
      domCards: domCards,
      pageUrl: lastUrl,
    );
  }

  static Future<
      ({
        List<DouyinWebCapture> captures,
        String url,
        String title,
        String readyState,
        bool hooked,
        int pending,
        List<String> paths,
        String bodySample,
        bool verificationRequired,
      })> _drainState(
    InAppWebViewController controller,
  ) async {
    try {
      final raw = await controller.evaluateJavascript(source: _kDrainStateScript);
      final map = _decodeJsonMap(raw);
      if (map == null) {
        return (
          captures: const <DouyinWebCapture>[],
          url: '',
          title: '',
          readyState: '',
          hooked: false,
          pending: 0,
          paths: const <String>[],
          bodySample: '',
          verificationRequired: false,
        );
      }
      final url = map['url']?.toString() ?? '';
      final title = map['title']?.toString() ?? '';
      final readyState = map['readyState']?.toString() ?? '';
      final hooked = map['hooked'] == true;
      final rawPending = map['pending'];
      final pending = rawPending is num ? rawPending.toInt() : int.tryParse(rawPending?.toString() ?? '') ?? 0;
      final bodyText = map['bodyText']?.toString() ?? '';
      final bodySample = bodyText.length > 100 ? bodyText.substring(0, 100) : bodyText;
      final rawPaths = map['paths'];
      final paths = rawPaths is List ? rawPaths.map((e) => e.toString()).toList(growable: false) : const <String>[];
      final captures = parseCapturePayloadList(map['captures']);
      final verificationRequired = isVerificationGate(url: url, title: title, bodyText: bodyText);
      return (
        captures: captures,
        url: url,
        title: title,
        readyState: readyState,
        hooked: hooked,
        pending: pending,
        paths: paths,
        bodySample: bodySample,
        verificationRequired: verificationRequired,
      );
    } catch (_) {
      return (
        captures: const <DouyinWebCapture>[],
        url: '',
        title: '',
        readyState: '',
        hooked: false,
        pending: 0,
        paths: const <String>[],
        bodySample: '',
        verificationRequired: false,
      );
    }
  }

  static Future<List<Map<String, dynamic>>> _extractDomCards(InAppWebViewController controller) async {
    try {
      final raw = await controller.evaluateJavascript(source: _kExtractDomCardsScript);
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! List) return const <Map<String, dynamic>>[];
      return <Map<String, dynamic>>[
        for (final item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  static Map<String, dynamic>? _decodeJsonMap(dynamic raw) {
    if (raw is Map<String, dynamic>) return raw;
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String && raw.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return null;
  }

  static Future<void> _syncCookies(String configuredCookie) async {
    final trimmed = configuredCookie.trim();
    if (_lastSyncedCookie == trimmed) return;
    try {
      final manager = CookieManager.instance();
      final existing = await manager.getCookies(url: _wwwOrigin);
      final existingMap = <String, String>{
        for (final c in existing)
          if (c.name.isNotEmpty) c.name: c.value?.toString() ?? '',
      };

      if (trimmed.isEmpty) {
        final hasOldSession = _sessionCookieNames.any((k) => (existingMap[k] ?? '').isNotEmpty);
        if (hasOldSession) {
          await manager.deleteCookies(url: _wwwOrigin, domain: '.douyin.com');
        }
        _lastSyncedCookie = trimmed;
        return;
      }

      final configuredMap = parseDouyinCookieHeader(trimmed);
      if (configuredMap.isEmpty) {
        _lastSyncedCookie = trimmed;
        return;
      }

      final sameSession = _sessionCookieNames.any(
        (k) => (configuredMap[k] ?? '').isNotEmpty && configuredMap[k] == existingMap[k],
      );

      for (final entry in configuredMap.entries) {
        final name = entry.key;
        final value = entry.value;
        if (name.isEmpty || value.isEmpty) continue;
        // Preserve WebView's fresher anti-bot tokens (msToken/ttwid/UIFID) when
        // the WebView already holds the same logged-in Douyin session.
        if (sameSession && (existingMap[name] ?? '').isNotEmpty) continue;
        if (existingMap[name] == value) continue;
        await manager.setCookie(
          url: _wwwOrigin,
          name: name,
          value: value,
          domain: '.douyin.com',
          path: '/',
          isSecure: true,
        );
      }
      _lastSyncedCookie = trimmed;
    } catch (e) {
      CoreLog.w('[douyin-search] cookie sync warning: $e');
    }
  }

  static Future<InAppWebViewController> _ensureWebView() async {
    if (_webView != null && _webView!.isRunning() && _controller != null) {
      return _controller!;
    }
    await dispose();

    final controllerCompleter = Completer<InAppWebViewController>();
    final webView = HeadlessInAppWebView(
      initialSize: _viewportSize,
      initialUserScripts: UnmodifiableListView<UserScript>(<UserScript>[
        UserScript(
          groupName: 'douyin_search_observer',
          source: kCaptureUserScript,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: true,
        ),
      ]),
      initialSettings: InAppWebViewSettings(
        userAgent: DouyinRequestParams.kDefaultUserAgent,
        javaScriptEnabled: true,
        domStorageEnabled: true,
        thirdPartyCookiesEnabled: true,
        useWideViewPort: true,
        loadWithOverviewMode: true,
        mediaPlaybackRequiresUserGesture: true,
        blockNetworkImage: true,
        transparentBackground: true,
        cacheEnabled: true,
      ),
      onWebViewCreated: (controller) {
        if (!controllerCompleter.isCompleted) {
          controllerCompleter.complete(controller);
        }
      },
      onLoadStart: (controller, url) {
        _pageLoaded = false;
        _pageLoadedAt = null;
        unawaited(controller.evaluateJavascript(source: kCaptureUserScript).catchError((_) {}));
      },
      onLoadStop: (controller, url) {
        _pageLoaded = true;
        _pageLoadedAt = DateTime.now();
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true) {
          CoreLog.w('[douyin-search] webview main-frame error: ${error.type} ${error.description}');
        }
      },
    );

    await webView.run();
    final controller = await controllerCompleter.future.timeout(const Duration(seconds: 10));
    _webView = webView;
    _controller = controller;
    return controller;
  }

  static void _resetIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleDisposeDelay, () {
      unawaited(dispose());
    });
  }

  /// Releases the background headless WebView and resets active search state.
  static Future<void> dispose() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    final view = _webView;
    _webView = null;
    _controller = null;
    _pageLoaded = false;
    _pageLoadedAt = null;
    _activeKeyword = '';
    _activeType = '';
    _lastSyncedCookie = null;
    if (view != null) {
      try {
        if (view.isRunning()) {
          await view.dispose();
        }
      } catch (_) {}
    }
  }
}
