import 'dart:developer';

import 'package:pure_live/core/platform/index.dart';
import 'package:pure_live/app/bootstrap/index.dart';
import 'package:pure_live/modules/live/iptv/services/iptv_sync_engine.dart';
import 'package:pure_live/modules/live/iptv/services/iptv_import_manager.dart';

import 'package:meta/meta.dart';
import 'package:pure_live/services/settings/settings.dart';
class AutoSyncScheduler {
  static final AutoSyncScheduler instance = AutoSyncScheduler._internal();
  AutoSyncScheduler._internal();

  final _hotResourcesGate = IptvResourceLoadGate<bool>();

  Future<void> checkAndExecuteAutoSync() async {
    if (!SettingsService.to.iptv.isAutoSyncEnabled.v) return;

    final db = DbService.to.db;
    final int hoursInterval = SettingsService.to.iptv.normalizeCurrentAutoSyncHours();
    final Duration checkInterval = Duration(hours: hoursInterval);

    try {
      final expiredPlaylists = await db.getExpiredNetworkProviders(checkInterval);
      for (var playlist in expiredPlaylists) {
        await IptvSyncEngine.instance.syncPlaylist(playlist);
      }
    } catch (e) {
      log("Auto sync background task working failed: $e");
    }
  }

  Future<bool> loadHotResources() => _hotResourcesGate.run(_loadHotResources);

  Future<bool> _loadHotResources() {
    // The hot list's subscription URL is user-manageable in settings -> IPTV; this
    // falls back to the built-in default when no override is set.
    final iptvUrl = SettingsService.to.iptv.effectiveHotResourceUrl;
    return IptvImportManager().importFromNetworkUrl(
      iptvUrl,
      AppPathManager.iptvHotFile,
      forceUpdate: true,
      showTips: false,
      isHot: true,
    );
  }
}

/// Coalesces simultaneous feature-entry requests into one import without
/// caching a failure or a completed operation forever.
@visibleForTesting
class IptvResourceLoadGate<T> {
  Future<T>? _inFlight;

  Future<T> run(Future<T> Function() operation) {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;

    late final Future<T> tracked;
    tracked = Future<T>.sync(operation).whenComplete(() {
      if (identical(_inFlight, tracked)) _inFlight = null;
    });
    _inFlight = tracked;
    return tracked;
  }
}
