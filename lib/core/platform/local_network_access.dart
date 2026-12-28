import 'dart:developer';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:pure_live/core/common/proxy_routing.dart' as proxy_routing;
import 'package:pure_live/core/i18n/locale_helper.dart';
import 'package:pure_live/core/utils/toast_util.dart';

/// Android 17 (API 37) blocks sockets to local-network addresses unless the
/// app holds ACCESS_LOCAL_NETWORK. A proxy on the PC or router is exactly such
/// an address, so every proxied request failed until this was granted.
class LocalNetworkAccess {
  LocalNetworkAccess._();

  static bool _requestedThisSession = false;

  /// Android 17's API level, where ACCESS_LOCAL_NETWORK first exists.
  static const int _firstGatedSdk = 37;

  static int? _sdkInt;
  static Future<int>? _sdkIntFuture;

  /// Below API 37 the permission does not exist and local-network sockets are
  /// always allowed. permission_handler then resolves it to no manifest names
  /// and answers *denied* to both check and request, which blocked the
  /// device-sync server on every older device; so it is not asked at all.
  static Future<bool> _isGated() async {
    final int sdk = _sdkInt ??= await (_sdkIntFuture ??= DeviceInfoPlugin().androidInfo
        .then((info) => info.version.sdkInt)
        .whenComplete(() => _sdkIntFuture = null));
    return sdk >= _firstGatedSdk;
  }

  /// Requests the permission once per session when an enabled proxy points at
  /// the local network; a no-op below Android 17.
  static Future<void> ensureForProxies(Iterable<({bool enabled, String host})> proxies) async {
    if (!Platform.isAndroid) return;
    final needsLan = proxies.any((p) => p.enabled && proxy_routing.isLocalNetworkProxyHost(p.host));
    if (!needsLan) return;
    await ensure();
  }

  /// Requests the permission (once per session unless still undecided) and
  /// reports whether local-network sockets are allowed. Always true off Android.
  static Future<bool> ensure() async {
    if (!Platform.isAndroid) return true;
    try {
      if (!await _isGated()) return true;
      final status = await Permission.accessLocalNetwork.status;
      if (status.isGranted || status.isLimited) return true;
      if (_requestedThisSession && !status.isDenied) return false;
      _requestedThisSession = true;
      final result = await Permission.accessLocalNetwork.request();
      if (result.isGranted || result.isLimited) return true;
      ToastUtil.show(i18n('local_network_permission_denied'));
      return false;
    } catch (error) {
      log('Local network permission request failed: $error');
      return true;
    }
  }
}
