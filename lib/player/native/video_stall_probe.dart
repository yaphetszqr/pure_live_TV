import 'dart:async';
import 'package:media_core_media_kit/media_core_media_kit.dart';
import 'package:pure_live/core/utils/core_log.dart';
import 'package:pure_live/player/native/native_video_output.dart';
import 'package:pure_live/services/settings/settings.dart';

/// Diagnostics for "the sound keeps playing but the picture freezes".
///
/// Samples the mpv player the room shows once a second. While the position
/// advances, a picture that stopped shows up as the video filter rate falling
/// to almost nothing, or as audio and video drifting apart. The start and the
/// end of such a stall are logged with the full state, plus a short status line
/// every ten seconds, so a local log taken after a freeze shows what mpv and
/// the native surface were doing at that moment.
///
/// Lines land in the local log (Settings → log management) through CoreLog,
/// tagged `[video-probe]`.
class VideoStallProbe {
  VideoStallProbe._();

  static final VideoStallProbe instance = VideoStallProbe._();

  static const Duration _interval = Duration(seconds: 1);
  static const int _heartbeatEvery = 10;

  /// Below this filter rate (frames per second) the picture counts as stopped.
  static const double _stalledFps = 3;

  /// A/V offset (seconds) beyond which the picture counts as stuck behind.
  static const double _stalledAvsync = 1.0;

  /// Dropped frames within one sample worth a line of their own.
  static const int _dropBurst = 15;

  static const List<String> _properties = [
    'time-pos',
    'pause',
    'paused-for-cache',
    'core-idle',
    'eof-reached',
    'vid',
    'avsync',
    'estimated-vf-fps',
    'container-fps',
    'frame-drop-count',
    'decoder-frame-drop-count',
    'vo-delayed-frame-count',
    'mistimed-frame-count',
    'demuxer-cache-duration',
    'video-bitrate',
    'hwdec-current',
    'current-vo',
    'video-params/w',
    'video-params/h',
  ];

  MediaKitPlayerAdapter? _adapter;
  Timer? _timer;

  /// Main-isolate scheduling delay. On this Flutter the UI isolate runs on the
  /// Android main thread, which also composites platform views and runs the
  /// loopback relay's sockets; a busy thread reads the CDN late.
  Timer? _lagTimer;
  static const Duration _lagTick = Duration(milliseconds: 100);
  static const int _lagSpikeMs = 200;
  DateTime? _lagExpected;
  int _lagMaxMs = 0;
  int _lagSpikes = 0;
  bool _sampling = false;
  int _samples = 0;

  double? _lastPos;
  int? _lastDrops;
  int? _lastDecoderDrops;
  DateTime? _stallStart;

  static bool get _shouldCollect {
    if (CoreLog.onPrintLog != null) return true;
    try {
      return SettingsService.to.isInitialized && SettingsService.to.logState.storedEnableLog;
    } catch (_) {
      return false;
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

  /// Starts sampling [adapter], replacing whatever was sampled before.
  void watch(MediaKitPlayerAdapter adapter) {
    if (identical(adapter, _adapter)) return;
    stop();
    _adapter = adapter;
    _timer = Timer.periodic(_interval, (_) => unawaited(_sample()));
    if (_shouldCollect) _ensureLagTimer();
    _logInfo('[video-probe] watching player ${adapter.id} (native output ${NativeVideoOutput.active ? 'on' : 'off'})');
  }

  void _ensureLagTimer() {
    if (_lagTimer != null) return;
    _lagExpected = DateTime.now().add(_lagTick);
    _lagTimer = Timer.periodic(_lagTick, (_) => _onLagTick());
  }

  void _stopLagTimer() {
    _lagTimer?.cancel();
    _lagTimer = null;
    _lagExpected = null;
    _lagMaxMs = 0;
    _lagSpikes = 0;
  }

  void _onLagTick() {
    if (!_shouldCollect) {
      _stopLagTimer();
      return;
    }
    final now = DateTime.now();
    final expected = _lagExpected;
    _lagExpected = now.add(_lagTick);
    if (expected == null) return;
    final late = now.difference(expected).inMilliseconds;
    if (late > _lagMaxMs) _lagMaxMs = late;
    if (late > _lagSpikeMs) {
      _lagSpikes++;
      _logWarn('[video-probe] main thread blocked ${late}ms');
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _lagTimer?.cancel();
    _lagTimer = null;
    if (_adapter != null && _stallStart != null) {
      _logInfo('[video-probe] stopped during a stall of ${_stallSeconds()}s');
    }
    _adapter = null;
    _samples = 0;
    _lagExpected = null;
    _lagMaxMs = 0;
    _lagSpikes = 0;
    _lastPos = null;
    _lastDrops = null;
    _lastDecoderDrops = null;
    _stallStart = null;
  }

  String _stallSeconds() {
    final start = _stallStart;
    if (start == null) return '0';
    return (DateTime.now().difference(start).inMilliseconds / 1000).toStringAsFixed(1);
  }

  Future<void> _sample() async {
    if (_sampling) return;
    if (!_shouldCollect) {
      _stopLagTimer();
      return;
    }
    _ensureLagTimer();
    final MediaKitPlayerAdapter? adapter = _adapter;
    if (adapter == null) return;
    if (!adapter.available) {
      stop();
      return;
    }
    final native = adapter.player.platform;
    if (native is! NativePlayer) return;

    _sampling = true;
    try {
      final values = <String, String>{};
      for (final name in _properties) {
        try {
          values[name] = await native.getProperty(name, waitForInitialization: false);
        } catch (_) {
          values[name] = '';
        }
      }
      if (!identical(adapter, _adapter)) return;
      _evaluate(adapter, values);
    } finally {
      _sampling = false;
    }
  }

  void _evaluate(MediaKitPlayerAdapter adapter, Map<String, String> v) {
    _samples++;
    final double? pos = double.tryParse(v['time-pos'] ?? '');
    final double? fps = double.tryParse(v['estimated-vf-fps'] ?? '');
    final double? avsync = double.tryParse(v['avsync'] ?? '');
    final int? drops = int.tryParse(v['frame-drop-count'] ?? '');
    final int? decoderDrops = int.tryParse(v['decoder-frame-drop-count'] ?? '');

    final double? lastPos = _lastPos;
    final bool advancing = pos != null && lastPos != null && pos - lastPos > 0.5;
    final bool hasVideo = (v['vid'] ?? '').isNotEmpty && v['vid'] != 'no';
    final bool active = v['pause'] != 'yes' && v['core-idle'] != 'yes' && v['eof-reached'] != 'yes';
    final bool playing = active && v['paused-for-cache'] != 'yes' && advancing;
    final bool fpsLow = fps != null && fps < _stalledFps;
    final bool drifted = avsync != null && avsync.abs() > _stalledAvsync;
    final bool cachePaused = v['paused-for-cache'] == 'yes' && lastPos != null && lastPos > 0;
    final bool posFrozen =
        hasVideo && active && v['paused-for-cache'] != 'yes' && pos != null && lastPos != null && (pos - lastPos).abs() < 0.2;
    final bool stalled = (playing && hasVideo && (fpsLow || drifted)) || cachePaused || posFrozen;

    if (stalled && _stallStart == null) {
      _stallStart = DateTime.now();
      final reason = [
        if (cachePaused) 'cache-pause',
        if (posFrozen) 'pos-frozen',
        if (fpsLow) 'vf-fps=$fps',
        if (drifted) 'avsync=$avsync',
      ].join(' ');
      _logWarn('[video-probe] VIDEO STALL start ($reason) ${_describe(adapter, v)}');
    } else if (!stalled && _stallStart != null) {
      _logWarn('[video-probe] VIDEO STALL end after ${_stallSeconds()}s ${_describe(adapter, v)}');
      _stallStart = null;
    }

    final int? lastDrops = _lastDrops;
    final int? lastDecoderDrops = _lastDecoderDrops;
    final int burst = (drops != null && lastDrops != null ? drops - lastDrops : 0) +
        (decoderDrops != null && lastDecoderDrops != null ? decoderDrops - lastDecoderDrops : 0);
    if (burst >= _dropBurst) {
      _logWarn('[video-probe] dropped $burst frames in ${_interval.inSeconds}s ${_describe(adapter, v)}');
    }

    if (_samples % _heartbeatEvery == 0) {
      _logInfo('[video-probe] status ${_describe(adapter, v)} mainThreadMaxLate=${_lagMaxMs}ms spikes=$_lagSpikes');
      _lagMaxMs = 0;
      _lagSpikes = 0;
    }

    _lastPos = pos;
    _lastDrops = drops;
    _lastDecoderDrops = decoderDrops;
  }

  String _describe(MediaKitPlayerAdapter adapter, Map<String, String> v) {
    String f(String name) => (v[name] ?? '').isEmpty ? '-' : v[name]!;
    return 'pos=${f('time-pos')} pause=${f('pause')} cachePause=${f('paused-for-cache')} idle=${f('core-idle')} '
        'eof=${f('eof-reached')} vid=${f('vid')} avsync=${f('avsync')} vfFps=${f('estimated-vf-fps')} '
        'fps=${f('container-fps')} drops=${f('frame-drop-count')}/${f('decoder-frame-drop-count')} '
        'delayed=${f('vo-delayed-frame-count')} mistimed=${f('mistimed-frame-count')} '
        'cache=${f('demuxer-cache-duration')}s vbr=${f('video-bitrate')} '
        'hwdec=${f('hwdec-current')} vo=${f('current-vo')} size=${f('video-params/w')}x${f('video-params/h')} '
        'native=${NativeVideoOutput.instance.describeFor(adapter)}';
  }
}
