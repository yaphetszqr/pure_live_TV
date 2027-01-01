import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:pure_live/app/router/app/app_routes.dart';
import 'package:pure_live/services/settings/settings.dart';

/// Keeps the video wallpaper in step with the player page's presence on the
/// navigation stack.
///
/// The route stack — not the engine — is the source of truth for "is the
/// player page on screen": ExoPlayer reports play/pause at buffer frequency,
/// and forwarding those to the wallpaper layer used to tear the background
/// decoder down and rebuild it on every tick. A push/pop is a real user
/// action; a buffer flip is not.
///
/// [wallpaperRouteObserver] is a single long-lived instance, like
/// `tvRouteObserver`. Constructing it inline in `routerProvider` replaced the
/// observer every time that provider rebuilt: the new instance started with
/// `_suspended == false` and the Navigator replays `didPush` for the routes
/// already on the stack, so the wallpaper was suspended/released again on every
/// rebuild instead of once per navigation.
final WallpaperRouteObserver wallpaperRouteObserver = WallpaperRouteObserver();

class WallpaperRouteObserver extends NavigatorObserver {
  WallpaperRouteObserver({this.onSync});

  /// Route name (not path) of the player page.
  ///
  /// Must match the `name:` of the `GoRoute` that hosts the page.
  static const String livePlayRouteName = AppRoutes.kLivePlayName;

  /// Optional test hook overriding the background-service call.
  final void Function(bool suspended)? onSync;

  final Set<Route<dynamic>> _liveRoutes = <Route<dynamic>>{};
  bool _suspended = false;

  bool _isLiveRoute(Route<dynamic>? route) => route?.settings.name == livePlayRouteName;

  void _sync(bool suspended) {
    if (_suspended == suspended) return;
    _suspended = suspended;
    final hook = onSync;
    if (hook != null) {
      hook(suspended);
      return;
    }
    try {
      unawaited(SettingsService.to.bg.setPlaybackActive(suspended));
    } catch (_) {
      // SettingsService not ready (early boot / tests): leave the wallpaper
      // as it is.
    }
  }

  void _release(Route<dynamic> route) {
    _liveRoutes.remove(route);
    _sync(_liveRoutes.isNotEmpty);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_isLiveRoute(route)) {
      _liveRoutes.add(route);
      _sync(true);
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (!_isLiveRoute(route)) return;
    // Keep the video wallpaper paused until the shrinking room unmounts and
    // releases its decoder, avoiding concurrent hardware decoders and flicker
    // when the viewer re-enters a room mid-exit.
    if (route is TransitionRoute<dynamic> && route.animation?.status == AnimationStatus.reverse) {
      unawaited(route.completed.whenComplete(() => _release(route)));
      return;
    }
    _release(route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_isLiveRoute(route)) _release(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    // Channel switching uses replace, so both routes are the player page:
    // `_sync(true)` is a no-op and the wallpaper stays suspended across the
    // handover instead of flickering.
    if (_isLiveRoute(oldRoute)) _liveRoutes.remove(oldRoute);
    if (_isLiveRoute(newRoute)) _liveRoutes.add(newRoute!);
    if (_isLiveRoute(newRoute) || _isLiveRoute(oldRoute)) {
      _sync(_liveRoutes.isNotEmpty);
    }
  }
}
