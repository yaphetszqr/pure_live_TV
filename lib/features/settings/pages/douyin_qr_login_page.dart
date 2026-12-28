import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:pure_live/exports/package_export.dart';
import 'package:pure_live/platforms/douyin/douyin_login_cookie.dart';
import 'package:pure_live/platforms/douyin/douyin_search.dart';
import 'package:pure_live/platforms/douyin/douyin_site.dart';
import 'package:pure_live/services/cookie_manager/cookie_controller.dart';

/// Decodes a `data:image/...;base64,<data>` URI extracted from the Douyin login
/// WebView into raw image bytes, or returns null if malformed.
@visibleForTesting
Uint8List? decodeDouyinQrDataUrl(String? dataUrl) {
  if (dataUrl == null || !dataUrl.startsWith('data:image/')) return null;
  final comma = dataUrl.indexOf(',');
  if (comma <= 0 || comma >= dataUrl.length - 1) return null;
  final meta = dataUrl.substring(0, comma).toLowerCase();
  if (!meta.contains(';base64')) return null;
  try {
    final bytes = base64Decode(dataUrl.substring(comma + 1).trim());
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

enum _DouyinLoginPhase { loading, qr, scanned, syncing, expired, failed }

/// Signs in to Douyin via its official web login page, rendering a clean
/// TV-sized QR card on top of the live WebView with instant fallback to the
/// original web page if Douyin shows security verification or changes layout.
class DouyinQrLoginPage extends ConsumerStatefulWidget {
  const DouyinQrLoginPage({super.key});

  @override
  ConsumerState<DouyinQrLoginPage> createState() => _DouyinQrLoginPageState();
}

class _DouyinQrLoginPageState extends ConsumerState<DouyinQrLoginPage> {
  static final WebUri _loginUrl = WebUri('https://sso.douyin.com/login/?service=https%3A%2F%2Flive.douyin.com%2F');
  static final WebUri _liveUrl = WebUri('https://live.douyin.com/');
  static final WebUri _wwwUrl = WebUri('https://www.douyin.com/');
  static final WebUri _ssoUrl = WebUri('https://sso.douyin.com/');
  static const Duration _pollInterval = Duration(milliseconds: 1500);
  static const Duration _qrExtractTimeout = Duration(seconds: 12);
  static const Duration _liveSyncTimeout = Duration(seconds: 4);

  /// Inspects Douyin's rendered login page to extract the official QR image and
  /// reflect scan/expiry/verification state in the TV UI.
  static const String _kQrProbeScript = r'''
(function() {
  try {
    function isVisible(el) {
      if (!el) return false;
      var style = window.getComputedStyle(el);
      if (!style || style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity || '1') <= 0.1) {
        return false;
      }
      var rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    }

    // 1. Detect Douyin security verification / captcha modals so the UI can
    // immediately reveal the original web page to the user.
    var verifySelectors = [
      'iframe[src*="verify"]',
      'iframe[src*="captcha"]',
      '#captcha_container',
      '.captcha_verify_container',
      '[class*="secsdk-captcha"]',
      '[class*="verify-bar"]'
    ];
    for (var i = 0; i < verifySelectors.length; i++) {
      var vEl = document.querySelector(verifySelectors[i]);
      if (vEl && isVisible(vEl)) {
        var vRect = vEl.getBoundingClientRect();
        if (vRect.width >= 120 && vRect.height >= 120) {
          return JSON.stringify({ state: 'verify' });
        }
      }
    }

    var bodyText = (document.body && document.body.innerText) ? document.body.innerText : '';
    if (bodyText.indexOf('扫码成功') !== -1 || bodyText.indexOf('请在手机上确认') !== -1 || bodyText.indexOf('请在手机端确认') !== -1) {
      return JSON.stringify({ state: 'scanned' });
    }

    // 2. Locate the rendered QR code image or canvas.
    var best = null;
    var bestScore = 0;

    function hintScore(el) {
      var text = '';
      var cur = el;
      for (var d = 0; d < 4 && cur; d++) {
        text += ' ' + (cur.className || '') + ' ' + (cur.id || '') + ' ' + (cur.getAttribute ? (cur.getAttribute('alt') || '') + ' ' + (cur.getAttribute('aria-label') || '') : '');
        cur = cur.parentElement;
      }
      text = text.toLowerCase();
      if (/qrcode|qr-code|qr_code|scan|二维码|扫码/.test(text)) return 45;
      if (/login|passport|auth/.test(text)) return 15;
      return 0;
    }

    var imgs = document.querySelectorAll('img');
    for (var j = 0; j < imgs.length; j++) {
      var img = imgs[j];
      if (!isVisible(img) || !img.complete || img.naturalWidth < 80 || img.naturalHeight < 80) continue;
      var r = img.getBoundingClientRect();
      if (r.width < 90 || r.height < 90 || r.width > 460 || r.height > 460) continue;
      if (Math.abs(r.width - r.height) > Math.max(r.width, r.height) * 0.25) continue;
      var src = img.currentSrc || img.src || '';
      if (!src) continue;
      var lowerSrc = src.toLowerCase();
      if (/avatar|favicon/.test(lowerSrc)) continue;

      var score = hintScore(img);
      if (src.indexOf('data:image/') === 0) score += 50;
      if (r.width >= 120 && r.width <= 360) score += 15;
      if (score >= 45 && score > bestScore) {
        bestScore = score;
        best = { type: 'img', el: img, src: src };
      }
    }

    var canvases = document.querySelectorAll('canvas');
    for (var k = 0; k < canvases.length; k++) {
      var cv = canvases[k];
      if (!isVisible(cv) || cv.width < 80 || cv.height < 80) continue;
      var cr = cv.getBoundingClientRect();
      if (cr.width < 90 || cr.height < 90 || cr.width > 460 || cr.height > 460) continue;
      if (Math.abs(cr.width - cr.height) > Math.max(cr.width, cr.height) * 0.25) continue;
      var cScore = hintScore(cv) + 40;
      if (cr.width >= 120 && cr.width <= 360) cScore += 15;
      if (cScore > bestScore) {
        bestScore = cScore;
        best = { type: 'canvas', el: cv };
      }
    }

    if (best) {
      if (bodyText.indexOf('二维码已失效') !== -1 || bodyText.indexOf('二维码已过期') !== -1 || bodyText.indexOf('已失效') !== -1) {
        return JSON.stringify({ state: 'expired' });
      }
      var dataUrl = null;
      var imageUrl = null;
      if (best.type === 'canvas') {
        try { dataUrl = best.el.toDataURL('image/png'); } catch (_) {}
      } else if (best.src.indexOf('data:image/') === 0) {
        dataUrl = best.src;
      } else {
        try {
          var off = document.createElement('canvas');
          off.width = best.el.naturalWidth;
          off.height = best.el.naturalHeight;
          var ctx = off.getContext('2d');
          ctx.drawImage(best.el, 0, 0);
          dataUrl = off.toDataURL('image/png');
        } catch (_) {
          imageUrl = best.src;
        }
      }
      if (dataUrl || imageUrl) {
        return JSON.stringify({ state: 'qr', dataUrl: dataUrl, imageUrl: imageUrl });
      }
    }

    // 3. If the login page defaulted to SMS/phone login, click the QR tab once.
    if (!window.__pureLiveQrTabClicked) {
      var clickables = document.querySelectorAll('button, a, div, span, li');
      for (var m = 0; m < clickables.length; m++) {
        var node = clickables[m];
        if (!isVisible(node)) continue;
        var label = (node.innerText || '').trim();
        if (label === '扫码登录' || label === '二维码登录') {
          window.__pureLiveQrTabClicked = true;
          node.click();
          break;
        }
      }
    }

    return JSON.stringify({ state: 'loading' });
  } catch (e) {
    return JSON.stringify({ state: 'loading' });
  }
})();
''';

  final CookieManager _cookies = CookieManager.instance();
  InAppWebViewController? _webController;
  Timer? _pollTimer;
  Timer? _fallbackTimer;
  bool _ready = false;
  bool _polling = false;
  bool _sessionDetected = false;
  bool _finished = false;
  bool _showRawWebView = false;
  bool _verifyNotice = false;
  _DouyinLoginPhase _phase = _DouyinLoginPhase.loading;
  String? _qrDataUrl;
  Uint8List? _qrBytes;
  String? _qrImageUrl;
  String _error = '';

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  /// Clears the WebView's own Douyin session first: it outlives "clear" on the
  /// cookie page, and would otherwise sign the old account straight back in.
  Future<void> _start() async {
    await _clearWebViewCookies();
    if (!mounted) return;
    setState(() => _ready = true);
    _pollTimer = Timer.periodic(_pollInterval, (_) => unawaited(_pollTick()));
    _armFallbackTimer();
  }

  Future<void> _clearWebViewCookies() async {
    for (final url in <WebUri>[_liveUrl, _wwwUrl, _ssoUrl]) {
      try {
        await _cookies.deleteCookies(url: url, domain: '.douyin.com');
      } catch (e) {
        CoreLog.error(e);
      }
    }
  }

  void _armFallbackTimer() {
    _fallbackTimer?.cancel();
    _fallbackTimer = Timer(_qrExtractTimeout, () {
      if (!mounted || _finished || _sessionDetected || _showRawWebView) return;
      if (_phase == _DouyinLoginPhase.loading && _qrBytes == null && _qrImageUrl == null) {
        setState(() => _showRawWebView = true);
      }
    });
  }

  Future<void> _reloadQr() async {
    if (_sessionDetected || _finished) return;
    setState(() {
      _phase = _DouyinLoginPhase.loading;
      _qrDataUrl = null;
      _qrBytes = null;
      _qrImageUrl = null;
      _error = '';
      _verifyNotice = false;
    });
    _armFallbackTimer();
    final controller = _webController;
    if (controller != null) {
      try {
        await controller.loadUrl(urlRequest: URLRequest(url: _loginUrl));
      } catch (e) {
        CoreLog.error(e);
      }
    }
  }

  Future<void> _pollTick() async {
    if (_polling || _finished || !mounted) return;
    _polling = true;
    try {
      final hasSession = await _checkLoginCookies();
      if (hasSession || _finished || !mounted) return;
      if (!_showRawWebView) {
        await _probeQrFromWebView();
      }
    } finally {
      _polling = false;
    }
  }

  Future<Map<String, String>> _readCookieMap(WebUri url) async {
    try {
      final list = await _cookies.getCookies(url: url);
      return <String, String>{for (final item in list) item.name: '${item.value}'};
    } catch (e) {
      CoreLog.error(e);
      return const <String, String>{};
    }
  }

  Future<bool> _checkLoginCookies() async {
    if (_finished || _sessionDetected) return _sessionDetected;
    final wwwCookies = await _readCookieMap(_wwwUrl);
    final liveCookies = await _readCookieMap(_liveUrl);
    final merged = mergeDouyinLoginCookies(<Map<String, String>>[wwwCookies, liveCookies]);
    if (merged == null || _finished || !mounted) return false;

    _sessionDetected = true;
    _pollTimer?.cancel();
    _fallbackTimer?.cancel();
    setState(() {
      _phase = _DouyinLoginPhase.syncing;
      _showRawWebView = false;
      _verifyNotice = false;
    });

    await _finalizeLiveSession(initialCookie: merged);
    return true;
  }

  /// Ensures `live.douyin.com` has had a chance to set its own subdomain
  /// cookies (`ttwid`, `msToken`, `__ac_nonce`) before persisting the merged
  /// session cookie header.
  Future<void> _finalizeLiveSession({required String initialCookie}) async {
    String bestCookie = initialCookie;
    final controller = _webController;
    final deadline = DateTime.now().add(_liveSyncTimeout);

    if (controller != null) {
      try {
        final current = await controller.getUrl();
        if (current == null || current.host.toLowerCase() != 'live.douyin.com') {
          await Future<void>.delayed(const Duration(milliseconds: 900));
          if (!mounted || _finished) return;
          final afterRedirect = await controller.getUrl();
          if (afterRedirect == null || afterRedirect.host.toLowerCase() != 'live.douyin.com') {
            await controller.loadUrl(urlRequest: URLRequest(url: _liveUrl));
          }
        }
      } catch (e) {
        CoreLog.error(e);
      }
    }

    while (mounted && !_finished && DateTime.now().isBefore(deadline)) {
      final wwwCookies = await _readCookieMap(_wwwUrl);
      final liveCookies = await _readCookieMap(_liveUrl);
      final merged = mergeDouyinLoginCookies(<Map<String, String>>[wwwCookies, liveCookies]);
      if (merged != null) {
        bestCookie = merged;
      }
      final currentHost = (await controller?.getUrl())?.host.toLowerCase() ?? '';
      if (currentHost == 'live.douyin.com' && (liveCookies['ttwid']?.isNotEmpty ?? false)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }

    if (!mounted || _finished) return;
    _finished = true;
    ref.read(cookieControllerProvider.notifier).setDouyinCookie(bestCookie);
    DouyinSite.invalidateCookieCache();
    Navigator.of(context).pop(true);
  }

  Future<void> _probeQrFromWebView() async {
    final controller = _webController;
    if (controller == null || _sessionDetected || _finished || !mounted) return;
    try {
      final raw = await controller.evaluateJavascript(source: _kQrProbeScript);
      if (!mounted || _sessionDetected || _finished) return;
      if (raw is! String || raw.isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final state = '${decoded['state'] ?? ''}';

      switch (state) {
        case 'verify':
          _fallbackTimer?.cancel();
          setState(() {
            _verifyNotice = true;
            _showRawWebView = true;
          });
        case 'scanned':
          _fallbackTimer?.cancel();
          if (_phase != _DouyinLoginPhase.scanned) {
            setState(() => _phase = _DouyinLoginPhase.scanned);
          }
        case 'expired':
          _fallbackTimer?.cancel();
          if (_phase != _DouyinLoginPhase.expired) {
            setState(() => _phase = _DouyinLoginPhase.expired);
          }
        case 'qr':
          final dataUrl = decoded['dataUrl'] as String?;
          final imageUrl = decoded['imageUrl'] as String?;
          if (dataUrl != null && dataUrl.isNotEmpty) {
            if (dataUrl != _qrDataUrl) {
              final bytes = decodeDouyinQrDataUrl(dataUrl);
              if (bytes != null) {
                _fallbackTimer?.cancel();
                setState(() {
                  _qrDataUrl = dataUrl;
                  _qrBytes = bytes;
                  _qrImageUrl = null;
                  _phase = _DouyinLoginPhase.qr;
                  _error = '';
                });
              }
            } else if (_phase != _DouyinLoginPhase.qr) {
              setState(() => _phase = _DouyinLoginPhase.qr);
            }
          } else if (imageUrl != null && imageUrl.isNotEmpty) {
            _fallbackTimer?.cancel();
            setState(() {
              _qrDataUrl = null;
              _qrBytes = null;
              _qrImageUrl = imageUrl;
              _phase = _DouyinLoginPhase.qr;
              _error = '';
            });
          }
      }
    } catch (e) {
      CoreLog.error(e);
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _fallbackTimer?.cancel();
    super.dispose();
  }

  Widget _buildQrStage(BuildContext context) {
    final tvTheme = context.tvTheme;
    final double boxSize = 300.ts(context);

    Widget content;
    switch (_phase) {
      case _DouyinLoginPhase.loading:
        content = AppStatusView(
          type: AppStatusType.loading,
          subtitle: i18n('douyin_qr_login_loading'),
          isMini: true,
        );
      case _DouyinLoginPhase.qr:
        final Widget qrImage = _qrBytes != null
            ? Image.memory(_qrBytes!, width: boxSize - 32.ts(context), height: boxSize - 32.ts(context), fit: BoxFit.contain, gaplessPlayback: true)
            : Image.network(_qrImageUrl ?? '', width: boxSize - 32.ts(context), height: boxSize - 32.ts(context), fit: BoxFit.contain);
        content = Container(
          width: boxSize,
          height: boxSize,
          padding: EdgeInsets.all(16.ts(context)),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24.sp),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 18.sp,
                offset: Offset(0, 6.sp),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12.sp),
            child: qrImage,
          ),
        );
      case _DouyinLoginPhase.scanned:
        content = AppStatusView(
          type: AppStatusType.loading,
          subtitle: i18n('douyin_qr_login_scanned'),
          isMini: true,
        );
      case _DouyinLoginPhase.syncing:
        content = AppStatusView(
          type: AppStatusType.loading,
          subtitle: i18n('douyin_qr_login_syncing'),
          isMini: true,
        );
      case _DouyinLoginPhase.expired:
        content = AppStatusView(
          type: AppStatusType.error,
          title: i18n('douyin_qr_login_expired'),
          isMini: true,
        );
      case _DouyinLoginPhase.failed:
        content = AppStatusView(
          type: AppStatusType.error,
          title: i18n('qr_load_failed'),
          subtitle: _error,
          isMini: true,
        );
    }

    return Container(
      constraints: BoxConstraints(minWidth: boxSize, minHeight: boxSize),
      alignment: Alignment.center,
      decoration: _phase == _DouyinLoginPhase.qr
          ? null
          : BoxDecoration(
              color: tvTheme.cardColor.withValues(alpha: 0.9),
              borderRadius: BorderRadius.circular(24.sp),
            ),
      padding: _phase == _DouyinLoginPhase.qr ? EdgeInsets.zero : EdgeInsets.all(20.ts(context)),
      child: content,
    );
  }

  Widget _buildCleanOverlay(BuildContext context) {
    final tvTheme = context.tvTheme;
    final String hint = _error.isNotEmpty
        ? i18n('douyin_qr_login_failed', args: {'error': _error})
        : switch (_phase) {
            _DouyinLoginPhase.scanned => i18n('douyin_qr_login_scanned'),
            _DouyinLoginPhase.syncing => i18n('douyin_qr_login_syncing'),
            _DouyinLoginPhase.expired => i18n('douyin_qr_login_expired'),
            _ => i18n('douyin_qr_login_hint'),
          };

    return ColoredBox(
      color: tvTheme.backgroundColor,
      child: TvScaffold(
        child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 760.ts(context)),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 32.ts(context), vertical: 24.ts(context)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Text(
                  i18n('douyin_qr_login_title'),
                  style: AppTextStyles.t28.copyWith(fontWeight: FontWeight.w600, color: tvTheme.primaryTextColor),
                ),
                SizedBox(height: 24.ts(context)),
                _buildQrStage(context),
                SizedBox(height: 22.ts(context)),
                Text(
                  hint,
                  textAlign: TextAlign.center,
                  style: AppTextStyles.t18.copyWith(color: tvTheme.secondaryTextColor, height: 1.4),
                ),
                SizedBox(height: 26.ts(context)),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 20.ts(context),
                  runSpacing: 12.ts(context),
                  children: [
                    TvButton(
                      title: i18n('refresh_qr'),
                      size: TvButtonSize.medium,
                      autofocus: true,
                      icon: Icon(Icons.refresh_rounded, size: 20.ts(context)),
                      onTap: _sessionDetected ? null : () => unawaited(_reloadQr()),
                    ),
                    TvButton(
                      title: i18n('douyin_qr_login_show_web'),
                      size: TvButtonSize.medium,
                      isSecondary: true,
                      icon: Icon(Icons.web_rounded, size: 20.ts(context)),
                      onTap: _sessionDetected ? null : () => setState(() => _showRawWebView = true),
                    ),
                    TvButton(
                      title: i18n('cancel'),
                      size: TvButtonSize.medium,
                      isSecondary: true,
                      icon: Icon(Icons.arrow_back_rounded, size: 20.ts(context)),
                      onTap: () => Navigator.of(context).pop(false),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildRawTopBar(BuildContext context) {
    final String banner = _verifyNotice
        ? i18n('douyin_qr_login_verify_required')
        : (_error.isEmpty ? i18n('douyin_qr_login_hint') : i18n('douyin_qr_login_failed', args: {'error': _error}));

    return Material(
      color: const Color(0xFF14151A),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 24.ts(context), vertical: 10.ts(context)),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  banner,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTextStyles.t16.copyWith(color: Colors.white),
                ),
              ),
              SizedBox(width: 16.ts(context)),
              TvButton(
                title: i18n('douyin_qr_login_show_qr'),
                size: TvButtonSize.small,
                isSecondary: true,
                icon: Icon(Icons.qr_code_2_rounded, size: 18.ts(context)),
                onTap: () => setState(() => _showRawWebView = false),
              ),
              SizedBox(width: 12.ts(context)),
              TvButton(
                title: i18n('refresh'),
                size: TvButtonSize.small,
                isSecondary: true,
                icon: Icon(Icons.refresh_rounded, size: 18.ts(context)),
                onTap: () => unawaited(_reloadQr()),
              ),
              SizedBox(width: 12.ts(context)),
              TvButton(
                title: i18n('cancel'),
                size: TvButtonSize.small,
                isSecondary: true,
                icon: Icon(Icons.arrow_back_rounded, size: 18.ts(context)),
                onTap: () => Navigator.of(context).pop(false),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final double rawBarHeight = 76.ts(context);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            top: _showRawWebView ? rawBarHeight : 0,
            child: ExcludeFocus(
              excluding: !_showRawWebView,
              child: !_ready
                  ? const SizedBox.shrink()
                  : InAppWebView(
                      initialUrlRequest: URLRequest(url: _loginUrl),
                      initialSettings: InAppWebViewSettings(
                        userAgent: DouyinSearch.userAgent,
                        javaScriptEnabled: true,
                        domStorageEnabled: true,
                        thirdPartyCookiesEnabled: true,
                        useWideViewPort: true,
                        loadWithOverviewMode: true,
                      ),
                      onWebViewCreated: (controller) {
                        _webController = controller;
                      },
                      onReceivedError: (controller, request, error) {
                        if (request.isForMainFrame != true || !mounted || _sessionDetected) return;
                        setState(() {
                          _error = error.description;
                          _phase = _DouyinLoginPhase.failed;
                        });
                      },
                      onLoadStop: (controller, url) {
                        unawaited(_pollTick());
                      },
                    ),
            ),
          ),
          if (_showRawWebView)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: rawBarHeight,
              child: _buildRawTopBar(context),
            ),
          if (!_showRawWebView)
            Positioned.fill(
              child: _buildCleanOverlay(context),
            ),
        ],
      ),
    );
  }
}
