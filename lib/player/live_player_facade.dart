import 'dart:async';
import 'dart:io';
import 'models/player_engine.dart';
import 'package:flutter/material.dart';
import 'package:rxdart/rxdart.dart' hide Rx;
import 'package:media_core/media_core.dart';
import 'package:media_core_live/media_core_live.dart';
import 'package:media_core_media_kit/media_core_media_kit.dart' show kMediaKitCustomInputKey, MediaKitPlayerAdapter;
import 'native/native_video_output.dart';
import 'native/video_stall_probe.dart';
import '../core/utils/core_log.dart';
import '../services/settings/settings.dart';
import 'core/playback_header_resolver.dart';
import 'core/flv_legacy_hevc_relay.dart';
import 'core/flv_splice_relay.dart';
import 'core/multicast_relay.dart';
import 'core/owned_input_opener.dart';
import 'core/playback_proxy_policy.dart';
import 'core/dummy_video_policy.dart';
import '../app/consts/app_theme_consts.dart';
import 'package:pure_live/core/models/live_room/live_room.dart';

/// App-facing facade over media_core's [LivePlaybackController].
///
/// Keeps the surface the features already consume — BehaviorSubject
/// state, videoKey bumps, engine switching, fit and volume — while
/// the watchdog / line / engine recovery runs inside media_core.
///
/// Playback state and errors are surfaced as-is: [PlayerCoreState] and
/// [PlayerFailure]. No app-side wrapper types are introduced.
///
/// ```text
/// features ──▶ LivePlayerFacade ──▶ LivePlaybackController (media_core)
///                    │                     └── PlayerKernel / adapters
///                    └── PlayerVideo.build() (owned by each adapter)
/// ```
final class LivePlayerFacade {
  /// Creates the facade.
  LivePlayerFacade(PlayerKernel kernel, {required PlayerEngine defaultEngine, this._onPreferredEngineChanged})
    : preferredEngine = defaultEngine {
    _controller = LivePlaybackController(kernel, onEngineFallbackSources: _refreshEngineFallbackSources);

    // The app lifecycle is the source of truth the handle's lifecycle
    // state machine was always meant to consume: backgrounding auto-pauses
    // the live player, foregrounding re-arms it (without auto-play). The
    // driver resolves the current handle per event, so it survives engine
    // switches.
    _appLifecycle = AppLifecycleDriver(
      resolve: () => _controller.handle,
      // Backgrounding must also stand the live controller's watchdogs down,
      // or its unexpected-pause recovery quietly resumes playback in the
      // background.
      onBackgrounded: (_) => _controller.noteBackgrounded(),
    );

    _bindController();
  }

  /// The engine the app prefers for the next session.
  PlayerEngine preferredEngine;

  /// Called before the sweep switches to [nextEngine], when every line
  /// failed on the current engine.
  ///
  /// Signed live URLs are usually single-use — the first engine's attempt
  /// consumes them — so the app should refetch fresh play URLs here and
  /// return them. Return an empty list (or leave this null) to reuse the
  /// lines the request already carries. The sweep restarts from line 0
  /// with the refreshed URLs.
  Future<List<String>> Function(String nextEngine)? onEngineFallbackUrls;

  /// When a leased source's URL stops working (Douyu's anonymous original
  /// quality carries `expire=300`), for the renewal that happens underneath the
  /// stream. Assigned by the live page: only it can ask the site layer, and the
  /// lease has to keep the room *and* the quality the player was opened with.
  DateTime? Function(String url)? onLeaseRefreshAt;

  /// Fetches fresh lines for that same room and quality.
  ///
  /// An expiring FLV is renewed with a URL that has never been opened, which is
  /// exactly what the recovery resolver already does. Returning an empty list
  /// leaves the current connection in place for the player's own recovery.
  Future<List<String>> Function()? onLeaseRenewalUrls;

  /// Headers the current request was built with, reused when the
  /// engine-fallback resolver hands over fresh URLs.
  Map<String, String> _lastHeaders = const <String, String>{};

  /// Original un-intercepted URLs of the active request, kept so engine
  /// switches can rebuild loopback relays for the target backend when no
  /// recovery URLs are returned.
  List<String> _lastRawUrls = const <String>[];

  /// CDNs observed serving legacy "codec id 12" HEVC FLV.
  ///
  /// The bundled libmpv ships FFmpeg 7.1, which only learned that spelling in
  /// 8.0 and therefore drops the video stream (audio keeps playing). Such a
  /// source is routed through a local rewrite relay that changes the tag header
  /// only; ordinary FLV keeps its direct connection. Which CDNs do this is
  /// deployment knowledge (and depends on individual broadcasters' encoders),
  /// so the list lives with the app, not in the player.
  static const Set<String> _legacyHevcFlvHosts = <String>{
    '.livetech.shopee.co.id',
    '.livestream.shopee.co.id',
    '.17app.co',
  };

  /// Relays started for the sources of the current request. Each one owns the
  /// CDN connection for the player, so it lives exactly as long as the lines it
  /// was built for: a new request (or teardown) retires them all.
  final List<FlvLegacyHevcRelay> _sourceRelays = <FlvLegacyHevcRelay>[];

  /// Splicers started for sources whose URL lease ends mid-playback. Same
  /// lifetime rule as [_sourceRelays], for the same reason.
  final List<FlvSpliceRelay> _spliceRelays = <FlvSpliceRelay>[];

  /// Multicast/RTP loopback relays started for IPTV sources of the current
  /// request. Same lifetime rule as [_sourceRelays].
  final List<MulticastRelay> _multicastRelays = <MulticastRelay>[];

  /// Monotonically bumped every time [_closeSourceRelays] retires active relays
  /// so an in-flight pre-warmed [MulticastRelay.start] closes immediately if it
  /// completes after its batch was already retired.
  int _relayGeneration = 0;

  /// Whether this request routes its loopback lines through the owned
  /// custom-input channel.
  ///
  /// Android + media_kit starts only: the opener is the media_kit adapter's
  /// contract, and every other engine still needs the plain loopback HTTP
  /// url it can open by itself.
  bool _ownsLoopbackInputs(String backend) => Platform.isAndroid && backend == BackendIds.mediaKit;

  /// Wraps [source] as a custom-input source carrying [recipe].
  ///
  /// The real (loopback or fallback) URL never enters the kernel's books:
  /// `owned://<host>` is all the logs and the quality surface see, and the
  /// recipe re-acquires the relay on every open instead of reusing a
  /// bootstrap URL.
  PlayerSource _ownedSource(PlayerSource source, OwnedInputRecipe recipe) {
    return source.copyWith(
      uri: Uri(scheme: 'owned', path: '/${source.uri.host}'),
      protocol: SourceProtocol.custom,
      headers: null,
      metadata: <String, Object?>{...source.metadata, kMediaKitCustomInputKey: recipe},
    );
  }

  /// Routes one source through the relay it needs, if any.
  ///
  /// A source whose URL lease ends mid-playback is spliced first: the relay
  /// renews the URL underneath one continuous stream, so the player never sees
  /// the cut (and never reopens the line, which is where a CDN or a decoder
  /// failure would otherwise burn the line). Only sources that carry no lease
  /// fall through to the rewrite relay.
  ///
  /// A relay that cannot start is not fatal: the source keeps its direct URL
  /// and behaves exactly as it would without this interception.
  Future<PlayerSource> _interceptSource(
    PlayerSource source,
    List<String> lines, {
    required String backend,
    bool prewarmMulticast = false,
  }) async {
    final url = source.uri.toString();
    final owns = _ownsLoopbackInputs(backend);

    final spliced = await _interceptLeasedSource(source, lines, owns: owns);

    if (spliced != null) return spliced;

    if (MulticastRelay.appliesTo(url)) {
      if (owns) {
        // Pre-start the background multicast isolate for the primary line so
        // IGMP join + PAT/PMT/Keyframe alignment overlap with controller
        // teardown, mpv property setup, and loopback TCP connect.
        final int relayGeneration = _relayGeneration;
        Future<MulticastRelay>? prewarmed = prewarmMulticast ? MulticastRelay.start(url) : null;
        if (prewarmed != null) {
          unawaited(
            prewarmed.then(
              (relay) {
                if (_disposed || relayGeneration != _relayGeneration) {
                  unawaited(relay.close());
                  return;
                }
                _multicastRelays.add(relay);
              },
              onError: (Object _) {},
            ),
          );
        }
        return _ownedSource(source, () async {
          try {
            final pending = prewarmed;
            prewarmed = null;
            final MulticastRelay relay;
            if (pending != null) {
              final candidate = await pending;
              if (!candidate.isClosed) {
                relay = candidate;
              } else {
                relay = await MulticastRelay.start(url);
                _multicastRelays.add(relay);
              }
            } else {
              relay = await MulticastRelay.start(url);
              _multicastRelays.add(relay);
            }
            return OwnedInputLease(
              relay.inputUri,
              // TsStartAligner delivers PAT+PMT+Keyframe at byte 0, so a tight
              // probe window prevents avformat_find_stream_info from stalling
              // on sparse/unknown secondary PMT tracks while still covering
              // ~0.5s of 40 Mbps 4K HEVC. Carrier LAN multicast arrives at
              // exact 1.0x real-time with no CDN burst, so a 0.25s
              // cache-pause-wait avoids the 3-second frame-1 stall on 4K 50fps
              // channels without touching media_kit's demuxer-lavf-o whitelist.
              mpvProperties: const <String, String>{
                'demuxer-lavf-probesize': '2097152',
                'demuxer-lavf-analyzeduration': '0.5',
                'cache-pause-wait': '0.25',
                'cache-pause-initial': 'no',
                'demuxer-readahead-secs': '2',
              },
              onClose: relay.close,
            );
          } catch (error) {
            debugPrint('MulticastRelay start failed: $error');
            return OwnedInputLease(source.uri, onClose: () async {});
          }
        });
      }
      try {
        final relay = await MulticastRelay.start(url);
        _multicastRelays.add(relay);
        return source.copyWith(uri: relay.inputUri, headers: null);
      } catch (error) {
        debugPrint('MulticastRelay start failed: $error');
        return source;
      }
    }

    if (!FlvLegacyHevcRelay.appliesTo(url, hostSuffixes: _legacyHevcFlvHosts)) {
      return source;
    }

    // The relay holds the source headers and carries them upstream itself;
    // handing them to a loopback request would only leak them into the
    // native player's logs.
    final headers = source.hasHeaders ? Map<String, String>.of(source.headers!.values) : const <String, String>{};

    if (owns) {
      return _ownedSource(source, () async {
        try {
          final relay = await FlvLegacyHevcRelay.start(
            url,
            headers,
            findProxy: (uri) => PlaybackProxyPolicy.currentDirectiveFor(uri),
            hostSuffixes: _legacyHevcFlvHosts,
          );
          _sourceRelays.add(relay);
          return OwnedInputLease(relay.inputUri, onClose: relay.close);
        } catch (error) {
          debugPrint('FlvLegacyHevcRelay start failed: $error');
          // The same escape the direct interception has: keep the line and
          // its headers, play it without the relay.
          return OwnedInputLease(source.uri, headers: headers.isEmpty ? null : headers, onClose: () async {});
        }
      });
    }

    try {
      final relay = await FlvLegacyHevcRelay.start(
        url,
        headers,
        findProxy: (uri) => PlaybackProxyPolicy.currentDirectiveFor(uri),
        hostSuffixes: _legacyHevcFlvHosts,
      );

      _sourceRelays.add(relay);

      return source.copyWith(uri: relay.inputUri, headers: null);
    } catch (error) {
      debugPrint('FlvLegacyHevcRelay start failed: $error');

      return source;
    }
  }

  /// Routes a source whose URL stops working mid-stream (Douyu's anonymous
  /// original quality carries `expire=300`) through the splicer.
  ///
  /// Returns `null` when this source has no lease the app knows about; the
  /// caller then decides whether the rewrite relay applies. The lease comes
  /// from the live page, which alone can resolve a replacement for the same
  /// room and quality.
  Future<PlayerSource?> _interceptLeasedSource(PlayerSource source, List<String> lines, {required bool owns}) async {
    final refreshAtFor = onLeaseRefreshAt;
    final renewUrls = onLeaseRenewalUrls;

    if (refreshAtFor == null || renewUrls == null) return null;

    final url = source.uri.toString();
    final refreshAt = refreshAtFor(url);

    if (!FlvSpliceRelay.appliesTo(url, refreshAt: refreshAt)) return null;

    // Keep the line the viewer is on when the fresh list still has it: the
    // splice follows the room's timestamps, and another CDN of the same room
    // carries the same content. When the current upstream repeatedly drops
    // video GOPs (current.degraded), rotate to the next CDN line.
    var activeLine = lines.indexOf(url);

    final headers = source.hasHeaders ? Map<String, String>.of(source.headers!.values) : const <String, String>{};

    Future<FlvSpliceRelay?> start() async {
      try {
        final relay = await FlvSpliceRelay.start(
          FlvLeasedSource(source.uri, refreshAt: refreshAt),
          renew: (current) async {
            final rawAvailable = (await renewUrls()).where((value) => value.trim().isNotEmpty).toList(growable: false);
            final flvOnly = rawAvailable.where((value) {
              final uri = Uri.tryParse(value);
              return uri != null && uri.path.toLowerCase().endsWith('.flv');
            }).toList(growable: false);
            final available = flvOnly.isNotEmpty ? flvOnly : rawAvailable;

            if (available.isEmpty) {
              throw StateError('No renewed FLV source');
            }

            if (current.degraded && available.length > 1) {
              final base = activeLine >= 0 && activeLine < available.length ? activeLine : 0;
              var picked = (base + 1) % available.length;
              for (var offset = 1; offset < available.length; offset++) {
                final idx = (base + offset) % available.length;
                final candidateHost = Uri.tryParse(available[idx])?.host;
                if (candidateHost != null && candidateHost != current.url.host) {
                  picked = idx;
                  break;
                }
              }
              activeLine = picked;
            }

            final next = activeLine >= 0 && activeLine < available.length ? available[activeLine] : available.first;

            return FlvLeasedSource(Uri.parse(next), refreshAt: refreshAtFor(next));
          },
          headers: headers,
          findProxy: (uri) => PlaybackProxyPolicy.currentDirectiveFor(uri),
        );

        _spliceRelays.add(relay);

        return relay;
      } catch (error) {
        debugPrint('FlvSpliceRelay start failed: $error');

        return null;
      }
    }

    // The relay holds the source headers and carries them upstream itself;
    // handing them to a loopback request would only leak them into the
    // native player's logs.

    if (owns) {
      return _ownedSource(source, () async {
        final relay = await start();
        if (relay == null) {
          return OwnedInputLease(source.uri, headers: headers.isEmpty ? null : headers, onClose: () async {});
        }
        return OwnedInputLease(relay.inputUri, onClose: relay.close);
      });
    }

    final relay = await start();
    if (relay == null) return null;

    return source.copyWith(uri: relay.inputUri, headers: null);
  }

  Future<List<PlayerSource>> _interceptSources(List<PlayerSource> sources, {required String backend}) async {
    final lines = sources.map((source) => source.uri.toString()).toList(growable: false);
    final intercepted = <PlayerSource>[];
    var prewarmedMulticast = false;

    for (final source in sources) {
      final bool prewarm = !prewarmedMulticast && MulticastRelay.appliesTo(source.uri.toString());
      if (prewarm) prewarmedMulticast = true;
      intercepted.add(await _interceptSource(source, lines, backend: backend, prewarmMulticast: prewarm));
    }

    return List<PlayerSource>.unmodifiable(intercepted);
  }

  /// Retires every relay of the request being replaced, if any.
  Future<void> _closeSourceRelays() async {
    _relayGeneration++;
    final relays = List<FlvLegacyHevcRelay>.of(_sourceRelays);
    final splicers = List<FlvSpliceRelay>.of(_spliceRelays);
    final multicasts = List<MulticastRelay>.of(_multicastRelays);

    _sourceRelays.clear();
    _spliceRelays.clear();
    _multicastRelays.clear();

    for (final relay in relays) {
      await relay.close();
    }

    for (final splicer in splicers) {
      await splicer.close();
    }

    for (final multicast in multicasts) {
      await multicast.close();
    }
  }

  /// The engine a request may start on.
  ///
  /// The legacy-HEVC hosts serve a stream whose FLV spelling the ExoPlayer and
  /// ijkplayer demuxers cannot read at all: Media3's `FlvExtractor` knows only
  /// classic FLV with AVC/AAC, and the FFmpeg inside flv_lzc is 4.0, older than
  /// the 6.1 that learned Enhanced FLV. A request carrying one of those hosts
  /// therefore starts on media_kit — whose libmpv reads the rewritten stream —
  /// instead of spending an attempt on an engine that cannot play it. The sweep
  /// still escalates from there; an explicit engine switch is left alone.
  String _startBackendFor(List<String> urls) {
    final preferred = _backendIdOf(preferredEngine);

    if (preferred == BackendIds.mediaKit || preferred == BackendIds.fvp) {
      return preferred;
    }

    final legacyHevc = urls.any((url) => FlvLegacyHevcRelay.appliesTo(url, hostSuffixes: _legacyHevcFlvHosts));
    if (legacyHevc) return BackendIds.mediaKit;

    // Carrier 4K IPTV multicast streams are 50fps 10-bit HEVC (~40-50 Mbps),
    // which IJK's FFmpeg 4.0 drops to CPU software decoding (pegging all cores
    // and overflowing buffers). Start on media_kit for hardware MediaCodec
    // decoding while still honouring explicit manual engine switches.
    if (preferred == BackendIds.fijk && urls.any(MulticastRelay.appliesTo)) {
      return BackendIds.mediaKit;
    }

    return preferred;
  }

  /// Whether [urls] / [room] belong to an IPTV session.
  ///
  /// IPTV streams stay on their chosen engine (defaulting multicast to `mpv`)
  /// and do not automatically fall back from `mpv` to `ijk`.
  @visibleForTesting
  static bool isIptvPlayback(List<String> urls, {LiveRoom? room}) =>
      room?.normalizedPlatformId == 'iptv' || urls.any(MulticastRelay.appliesTo);

  Future<List<PlayerSource>> _refreshEngineFallbackSources(String nextEngine, List<PlayerSource> currentSources) async {
    final resolver = onEngineFallbackUrls;
    if (resolver == null) {
      return const <PlayerSource>[];
    }

    final urls = await resolver(nextEngine);
    if (urls.isEmpty) {
      return const <PlayerSource>[];
    }

    await _closeSourceRelays();
    return _interceptSources(LiveSourceRequest.fromUrls(urls, headers: _lastHeaders).sources, backend: nextEngine);
  }

  late final LivePlaybackController _controller;

  late final AppLifecycleDriver _appLifecycle;

  // Callback stored through the initializer list.
  // ignore: prefer_initializing_formals
  final void Function(PlayerEngine engine)? _onPreferredEngineChanged;

  // ---------------------------------------------------------------------------
  // Rx state (the legacy surface)
  // ---------------------------------------------------------------------------

  final _stateSubject = BehaviorSubject<PlayerCoreState>.seeded(const PlayerCoreState());

  final _playingSubject = BehaviorSubject<bool>.seeded(false);

  final _errorSubject = PublishSubject<PlayerFailure>();

  final _widthSubject = BehaviorSubject<int?>.seeded(null);

  final _heightSubject = BehaviorSubject<int?>.seeded(null);

  final videoFitIndex = BehaviorSubject<int>.seeded(0);

  final videoKey = BehaviorSubject<ValueKey>.seeded(const ValueKey('video_0'));

  final isVerticalVideo = BehaviorSubject<bool>.seeded(false);

  /// Whether the current surface has a picture to show.
  ///
  /// False whenever there is provably nothing on screen - no player yet, a
  /// source opening, an engine switch in progress, playback stopped - and
  /// true once the adapter reports a decoded frame (video size) or a
  /// playing state. The play page shows its loading overlay while this is
  /// false instead of staring at a black surface.
  final _pictureSubject = BehaviorSubject<bool>.seeded(false);

  /// Picture-availability stream. See [_pictureSubject].
  Stream<bool> get onPictureAvailable => _pictureSubject.stream;

  /// Whether the current surface has a picture right now.
  bool get hasPicture => _pictureSubject.value;

  void _setPictureAvailable(bool available) {
    if (_pictureSubject.value == available) return;
    _pictureSubject.add(available);
  }

  /// Audio-only playback mode, as the play page sees it.
  ///
  /// Seeded from the persisted setting so a room entered after a settings
  /// restore (backup / WebDAV / LAN sync) starts in the right mode.
  final _audioOnlySubject = BehaviorSubject<bool>.seeded(SettingsService.to.playerState.audioOnly);

  /// Audio-only playback mode stream.
  Stream<bool> get onAudioOnlyChanged => _audioOnlySubject.stream;

  /// The session's platform, for the audio-live fallback in the dummy-video
  /// check. Set on play, cleared with the next one.
  String? _currentPlatform;

  /// A video track that carries no picture (placeholder track or audio-live
  /// platform): the room cover shows instead of a black frame.
  final _dummyVideoSubject = BehaviorSubject<bool>.seeded(false);

  Stream<bool> get onDummyVideoChanged => _dummyVideoSubject.stream;

  bool get isDummyVideo => _dummyVideoSubject.value;

  void _updateDummyVideo(int width, int height) {
    final dummy = isDummyVideoSize(width: width, height: height) || isAudioOnlyPlatform(_currentPlatform);
    if (dummy != _dummyVideoSubject.value) _dummyVideoSubject.add(dummy);
  }

  StreamSubscription<PlayerFailure>? _errorSub;
  StreamSubscription<PlayerCoreState>? _stateSub;
  StreamSubscription<PlayerHandle>? _handleSub;
  StreamSubscription<PlayerAdapterEvent>? _adapterSub;
  StreamSubscription<PlayerBackendChange>? _backendChangeSub;

  bool _disposed = false;

  /// Monotonically bumped by every `play`, `playRequest`, and `close` so a
  /// stale teardown from an outgoing route cannot wipe the newly bound handle,
  /// subscriptions, or source relays of a room that opened before it finished.
  int _sessionGeneration = 0;

  // ---------------------------------------------------------------------------
  // Last playback request
  // ---------------------------------------------------------------------------

  /// The last complete source request handed to media_core.
  ///
  /// Keeping the request as one object prevents the URL, fallback lines,
  /// headers and room metadata from drifting apart during an engine switch.
  LiveSourceRequest? _lastRequest;

  // ---------------------------------------------------------------------------
  // Handle / adapter binding
  // ---------------------------------------------------------------------------

  /// The handle whose adapter events are currently bound.
  ///
  /// The controller creates its handle inside its first open(), so binding
  /// before play() would not bind anything. We therefore check the handle
  /// whenever the facade interacts with the controller.
  PlayerHandle? _boundHandle;

  /// Whether the adapter last reported buffering.
  ///
  /// media_core declares buffering the moment open() returns, and that is not
  /// the adapter's opinion. For a live stream it can also be the last state
  /// change there ever is, which leaves the spinner on screen over a picture
  /// that is playing fine. Only the adapter's own report separates the two.
  bool _adapterBuffering = false;

  // ---------------------------------------------------------------------------
  // Engine switch coordination
  // ---------------------------------------------------------------------------

  int _videoKeyGeneration = 0;

  // ---------------------------------------------------------------------------
  // Streams (the legacy surface)
  // ---------------------------------------------------------------------------

  Stream<PlayerCoreState> get onStateChanged => _stateSubject.stream;

  Stream<bool> get onPlaying => _playingSubject.stream;

  Stream<PlayerFailure> get onError => _errorSubject.stream;

  bool get initialized => !_stateSubject.value.disposed;

  bool get isPlayingNow => _playingSubject.value;

  /// The underlying media_core controller.
  LivePlaybackController get controller => _controller;

  // ---------------------------------------------------------------------------
  // Controller binding
  // ---------------------------------------------------------------------------

  /// Binds the controller-level streams.
  ///
  /// Controller streams live for the lifetime of the facade, so these
  /// subscriptions are created once instead of being recreated on every play.
  void _bindController() {
    _stateSub = _controller.onStateChanged.listen(_onLiveStateChanged);

    _errorSub = _controller.onError.listen((failure) {
      if (_disposed) return;
      _errorSubject.add(failure);
    });

    // The controller swaps handles when an engine switch commits. The
    // videoKey bump at that moment replaces the mounted surface exactly
    // when the new engine already has a decoded frame, which is what
    // keeps the engine-switch black flash to a single frame.
    _handleSub = _controller.onHandleChanged.listen((_) {
      if (_disposed) return;
      _bindCurrentHandle();
      _bumpVideoKey();
    });
  }

  /// Makes sure the current controller handle has its adapter events bound.
  void _bindCurrentHandle() {
    if (_disposed) return;
    // The committed player is the one the room shows; after an engine switch
    // it takes the native surface over from the retired one.
    if (_controller.handle?.adapter case final MediaKitPlayerAdapter adapter) {
      NativeVideoOutput.instance.claim(adapter);
      VideoStallProbe.instance.watch(adapter);
    } else {
      VideoStallProbe.instance.stop();
    }

    final handle = _controller.handle;

    if (handle == null) {
      return;
    }

    if (identical(handle, _boundHandle)) {
      return;
    }

    _boundHandle = handle;
    _bindAdapter(handle);

    // Seed from the handle that is already running.
    //
    // Picture availability used to be driven purely by adapter events, and
    // those are one-shot: for a handle that was opened and verified before
    // the facade bound it, the Playing / video-size events have already
    // fired and are never delivered again. The flag then stayed false, the
    // loading overlay stayed up over a playing stream, and the app's 30s
    // stall report turned that into a visible "playback failed". Reading
    // the handle's own mirror at bind time removes the dependency on
    // catching an event that has already passed.
    _setPictureAvailable(handle.isPlaying);
  }

  void _bindAdapter(PlayerHandle handle) {
    unawaited(_adapterSub?.cancel());
    unawaited(_backendChangeSub?.cancel());

    _adapterBuffering = false;

    // The handle's stream, not the adapter instance's: recovery can swap
    // the adapter inside the handle, and a subscription taken from the
    // adapter would go silently dead at that moment — playing/size updates
    // would stop while the new engine played on.
    _adapterSub = handle.adapterEvents.listen(_onAdapterEvent, onError: (Object _) {});

    // A recovery engine swap must rebuild the video surface: the widget
    // tree still holds the previous adapter's texture.
    _backendChangeSub = handle.backendChanges.listen((_) => _bumpVideoKey());
  }

  void _onAdapterEvent(PlayerAdapterEvent event) {
    if (_disposed) return;

    if (event is PlayerAdapterPlaying) {
      _adapterBuffering = false;
      _playingSubject.add(true);
      _setPictureAvailable(true);
      return;
    }

    if (event is PlayerAdapterPaused) {
      _playingSubject.add(false);
      // A pause is not the end of the room, and ExoPlayer reports one for every
      // buffering hiccup (`onIsPlayingChanged` is playWhenReady && READY). Only
      // [PlayerAdapterStopped] and close() release the background wallpaper:
      // toggling it here tore the wallpaper's decoder down and rebuilt it on
      // every rebuffer, which flickered on Android TV.
      return;
    }

    if (event is PlayerAdapterStopped) {
      _adapterBuffering = false;
      _playingSubject.add(false);
      _setPictureAvailable(false);
      return;
    }

    if (event case PlayerAdapterBuffering(buffering: final buffering)) {
      _adapterBuffering = buffering;
      return;
    }

    if (event case PlayerAdapterVideoSizeChanged(width: final width, height: final height)) {
      _widthSubject.add(width);
      _heightSubject.add(height);
      isVerticalVideo.add(height >= width);
      _updateDummyVideo(width, height);

      // A video-size report means a frame was decoded and laid out: the
      // surface has a picture even if the playing event is still pending.
      _setPictureAvailable(true);
    }
  }

  void _onLiveStateChanged(PlayerCoreState state) {
    if (_disposed) return;

    // media_core raises buffering the moment open() returns, and for a live
    // stream that declaration can be the last state change there ever is -
    // which pins the spinner over a picture that is playing fine. Only a
    // buffering state reported by the adapter itself is considered real.
    //
    // When media_core reports synthetic buffering while the adapter is already
    // playing, mirror the state as playing so the controller/UI does not remain
    // stuck in buffering.
    if (state.playback == PlayerPlaybackState.buffering && !_adapterBuffering) {
      _stateSubject.add(state.copyWith(playback: PlayerPlaybackState.playing));
      return;
    }

    // Picture availability follows the controller's own state machine, so
    // it does not depend on catching a one-shot adapter event: playing
    // means frames are on screen, opening/idle/stopped means they are not.
    // A synthetic buffering declaration is deliberately not treated as
    // "no picture" - it is the state open() returns in, and the adapter's
    // own report is what decides whether anything is actually buffering.
    switch (state.playback) {
      case PlayerPlaybackState.playing:
        _setPictureAvailable(true);
      case PlayerPlaybackState.opening:
      case PlayerPlaybackState.idle:
      case PlayerPlaybackState.stopped:
        _setPictureAvailable(false);
      case PlayerPlaybackState.paused:
      case PlayerPlaybackState.buffering:
      case PlayerPlaybackState.seeking:
      case PlayerPlaybackState.stopping:
      case PlayerPlaybackState.completed:
      case PlayerPlaybackState.error:
        break;
    }

    _stateSubject.add(state);
  }

  // ---------------------------------------------------------------------------
  // Playback
  // ---------------------------------------------------------------------------

  /// Starts playing [url] with [playUrls] as fallback lines.
  Future<void> play(String url, List<String> playUrls, Map<String, String> headers, {LiveRoom? room}) async {
    if (_disposed) {
      throw StateError('LivePlayerFacade has already been disposed');
    }

    final sourceUrl = url.trim();

    if (sourceUrl.isEmpty) {
      throw ArgumentError('Remote playback source is empty');
    }

    final int generation = ++_sessionGeneration;

    // Reset per session: the previous room's dummy verdict must not carry
    // over while the first frame of this one is still pending.
    _currentPlatform = room?.platform;
    if (_dummyVideoSubject.value) _dummyVideoSubject.add(false);

    // With no explicit headers, resolve them per platform (UA /
    // referer the live site requires).
    Map<String, String> effectiveHeaders = headers;

    if (headers.isEmpty && room != null && room.platform.isNotEmpty && !MulticastRelay.appliesTo(sourceUrl)) {
      effectiveHeaders = await PlaybackHeaderResolver.resolve(
        platform: room.platform,
        roomId: room.roomId,
        roomHeaders: room.httpHeaders,
      );
      if (_disposed || generation != _sessionGeneration) return;
    }

    final urls = <String>[
      if (playUrls.isEmpty) sourceUrl else ...[sourceUrl, ...playUrls.where((value) => value != sourceUrl)],
    ];

    _lastHeaders = effectiveHeaders;
    _lastRawUrls = urls;

    // A new request replaces the old lines, so the relays that served them are
    // retired first; the sources of this request get their own.
    await _closeSourceRelays();
    if (_disposed || generation != _sessionGeneration) return;

    // Pin the engine the user chose: the explicit preference cannot lose a
    // tie-break. Close/play ordering is the controller queue's job now.
    final startBackend = _startBackendFor(urls);
    final bool isIptv = isIptvPlayback(urls, room: room);

    final request = LiveSourceRequest(
      sources: await _interceptSources(
        LiveSourceRequest.fromUrls(urls, headers: effectiveHeaders, title: room?.title).sources,
        backend: startBackend,
      ),
      title: room?.title,
      allowEngineFallback: isIptv ? false : null,
    );
    if (_disposed || generation != _sessionGeneration) return;

    // Remember the complete request before opening it.
    //
    // An engine switch can happen immediately after play() returns, so the
    // replay path must have the exact same source information available.
    _lastRequest = request;

    await _controller.play(request, preferredBackend: startBackend);
    if (_disposed || generation != _sessionGeneration) return;

    // The controller creates the handle during open(). Bind whatever is
    // current after the queued task settled.
    _bindCurrentHandle();

    // Apply the audio-only preference to the freshly bound adapter; the
    // controller remembers it and re-applies it across engine switches.
    await setAudioOnly(SettingsService.to.playerState.audioOnly);
    if (_disposed || generation != _sessionGeneration) return;

    if (room != null) {
      await setVolume(1.0);
    }
    if (_disposed || generation != _sessionGeneration) return;

    // Some adapters can replace their handle during the open/recovery path.
    // Check once more after all adapter configuration has completed.
    _bindCurrentHandle();
  }

  /// Replays the current source.
  Future<void> retry() async {
    if (_disposed) return;

    await _controller.retry();
    _bindCurrentHandle();
  }

  /// Toggles play/pause.
  Future<void> togglePlayPause() async {
    if (_disposed) return;

    await _controller.togglePlayPause();
    _bindCurrentHandle();
  }

  /// Pauses playback.
  Future<void> pause() async {
    if (_disposed) return;

    await _controller.pause();
  }

  /// Resumes playback.
  Future<void> resume() async {
    if (_disposed) return;

    await _controller.resume();
    _bindCurrentHandle();
  }

  /// Stops playback and releases the player.
  Future<void> close() async {
    if (_disposed) return;
    final int generation = ++_sessionGeneration;
    VideoStallProbe.instance.stop();
    await _controller.close();
    if (_disposed || generation != _sessionGeneration) return;
    await _closeSourceRelays();
    if (_disposed || generation != _sessionGeneration) return;
    _boundHandle = null;
    _adapterBuffering = false;
    _playingSubject.add(false);
    await _adapterSub?.cancel();
    _adapterSub = null;
    await _backendChangeSub?.cancel();
    _backendChangeSub = null;
  }

  /// Sets the volume (0.0–1.0).
  /// Sets the volume (0.0–1.0).
  Future<void> setVolume(double volume) async {
    if (_disposed) {
      return;
    }

    final normalized = volume.clamp(0.0, 1.0);

    await _controller.setVolume(normalized);
  }

  /// Whether playback is restricted to the audio track.
  bool get isAudioOnly => _audioOnlySubject.value;

  /// Restricts playback to the audio track.
  ///
  /// [isAudioOnlySubject] is the surface the UI listens to: the audio-only
  /// panel replaces the video surface on the play page, and it has to
  /// appear even when the active engine cannot switch its video track off
  /// (see `BetterPlayerAdapter`). The track switch itself is the
  /// controller's business — it stores the preference, applies it to the
  /// adapter that declares [PlayerAdapterCapabilities.supportsAudioOnly],
  /// and re-applies it whenever a new adapter is bound.
  Future<void> setAudioOnly(bool audioOnly) async {
    if (_disposed) return;

    if (_audioOnlySubject.value != audioOnly) {
      _audioOnlySubject.add(audioOnly);
    }

    await _controller.setAudioOnly(audioOnly);
  }

  // ---------------------------------------------------------------------------
  // Engine switching
  // ---------------------------------------------------------------------------

  /// Switches the engine, disposing the player that runs now.
  ///
  /// [resumeCurrentSource] re-opens the remembered request; the settings
  /// page passes false so the last room does not restart behind the
  /// settings screen.
  ///
  /// Close and play are tasks on the controller's queue, so they run in
  /// order and nothing can interleave: no delayed replay, no stale-request
  /// race. A switch is simply two consecutive tasks.
  Future<void> switchEngine(PlayerEngine engine, {bool isManual = false, bool resumeCurrentSource = true}) async {
    if (_disposed) return;

    preferredEngine = engine;

    if (isManual) {
      _onPreferredEngineChanged?.call(engine);
    }

    var request = _lastRequest;

    // Unmount the surface first: the retired adapter's widget must leave
    // the tree before its texture is disposed.
    _bumpVideoKey();

    await close();

    if (_disposed || !resumeCurrentSource || request == null || request.sources.isEmpty) {
      return;
    }

    // Manual engine switch runs the same single-use-URL refresh as the
    // sweep's engine fallback: the lines in the remembered request were
    // consumed by the engine that just retired, so replaying them on the
    // new engine fails on an expired signature before playback even
    // starts. An empty or failed refresh keeps the existing lines.
    final refresh = onEngineFallbackUrls;
    var refreshed = false;

    if (refresh != null) {
      try {
        final fresh = await refresh(_backendIdOf(engine));

        if (fresh.isNotEmpty) {
          // Fresh lines replace the remembered ones, so the relays of those are
          // retired and the new lines get their own.
          await _closeSourceRelays();

          request = LiveSourceRequest(
            sources: await _interceptSources(
              LiveSourceRequest.fromUrls(fresh, headers: _lastHeaders, title: request.title).sources,
              backend: _backendIdOf(engine),
            ),
            title: request.title,
            allowEngineFallback: request.allowEngineFallback,
          );
          refreshed = true;
        }
      } catch (_) {
        // Keep the remembered request; the sweep reports the failure.
      }
    }

    // close() above retired any active multicast relay; rebuild it for the new
    // engine when no fresh lines were supplied.
    if (!refreshed && _lastRawUrls.any(MulticastRelay.appliesTo)) {
      final currentTitle = request?.title;
      final allowFallback = request?.allowEngineFallback;
      request = LiveSourceRequest(
        sources: await _interceptSources(
          LiveSourceRequest.fromUrls(_lastRawUrls, headers: _lastHeaders, title: currentTitle).sources,
          backend: _backendIdOf(engine),
        ),
        title: currentTitle,
        allowEngineFallback: allowFallback,
      );
    }

    await playRequest(request!);
  }

  /// Plays a previously built request as-is.
  Future<void> playRequest(LiveSourceRequest request) async {
    if (_disposed) return;

    final int generation = ++_sessionGeneration;

    _lastRequest = request;

    await _controller.play(request, preferredBackend: _backendIdOf(preferredEngine));
    if (_disposed || generation != _sessionGeneration) return;

    _bindCurrentHandle();

    await setAudioOnly(SettingsService.to.playerState.audioOnly);
    if (_disposed || generation != _sessionGeneration) return;

    _bindCurrentHandle();
  }

  /// The backend id [engine] is registered under.
  ///
  /// Exhaustive over [PlayerEngine] on purpose: a `default:` branch is how
  /// `fvp` silently became `mpv` — the setting was stored and passed along
  /// correctly, and then the last conversion turned "fvp" into "mpv". A switch
  /// expression over the enum without a default makes the next engine a
  /// compile error instead.
  String _backendIdOf(PlayerEngine engine) => switch (engine) {
    PlayerEngine.mediaKit => BackendIds.mediaKit,
    PlayerEngine.fijk => BackendIds.fijk,
    PlayerEngine.betterPlayer => BackendIds.betterPlayer,
    PlayerEngine.fvp => BackendIds.fvp,
  };

  /// Returns the engine currently in use.
  ///
  /// The ids come from the library, so this one needs a fallback — but the
  /// engines this app registers are all named, and an unlisted one used to be
  /// reported as media_kit while it played.
  PlayerEngine get currentEngine => switch (_controller.backendId) {
    BackendIds.fijk => PlayerEngine.fijk,
    BackendIds.betterPlayer => PlayerEngine.betterPlayer,
    BackendIds.fvp => PlayerEngine.fvp,
    _ => PlayerEngine.mediaKit,
  };

  // ---------------------------------------------------------------------------
  // Request metadata
  // ---------------------------------------------------------------------------

  // ---------------------------------------------------------------------------
  // Fit
  // ---------------------------------------------------------------------------

  /// Changes the viewport fit by index into the app fit list.
  void changeVideoFit(int index) {
    final fitList = AppThemeConsts.videoFitList;

    if (index < 0 || index >= fitList.length) {
      return;
    }

    videoFitIndex.add(index);
    _applyVideoFit(fitList[index]);
  }

  void _applyVideoFit(BoxFit fit) {
    // The fit lives on the PlayerVideo contract itself — every video-capable
    // adapter owns its fit notifier, so no per-adapter downcast is needed.
    if (_controller.handle?.adapter case final PlayerVideo video) video.setVideoFit(fit);
  }

  // ---------------------------------------------------------------------------
  // Video widget
  // ---------------------------------------------------------------------------

  /// Builds the current video widget.
  ///
  /// Returns a black placeholder while no player is active.
  Widget getVideoWidget(int fitIndex, {Widget? controls, required List<BoxFit> fitList}) {
    // The native surface lives outside the per-engine subtree: it is mounted
    // with the room, before any player exists, and outlives engine switches.
    final bool native = NativeVideoOutput.active;
    final Widget adapterView = StreamBuilder<ValueKey>(
        stream: videoKey.stream,
        initialData: videoKey.value,
        builder: (context, _) {
          final handle = _controller.handle;
          final adapter = handle?.adapter;

          if (adapter == null) {
            // Over the native surface stay clear: the player draws into it
            // before the controller hands the handle over.
            return native ? const SizedBox.expand() : const ColoredBox(color: Colors.black);
          }

          return KeyedSubtree(key: ValueKey('${videoKey.value}_${adapter.id}'), child: _buildAdapterView(adapter));
        },
    );
    if (native) {
      // NativeVideoSurfaceHost paints its own shrinking black room ground so
      // the uncovered Home page stays transparent around it during exit.
      return Stack(fit: StackFit.expand, children: [const NativeVideoSurfaceHost(), adapterView]);
    }
    return Container(color: Colors.black, child: adapterView);
  }

  /// Builds the live surface of [adapter].
  Widget _buildAdapterView(PlayerAdapter adapter) {
    // Native video output: the room's NativeVideoSurfaceHost, below this
    // subtree, shows the picture; this layer stays transparent over it.
    if (NativeVideoOutput.active && adapter is MediaKitPlayerAdapter && adapter.available) {
      return const SizedBox.expand();
    }

    if (adapter case final PlayerVideo video) {
      // The native surface this player rendered through earlier left the
      // texture output idle; it has to draw again before the texture is shown.
      if (adapter is MediaKitPlayerAdapter) NativeVideoOutput.instance.restoreTextureIfNeeded(adapter);
      return video.build();
    }

    return const ColoredBox(color: Colors.black);
  }

  void _bumpVideoKey() {
    try {
      CoreLog.i('[video-probe] video surface rebuilt (handle ${_controller.handle?.adapter.id ?? '-'})');
    } catch (_) {}
    videoKey.add(ValueKey('video_${++_videoKeyGeneration}'));
  }

  // ---------------------------------------------------------------------------
  // Presentation visibility (watchdog hint)
  // ---------------------------------------------------------------------------
  // ---------------------------------------------------------------------------
  // Dispose
  // ---------------------------------------------------------------------------

  /// Releases the facade.
  Future<void> dispose() async {
    if (_disposed) return;

    _disposed = true;
    VideoStallProbe.instance.stop();

    await _closeSourceRelays();

    await _stateSub?.cancel();
    await _errorSub?.cancel();
    await _handleSub?.cancel();
    await _adapterSub?.cancel();

    _stateSub = null;
    _errorSub = null;
    _handleSub = null;
    _adapterSub = null;

    _boundHandle = null;
    _adapterBuffering = false;

    await _backendChangeSub?.cancel();
    _backendChangeSub = null;

    _appLifecycle.dispose();

    await _controller.dispose();

    await _stateSubject.close();
    await _playingSubject.close();
    await _errorSubject.close();
    await _widthSubject.close();
    await _heightSubject.close();
    await isVerticalVideo.close();
    await _dummyVideoSubject.close();
    await _pictureSubject.close();
    await videoFitIndex.close();
    await videoKey.close();
    await _audioOnlySubject.close();
  }
}
