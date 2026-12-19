import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:media_core_logging/media_core_logging.dart';
import 'package:pure_live/core/utils/core_log.dart';
import 'package:pure_live/player/core/flv_tag_framer.dart';

/// Where the splicer reports: the same hub the playback diagnostics use, so a
/// "did it renew?" question is answered by the log the viewer already watches.
final LogModule _log = MediaCoreLog.of(LogCategory.source);

typedef _DiagSink = void Function(String message);
typedef _LogSink = void Function(
  String level,
  String message, {
  Object? error,
  Map<String, Object?>? fields,
});

/// Relay diagnostics for the local log (Settings → log management), where the
/// "sound plays, picture freezes" reports are investigated: media_core's hub
/// above does not reach that file.
void _diag(String message) {
  // Never let a log line break the stream (or a test without app settings).
  try {
    CoreLog.i('[flv-relay] $message');
  } catch (_) {}
}

void _emitMainLog(
  String level,
  String message, {
  Object? error,
  Map<String, Object?>? fields,
}) {
  try {
    final resolvedFields = fields ?? const <String, Object?>{};
    switch (level) {
      case 'info':
        _log.info(message, fields: resolvedFields);
      case 'warning':
        _log.warning(message, error: error, fields: resolvedFields);
      case 'debug':
        _log.debug(message, fields: resolvedFields);
    }
  } catch (_) {}
}

/// How the upstream socket is read, for the relay diagnostics: whether the
/// CDN sees this client read slowly (pauses, long gaps between chunks).
class _UpstreamStats {
  int bytes = 0;
  int chunks = 0;
  int maxChunkGapMs = 0;
  int pauses = 0;
  int pausedMs = 0;
  DateTime? _lastChunk;
  DateTime? _pausedAt;

  void chunk(int length) {
    final now = DateTime.now();
    final last = _lastChunk;
    if (last != null) maxChunkGapMs = max(maxChunkGapMs, now.difference(last).inMilliseconds);
    _lastChunk = now;
    bytes += length;
    chunks++;
  }

  void paused() {
    if (_pausedAt != null) return;
    pauses++;
    _pausedAt = DateTime.now();
  }

  void resumed() {
    final at = _pausedAt;
    if (at == null) return;
    pausedMs += DateTime.now().difference(at).inMilliseconds;
    _pausedAt = null;
  }

  /// One line for the summary, then the window starts over.
  String take(Duration elapsed, int queued) {
    final now = DateTime.now();
    final activePausedAt = _pausedAt;
    if (activePausedAt != null) {
      pausedMs += now.difference(activePausedAt).inMilliseconds;
      _pausedAt = now;
    }
    final seconds = max(1, elapsed.inMilliseconds) / 1000;
    final line = 'upstream ${(bytes * 8 / 1000 / seconds).toStringAsFixed(0)}kbps in $chunks chunks, '
        'longest chunk gap ${maxChunkGapMs}ms, read pauses $pauses (${pausedMs}ms), queued $queued';
    bytes = chunks = maxChunkGapMs = pauses = pausedMs = 0;
    return line;
  }
}

/// Per-session counters behind the relay diagnostics.
class _RelayStats {
  _RelayStats(this.lastSummary);

  static const Duration summaryEvery = Duration(seconds: 10);

  /// Upstream silence on video, while audio keeps arriving, worth a line.
  static const Duration videoGap = Duration(seconds: 2);

  int videoIn = 0, videoOut = 0, audioIn = 0, audioOut = 0;
  DateTime? lastVideoArrival;
  int audioSinceVideo = 0;
  bool gapReported = false;

  /// A run of video tags dropped for going back in time.
  int droppedRun = 0;
  int maxBackMs = 0;
  DateTime? droppedSince;
  int droppedTotal = 0;

  DateTime lastSummary;

  /// Wall clock and content time of the first video tag: their difference
  /// later is how far this client has fallen behind the live edge (it grows
  /// while reading slower than real time; a CDN that drops a GOP shrinks it).
  DateTime? wall0;
  int? ts0;
  int lagMs = 0;
  int maxLagMs = 0;

  void reset(DateTime now) {
    videoIn = videoOut = audioIn = audioOut = 0;
    maxLagMs = lagMs;
    lastSummary = now;
  }
}

/// `host/path` of [url] — never its query: the query carries the lease, the
/// signature and the device id, and a log line outlives all three.
String _describe(Uri url) => '${url.host}${url.path}';

/// A live FLV source whose URL stops working at a known time.
///
/// Douyu's anonymous URL carries `expire=300`: the CDN closes the open
/// connection 300 s after the URL was issued, and only a *new* URL of the same
/// room keeps streaming. [refreshAt] is when the next URL should be fetched —
/// early enough that the handover finishes before the cut.
@immutable
class FlvLeasedSource {
  const FlvLeasedSource(this.url, {this.refreshAt, this.degraded = false});

  final Uri url;

  /// When to fetch the next URL. The old connection keeps streaming until the
  /// new one reaches a keyframe, so this must leave time before the cut.
  final DateTime? refreshAt;

  /// Whether this upstream dropped video GOPs mid-stream and is requesting a
  /// switch to an alternate CDN line when one is available.
  final bool degraded;
}

/// Resolves a fresh URL for the same room, quality and line.
typedef FlvSourceRenewer = Future<FlvLeasedSource> Function(FlvLeasedSource current);

/// One upstream connection, as the FLV file header followed by complete tags
/// (tag header, data and trailing PreviousTagSize, as [FlvTagFramer] yields).
abstract interface class FlvTagReader {
  /// The next packet, or null at the end of the stream.
  Future<Uint8List?> next();

  Future<void> cancel();
}

typedef FlvTagReaderOpener = Future<FlvTagReader> Function(Uri url);

/// FLV tag fields used for splicing; [tag] is a complete tag.
abstract final class FlvTag {
  static const int audio = 8;
  static const int video = 9;
  static const int script = 18;

  static int type(Uint8List tag) => tag[0] & 0x1f;

  static int timestamp(Uint8List tag) => (tag[7] << 24) | (tag[4] << 16) | (tag[5] << 8) | tag[6];

  static Uint8List withTimestamp(Uint8List tag, int timestamp) {
    final copy = Uint8List.fromList(tag);
    final value = timestamp & 0xffffffff;
    copy[4] = (value >> 16) & 0xff;
    copy[5] = (value >> 8) & 0xff;
    copy[6] = value & 0xff;
    copy[7] = (value >> 24) & 0xff;
    return copy;
  }

  static bool _enhanced(Uint8List tag) => (tag[11] & 0x80) != 0;

  /// AVC/HEVC decoder configuration (legacy FLV or Enhanced FLV SequenceStart).
  static bool isVideoConfig(Uint8List tag) {
    if (type(tag) != video || tag.length < 17) return false;
    if (_enhanced(tag)) return (tag[11] & 0x0f) == 0;
    final codec = tag[11] & 0x0f;
    return (codec == 7 || codec == 12) && tag[12] == 0;
  }

  static bool isKeyframe(Uint8List tag) =>
      type(tag) == video && tag.length > 12 && ((tag[11] >> 4) & 7) == 1 && !isVideoConfig(tag);

  /// AAC AudioSpecificConfig.
  static bool isAudioConfig(Uint8List tag) =>
      type(tag) == audio && tag.length > 16 && (tag[11] >> 4) == 10 && tag[12] == 0;

  /// Whether both tags carry the same bytes from the tag header's flags on
  /// (the trailing PreviousTagSize differs between CDNs).
  static bool samePayload(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 11; i < a.length - 4; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _PreparedUpstream {
  const _PreparedUpstream({
    required this.source,
    required this.reader,
    required this.keyframe,
    required this.videoConfig,
    required this.audioConfig,
    required this.offset,
  });

  final FlvLeasedSource source;
  final FlvTagReader reader;
  final Uint8List keyframe;
  final Uint8List? videoConfig;
  final Uint8List? audioConfig;
  final int offset;
}

/// Streams one continuous FLV to a player while replacing expiring upstream
/// URLs underneath it.
///
/// Before [FlvLeasedSource.refreshAt] the next URL is resolved and connected
/// while the current one keeps streaming. The switch happens at the first
/// keyframe of the new connection that the old one has not delivered yet: the
/// old stream is forwarded up to that timestamp, then the new one from its
/// keyframe on. Both connections of one Douyu room carry the same stream
/// timestamps, so the player sees no gap, repeat or reset; a new connection on
/// another timeline is shifted to continue the old one. If the old stream ends
/// before a new URL is ready, the switch skips at most one GOP.
class FlvSpliceSession {
  /// Built by [FlvSpliceRelay] for one downstream connection.
  FlvSpliceSession._(
    this._source,
    this._open,
    this._renew,
    this._emit,
    this._onRenewed, {
    DateTime Function()? now,
    _DiagSink? diag,
    _LogSink? log,
  }) : _now = now ?? DateTime.now,
       _diagSink = diag ?? _diag,
       _logSink = log ?? _emitMainLog {
    _stats = _RelayStats(_now());
  }

  /// A session over [open]'s readers, for tests.
  @visibleForTesting
  factory FlvSpliceSession.forTesting(
    FlvLeasedSource source,
    FlvTagReaderOpener open,
    void Function(Uint8List packet) emit, {
    FlvSourceRenewer? renew,
    DateTime Function()? now,
  }) => FlvSpliceSession._(source, open, renew ?? (current) async => current, emit, null, now: now);

  /// Longest wait for the old stream to reach the new keyframe. Tuned here:
  /// a longer wait rides out a slow CDN, a shorter one hands the cut to the
  /// player's own recovery instead of stalling on it.
  static const Duration handoverTimeout = Duration(seconds: 10);

  /// A new connection whose first video timestamp is further away than this
  /// from the delivered position is on another timeline and gets shifted.
  static const Duration alignmentWindow = Duration(seconds: 60);

  /// A step forward this much longer than one frame is a timeline jump.
  ///
  /// Douyu's stream jumps its whole timeline (audio and video together) by a
  /// few seconds every so often, or a congested CDN edge node drops a video GOP
  /// while keeping audio frames. mpv's own clock plays through a whole-timeline
  /// jump, and on a dropped video GOP it holds the last video frame for 2-4 s
  /// while playing the orphan audio; a TV video plane fed straight by
  /// MediaCodec (the native video output) freezes the picture for the full gap.
  /// Jumps are compacted out of the timeline here.
  static const int timelineJumpMs = 1000;

  /// Maximum audio lead ahead of [_lastVideo] emitted immediately before
  /// holding audio to see whether the CDN dropped a video GOP.
  ///
  /// Kept above typical FLV muxer A/V interleave skew (~100-150 ms) so healthy
  /// streams never stall audio frames, while keeping GOP-compaction video step
  /// under 200 ms.
  static const int maxAudioLeadMs = 150;

  /// How long audio may be held waiting for the next video keyframe during a
  /// CDN video GOP drop before giving up and passing audio straight through.
  ///
  /// Must exceed Douyu's common 4 s GOP length; a 3 s ceiling used to flush
  /// orphan audio mid-drop in real wall-clock time, freezing the picture while
  /// starving the player first.
  static const Duration leadAudioHoldWindow = Duration(seconds: 6);
  static const int leadAudioMaxTags = 400;

  /// Ordinary GOP drops needed on one connection before rotating CDN lines.
  static const int degradedGopDropsThreshold = 2;

  /// A single video GOP drop at least this long rotates CDN lines immediately
  /// without waiting for a second stall.
  static const int severeGopDropMs = 3500;

  /// Sampling interval and accumulated real-time deficit before declaring an
  /// upstream CDN throttled and rotating to the next line.
  ///
  /// Douyu's shared `scdn` edges (`edgesrv.com`) frequently throttle TCP
  /// delivery to 700-1800 kbps (20-35% of live bitrate) without dropping GOPs
  /// or closing the socket, starving mpv into repeated 6-8 s cache-pauses.
  static const Duration throttleCheckWindow = Duration(seconds: 3);
  static const int throttleDeficitThresholdMs = 4500;

  /// Minimum interval between early CDN line rotations triggered by repeated
  /// upstream video GOP drops or severe CDN throttling.
  static const Duration earlyHandoverCooldown = Duration(seconds: 25);

  /// How long tags wait for the other stream to confirm a jump before they go
  /// out unchanged.
  static const Duration jumpConfirmWindow = Duration(seconds: 3);
  static const int jumpConfirmMaxTags = 300;

  final FlvTagReaderOpener _open;
  final FlvSourceRenewer _renew;
  final void Function(Uint8List packet) _emit;
  final void Function(FlvLeasedSource source)? _onRenewed;
  final DateTime Function() _now;
  final _DiagSink _diagSink;
  final _LogSink _logSink;

  FlvLeasedSource _source;
  FlvTagReader? _reader;
  Future<Uint8List?>? _pending;
  int _offset = 0;
  int? _lastVideo;
  int? _lastAudio;
  Uint8List? _lastAudioTag;

  /// Milliseconds removed from the timeline by compacted jumps (<= 0).
  int _compaction = 0;

  /// Recent frame steps, the yardstick a jump is measured against.
  int _videoStep = 33;
  int _audioStep = 23;

  /// A jump seen on one stream, waiting for the other stream's next tag.
  ({int type, int jumpMs, bool gopDrop, int droppedAudio})? _pendingJump;
  final List<(Uint8List, int)> _held = <(Uint8List, int)>[];
  DateTime? _heldSince;
  final ListQueue<(Uint8List, int)> _leadAudio = ListQueue<(Uint8List, int)>();
  DateTime? _leadAudioSince;

  /// Set when [_leadAudio] times out waiting for video (e.g. broadcaster turned
  /// off video). While set, audio passes straight through instead of buffering
  /// in repeated timeout bursts until video resumes.
  bool _videoStarved = false;
  int _upstreamGopDrops = 0;
  DateTime? _paceWindowWall;
  int? _paceWindowVideoTs;
  int _throttleDeficitMs = 0;
  String? _degradeReason;
  bool _requestEarlyHandover = false;
  DateTime? _lastEarlyHandoverAt;
  Uint8List? _videoConfig;
  Uint8List? _audioConfig;
  FlvTagReader? _prepReader;
  bool _cancelled = false;
  int _switches = 0;
  late final _RelayStats _stats;

  int get switches => _switches;

  static final Object _deadline = Object();

  Future<void> run() async {
    final first = await _open(_source.url);
    _reader = first;
    final header = await first.next();
    if (header == null) throw const FormatException('Empty FLV upstream');
    _emit(header);
    try {
      while (!_cancelled) {
        _requestEarlyHandover = false;
        final ended = await _pumpUntil(
          _source.refreshAt,
          isStopped: () => _requestEarlyHandover,
        );
        if (_cancelled) return;
        final earlyDegraded = !ended && _requestEarlyHandover;
        _requestEarlyHandover = false;
        final previousRefreshAt = _source.refreshAt;
        if (earlyDegraded) {
          _lastEarlyHandoverAt = _now();
          _source = FlvLeasedSource(_source.url, refreshAt: previousRefreshAt, degraded: true);
          _diagSink('${_degradeReason ?? 'upstream degraded'}; requesting early switch to next CDN line');
          _degradeReason = null;
        }
        final outcome = await _handover(oldEnded: ended);
        if (!outcome.switched) {
          if (outcome.oldEnded) return;
          if (earlyDegraded) {
            _source = FlvLeasedSource(_source.url, refreshAt: previousRefreshAt);
          } else {
            // Keep the working connection; the next cut ends the session and the
            // player's own recovery takes over.
            _source = FlvLeasedSource(_source.url);
          }
        }
      }
    } finally {
      await _dropReader();
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    await _dropReader();
    final prep = _prepReader;
    _prepReader = null;
    if (prep != null) await prep.cancel();
  }

  /// Forwards the current reader until [deadline] or [stopSignal].
  /// Returns true if the reader reached end-of-stream.
  Future<bool> _pumpUntil(
    DateTime? deadline, {
    Future<void>? stopSignal,
    bool Function()? isStopped,
  }) async {
    if (isStopped?.call() ?? false) return false;
    if (deadline != null && !deadline.isAfter(_now())) return false;

    var interrupted = false;
    void Function()? onInterrupt;
    void fireInterrupt() {
      interrupted = true;
      final cb = onInterrupt;
      onInterrupt = null;
      cb?.call();
    }

    Timer? deadlineTimer;
    if (deadline != null) {
      final remaining = deadline.difference(_now());
      if (remaining <= Duration.zero) return false;
      deadlineTimer = Timer(remaining, fireInterrupt);
    }
    if (stopSignal != null) {
      unawaited(stopSignal.then((_) => fireInterrupt()));
    }

    try {
      var syncBurst = 0;
      while (!_cancelled) {
        if (interrupted || (isStopped?.call() ?? false)) return false;
        if (deadline != null && !deadline.isAfter(_now())) return false;

        final reader = _reader!;
        // Fast synchronous path when tags are already framed in the reader
        // queue: avoids allocating a Future/Completer/Timer per tag.
        if (_pending == null && reader is _HttpFlvTagReader) {
          final syncTag = reader.tryNextSync();
          if (syncTag != null) {
            _forward(syncTag, _offset);
            if (++syncBurst >= 256) {
              syncBurst = 0;
              await Future<void>.delayed(Duration.zero);
            }
            continue;
          }
        }
        syncBurst = 0;

        final pending = _pending ??= reader.next();
        Object? next;
        if (deadline == null && stopSignal == null) {
          next = await pending;
        } else {
          final completer = Completer<Object?>();
          onInterrupt = () {
            if (!completer.isCompleted) completer.complete(_deadline);
          };
          unawaited(
            pending.then(
              (value) {
                if (!completer.isCompleted) completer.complete(value);
              },
              onError: (Object error, StackTrace stack) {
                if (!completer.isCompleted) completer.completeError(error, stack);
              },
            ),
          );
          try {
            next = await completer.future;
          } finally {
            onInterrupt = null;
          }
          if (identical(next, _deadline)) return false;
          if (next != null && (interrupted || (isStopped?.call() ?? false))) {
            // Keep the tag buffered so the handover drain loop reads it first.
            _pending = Future<Uint8List?>.value(next as Uint8List);
            return false;
          }
        }
        _pending = null;

        if (next == null) {
          _flushLeadAudio();
          _flushHeld();
          return true;
        }
        _forward(next as Uint8List, _offset);
      }
      return false;
    } finally {
      deadlineTimer?.cancel();
      onInterrupt = null;
    }
  }

  Future<_PreparedUpstream?> _prepareUpstream({
    required void Function() onPauseOld,
  }) async {
    final FlvLeasedSource next;
    final FlvTagReader reader;
    try {
      next = await _renew(_source);
      reader = await _open(next.url);
    } on Object catch (error) {
      _logSink('warning', 'splice: renewal failed, keeping the current upstream', error: error);
      _diagSink('renewal failed, keeping the current upstream: $error');
      return null;
    }
    if (_cancelled) {
      await reader.cancel();
      return null;
    }
    _prepReader = reader;
    Uint8List? keyframe;
    Uint8List? videoConfig;
    Uint8List? audioConfig;
    int? offset;
    var pausedOld = false;
    try {
      if (await reader.next().timeout(const Duration(seconds: 15)) == null) {
        throw const FormatException('Empty FLV upstream');
      }
      final searchEnd = _now().add(const Duration(seconds: 15));
      var staleKeyframes = 0;
      while (!_cancelled && keyframe == null) {
        if (_now().isAfter(searchEnd)) throw TimeoutException('No keyframe on the new FLV upstream');
        final tag = await reader.next().timeout(const Duration(seconds: 15));
        if (tag == null) throw const FormatException('New FLV upstream ended before a keyframe');
        if (FlvTag.isVideoConfig(tag)) {
          videoConfig = tag;
          continue;
        }
        if (FlvTag.isAudioConfig(tag)) {
          audioConfig = tag;
          continue;
        }
        if (FlvTag.type(tag) != FlvTag.video) continue;
        final raw = FlvTag.timestamp(tag);
        final last = _lastVideo;
        final baseShift = _offset + _compaction;
        final candidateOffset = offset ??
            (last == null || (raw + baseShift - last).abs() <= alignmentWindow.inMilliseconds
                ? baseShift
                : null);
        if (FlvTag.isKeyframe(tag)) {
          var resolvedOffset = candidateOffset ?? (last! + 1 - raw);
          if (_source.degraded && last != null) {
            final int baseline = max(last, _lastAudio ?? last);
            if (raw + resolvedOffset <= baseline || (raw + resolvedOffset - baseline) > timelineJumpMs) {
              resolvedOffset = baseline + _videoStep - raw;
            }
            offset = resolvedOffset;
            keyframe = tag;
          } else if (last == null || raw + resolvedOffset > last) {
            offset = resolvedOffset;
            keyframe = tag;
          } else {
            // New CDN stream is valid; its first keyframe is typically the
            // start of the CDN's cached GOP. Only pause the old stream if a
            // second keyframe is still behind _lastVideo.
            offset ??= resolvedOffset;
            staleKeyframes++;
            if (staleKeyframes >= 2 && !pausedOld) {
              pausedOld = true;
              onPauseOld();
            }
          }
        } else if (candidateOffset != null) {
          offset ??= candidateOffset;
        }
      }
    } on Object catch (error) {
      if (identical(_prepReader, reader)) _prepReader = null;
      _logSink('warning', 'splice: new upstream unusable, keeping the current one', error: error);
      _diagSink('new upstream unusable, keeping the current one: $error');
      await reader.cancel();
      return null;
    }
    if (identical(_prepReader, reader)) _prepReader = null;
    if (_cancelled || keyframe == null || offset == null) {
      await reader.cancel();
      return null;
    }
    return _PreparedUpstream(
      source: next,
      reader: reader,
      keyframe: keyframe,
      videoConfig: videoConfig,
      audioConfig: audioConfig,
      offset: offset,
    );
  }

  Future<({bool switched, bool oldEnded})> _handover({required bool oldEnded}) async {
    _PreparedUpstream? prepared;
    var currentEnded = oldEnded;
    if (currentEnded) {
      prepared = await _prepareUpstream(onPauseOld: () {});
    } else {
      final stopPump = Completer<void>();
      var stopped = false;
      void triggerStop() {
        stopped = true;
        if (!stopPump.isCompleted) stopPump.complete();
      }

      final prepFuture = _prepareUpstream(onPauseOld: triggerStop).then((value) {
        triggerStop();
        return value;
      });
      currentEnded = await _pumpUntil(
        null,
        stopSignal: stopPump.future,
        isStopped: () => stopped,
      );
      prepared = await prepFuture;
    }
    if (_cancelled || prepared == null) {
      if (prepared != null) await prepared.reader.cancel();
      return (switched: false, oldEnded: currentEnded);
    }
    final next = prepared.source;
    final reader = prepared.reader;
    final keyframe = prepared.keyframe;
    final videoConfig = prepared.videoConfig;
    final audioConfig = prepared.audioConfig;
    final offset = prepared.offset;
    final switchAt = FlvTag.timestamp(keyframe) + offset;

    if (!currentEnded && !_source.degraded) {
      // Deliver the old stream up to the new keyframe.
      final until = _now().add(handoverTimeout);
      var timedOut = false;
      void Function()? onTimeout;
      final drainTimer = Timer(handoverTimeout, () {
        timedOut = true;
        final cb = onTimeout;
        onTimeout = null;
        cb?.call();
      });
      try {
        while (!_cancelled && !timedOut && _now().isBefore(until)) {
          final currentReader = _reader!;
          Object? next;
          if (_pending == null && currentReader is _HttpFlvTagReader) {
            next = currentReader.tryNextSync();
          }
          if (next == null) {
            final pending = _pending ??= currentReader.next();
            final completer = Completer<Object?>();
            onTimeout = () {
              if (!completer.isCompleted) completer.complete(_deadline);
            };
            unawaited(
              pending.then(
                (value) {
                  if (!completer.isCompleted) completer.complete(value);
                },
                onError: (Object error, StackTrace stack) {
                  if (!completer.isCompleted) completer.completeError(error, stack);
                },
              ),
            );
            try {
              next = await completer.future;
            } finally {
              onTimeout = null;
            }
            if (identical(next, _deadline)) break;
            _pending = null;
          }
          if (next == null) break;
          final tag = next as Uint8List;
          final type = FlvTag.type(tag);
          final ts = FlvTag.timestamp(tag) + _offset + _compaction;
          if (type == FlvTag.video && ts >= switchAt) break;
          if (type == FlvTag.audio && ts >= switchAt) continue;
          _forward(tag, _offset);
        }
      } finally {
        drainTimer.cancel();
        onTimeout = null;
      }
    }
    await _dropReader();
    if (_cancelled) {
      await reader.cancel();
      return (switched: false, oldEnded: true);
    }

    // Tags held for a jump decision belong to the old timeline.
    _flushLeadAudioBefore(switchAt);
    _flushHeld();

    // Position the old stream had reached after drain/flush — the final truth.
    // Re-check the new keyframe against this position so a concurrent tag that
    // landed before the old pump stopped can never make the new IDR keyframe go
    // backwards and get dropped by _forwardNow.
    final int? previousVideo = _lastVideo;
    final int? previousAudio = _lastAudio;
    final int rawKeyframeTs = FlvTag.timestamp(keyframe);
    var effectiveOffset = offset;
    var effectiveSwitchAt = rawKeyframeTs + effectiveOffset;
    final int? floor = previousVideo == null
        ? previousAudio
        : (previousAudio == null ? previousVideo : max(previousVideo, previousAudio));

    if (previousVideo != null && effectiveSwitchAt <= previousVideo) {
      final int target = max(previousVideo, floor ?? previousVideo) + _videoStep;
      effectiveOffset = target - rawKeyframeTs;
      effectiveSwitchAt = target;
    } else if (_source.degraded &&
        floor != null &&
        (effectiveSwitchAt <= floor || effectiveSwitchAt - floor > timelineJumpMs)) {
      final int target = floor + _videoStep;
      effectiveOffset = target - rawKeyframeTs;
      effectiveSwitchAt = target;
    }

    _reader = reader;
    _offset = effectiveOffset;
    // The new upstream is aligned by [effectiveOffset]; a jump left between
    // the two is compacted by the detector like any other.
    _compaction = 0;
    _videoStarved = false;
    _upstreamGopDrops = 0;
    _paceWindowWall = null;
    _paceWindowVideoTs = null;
    _throttleDeficitMs = 0;
    _degradeReason = null;
    _requestEarlyHandover = false;
    _lastAudioTag = null;
    _source = next;
    _switches++;
    final configs = <Uint8List>[
      if (videoConfig != null && (_videoConfig == null || !FlvTag.samePayload(videoConfig, _videoConfig!)))
        FlvTag.withTimestamp(videoConfig, rawKeyframeTs),
      if (audioConfig != null && (_audioConfig == null || !FlvTag.samePayload(audioConfig, _audioConfig!)))
        FlvTag.withTimestamp(audioConfig, rawKeyframeTs),
    ];
    if (_jumpOf(keyframe, effectiveOffset) != null) {
      _forward(keyframe, effectiveOffset);
      // Keep sequence headers ahead of the keyframe while sharing its final
      // timestamp once the pending jump resolves.
      _held.insertAll(0, configs.map((config) => (config, effectiveOffset)));
    } else {
      for (final config in configs) {
        _forward(config, effectiveOffset);
      }
      _forward(keyframe, effectiveOffset);
    }
    _onRenewed?.call(next);

    _diagSink('switched to a renewed upstream #$_switches ${_describe(next.url)} '
        '(gap ${previousVideo == null ? '?' : effectiveSwitchAt - previousVideo}ms, offset ${effectiveOffset}ms)');
    _logSink(
      'info',
      'splice: switched to a renewed upstream',
      fields: <String, Object?>{
        'switch': _switches,
        'gapMs': previousVideo == null ? null : effectiveSwitchAt - previousVideo,
        'offsetMs': effectiveOffset,
        'upstream': _describe(next.url),
      },
    );

    return (switched: true, oldEnded: currentEnded);
  }

  void _forward(Uint8List tag, int offset) {
    final type = FlvTag.type(tag);
    if (type == FlvTag.script && _switches > 0) return;
    final isConfig = FlvTag.isVideoConfig(tag) || FlvTag.isAudioConfig(tag);
    _noteArrival(type, FlvTag.timestamp(tag) + offset, isConfig: isConfig);

    if (type == FlvTag.video && !isConfig && _videoStarved) {
      _videoStarved = false;
      final int vTs = FlvTag.timestamp(tag) + offset + _compaction;
      final int? lastAudio = _lastAudio;
      // Audio already ran forward while video was absent; once video resumes
      // near the live audio timeline, pass it through directly without holding
      // for an audio jump that will not happen.
      if (lastAudio != null && (vTs - lastAudio).abs() <= timelineJumpMs) {
        _forwardNow(tag, offset);
        return;
      }
    }

    if (_pendingJump != null) {
      _held.add((tag, offset));
      _resolveJump();
      return;
    }

    final int? jump = _jumpOf(tag, offset);
    if (jump != null) {
      if (type == FlvTag.video && _leadAudio.isNotEmpty && _lastVideo != null) {
        final (lastLeadTag, lastLeadOffset) = _leadAudio.last;
        final int lastLeadTs = FlvTag.timestamp(lastLeadTag) + lastLeadOffset + _compaction;
        final int vTs = FlvTag.timestamp(tag) + offset + _compaction;
        if (lastLeadTs - _lastVideo! > timelineJumpMs && vTs <= lastLeadTs + timelineJumpMs) {
          final remainingLead = <(Uint8List, int)>[];
          int droppedAudio = 0;
          for (final (aTag, aOffset) in _leadAudio) {
            final int aTs = FlvTag.timestamp(aTag) + aOffset + _compaction;
            if (aTs >= vTs - _audioStep) {
              remainingLead.add((aTag, aOffset));
            } else {
              droppedAudio++;
            }
          }
          _leadAudio.clear();
          _leadAudioSince = null;
          _pendingJump = (
            type: type,
            jumpMs: jump,
            gopDrop: true,
            droppedAudio: droppedAudio,
          );
          _held.add((tag, offset));
          _held.addAll(remainingLead);
          _heldSince = _now();
          _resolveJump();
          return;
        }
      }
      _flushLeadAudio();
      _pendingJump = (type: type, jumpMs: jump, gopDrop: false, droppedAudio: 0);
      _held.add((tag, offset));
      _heldSince = _now();
      return;
    }

    if (type == FlvTag.audio && !isConfig && _lastVideo != null && !_videoStarved) {
      final int ts = FlvTag.timestamp(tag) + offset + _compaction;
      if (ts - _lastVideo! > maxAudioLeadMs) {
        _leadAudio.add((tag, offset));
        final since = _leadAudioSince ??= _now();
        if (_leadAudio.length >= leadAudioMaxTags || _now().difference(since) >= leadAudioHoldWindow) {
          _videoStarved = true;
          _diagSink('video absent for ${_now().difference(since).inMilliseconds}ms '
              '(${_leadAudio.length} audio tags held); releasing audio pass-through');
          _flushLeadAudio();
          _maybeRequestEarlyHandover(
            severe: true,
            reason: 'upstream video absent for ${_now().difference(since).inMilliseconds}ms',
          );
        }
        return;
      }
    }

    _forwardNow(tag, offset);
    if (type == FlvTag.video && !isConfig && _leadAudio.isNotEmpty && _lastVideo != null) {
      _flushLeadAudioUpTo(_lastVideo! + maxAudioLeadMs);
    }
  }

  /// How far [tag] jumps past its stream's previous tag beyond one frame, or
  /// null when it does not jump.
  int? _jumpOf(Uint8List tag, int offset) {
    final type = FlvTag.type(tag);
    if (FlvTag.isVideoConfig(tag) || FlvTag.isAudioConfig(tag)) return null;
    int? last;
    if (type == FlvTag.video) {
      last = _lastVideo;
    } else if (type == FlvTag.audio) {
      if (_leadAudio.isNotEmpty) {
        final (lastLeadTag, lastLeadOffset) = _leadAudio.last;
        last = FlvTag.timestamp(lastLeadTag) + lastLeadOffset + _compaction;
      } else {
        last = _lastAudio;
      }
    }
    if (last == null) return null;
    final int gap = FlvTag.timestamp(tag) + offset + _compaction - last;
    final int step = type == FlvTag.video ? _videoStep : _audioStep;
    return gap - step > timelineJumpMs ? gap - step : null;
  }

  /// Decides a pending jump once the other stream shows its next tag: a jump
  /// on both is the timeline moving and is compacted; a jump on one alone is
  /// content actually missing and is left alone (except a CDN video-GOP drop
  /// where audio kept advancing and video jumped to catch up).
  void _resolveJump() {
    final pending = _pendingJump!;
    if (pending.gopDrop) {
      final (vTag, vOffset) = _held.first;
      final int vTs = FlvTag.timestamp(vTag) + vOffset + _compaction;
      int anchorTs = vTs - _audioStep;
      if (_held.length > 1) {
        final (aTag, aOffset) = _held[1];
        final int aTs = FlvTag.timestamp(aTag) + aOffset + _compaction;
        anchorTs = min(vTs, aTs);
      }
      final int baseline = _lastAudio ?? _lastVideo ?? 0;
      final int delta = max(0, min(pending.jumpMs, anchorTs - baseline - _audioStep));
      if (delta > 0) {
        _compaction -= delta;
      }
      _upstreamGopDrops++;
      _diagSink('compacted video GOP drop of ${delta}ms (video jumped ${pending.jumpMs}ms, '
          'dropped ${pending.droppedAudio} orphan audio tags, total compacted ${-_compaction}ms, '
          'gopDrops=$_upstreamGopDrops)');
      _maybeRequestEarlyHandover(
        severe: pending.jumpMs >= severeGopDropMs,
        reason: 'upstream dropped $_upstreamGopDrops video GOPs (${pending.jumpMs}ms)',
      );
      _flushHeld();
      return;
    }
    final int other = pending.type == FlvTag.video ? FlvTag.audio : FlvTag.video;
    for (final (tag, offset) in _held.skip(1)) {
      if (FlvTag.type(tag) != other || FlvTag.isVideoConfig(tag) || FlvTag.isAudioConfig(tag)) continue;
      final int? otherJump = _jumpOf(tag, offset);
      final String first = pending.type == FlvTag.video ? 'video' : 'audio';
      if (otherJump != null) {
        final int delta = min(pending.jumpMs, otherJump);
        _compaction -= delta;
        _diagSink('timeline jumped ${delta}ms ($first ${pending.jumpMs}ms, other ${otherJump}ms); compacted, '
            'total ${-_compaction}ms');
      } else {
        _diagSink('only $first jumped ${pending.jumpMs}ms; left unchanged (behind live now ${_stats.lagMs}ms)');
      }
      _flushHeld();
      return;
    }
    final since = _heldSince;
    if (_held.length >= jumpConfirmMaxTags || (since != null && _now().difference(since) >= jumpConfirmWindow)) {
      _diagSink('jump of ${pending.jumpMs}ms not confirmed by the other stream within ${_held.length} tags; left unchanged');
      _flushHeld();
    }
  }

  void _flushHeld() {
    if (_held.isEmpty && _pendingJump == null) return;
    final held = List<(Uint8List, int)>.of(_held);
    _held.clear();
    _pendingJump = null;
    _heldSince = null;
    for (final (tag, offset) in held) {
      _forwardNow(tag, offset);
    }
  }

  void _flushLeadAudio() {
    if (_leadAudio.isEmpty) return;
    final lead = List<(Uint8List, int)>.of(_leadAudio);
    _leadAudio.clear();
    _leadAudioSince = null;
    for (final (tag, offset) in lead) {
      _forwardNow(tag, offset);
    }
  }

  void _maybeRequestEarlyHandover({required bool severe, String? reason}) {
    if (!severe && _upstreamGopDrops < degradedGopDropsThreshold) return;
    if (_source.refreshAt == null || _prepReader != null) return;
    if (_lastEarlyHandoverAt != null && _now().difference(_lastEarlyHandoverAt!) < earlyHandoverCooldown) return;
    if (reason != null) _degradeReason = reason;
    _requestEarlyHandover = true;
  }

  void _flushLeadAudioUpTo(int maxTs) {
    while (_leadAudio.isNotEmpty) {
      final (tag, offset) = _leadAudio.first;
      final int ts = FlvTag.timestamp(tag) + offset + _compaction;
      if (ts > maxTs) break;
      _leadAudio.removeFirst();
      _forwardNow(tag, offset);
    }
    if (_leadAudio.isEmpty) {
      _leadAudioSince = null;
    }
  }

  void _flushLeadAudioBefore(int limitTs) {
    final lead = List<(Uint8List, int)>.of(_leadAudio);
    _leadAudio.clear();
    _leadAudioSince = null;
    for (final (tag, offset) in lead) {
      final int ts = FlvTag.timestamp(tag) + offset + _compaction;
      if (ts < limitTs) {
        _forwardNow(tag, offset);
      }
    }
  }

  void _forwardNow(Uint8List tag, int offset) {
    final type = FlvTag.type(tag);
    final int shift = offset + _compaction;
    final ts = FlvTag.timestamp(tag) + shift;
    if (FlvTag.isVideoConfig(tag)) {
      _videoConfig = tag;
    } else if (FlvTag.isAudioConfig(tag)) {
      _audioConfig = tag;
    } else if (type == FlvTag.video) {
      if (_lastVideo != null && ts < _lastVideo!) {
        _noteDroppedVideo(_lastVideo! - ts);
        return;
      }
      _noteVideoResumed(ts);
      final int? last = _lastVideo;
      if (last != null && ts - last > 0 && ts - last < 200) _videoStep = ts - last;
      _lastVideo = ts;
    } else if (type == FlvTag.audio) {
      // Allow same-timestamp audio tags with different payloads: Douyu injects
      // a 1 Hz AAC ID_FIL fill/watermark tag sharing the exact millisecond
      // timestamp of the real 1024-sample stereo AAC frame immediately after it.
      // Dropping `ts == _lastAudio` discarded 1 real audio frame every second,
      // speeding mpv's audio clock up by +2.3% and draining cache to 0.
      if (_lastAudio != null) {
        if (ts < _lastAudio!) return;
        if (ts == _lastAudio! && _lastAudioTag != null && FlvTag.samePayload(tag, _lastAudioTag!)) return;
      }
      final int? last = _lastAudio;
      if (last != null && ts - last > 0 && ts - last < 200) _audioStep = ts - last;
      _lastAudio = ts;
      _lastAudioTag = tag;
    }
    if (type == FlvTag.video) _stats.videoOut++;
    if (type == FlvTag.audio) _stats.audioOut++;
    _emit(shift == 0 ? tag : FlvTag.withTimestamp(tag, ts));
  }

  // ---------------------------------------------------------------------------
  // Diagnostics
  // ---------------------------------------------------------------------------

  /// Counts what the upstream delivers and reports a stretch of audio with no
  /// video: that is the CDN (or the source) not sending pictures, before this
  /// relay has done anything to them.
  void _noteArrival(int type, int rawTs, {bool isConfig = false}) {
    final stats = _stats;
    final now = _now();
    if (type == FlvTag.video) {
      stats.videoIn++;
      if (!isConfig) {
        final wall0 = stats.wall0;
        final ts0 = stats.ts0;
        if (wall0 == null || ts0 == null) {
          stats.wall0 = now;
          stats.ts0 = rawTs;
        } else {
          stats.lagMs = now.difference(wall0).inMilliseconds - (rawTs - ts0);
          stats.maxLagMs = max(stats.maxLagMs, stats.lagMs);
        }
        _checkUpstreamPace(now, rawTs);
      }
      final last = stats.lastVideoArrival;
      if (stats.gapReported && last != null) {
        _diagSink('upstream video resumed after ${now.difference(last).inMilliseconds}ms '
            '(${stats.audioSinceVideo} audio tags arrived meanwhile)');
      }
      stats.lastVideoArrival = now;
      stats.audioSinceVideo = 0;
      stats.gapReported = false;
    } else if (type == FlvTag.audio) {
      stats.audioIn++;
      stats.audioSinceVideo++;
      final last = stats.lastVideoArrival;
      if (!stats.gapReported && last != null && now.difference(last) > _RelayStats.videoGap) {
        stats.gapReported = true;
        _diagSink('upstream sends audio but no video for ${now.difference(last).inMilliseconds}ms');
      }
    }
    final elapsed = now.difference(stats.lastSummary);
    if (elapsed >= _RelayStats.summaryEvery) {
      final reader = _reader;
      final upstream = reader is _HttpFlvTagReader ? '; ${reader.takeStats(elapsed)}' : '';
      _diagSink('last ${elapsed.inSeconds}s: video in/out ${stats.videoIn}/${stats.videoOut}, '
          'audio in/out ${stats.audioIn}/${stats.audioOut}, dropped video total ${stats.droppedTotal}, '
          'lastVideoTs=$_lastVideo lastAudioTs=$_lastAudio offset=$_offset compacted=${-_compaction}ms switches=$_switches; '
          'behind live ${stats.lagMs}ms (max ${stats.maxLagMs}ms)$upstream');
      stats.reset(now);
    }
  }

  /// Detects a CDN edge that throttles throughput well below real-time without
  /// closing the socket or dropping GOPs, and requests an early switch before
  /// the player's buffer runs dry.
  void _checkUpstreamPace(DateTime now, int rawVideoTs) {
    final reader = _reader;
    if (reader is _HttpFlvTagReader && reader.isBackpressured) {
      _paceWindowWall = now;
      _paceWindowVideoTs = rawVideoTs;
      _throttleDeficitMs = 0;
      return;
    }
    final winWall = _paceWindowWall;
    final winTs = _paceWindowVideoTs;
    if (winWall == null || winTs == null) {
      _paceWindowWall = now;
      _paceWindowVideoTs = rawVideoTs;
      return;
    }
    final int wallMs = now.difference(winWall).inMilliseconds;
    if (wallMs < throttleCheckWindow.inMilliseconds) return;

    final int contentMs = rawVideoTs - winTs;
    _paceWindowWall = now;
    _paceWindowVideoTs = rawVideoTs;

    if (contentMs < 0) {
      _throttleDeficitMs = 0;
      return;
    }
    final int deficitMs = wallMs - contentMs;
    if (deficitMs > 500) {
      _throttleDeficitMs += deficitMs;
    } else if (deficitMs < 0) {
      _throttleDeficitMs = max(0, _throttleDeficitMs + deficitMs);
    } else {
      _throttleDeficitMs = max(0, _throttleDeficitMs - 500);
    }
    if (_throttleDeficitMs >= throttleDeficitThresholdMs) {
      _maybeRequestEarlyHandover(
        severe: true,
        reason: 'upstream throttled (${_throttleDeficitMs}ms behind real-time, '
            'delivered ${contentMs}ms in ${wallMs}ms)',
      );
    }
  }

  /// A video tag older than the last forwarded one is dropped. A long run of
  /// these is a picture that stops while the sound goes on.
  void _noteDroppedVideo(int backMs) {
    final stats = _stats;
    stats.droppedTotal++;
    if (stats.droppedRun == 0) {
      stats.droppedSince = _now();
      _diagSink('video timestamp went back by ${backMs}ms (last forwarded $_lastVideo); dropping until it catches up');
    }
    stats.droppedRun++;
    stats.maxBackMs = max(stats.maxBackMs, backMs);
  }

  void _noteVideoResumed(int ts) {
    final stats = _stats;
    if (stats.droppedRun == 0) return;
    final since = stats.droppedSince;
    _diagSink('dropped ${stats.droppedRun} video tags over '
        '${since == null ? '?' : _now().difference(since).inMilliseconds}ms '
        '(went back up to ${stats.maxBackMs}ms); forwarding again at ts=$ts');
    stats.droppedRun = 0;
    stats.maxBackMs = 0;
    stats.droppedSince = null;
  }

  Future<void> _dropReader() async {
    final reader = _reader;
    _reader = null;
    final pending = _pending;
    _pending = null;
    pending?.ignore();
    if (reader != null) await reader.cancel();
  }
}

/// Loopback HTTP relay serving [FlvSpliceSession] to a native player from a
/// dedicated background [Isolate].
///
/// ### Why this lives in a background isolate
///
/// On Android TV (merged UI+Platform thread in Flutter 3.47 running 60 fps
/// danmaku + Hybrid Composition `SurfaceView`), Dart's `RawSecureSocket` +
/// `_HttpParser` schedules `Timer.run` + `_IOService` replies on every HTTP
/// chunk (~2-3 KB). When running on the Flutter UI isolate, Android
/// `Choreographer` VSYNC barriers gate those callbacks to ~60 chunks/s
/// (~120-180 KB/s), pinning the upstream kernel TCP `Recv-Q` at 0.6-1.7 MB and
/// triggering CDN zero-window GOP drops and `mpv` cache-pauses. Running the
/// loopback server, TLS decryption, FLV framing, and timestamp compaction on a
/// dedicated `DartWorker` isolate decouples media I/O completely from UI frame
/// rendering, leaving only lightweight RPCs back to the main isolate for lease
/// renewal (~once every 4 min), proxy lookup (once per upstream open), and
/// 10-second diagnostic logs.
class FlvSpliceRelay {
  FlvSpliceRelay._(
    this._isolate,
    this._workerSendPort,
    this._mainPort,
    this._exitPort,
    this._closedCompleter,
    this._port,
    this._secret,
  );

  final Isolate _isolate;
  final SendPort _workerSendPort;
  final ReceivePort _mainPort;
  final ReceivePort _exitPort;
  final Completer<void> _closedCompleter;
  final int _port;
  final String _secret;
  Future<void>? _closing;
  bool _closed = false;

  /// Whether the relay has been closed and must not be handed out again.
  bool get isClosed => _closed;

  /// The loopback URI the native player should open.
  Uri get inputUri => Uri(scheme: 'http', host: '127.0.0.1', port: _port, path: '/$_secret/live.flv');

  /// Plain FLV over HTTP(S) with a lease this app knows about. The lease is the
  /// opt-in: the caller only attaches one for platforms whose CDN closes the
  /// open connection when it ends (Douyu — `expire=300` anonymously, and the
  /// same schedule behind a signed-in `expire=0` link). Leases that only stop
  /// *new* connections never reach this relay, and every other input keeps its
  /// direct native connection.
  static bool appliesTo(String url, {required DateTime? refreshAt}) {
    if (refreshAt == null) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || !const <String>{'http', 'https'}.contains(uri.scheme.toLowerCase())) return false;
    return uri.path.toLowerCase().endsWith('.flv');
  }

  /// Spawns the background relay isolate and binds its loopback server for [initial].
  ///
  /// [findProxy] resolves the upstream connections on the main isolate exactly
  /// like the player would have, so a configured proxy keeps applying to the
  /// CDN requests.
  static Future<FlvSpliceRelay> start(
    FlvLeasedSource initial, {
    required FlvSourceRenewer renew,
    required Map<String, String> headers,
    required String Function(Uri) findProxy,
  }) async {
    final random = Random.secure();
    final secret = base64UrlEncode(List<int>.generate(18, (_) => random.nextInt(256))).replaceAll('=', '');
    final mainPort = ReceivePort();
    final exitPort = ReceivePort();
    final ready = Completer<(int, SendPort)>();
    final closedCompleter = Completer<void>();
    SendPort? workerSendPort;

    exitPort.listen((_) {
      if (!ready.isCompleted) {
        ready.completeError(StateError('FLV splice relay isolate exited before binding'));
      }
      if (!closedCompleter.isCompleted) {
        closedCompleter.complete();
      }
    });

    mainPort.listen((dynamic raw) {
      if (raw is! List<Object?> || raw.isEmpty) return;
      final kind = raw[0] as String;
      switch (kind) {
        case 'ready':
          final port = raw[1] as int;
          final sendPort = raw[2] as SendPort;
          workerSendPort = sendPort;
          if (!ready.isCompleted) {
            ready.complete((port, sendPort));
          }
        case 'startup_error':
          if (!ready.isCompleted) {
            ready.completeError(StateError('${raw[1]}'));
          }
        case 'diag':
          _diag(raw[1] as String);
        case 'log':
          final level = raw[1] as String;
          final message = raw[2] as String;
          final errorStr = raw[3] as String?;
          final fieldsRaw = raw[4] as Map<Object?, Object?>?;
          final fields = fieldsRaw?.map((key, value) => MapEntry('$key', value));
          _emitMainLog(level, message, error: errorStr, fields: fields);
        case 'find_proxy':
          final reqId = raw[1] as int;
          final urlStr = raw[2] as String;
          String directive = 'DIRECT';
          try {
            directive = findProxy(Uri.parse(urlStr));
          } catch (_) {
            directive = 'DIRECT';
          }
          workerSendPort?.send(<Object?>['find_proxy_ok', reqId, directive]);
        case 'renew':
          final reqId = raw[1] as int;
          final urlStr = raw[2] as String;
          final refreshAtUs = raw[3] as int?;
          final degraded = raw[4] as bool;
          final current = FlvLeasedSource(
            Uri.parse(urlStr),
            refreshAt: refreshAtUs == null ? null : DateTime.fromMicrosecondsSinceEpoch(refreshAtUs),
            degraded: degraded,
          );
          unawaited(
            renew(current).then(
              (next) {
                workerSendPort?.send(<Object?>[
                  'renew_ok',
                  reqId,
                  next.url.toString(),
                  next.refreshAt?.microsecondsSinceEpoch,
                  next.degraded,
                ]);
              },
              onError: (Object error, StackTrace _) {
                workerSendPort?.send(<Object?>['renew_err', reqId, '$error']);
              },
            ),
          );
        case 'closed':
          if (!closedCompleter.isCompleted) {
            closedCompleter.complete();
          }
      }
    });

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn<List<Object?>>(
        _flvSpliceRelayIsolateMain,
        <Object?>[
          mainPort.sendPort,
          initial.url.toString(),
          initial.refreshAt?.microsecondsSinceEpoch,
          initial.degraded,
          Map<String, String>.from(headers),
          secret,
        ],
        onExit: exitPort.sendPort,
        debugName: 'flv-splice-relay',
      );
    } on Object {
      mainPort.close();
      exitPort.close();
      rethrow;
    }

    final int port;
    final SendPort resolvedWorkerPort;
    try {
      (port, resolvedWorkerPort) = await ready.future.timeout(const Duration(seconds: 10));
    } on Object {
      isolate.kill(priority: Isolate.immediate);
      mainPort.close();
      exitPort.close();
      rethrow;
    }

    final relay = FlvSpliceRelay._(
      isolate,
      resolvedWorkerPort,
      mainPort,
      exitPort,
      closedCompleter,
      port,
      secret,
    );

    final refreshAt = initial.refreshAt;
    _diag('relay armed on 127.0.0.1:${relay.inputUri.port} (isolate) for ${_describe(initial.url)}, '
        'renew in ${refreshAt?.difference(DateTime.now()).inSeconds}s');
    _log.info(
      'splice: relay armed',
      fields: <String, Object?>{
        'upstream': _describe(initial.url),
        'local': relay.inputUri.port,
        'renewInMs': refreshAt?.difference(DateTime.now()).inMilliseconds,
        'isolate': true,
      },
    );

    return relay;
  }

  /// Closes the server, every session, and the background isolate. Idempotent.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    try {
      _workerSendPort.send(const <Object?>['close']);
      await _closedCompleter.future.timeout(const Duration(seconds: 3));
    } on Object {
      // Force-terminate below if the worker isolate did not finish in time.
    } finally {
      _isolate.kill(priority: Isolate.immediate);
      _mainPort.close();
      _exitPort.close();
    }
  }
}

/// Entry point for the dedicated FLV splice relay background [Isolate].
Future<void> _flvSpliceRelayIsolateMain(List<Object?> init) async {
  final mainSendPort = init[0] as SendPort;
  final initialUrl = Uri.parse(init[1] as String);
  final initialRefreshAtUs = init[2] as int?;
  final initialDegraded = init[3] as bool;
  final rawHeaders = init[4] as Map<Object?, Object?>;
  final headers = Map<String, String>.unmodifiable(<String, String>{
    for (final entry in rawHeaders.entries) '${entry.key}': '${entry.value}',
  });
  final secret = init[5] as String;

  final initial = FlvLeasedSource(
    initialUrl,
    refreshAt: initialRefreshAtUs == null ? null : DateTime.fromMicrosecondsSinceEpoch(initialRefreshAtUs),
    degraded: initialDegraded,
  );

  final workerPort = ReceivePort();
  final HttpServer server;
  try {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: false);
  } on Object catch (error) {
    mainSendPort.send(<Object?>['startup_error', '$error']);
    workerPort.close();
    return;
  }

  final host = _IsolateRelayHost(
    server,
    initial,
    headers,
    secret,
    mainSendPort,
    workerPort,
  );
  host.start();
  mainSendPort.send(<Object?>['ready', server.port, workerPort.sendPort]);
}

/// Runs inside the background relay isolate: owns the loopback [HttpServer],
/// upstream [HttpClient] connections, FLV framing, and [FlvSpliceSession]s.
class _IsolateRelayHost {
  _IsolateRelayHost(
    this._server,
    this._source,
    this._headers,
    this._secret,
    this._mainSendPort,
    this._workerPort,
  );

  final HttpServer _server;
  FlvLeasedSource _source;
  final Map<String, String> _headers;
  final String _secret;
  final SendPort _mainSendPort;
  final ReceivePort _workerPort;
  final Set<FlvSpliceSession> _sessions = <FlvSpliceSession>{};
  final Set<Future<void>> _serving = <Future<void>>{};
  final Map<int, Completer<FlvLeasedSource>> _pendingRenewals = <int, Completer<FlvLeasedSource>>{};
  final Map<int, Completer<String>> _pendingProxies = <int, Completer<String>>{};
  int _nextReqId = 1;
  StreamSubscription<HttpRequest>? _requests;
  Future<FlvLeasedSource>? _renewing;
  Future<void>? _closing;
  bool _closed = false;

  String get _expectedPath => '/$_secret/live.flv';

  void _sendDiag(String message) {
    _mainSendPort.send(<Object?>['diag', message]);
  }

  void _sendLog(
    String level,
    String message, {
    Object? error,
    Map<String, Object?>? fields,
  }) {
    _mainSendPort.send(<Object?>['log', level, message, error?.toString(), fields]);
  }

  void start() {
    _workerPort.listen((dynamic raw) {
      if (raw is! List<Object?> || raw.isEmpty) return;
      final kind = raw[0] as String;
      switch (kind) {
        case 'find_proxy_ok':
          final reqId = raw[1] as int;
          final directive = raw[2] as String;
          _pendingProxies.remove(reqId)?.complete(directive);
        case 'renew_ok':
          final reqId = raw[1] as int;
          final urlStr = raw[2] as String;
          final refreshAtUs = raw[3] as int?;
          final degraded = raw[4] as bool;
          _pendingRenewals.remove(reqId)?.complete(
            FlvLeasedSource(
              Uri.parse(urlStr),
              refreshAt: refreshAtUs == null ? null : DateTime.fromMicrosecondsSinceEpoch(refreshAtUs),
              degraded: degraded,
            ),
          );
        case 'renew_err':
          final reqId = raw[1] as int;
          final err = raw[2] as String;
          _pendingRenewals.remove(reqId)?.completeError(StateError(err));
        case 'close':
          unawaited(_close());
      }
    });

    _requests = _server.listen((request) {
      if (request.method != 'GET' || request.uri.path != _expectedPath || _closed) {
        unawaited(_reject(request, HttpStatus.notFound));
        return;
      }
      late final Future<void> serving;
      serving = _serve(request).whenComplete(() => _serving.remove(serving));
      _serving.add(serving);
    });
  }

  Future<String> _resolveProxy(Uri url) async {
    if (_closed) return 'DIRECT';
    final reqId = _nextReqId++;
    final completer = Completer<String>();
    _pendingProxies[reqId] = completer;
    _mainSendPort.send(<Object?>['find_proxy', reqId, url.toString()]);
    try {
      return await completer.future.timeout(const Duration(seconds: 5));
    } on Object {
      _pendingProxies.remove(reqId);
      return 'DIRECT';
    }
  }

  Future<FlvLeasedSource> _renewViaMain(FlvLeasedSource current) {
    if (_closed) return Future<FlvLeasedSource>.error(StateError('Relay closed'));
    final reqId = _nextReqId++;
    final completer = Completer<FlvLeasedSource>();
    _pendingRenewals[reqId] = completer;
    _mainSendPort.send(<Object?>[
      'renew',
      reqId,
      current.url.toString(),
      current.refreshAt?.microsecondsSinceEpoch,
      current.degraded,
    ]);
    return completer.future;
  }

  /// Concurrent sessions (a native reconnect overlapping the old request)
  /// share one resolver call per lease.
  Future<FlvLeasedSource> _renewShared(FlvLeasedSource current) {
    // Compare URLs rather than object identity: a session re-wraps the same
    // URL when clearing `degraded` after a failed early handover, and must
    // still resolve a fresh URL when the scheduled lease deadline arrives.
    if (current.url != _source.url) {
      return Future.value(_source);
    }
    return _renewing ??= _renewViaMain(current)
        .then((next) {
          _source = next;
          return next;
        })
        .whenComplete(() => _renewing = null);
  }

  Future<FlvTagReader> _openUpstream(Uri url) async {
    final proxyDirective = await _resolveProxy(url);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..autoUncompress = false;
    client.findProxy = (_) => proxyDirective;
    try {
      final request = await client.getUrl(url);
      _headers.forEach((name, value) => request.headers.set(name, value));
      final response = await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('FLV upstream answered ${response.statusCode}', uri: url);
      }
      return _HttpFlvTagReader(client, response, diag: _sendDiag, log: _sendLog);
    } on Object {
      client.close(force: true);
      rethrow;
    }
  }

  Future<void> _serve(HttpRequest downstream) async {
    final response = downstream.response;
    var started = false;
    var downstreamClosed = false;
    final pendingWrite = BytesBuilder(copy: false);
    var flushScheduled = false;
    late final FlvSpliceSession session;

    void flushPending() {
      flushScheduled = false;
      if (downstreamClosed || pendingWrite.isEmpty) {
        pendingWrite.clear();
        return;
      }
      try {
        response.add(pendingWrite.takeBytes());
      } on Object {
        downstreamClosed = true;
        pendingWrite.clear();
        unawaited(session.cancel());
      }
    }

    session = FlvSpliceSession._(
      _source,
      _openUpstream,
      _renewShared,
      (packet) {
        if (downstreamClosed) return;
        if (!started) {
          started = true;
          response.headers.contentType = ContentType('video', 'x-flv');
          response.headers.set('cache-control', 'no-store');
          response.bufferOutput = false;
        }
        // Coalesce tags emitted within one microtask turn into a single
        // loopback socket write, cutting per-tag syscalls by ~10x without
        // adding frame latency.
        pendingWrite.add(packet);
        if (pendingWrite.length >= 64 * 1024) {
          flushPending();
        } else if (!flushScheduled) {
          flushScheduled = true;
          scheduleMicrotask(flushPending);
        }
      },
      null,
      diag: _sendDiag,
      log: _sendLog,
    );
    // Cancel the upstream immediately if the player disconnects mid-stream so
    // an abandoned connection neither leaks CDN bandwidth nor throws unhandled
    // socket errors on response.done.
    unawaited(
      response.done
          .catchError((Object _) {})
          .whenComplete(() {
            downstreamClosed = true;
            pendingWrite.clear();
            unawaited(session.cancel());
          }),
    );
    _sessions.add(session);
    try {
      await session.run();
      flushPending();
    } on Object catch (error) {
      _sendLog('warning', 'splice: session ended', error: error);
      _sendDiag('session ended: $error');
      if (!started && !downstreamClosed) {
        try {
          response.statusCode = HttpStatus.badGateway;
        } on StateError {
          /* Headers already sent. */
        }
      }
    } finally {
      _sessions.remove(session);
      downstreamClosed = true;
      pendingWrite.clear();
      try {
        await response.close();
      } on Object {
        /* The native reader may already have gone. */
      }
    }
  }

  Future<void> _close() => _closing ??= _closeImpl();

  Future<void> _closeImpl() async {
    _closed = true;
    for (final completer in _pendingProxies.values) {
      if (!completer.isCompleted) completer.complete('DIRECT');
    }
    _pendingProxies.clear();
    for (final completer in _pendingRenewals.values) {
      if (!completer.isCompleted) completer.completeError(StateError('Relay closed'));
    }
    _pendingRenewals.clear();

    await Future.wait(_sessions.toList().map((session) => session.cancel()));
    await _server.close(force: true);
    await _requests?.cancel();
    await Future.wait(_serving.toList());
    _mainSendPort.send(const <Object?>['closed']);
    _workerPort.close();
  }

  static Future<void> _reject(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
      await request.response.close();
    } on Object {
      /* Peer closed its request. */
    }
  }
}

class _HttpFlvTagReader implements FlvTagReader {
  _HttpFlvTagReader(
    this._client,
    Stream<List<int>> body, {
    _DiagSink? diag,
    _LogSink? log,
  }) : _diagSink = diag ?? _diag,
       _logSink = log ?? _emitMainLog {
    _subscription = body.listen(
      (chunk) {
        _upstream.chunk(chunk.length);
        try {
          _framer.drain(chunk, _queue.add);
        } on FormatException catch (error, stack) {
          _fail(error, stack);
          return;
        }
        _wake();
        // Bound memory while the session is not reading (it waits on the
        // other connection during a handover).
        if (_queue.length > 2048 && !_subscription.isPaused) {
          _subscription.pause();
          _upstream.paused();
          _diagSink('upstream reading paused: ${_queue.length} tags queued (the player side is not taking them)');
        }
      },
      onError: (Object error, StackTrace stack) => _fail(error, stack),
      onDone: () {
        _done = true;
        _wake();
      },
      cancelOnError: true,
    );
  }

  final HttpClient _client;
  final _DiagSink _diagSink;
  final _LogSink _logSink;
  final FlvTagFramer _framer = FlvTagFramer();
  final ListQueue<Uint8List> _queue = ListQueue<Uint8List>();
  final _UpstreamStats _upstream = _UpstreamStats();
  late final StreamSubscription<List<int>> _subscription;
  Completer<void>? _waiter;
  Object? _error;
  bool _done = false;

  bool get isBackpressured => _subscription.isPaused || _upstream.pauses > 0;

  String takeStats(Duration elapsed) => _upstream.take(elapsed, _queue.length);

  Uint8List? tryNextSync() {
    if (_queue.isEmpty) return null;
    final packet = _queue.removeFirst();
    if (_queue.length < 512 && _subscription.isPaused) {
      _subscription.resume();
      _upstream.resumed();
    }
    return packet;
  }

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  void _fail(Object error, StackTrace stack) {
    _error = error;
    _done = true;
    _wake();
  }

  @override
  Future<Uint8List?> next() async {
    while (_queue.isEmpty) {
      if (_error != null) {
        // A reset or truncated body ends this connection like a clean close;
        // the session decides whether a new URL follows.
        _logSink('debug', 'splice: upstream connection ended', fields: <String, Object?>{'error': '$_error'});
        return null;
      }
      if (_done) return null;
      if (_subscription.isPaused) {
        _subscription.resume();
        _upstream.resumed();
      }
      await (_waiter ??= Completer<void>()).future;
    }
    final packet = _queue.removeFirst();
    if (_queue.length < 512 && _subscription.isPaused) {
      _subscription.resume();
      _upstream.resumed();
    }
    return packet;
  }

  @override
  Future<void> cancel() async {
    _done = true;
    _wake();
    _client.close(force: true);
    try {
      await _subscription.cancel();
    } on Object {
      /* Already failed. */
    }
  }
}
