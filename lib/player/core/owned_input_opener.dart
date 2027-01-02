import 'dart:async';

import 'package:media_core_media_kit/media_core_media_kit.dart' as mk;
import 'package:pure_live/core/utils/core_log.dart';

/// One caller-owned loopback input handed to a kernel player at open time.
///
/// [close] is idempotent: the opener retires a replaced lease while the
/// facade's request teardown may close the same lease too.
class OwnedInputLease {
  OwnedInputLease(this.uri, {this.headers, this.mpvProperties, required this.onClose});

  final Uri uri;

  /// Request headers, only for a lease that falls back to a direct remote
  /// URL — a loopback relay carries its own upstream headers.
  final Map<String, String>? headers;

  /// Per-open mpv properties applied before `open()` and restored to
  /// [mpvRestoreDefaults] when a subsequent open does not set them.
  final Map<String, String>? mpvProperties;

  final Future<void> Function() onClose;

  Future<void>? _closing;

  /// Whether this lease is a local relay input rather than a direct remote
  /// fallback.
  bool get isLoopback => uri.host == '127.0.0.1' || uri.host == 'localhost';

  Future<void> close() => _closing ??= onClose();
}

/// Produces exactly one owned input per call.
///
/// A fresh relay (or replacement of a dead one) is acquired on every open,
/// never a reused bootstrap URL.
typedef OwnedInputRecipe = Future<OwnedInputLease> Function();

OwnedInputRecipe? asOwnedInputRecipe(Object? recipe) => recipe is OwnedInputRecipe ? recipe : null;

/// Baseline mpv values restored when an earlier owned lease overrode them.
const Map<String, String> _mpvPropertyBaselines = <String, String>{
  'demuxer-lavf-probesize': '1048576',
  'demuxer-lavf-analyzeduration': '1',
  'cache-pause-wait': '3',
  'cache-pause-initial': 'no',
  'demuxer-readahead-secs': '10',
};

class _OwnedLeaseState {
  OwnedInputLease? active;
  final Set<String> overriddenProperties = <String>{};
  StreamSubscription<String>? errorLogSub;
}

/// Lease bookkeeping per kernel player, so a reopen on the same engine
/// retires the input the previous open carried before starting a new one.
final Expando<_OwnedLeaseState> _ownedStates = Expando<_OwnedLeaseState>();

/// media_core `customInputOpener` for the media_kit adapter.
///
/// A source carrying [mk.kMediaKitCustomInputKey] is opened through here
/// instead of the adapter's plain `player.open(Media(uri))`. The proxy is
/// cleared per open — the adapter's session option was snapshotted at
/// creation and a loopback line must never travel through it — and the
/// lease travels with the player, not with the request.
Future<void> openOwnedInputOnKernelPlayer(dynamic player, Object recipe) async {
  final owned = asOwnedInputRecipe(recipe);
  if (owned == null) {
    throw ArgumentError.value(recipe, 'recipe', 'Not an owned-input recipe');
  }

  final mkPlayer = player as mk.Player;
  final state = _ownedStates[mkPlayer] ??= _OwnedLeaseState();
  state.errorLogSub ??= mkPlayer.stream.error.listen((message) {
    try {
      CoreLog.w('[mpv-owned] error: $message');
    } catch (_) {}
  }, onError: (Object _) {});

  final previous = state.active;
  state.active = null;
  if (previous != null) {
    unawaited(previous.close());
  }

  final lease = await owned();
  state.active = lease;

  try {
    final platform = mkPlayer.platform as dynamic;
    if (lease.isLoopback) {
      // A loopback line must never travel through the session proxy; a
      // direct-fallback lease keeps the proxy the adapter was configured
      // with.
      await platform.setProperty('http-proxy', '');
    }

    final overrides = lease.mpvProperties ?? const <String, String>{};
    for (final key in state.overriddenProperties.toList()) {
      if (!overrides.containsKey(key)) {
        final baseline = _mpvPropertyBaselines[key];
        if (baseline != null) {
          await platform.setProperty(key, baseline);
        }
        state.overriddenProperties.remove(key);
      }
    }
    for (final entry in overrides.entries) {
      await platform.setProperty(entry.key, entry.value);
      state.overriddenProperties.add(entry.key);
    }

    await mkPlayer.open(
      mk.Media(lease.uri.toString(), httpHeaders: lease.headers),
      play: true,
    );
  } catch (error) {
    if (identical(state.active, lease)) {
      state.active = null;
    }
    unawaited(lease.close());
    rethrow;
  }
}
