import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:media_core_media_kit/media_core_media_kit.dart';
import 'package:pure_live/core/utils/core_log.dart';
import 'package:pure_live/core/utils/hive_pref_util.dart';

/// mpv drawn into a native Android SurfaceView instead of a Flutter texture.
///
/// TVs often render their UI at 1080p and scale it to a 4K panel. A texture is
/// composited into that UI layer, so a 1440p or 2160p stream is squeezed to
/// 1080p first. A SurfaceView embedded with Hybrid Composition gets its own
/// hardware layer: with `hwdec=mediacodec` and `vo=mediacodec_embed` the
/// decoder writes straight into it and the TV scales the frames to the panel.
///
/// The surface has to be wired before mpv starts decoding. Switching the
/// output of a player that is already decoding rebuilds the video decoder,
/// which then waits for the next keyframe: seconds of sound without picture on
/// a live stream. So the room mounts [NativeVideoSurfaceHost] when it opens,
/// and every media_kit player reports itself here the moment it is created
/// ([adapterCreated]), before its source is opened.
///
/// All mpv writes for the surface run through one queue: they are synchronous
/// on the UI thread, and interleaving two of them is how a stale detach used to
/// clobber a fresh attach.
class NativeVideoOutput {
  NativeVideoOutput._();

  static final NativeVideoOutput instance = NativeVideoOutput._();

  static const String _prefKey = 'nativeVideoSurface';

  /// The user's choice. Applies to rooms opened after it changes.
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(HivePrefUtil.getBool(_prefKey) ?? false);

  static Future<void> setEnabled(bool value) async {
    enabled.value = value;
    await HivePrefUtil.setBool(_prefKey, value);
  }

  /// Whether rooms render through the native surface.
  static bool get active => Platform.isAndroid && enabled.value;

  static bool _hcppSupported = false;
  static Future<bool>? _hcppProbe;

  /// Whether Android 14+ Impeller HCPP (`SurfaceControl`) platform views are
  /// supported on this device. Resolved asynchronously by [probeHcppSupport].
  static bool get hcppSupported => _hcppSupported;

  /// Queries the Flutter engine once for HCPP (`SurfaceControl`) support so
  /// [NativeVideoSurfaceHost] can pick `initHybridAndroidView` synchronously
  /// when a room opens, falling back to `initExpensiveAndroidView` otherwise.
  static Future<bool> probeHcppSupport() {
    if (!Platform.isAndroid) return Future<bool>.value(false);
    return _hcppProbe ??= HybridAndroidViewController.checkIfSupported().then((supported) {
      _hcppSupported = supported;
      _log('HCPP SurfaceControl supported: $supported');
      return supported;
    }).catchError((Object e) {
      _hcppSupported = false;
      _logWarn('HCPP probe failed: $e');
      return false;
    });
  }

  /// The player the surface belongs to. Set the moment a player is built,
  /// before it is initialized.
  final ValueNotifier<MediaKitPlayerAdapter?> owner = ValueNotifier<MediaKitPlayerAdapter?>(null);

  /// The player currently drawing into the surface, initialized by then.
  /// Hosts lay the surface out by its video size and fit.
  final ValueNotifier<MediaKitPlayerAdapter?> attached = ValueNotifier<MediaKitPlayerAdapter?>(null);

  Object? _host;
  int _wid = 0;
  int _width = 0;
  int _height = 0;

  MediaKitPlayerAdapter? _attachedTo;
  int _attachedWid = 0;

  Future<void> _queue = Future<void>.value();

  /// When each player was built, to log how long wiring it took.
  final Expando<DateTime> _createdAt = Expando<DateTime>();

  static void _log(String message) {
    try {
      CoreLog.i('[native-video] $message');
    } catch (_) {}
  }

  static void _logWarn(String message) {
    try {
      CoreLog.w('[native-video] $message');
    } catch (_) {}
  }

  /// One line on the surface's relation to [adapter], for diagnostics.
  String describeFor(MediaKitPlayerAdapter adapter) {
    if (!active) return 'off';
    final String role = identical(_attachedTo, adapter)
        ? 'attached'
        : identical(owner.value, adapter)
        ? 'owner-not-attached'
        : 'other-player';
    return '$role wid=${_attachedWid != 0 ? _attachedWid : _wid} surface=${_width}x$_height host=${_host != null}';
  }

  /// media_kit's Android controller of each player whose `wid` listener is
  /// unhooked while the surface drives it.
  final Expando<Object> _unhooked = Expando<Object>();

  /// Players whose video track this class turned off; it is turned back on
  /// when they get a surface again.
  final Expando<bool> _videoOff = Expando<bool>();

  /// Players whose texture output was given back without being redrawn.
  final Expando<Object> _pendingTextureRestore = Expando<Object>();

  // ---------------------------------------------------------------------------
  // Players
  // ---------------------------------------------------------------------------

  /// A media_kit player was just built, its source not opened yet.
  ///
  /// It takes the surface unless another live player holds it (a player that
  /// is no longer [MediaKitPlayerAdapter.available] has been released). That happens
  /// when an engine switch stages a new player while the old one still plays:
  /// a Surface accepts one producer, so the new player takes over at commit,
  /// through [claim].
  void adapterCreated(MediaKitPlayerAdapter adapter) {
    if (!active) return;
    _createdAt[adapter] = DateTime.now();
    final MediaKitPlayerAdapter? current = owner.value;
    if (current != null && current.available && current != adapter) {
      _log('player ${adapter.id} created; ${current.id} still holds the surface, waiting for commit');
      return;
    }
    _log('player ${adapter.id} created; takes the surface');
    owner.value = adapter;
    _sync();
  }

  /// [adapter] is the player the room now shows.
  void claim(MediaKitPlayerAdapter adapter) {
    if (!active || owner.value == adapter) return;
    _log('player ${adapter.id} committed; takes the surface over from ${owner.value?.id}');
    owner.value = adapter;
    _sync();
  }

  // ---------------------------------------------------------------------------
  // Surface (reported by the host's platform view)
  // ---------------------------------------------------------------------------

  void _surfaceAvailable(Object host, int wid, int width, int height) {
    _log('surface available wid=$wid ${width}x$height${_host != null && _host != host ? ' (replaces another host)' : ''}');
    _host = host;
    _wid = wid;
    _width = width;
    _height = height;
    _sync();
  }

  void _surfaceResized(Object host, int width, int height) {
    if (host != _host) return;
    _log('surface resized ${width}x$height');
    _width = width;
    _height = height;
    _enqueue(() async {
      final MediaKitPlayerAdapter? adapter = _attachedTo;
      if (adapter != null && adapter.available) await _set(adapter, 'android-surface-size', '${width}x$height');
    });
  }

  /// The host's surface is gone (view removed, or the app went to the
  /// background). A newer host may already have taken over.
  void _surfaceGone(Object host) {
    if (host != _host) return;
    _log('surface gone (wid=$_wid)');
    _host = null;
    _wid = 0;
    _sync();
  }

  // ---------------------------------------------------------------------------
  // Wiring
  // ---------------------------------------------------------------------------

  void _enqueue(Future<void> Function() step) {
    _queue = _queue.then((_) => step()).catchError((Object e) {
      _logWarn('step failed: $e');
    });
  }

  /// Brings mpv in line with the current surface and owner. Every decision is
  /// taken when the step runs, so a burst of changes settles on the last one.
  void _sync() {
    _enqueue(() async {
      final MediaKitPlayerAdapter? target = owner.value;
      final int wid = _wid;
      // A just-built owner is not initialized (not `available`) yet; _attach
      // waits for that.
      final bool wanted = target != null && wid != 0;
      final MediaKitPlayerAdapter? current = _attachedTo;

      if (current != null && (!wanted || current != target || _attachedWid != wid)) {
        _attachedTo = null;
        _attachedWid = 0;
        attached.value = null;
        if (current.available) await _detach(current, keepUnhooked: wanted && current == target);
      }
      if (wanted && _attachedTo == null) await _attach(target, wid);
    });
  }

  Future<void> _attach(MediaKitPlayerAdapter adapter, int wid) async {
    final dynamic controller = await _textureController(adapter);
    if (controller == null || !adapter.available || owner.value != adapter || _wid != wid) {
      _log('attach of ${adapter.id} skipped (controller=${controller != null} available=${adapter.available} '
          'owner=${identical(owner.value, adapter)} widCurrent=${_wid == wid})');
      return;
    }
    // Whether mpv already decodes video tells if the surface came in time: a
    // switch mid-stream rebuilds the decoder, which then waits for a keyframe.
    final String decodedWidth = await _get(adapter, 'video-params/w');

    // AndroidVideoController is not exported; its `wid` notifier and
    // `widListener` are public members, reached dynamically.
    if (_unhooked[adapter.player] == null) {
      (controller.wid as ValueNotifier<int?>).removeListener(controller.widListener as VoidCallback);
      _unhooked[adapter.player] = controller;
    }
    _pendingTextureRestore[adapter.player] = null;

    // media_kit's own order: vo=null first, then size and wid, then the real vo.
    await _set(adapter, 'vo', 'null');
    await _set(adapter, 'hwdec', 'mediacodec');
    await _set(adapter, 'android-surface-size', '${_width}x$_height');
    await _set(adapter, 'wid', '$wid');
    await _set(adapter, 'vo', 'mediacodec_embed');
    if (_videoOff[adapter.player] == true) {
      _videoOff[adapter.player] = null;
      await _set(adapter, 'vid', 'auto');
    }
    _attachedTo = adapter;
    _attachedWid = wid;
    attached.value = adapter;
    final DateTime? created = _createdAt[adapter];
    _log('attached ${adapter.id} wid=$wid ${_width}x$_height '
        '${created == null ? '' : '${DateTime.now().difference(created).inMilliseconds}ms after creation, '}'
        'decoding before attach: ${decodedWidth.isEmpty ? 'no' : 'yes (width $decodedWidth)'}; '
        'now vo=${await _get(adapter, 'current-vo')} hwdec=${await _get(adapter, 'hwdec-current')}');
  }

  /// Takes the surface away from [adapter].
  ///
  /// Video decoding stops first: dropping the output while frames are still
  /// decoding makes mpv rebuild the decoder in software, and these writes are
  /// synchronous on the UI thread. With no video track the rest is instant.
  Future<void> _detach(MediaKitPlayerAdapter adapter, {required bool keepUnhooked}) async {
    _log('detaching ${adapter.id} (keep texture unhooked: $keepUnhooked)');
    _videoOff[adapter.player] = true;
    await _set(adapter, 'vid', 'no');
    await _set(adapter, 'vo', 'null');
    await _set(adapter, 'wid', '0');
    if (!keepUnhooked) await _releaseTexture(adapter);
  }

  /// Gives `wid` back to media_kit and puts its decoder setting back, without
  /// redrawing: see [restoreTextureIfNeeded].
  Future<void> _releaseTexture(MediaKitPlayerAdapter adapter) async {
    final dynamic controller = _unhooked[adapter.player];
    if (controller == null) return;
    _unhooked[adapter.player] = null;
    (controller.wid as ValueNotifier<int?>).addListener(controller.widListener as VoidCallback);
    final String? hwdec = (controller.configuration as VideoControllerConfiguration).hwdec;
    if (hwdec != null) await _set(adapter, 'hwdec', hwdec);
    _pendingTextureRestore[adapter.player] = controller;
  }

  /// media_kit's Android controller of [adapter], once the adapter has been
  /// initialized and the controller created. Null for an audio-only player.
  Future<dynamic> _textureController(MediaKitPlayerAdapter adapter) async {
    // The kernel initializes a player right after building it; the controller
    // exists from then on.
    for (var i = 0; i < 100 && adapter.videoController == null; i++) {
      if (owner.value != adapter) return null;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    final controller = adapter.videoController;
    if (controller == null) return null;
    return controller.platform.future;
  }

  Future<void> _set(MediaKitPlayerAdapter adapter, String name, String value) async {
    try {
      final native = adapter.player.platform;
      if (native is NativePlayer) await native.setProperty(name, value);
    } catch (e) {
      _logWarn('mpv rejected $name=$value: $e');
    }
  }

  Future<String> _get(MediaKitPlayerAdapter adapter, String name) async {
    try {
      final native = adapter.player.platform;
      if (native is NativePlayer) return await native.getProperty(name, waitForInitialization: false);
    } catch (_) {}
    return '';
  }

  /// Re-arms media_kit's texture output for [adapter] if the surface left it
  /// idle. Called before the texture view is built for the same player.
  ///
  /// Not done when the surface goes away: re-initialising the output while
  /// video is decoding makes mpv rebuild its decoder, in software, through
  /// synchronous writes on the UI thread. Most of the time the player is
  /// closing anyway.
  void restoreTextureIfNeeded(MediaKitPlayerAdapter adapter) {
    final Player player;
    try {
      player = adapter.player;
    } catch (_) {
      return;
    }
    final dynamic controller = _pendingTextureRestore[player];
    if (controller == null) return;
    _pendingTextureRestore[player] = null;
    _enqueue(() async {
      if (!adapter.available) return;
      if (_videoOff[player] == true) {
        _videoOff[player] = null;
        await _set(adapter, 'vid', 'auto');
      }
      await (controller.widListener() as Future<void>);
    });
  }
}

/// Computes the native Android `SurfaceView` dimensions for a video of
/// [videoWidth]×[videoHeight] inside a viewport of [box] under [fit].
///
/// `vo=mediacodec_embed` stretches the decoded frame across the whole surface,
/// so the surface itself must carry the fitted aspect ratio (for `contain` it
/// shrinks inside [box] leaving black bars; for `cover` / `fitWidth` /
/// `fitHeight` it grows past [box] at true aspect ratio so the enclosing
/// `ClipRect` crops without distorting the picture).
@visibleForTesting
Size nativeVideoSurfaceSize({
  required Size box,
  required int videoWidth,
  required int videoHeight,
  required BoxFit fit,
}) {
  if (!box.isFinite || box.isEmpty || videoWidth <= 0 || videoHeight <= 0) {
    return box;
  }
  final Size input = Size(videoWidth.toDouble(), videoHeight.toDouble());
  final FittedSizes fitted = applyBoxFit(fit, input, box);
  if (fitted.source.width <= 0 || fitted.source.height <= 0) {
    return box;
  }
  final double scaleX = fitted.destination.width / fitted.source.width;
  final double scaleY = fitted.destination.height / fitted.source.height;
  return Size(input.width * scaleX, input.height * scaleY);
}

/// The native SurfaceView a room shows mpv through. Mounted with the room, so
/// the surface exists before the player starts decoding.
class NativeVideoSurfaceHost extends StatefulWidget {
  const NativeVideoSurfaceHost({super.key});

  @override
  State<NativeVideoSurfaceHost> createState() => _NativeVideoSurfaceHostState();
}

class _NativeVideoSurfaceHostState extends State<NativeVideoSurfaceHost> {
  static const String _viewType = 'purelive/native_video_surface';
  static const MethodChannel _exitChannel = MethodChannel('purelive/native_video_exit');
  static const Curve _exitOpacityCurve = Interval(0, 0.20, curve: Curves.easeInOut);

  final NativeVideoOutput _output = NativeVideoOutput.instance;
  final Object _token = Object();
  late final bool _useHcpp;
  MethodChannel? _channel;
  Animation<double>? _routeAnimation;
  bool _lockedForExit = false;
  bool _exitHandedOff = false;
  double _lastAlpha = 1.0;
  final List<StreamSubscription<int?>> _sizeSubscriptions = [];
  MediaKitPlayerAdapter? _watched;
  Size? _lastSurfaceSize;
  (int, int, int, int, int, int)? _lastSentBounds;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid && NativeVideoOutput._hcppProbe == null) {
      unawaited(NativeVideoOutput.probeHcppSupport());
    }
    _useHcpp = NativeVideoOutput.hcppSupported;
    _output.attached.addListener(_onAttachedChanged);
    _onAttachedChanged();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final Animation<double>? nextAnimation = ModalRoute.of(context)?.animation;
    if (nextAnimation != _routeAnimation) {
      _routeAnimation?.removeListener(_onRouteAnimationTick);
      _routeAnimation = nextAnimation;
      _routeAnimation?.addListener(_onRouteAnimationTick);
      _onRouteAnimationTick();
    }
  }

  void _onRouteAnimationTick() {
    final Animation<double>? animation = _routeAnimation;
    final MethodChannel? channel = _channel;
    if (animation == null || channel == null) return;
    final double scale = animation.value.clamp(0.0, 1.0);
    if (_useHcpp) {
      if ((animation.status == AnimationStatus.reverse || scale < 1.0) && !_exitHandedOff) {
        _exitHandedOff = true;
        final bool suppress = NativeVideoExitPolicy.shouldSuppressOf(context);
        unawaited(
          channel
              .invokeMethod<void>('prepareExit', <String, Object>{'durationMs': 420, 'suppress': suppress})
              .catchError((Object _) {}),
        );
        if (mounted) setState(() {});
        if (!suppress) {
          // Wait for two Flutter frames after unmounting the PlatformView so
          // Impeller has rendered and presented Home onto FlutterSurfaceView
          // before the hardware video layer begins shrinking off 100%.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              final double remaining = (_routeAnimation?.value ?? 0.8).clamp(0.0, 1.0);
              final int durationMs = (remaining * 500).round().clamp(360, 480);
              unawaited(
                _exitChannel
                    .invokeMethod<void>('begin', <String, Object>{'durationMs': durationMs})
                    .catchError((Object _) {}),
              );
            });
            WidgetsBinding.instance.scheduleFrame();
          });
        }
      }
      return;
    }
    if (scale < 1.0 && !_lockedForExit) {
      _lockedForExit = true;
      unawaited(channel.invokeMethod<void>('lockForExit').catchError((Object _) {}));
    }
    final double opacity = _exitOpacityCurve.transform(scale);
    if ((opacity - _lastAlpha).abs() >= 0.01 || (opacity == 0.0 && _lastAlpha != 0.0)) {
      _lastAlpha = opacity;
      unawaited(channel.invokeMethod<void>('setAlpha', opacity).catchError((Object _) {}));
    }
  }

  void _syncHcppBounds({
    required int x,
    required int y,
    required int width,
    required int height,
    required int viewportWidth,
    required int viewportHeight,
  }) {
    final next = (x, y, width, height, viewportWidth, viewportHeight);
    if (_lastSentBounds == next) return;
    _lastSentBounds = next;
    final MethodChannel? channel = _channel;
    if (channel == null || _exitHandedOff) return;
    unawaited(
      channel
          .invokeMethod<void>('setBounds', <String, int>{
            'x': x,
            'y': y,
            'width': width,
            'height': height,
            'viewportWidth': viewportWidth,
            'viewportHeight': viewportHeight,
          })
          .catchError((Object _) {}),
    );
  }

  /// Follows the attached player's video size, which lays the surface out.
  void _onAttachedChanged() {
    final MediaKitPlayerAdapter? adapter = _output.attached.value;
    if (adapter == _watched) return;
    _watched = adapter;
    for (final subscription in _sizeSubscriptions) {
      unawaited(subscription.cancel());
    }
    _sizeSubscriptions.clear();
    if (adapter != null && adapter.available) {
      final Player player = adapter.player;
      _sizeSubscriptions.add(player.stream.width.listen((_) => _rebuild()));
      _sizeSubscriptions.add(player.stream.height.listen((_) => _rebuild()));
    }
    _rebuild();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  void _onPlatformViewCreated(int id) {
    final channel = MethodChannel('$_viewType/$id');
    _channel = channel;
    channel.setMethodCallHandler(_onCall);
    final pendingBounds = _lastSentBounds;
    if (_useHcpp && pendingBounds != null && !_exitHandedOff) {
      final (x, y, width, height, viewportWidth, viewportHeight) = pendingBounds;
      unawaited(
        channel
            .invokeMethod<void>('setBounds', <String, int>{
              'x': x,
              'y': y,
              'width': width,
              'height': height,
              'viewportWidth': viewportWidth,
              'viewportHeight': viewportHeight,
            })
            .catchError((Object _) {}),
      );
    }
    // The surface may already exist; ask for it now that Dart listens.
    unawaited(channel.invokeMethod<void>('sync').catchError((Object _) {}));
    _onRouteAnimationTick();
  }

  Future<dynamic> _onCall(MethodCall call) async {
    final Map<dynamic, dynamic> args = (call.arguments as Map?) ?? const {};
    switch (call.method) {
      case 'attach':
        _output._surfaceAvailable(_token, args['wid'] as int, args['width'] as int, args['height'] as int);
      case 'resize':
        _output._surfaceResized(_token, args['width'] as int, args['height'] as int);
      case 'detach':
        _output._surfaceGone(_token);
    }
  }

  @override
  void dispose() {
    _routeAnimation?.removeListener(_onRouteAnimationTick);
    _output.attached.removeListener(_onAttachedChanged);
    for (final subscription in _sizeSubscriptions) {
      unawaited(subscription.cancel());
    }
    _channel?.setMethodCallHandler(null);
    _output._surfaceGone(_token);
    super.dispose();
  }

  /// mediacodec_embed fills the whole surface, so the surface itself is laid
  /// out with the video's aspect ratio and the owner's fit.
  Size _surfaceSize(BoxConstraints constraints, BoxFit fit) {
    final Size box = constraints.biggest;
    final MediaKitPlayerAdapter? adapter = _watched;
    if (adapter == null || !adapter.available || !box.isFinite) return box;
    return nativeVideoSurfaceSize(
      box: box,
      videoWidth: adapter.player.state.width ?? 0,
      videoHeight: adapter.player.state.height ?? 0,
      fit: fit,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_useHcpp && _exitHandedOff) {
      // NativeVideoExitAnimator now owns the SurfaceControl hierarchy and
      // animates it directly at 60 FPS via Choreographer. Unmounting the
      // PlatformView lets Flutter render Home underneath at full frame rate.
      return const SizedBox.shrink();
    }

    final ValueListenable<BoxFit> fitListenable = _watched?.fitListenable ?? const _FixedFit(BoxFit.contain);
    final Animation<double> routeAnim = _routeAnimation ?? kAlwaysCompleteAnimation;
    final Widget platformView = PlatformViewLink(
      viewType: _viewType,
      surfaceFactory: (context, controller) => AndroidViewSurface(
        controller: controller as AndroidViewController,
        gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      ),
      onCreatePlatformView: (params) {
        final Map<String, Object> creationParams = <String, Object>{'hcpp': _useHcpp};
        final AndroidViewController controller = _useHcpp
            ? PlatformViewsService.initHybridAndroidView(
                id: params.id,
                viewType: _viewType,
                layoutDirection: TextDirection.ltr,
                creationParams: creationParams,
                creationParamsCodec: const StandardMessageCodec(),
              )
            : PlatformViewsService.initExpensiveAndroidView(
                id: params.id,
                viewType: _viewType,
                layoutDirection: TextDirection.ltr,
                creationParams: creationParams,
                creationParamsCodec: const StandardMessageCodec(),
              );
        return controller
          ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
          ..addOnPlatformViewCreatedListener(_onPlatformViewCreated)
          ..create();
      },
    );

    if (_useHcpp) {
      final double dpr = MediaQuery.devicePixelRatioOf(context);
      return ValueListenableBuilder<BoxFit>(
        valueListenable: fitListenable,
        builder: (context, fit, _) => LayoutBuilder(
          builder: (context, constraints) {
            final Size box = constraints.biggest;
            final Size size = _surfaceSize(constraints, fit);
            if (box.isFinite && !box.isEmpty && size.isFinite && !size.isEmpty) {
              final int viewportW = (box.width * dpr).round().clamp(1, 16384);
              final int viewportH = (box.height * dpr).round().clamp(1, 16384);
              final int videoW = (size.width * dpr).round().clamp(1, 16384);
              final int videoH = (size.height * dpr).round().clamp(1, 16384);
              final int videoX = ((viewportW - videoW) / 2).round();
              final int videoY = ((viewportH - videoH) / 2).round();
              _syncHcppBounds(
                x: videoX,
                y: videoY,
                width: videoW,
                height: videoH,
                viewportWidth: viewportW,
                viewportHeight: viewportH,
              );
            }
            // NativeVideoBg inside NativeVideoContainer paints the black room
            // ground, keeping FlutterSurfaceView transparent so Home appears
            // immediately once the PlatformView unmounts.
            return platformView;
          },
        ),
      );
    }

    return ValueListenableBuilder<BoxFit>(
      valueListenable: fitListenable,
      builder: (context, fit, _) => LayoutBuilder(
        builder: (context, constraints) {
          final Size box = constraints.biggest;
          final Size rawSize = _surfaceSize(constraints, fit);
          return AnimatedBuilder(
            animation: routeAnim,
            child: platformView,
            builder: (context, child) {
              final double s = routeAnim.value.clamp(0.0, 1.0);
              final bool exiting = s < 0.9999;
              final Size size = exiting && _lastSurfaceSize != null ? _lastSurfaceSize! : rawSize;
              if (!exiting) _lastSurfaceSize = rawSize;

              final double viewportWidth = box.width;
              final double viewportHeight = box.height;
              final double opacity = _exitOpacityCurve.transform(s);

              // Visible surface rect inside the viewport before exit scaling.
              final double x0 = (viewportWidth - size.width) / 2;
              final double y0 = (viewportHeight - size.height) / 2;
              final double vx = x0.clamp(0.0, viewportWidth);
              final double vy = y0.clamp(0.0, viewportHeight);
              final double vw = ((x0 + size.width).clamp(0.0, viewportWidth) - vx).clamp(0.0, viewportWidth);
              final double vh = ((y0 + size.height).clamp(0.0, viewportHeight) - vy).clamp(0.0, viewportHeight);

              final double left = vx * s;
              final double top = viewportHeight * (1.0 - s) + vy * s;
              final double width = (vw * s).clamp(1.0, viewportWidth);
              final double height = (vh * s).clamp(1.0, viewportHeight);

              return Stack(
                fit: StackFit.expand,
                children: [
                  // Shrinking black room ground (covers letterbox bars for
                  // portrait streams while leaving the uncovered Home page clear).
                  if (s > 0.01)
                    Positioned(
                      left: 0,
                      top: viewportHeight * (1.0 - s),
                      width: viewportWidth * s,
                      height: viewportHeight * s,
                      child: ColoredBox(color: Colors.black.withValues(alpha: opacity)),
                    ),
                  // Direct layout shrink keeps SurfaceView's Android View bounds
                  // equal to the shrunken rect, eliminating the full-width
                  // transparent punch-hole black bar caused by ScaleTransition.
                  Positioned(
                    left: left,
                    top: top,
                    width: width,
                    height: height,
                    child: ClipRect(
                      child: OverflowBox(
                        alignment: Alignment.center,
                        minWidth: 0,
                        minHeight: 0,
                        maxWidth: exiting ? width : size.width,
                        maxHeight: exiting ? height : size.height,
                        child: SizedBox(
                          width: exiting ? width : size.width,
                          height: exiting ? height : size.height,
                          child: s <= 0.02 ? const SizedBox.shrink() : child,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

/// Tells [NativeVideoSurfaceHost] whether an opaque Flutter screen (offline,
/// failure overlay, audio-only cover, or no decoded picture yet) is replacing
/// the live video so the hardware exit animator yields to the Flutter overlay.
class NativeVideoExitPolicy extends InheritedWidget {
  const NativeVideoExitPolicy({
    super.key,
    required this.shouldSuppressVideoOnExit,
    required super.child,
  });

  final bool Function() shouldSuppressVideoOnExit;

  static bool shouldSuppressOf(BuildContext context) {
    final NativeVideoExitPolicy? policy = context.getInheritedWidgetOfExactType<NativeVideoExitPolicy>();
    return policy?.shouldSuppressVideoOnExit() ?? false;
  }

  @override
  bool updateShouldNotify(NativeVideoExitPolicy oldWidget) =>
      shouldSuppressVideoOnExit != oldWidget.shouldSuppressVideoOnExit;
}

/// Applies the live-room shrink-to-bottom-left exit transition to pure Flutter
/// overlays when [NativeVideoOutput.active] is true.
///
/// In native-surface mode `LivePlayRoute` skips wrapping the whole route in
/// `ScaleTransition` so Android's `SurfaceView` does not punch a full-width
/// black hole through Home. [NativeVideoSurfaceHost] shrinks the video layer
/// directly, while this widget shrinks the Flutter overlays (danmaku, HUD,
/// offline/failure screens, audio-only cover, side panels) in lockstep.
class NativeExitOverlayTransition extends StatelessWidget {
  const NativeExitOverlayTransition({super.key, required this.child});

  static final Animatable<double> _exitOpacityTween = CurveTween(
    curve: const Interval(0, 0.20, curve: Curves.easeInOut),
  );

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!NativeVideoOutput.active) return child;
    final Animation<double>? routeAnim = ModalRoute.of(context)?.animation;
    if (routeAnim == null) return child;
    return FadeTransition(
      opacity: routeAnim.drive(_exitOpacityTween),
      child: ScaleTransition(scale: routeAnim, alignment: Alignment.bottomLeft, child: child),
    );
  }
}

/// A fit that never changes, for when no player owns the surface yet.
class _FixedFit implements ValueListenable<BoxFit> {
  const _FixedFit(this.value);

  @override
  final BoxFit value;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}
