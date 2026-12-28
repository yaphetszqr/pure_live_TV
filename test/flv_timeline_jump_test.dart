import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/platforms/douyu/douyu_site.dart';
import 'package:pure_live/player/core/flv_splice_relay.dart';
import 'package:pure_live/player/core/flv_tag_framer.dart';

/// One complete FLV tag (header, payload, PreviousTagSize).
Uint8List _tag(int type, int ts, {bool config = false, bool keyframe = false}) {
  final payload = type == FlvTag.video
      ? <int>[config || keyframe ? 0x17 : 0x27, config ? 0 : 1, 0, 0, 0, 0]
      : <int>[0xAF, config ? 0 : 1, 0, 0, 0, 0];
  final size = payload.length;
  final bytes = <int>[
    type,
    (size >> 16) & 0xff, (size >> 8) & 0xff, size & 0xff,
    (ts >> 16) & 0xff, (ts >> 8) & 0xff, ts & 0xff, (ts >> 24) & 0xff,
    0, 0, 0,
    ...payload,
    0, 0, 0, 11 + size,
  ];
  return Uint8List.fromList(bytes);
}

Uint8List _v(int ts) => _tag(FlvTag.video, ts);
Uint8List _k(int ts) => _tag(FlvTag.video, ts, keyframe: true);
Uint8List _a(int ts) => _tag(FlvTag.audio, ts);

class _Reader implements FlvTagReader {
  _Reader(this._packets);
  final List<Uint8List> _packets;
  int _i = 0;

  @override
  Future<Uint8List?> next() async => _i < _packets.length ? _packets[_i++] : null;

  @override
  Future<void> cancel() async {}
}

/// Runs [tags] through a session and returns the (type, timestamp) it emits.
Future<List<(int, int)>> _relay(List<Uint8List> tags) async {
  final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
  final out = <(int, int)>[];
  final session = FlvSpliceSession.forTesting(
    FlvLeasedSource(Uri.parse('http://cdn.test/live.flv')),
    (_) async => _Reader([header, ...tags]),
    (packet) {
      if (packet.length > 11 && packet[0] != 0x46) out.add((FlvTag.type(packet), FlvTag.timestamp(packet)));
    },
  );
  await session.run();
  return out;
}

/// Interleaved 30 fps video and ~43 fps audio from [start] for [ms].
List<Uint8List> _stream(int start, int ms) {
  final tags = <Uint8List>[];
  var v = start, a = start;
  while (v < start + ms || a < start + ms) {
    if (v <= a) {
      tags.add(_v(v));
      v += 33;
    } else {
      tags.add(_a(a));
      a += 23;
    }
  }
  return tags;
}

int _maxGap(List<(int, int)> out, int type) {
  final ts = [for (final (t, s) in out) if (t == type) s];
  var gap = 0;
  for (var i = 1; i < ts.length; i++) {
    if (ts[i] - ts[i - 1] > gap) gap = ts[i] - ts[i - 1];
  }
  return gap;
}

void main() {
  test('a continuous stream passes through unchanged', () async {
    final tags = _stream(1000, 2000);
    final out = await _relay(tags);
    expect(out.length, tags.length);
    expect(out.first.$2, 1000);
    expect(_maxGap(out, FlvTag.video), 33);
  });

  test('a jump of the whole timeline is compacted on both streams', () async {
    final out = await _relay([..._stream(1000, 1000), ..._stream(5000, 1000)]);
    expect(_maxGap(out, FlvTag.video), lessThan(200));
    expect(_maxGap(out, FlvTag.audio), lessThan(200));
    // Audio and video stay together after the compaction.
    final lastVideo = out.lastWhere((e) => e.$1 == FlvTag.video).$2;
    final lastAudio = out.lastWhere((e) => e.$1 == FlvTag.audio).$2;
    expect((lastVideo - lastAudio).abs(), lessThan(100));
  });

  test('every tag still goes out, in order', () async {
    final tags = [..._stream(1000, 1000), ..._stream(5000, 1000)];
    final out = await _relay(tags);
    expect([for (final e in out) e.$1], [for (final t in tags) FlvTag.type(t)]);
  });

  test('video missing while audio continues (CDN GOP drop) is compacted', () async {
    final tags = <Uint8List>[];
    for (var t = 1000; t < 2000; t += 33) {
      tags.add(_v(t));
    }
    // Audio keeps going while video is absent for 3 s.
    for (var t = 1000; t < 6000; t += 23) {
      tags.add(_a(t));
    }
    tags.sort((x, y) => FlvTag.timestamp(x).compareTo(FlvTag.timestamp(y)));
    tags.add(_v(5000));
    tags.add(_a(6000));
    final out = await _relay(tags);
    expect(_maxGap(out, FlvTag.video), lessThan(200));
    expect(_maxGap(out, FlvTag.audio), lessThan(200));
  });

  test('audio-first jump is also compacted when video confirms', () async {
    final out = await _relay([..._stream(1000, 1000), _a(5000), _v(5000), ..._stream(5033, 500)]);
    expect(_maxGap(out, FlvTag.video), lessThan(200));
    expect(_maxGap(out, FlvTag.audio), lessThan(200));
  });

  test('unconfirmed jump flushes after jumpConfirmMaxTags without dropping tags', () async {
    final tags = <Uint8List>[
      ..._stream(1000, 500),
      _a(6000),
      for (var i = 0; i < FlvSpliceSession.jumpConfirmMaxTags; i++) _v(1500 + i * 33),
    ];
    final out = await _relay(tags);
    expect(out.length, tags.length);
  });

  test('handover after compaction keeps sequence headers aligned with compacted keyframe', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final vConfig1 = _tag(FlvTag.video, 1000, config: true);
    final vConfig2 = Uint8List.fromList(vConfig1)..[16] = 1;
    final first = [
      header,
      vConfig1,
      ..._stream(1000, 1000),
      // Timeline jump compacted on the first connection (-~5000ms).
      ..._stream(7000, 1000),
    ];
    // Renewed connection starts 3000ms ahead on raw timeline with a new config.
    final second = [
      header,
      vConfig2,
      _k(11000),
      _a(11000),
      ..._stream(11033, 500),
    ];
    var opened = 0;
    var renews = 0;
    final emitted = <Uint8List>[];
    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(Uri.parse('http://cdn.test/live1.flv')),
      (_) async => _Reader(opened++ == 0 ? first : second),
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) emitted.add(packet);
      },
      renew: (_) async {
        if (renews++ > 0) throw StateError('no further lease');
        return FlvLeasedSource(Uri.parse('http://cdn.test/live2.flv'));
      },
    );
    await session.run();

    final configIdx = emitted.lastIndexWhere(FlvTag.isVideoConfig);
    expect(configIdx, greaterThan(0));
    expect(FlvTag.isKeyframe(emitted[configIdx + 1]), isTrue);
    expect(FlvTag.timestamp(emitted[configIdx]), FlvTag.timestamp(emitted[configIdx + 1]));
    expect(
      _maxGap(
        [for (final p in emitted) if (!FlvTag.isVideoConfig(p)) (FlvTag.type(p), FlvTag.timestamp(p))],
        FlvTag.video,
      ),
      lessThan(200),
    );
  });

  test('old stream keeps forwarding while renewal is pending and fails cleanly', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final renewStarted = Completer<void>();
    final finishRenew = Completer<FlvLeasedSource>();
    final clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <int>[];

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://cdn.test/live1.flv'),
        refreshAt: clock.subtract(const Duration(seconds: 1)),
      ),
      (_) async => _StreamReader(oldController.stream),
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46 && FlvTag.type(packet) == FlvTag.video) {
          emitted.add(FlvTag.timestamp(packet));
        }
      },
      renew: (_) {
        if (!renewStarted.isCompleted) renewStarted.complete();
        return finishRenew.future;
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    oldController.add(_k(1000));
    await renewStarted.future;

    // Renewal is still in flight; tags arriving on the old upstream must still
    // be forwarded immediately rather than stalling behind _renew().
    oldController.add(_v(1033));
    oldController.add(_v(1066));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(emitted, [1000, 1033, 1066]);

    // Fail the renewal; the old upstream keeps running through remaining tags.
    finishRenew.completeError(TimeoutException('slow api'));
    await Future<void>.delayed(Duration.zero);
    oldController.add(_v(1100));
    await oldController.close();
    await runFuture;
    expect(emitted, [1000, 1033, 1066, 1100]);
  });

  test('concurrent renewal switches seamlessly on an overtaking keyframe', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final newController = StreamController<Uint8List?>();
    final renewStarted = Completer<void>();
    final allowNewOpen = Completer<void>();
    final clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <(int, int)>[];
    var opened = 0;
    var renews = 0;

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://cdn.test/live1.flv'),
        refreshAt: clock.subtract(const Duration(seconds: 1)),
      ),
      (_) async {
        final idx = opened++;
        if (idx == 0) return _StreamReader(oldController.stream);
        await allowNewOpen.future;
        return _StreamReader(newController.stream);
      },
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) {
          emitted.add((FlvTag.type(packet), FlvTag.timestamp(packet)));
        }
      },
      renew: (_) async {
        if (!renewStarted.isCompleted) renewStarted.complete();
        if (renews++ > 0) throw StateError('no further lease');
        return FlvLeasedSource(Uri.parse('http://cdn.test/live2.flv'));
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    oldController.add(_k(1000));
    await renewStarted.future;

    // While new upstream connects, old upstream continues streaming smoothly.
    oldController.add(_v(1033));
    oldController.add(_a(1033));
    oldController.add(_v(1066));
    await Future<void>.delayed(Duration.zero);
    expect([for (final e in emitted) if (e.$1 == FlvTag.video) e.$2], [1000, 1033, 1066]);

    // New upstream first sends a stale keyframe (1000 <= 1066), then an
    // overtaking keyframe (1132). Handover pauses old, switches cleanly at 1132.
    allowNewOpen.complete();
    newController.add(header);
    newController.add(_k(1000));
    await Future<void>.delayed(Duration.zero);
    oldController.add(_v(1099));
    newController.add(_k(1132));
    newController.add(_a(1132));
    newController.add(_v(1165));
    await Future<void>.delayed(Duration.zero);
    await oldController.close();
    await newController.close();
    await runFuture;

    final videos = [for (final e in emitted) if (e.$1 == FlvTag.video) e.$2];
    expect(session.switches, 1);
    expect(videos, [1000, 1033, 1066, 1099, 1132, 1165]);
  });

  test('CDN video GOP drop (audio continues while video skips to next keyframe) is compacted', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final controller = StreamController<Uint8List?>();
    final clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <(int, int)>[];

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(Uri.parse('http://cdn.test/live.flv')),
      (_) async => _StreamReader(controller.stream),
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) {
          emitted.add((FlvTag.type(packet), FlvTag.timestamp(packet)));
        }
      },
      renew: (_) async => throw StateError('no lease'),
      now: () => clock,
    );

    final runFuture = session.run();
    controller.add(header);
    for (int t = 0; t <= 100; t += 20) {
      controller.add(_v(t));
      controller.add(_a(t));
    }
    // CDN drops a 4s video GOP while continuing to send audio frames.
    for (int t = 120; t <= 4120; t += 20) {
      controller.add(_a(t));
    }
    // Video resumes at keyframe 4100, followed by normal A/V frames.
    controller.add(_k(4100));
    controller.add(_v(4140));
    controller.add(_a(4140));
    await controller.close();
    await runFuture;

    final videos = [for (final e in emitted) if (e.$1 == FlvTag.video) e.$2];
    final audios = [for (final e in emitted) if (e.$1 == FlvTag.audio) e.$2];
    expect(videos.length, greaterThanOrEqualTo(7));
    for (int i = 1; i < videos.length; i++) {
      expect(videos[i] - videos[i - 1], inInclusiveRange(1, 200));
    }
    for (int i = 1; i < audios.length; i++) {
      expect(audios[i] - audios[i - 1], inInclusiveRange(1, 200));
    }
  });

  test('repeated video GOP drops on a leased source trigger early degraded handover', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final newController = StreamController<Uint8List?>();
    final clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final degradedFlags = <bool>[];
    var opened = 0;

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://cdn1.test/live.flv'),
        refreshAt: clock.add(const Duration(minutes: 4)),
      ),
      (_) async {
        if (opened++ == 0) return _StreamReader(oldController.stream);
        return _StreamReader(newController.stream);
      },
      (_) {},
      renew: (current) async {
        if (degradedFlags.isNotEmpty) throw StateError('stop');
        degradedFlags.add(current.degraded);
        return FlvLeasedSource(Uri.parse('http://cdn2.test/live.flv'));
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    for (int t = 0; t <= 100; t += 20) {
      oldController.add(_k(t));
      oldController.add(_a(t));
    }
    // First video GOP drop (~2s): compacted without rotating CDN yet.
    for (int t = 120; t <= 2120; t += 20) {
      oldController.add(_a(t));
    }
    oldController.add(_k(2100));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(degradedFlags, isEmpty);

    // Second video GOP drop (~2s) triggers early degraded handover.
    for (int t = 2120; t <= 4120; t += 20) {
      oldController.add(_a(t));
    }
    oldController.add(_k(4100));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    newController.add(header);
    newController.add(_k(4200));
    newController.add(_a(4200));
    await Future<void>.delayed(Duration.zero);
    await oldController.close();
    await newController.close();
    await runFuture;

    expect(degradedFlags, [true]);
    expect(session.switches, 1);
  });

  test('4s CDN video GOP drop under advancing real-time clock is compacted and triggers immediate handover', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final newController = StreamController<Uint8List?>();
    var clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <(int, int)>[];
    final degradedFlags = <bool>[];
    var opened = 0;

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://cdn1.test/live.flv'),
        refreshAt: clock.add(const Duration(minutes: 4)),
      ),
      (_) async {
        if (opened++ == 0) return _StreamReader(oldController.stream);
        return _StreamReader(newController.stream);
      },
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) {
          emitted.add((FlvTag.type(packet), FlvTag.timestamp(packet)));
        }
      },
      renew: (current) async {
        if (degradedFlags.isNotEmpty) throw StateError('stop');
        degradedFlags.add(current.degraded);
        return FlvLeasedSource(Uri.parse('http://cdn2.test/live.flv'));
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    for (int t = 0; t <= 100; t += 20) {
      clock = DateTime.utc(2026, 1, 1, 0, 0, 0, t);
      oldController.add(_k(t));
      oldController.add(_a(t));
      await Future<void>.delayed(Duration.zero);
    }
    // Real wall-clock advances by 4.0 seconds while only audio arrives (common
    // 4s Douyu GOP drop). Must NOT flush prematurely at 3s.
    for (int t = 120; t <= 4120; t += 20) {
      clock = DateTime.utc(2026, 1, 1, 0, 0, 0, t);
      oldController.add(_a(t));
      await Future<void>.delayed(Duration.zero);
    }
    clock = DateTime.utc(2026, 1, 1, 0, 0, 4, 120);
    oldController.add(_k(4100));
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    // Severe (>=3.5s) drop rotates immediately without waiting for a second drop.
    expect(degradedFlags, [true]);

    newController.add(header);
    newController.add(_k(4140));
    newController.add(_a(4140));
    await Future<void>.delayed(Duration.zero);
    await oldController.close();
    await newController.close();
    await runFuture;

    final videos = [for (final e in emitted) if (e.$1 == FlvTag.video) e.$2];
    final audios = [for (final e in emitted) if (e.$1 == FlvTag.audio) e.$2];
    expect(session.switches, 1);
    for (int i = 1; i < videos.length; i++) {
      expect(videos[i] - videos[i - 1], inInclusiveRange(1, 220));
    }
    for (int i = 1; i < audios.length; i++) {
      expect(audios[i] - audios[i - 1], inInclusiveRange(1, 220));
    }
  });

  test('prolonged video starvation releases audio smoothly instead of periodic burst stalls', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final controller = StreamController<Uint8List?>();
    var clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <(int, int)>[];

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(Uri.parse('http://cdn.test/live.flv')),
      (_) async => _StreamReader(controller.stream),
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) {
          emitted.add((FlvTag.type(packet), FlvTag.timestamp(packet)));
        }
      },
      renew: (_) async => throw StateError('no lease'),
      now: () => clock,
    );

    final runFuture = session.run();
    controller.add(header);
    controller.add(_k(0));
    controller.add(_a(0));
    await Future<void>.delayed(Duration.zero);

    // 7s of audio with no video: exceeds leadAudioHoldWindow (6s) once and
    // enters pass-through mode so subsequent audio arrives immediately.
    for (int t = 20; t <= 6500; t += 20) {
      clock = DateTime.utc(2026, 1, 1, 0, 0, 0, t);
      controller.add(_a(t));
      await Future<void>.delayed(Duration.zero);
    }
    final countBeforeNext = emitted.length;
    clock = DateTime.utc(2026, 1, 1, 0, 0, 6, 520);
    controller.add(_a(6520));
    await Future<void>.delayed(Duration.zero);
    // Must pass straight through rather than re-buffering another 6s window.
    expect(emitted.length, countBeforeNext + 1);
    expect(emitted.last, (FlvTag.audio, 6520));

    // When video eventually resumes near live audio, it emits immediately.
    controller.add(_k(6540));
    controller.add(_a(6540));
    await controller.close();
    await runFuture;

    expect(emitted.where((e) => e.$1 == FlvTag.video).map((e) => e.$2).toList(), [0, 6540]);
  });

  test('handover never drops the new stream first keyframe if old stream overtakes during flush', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final newOpened = Completer<void>();
    final clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final emitted = <Uint8List>[];
    var opened = 0;
    var renews = 0;

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://cdn1.test/live.flv'),
        refreshAt: clock.subtract(const Duration(seconds: 1)),
      ),
      (_) async {
        if (opened++ == 0) return _StreamReader(oldController.stream);
        if (!newOpened.isCompleted) newOpened.complete();
        // While old upstream holds an unconfirmed jump tag _v(2500) (_lastVideo
        // is still 1000), new upstream picks _k(1033). When handover flushes
        // _held, _lastVideo jumps to 2500 (> switchAt 1033); handover must
        // re-anchor the new keyframe above 2500 instead of dropping it.
        return _CallbackReader([
          () => header,
          () => _k(1033),
          () => _v(1066),
        ]);
      },
      (packet) {
        if (packet.length > 11 && packet[0] != 0x46) emitted.add(packet);
      },
      renew: (_) async {
        if (renews++ > 0) throw StateError('stop');
        // Let the old stream queue an unconfirmed jump tag before new stream opens.
        oldController.add(_v(2500));
        await Future<void>.delayed(Duration.zero);
        return FlvLeasedSource(Uri.parse('http://cdn2.test/live.flv'));
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    oldController.add(_k(1000));
    await newOpened.future;
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    await oldController.close();
    await runFuture;

    expect(session.switches, 1);
    final keyframes = emitted.where(FlvTag.isKeyframe).toList();
    // Both initial keyframe and new upstream's opening IDR keyframe must survive,
    // and the new keyframe must be shifted past the flushed 2500 video frame.
    expect(keyframes.length, 2);
    final videoTs = [
      for (final p in emitted)
        if (FlvTag.type(p) == FlvTag.video) FlvTag.timestamp(p),
    ];
    expect(videoTs, contains(2500));
    expect(FlvTag.timestamp(keyframes.last), greaterThan(2500));
    for (int i = 1; i < videoTs.length; i++) {
      expect(videoTs[i], greaterThanOrEqualTo(videoTs[i - 1]));
    }
  });

  test('relay cancels upstream immediately when downstream player disconnects', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final upstreamClosed = Completer<void>();
    Timer? pushTimer;

    upstream.listen((req) {
      req.response.bufferOutput = false;
      req.response.add(header);
      var ts = 0;
      pushTimer = Timer.periodic(const Duration(milliseconds: 20), (timer) {
        try {
          req.response.add(_k(ts));
          ts += 20;
        } catch (_) {
          timer.cancel();
        }
      });
      req.response.done
          .catchError((Object _) {})
          .whenComplete(() {
            pushTimer?.cancel();
            if (!upstreamClosed.isCompleted) upstreamClosed.complete();
          });
    });

    final relay = await FlvSpliceRelay.start(
      FlvLeasedSource(
        Uri.parse('http://127.0.0.1:${upstream.port}/live.flv'),
        refreshAt: DateTime.now().add(const Duration(minutes: 5)),
      ),
      renew: (current) async => current,
      headers: const {},
      findProxy: (_) => 'DIRECT',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(relay.inputUri);
      final response = await request.close();
      final sub = response.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // Simulate player abruptly dropping the loopback connection.
      await sub.cancel();
      client.close(force: true);

      await upstreamClosed.future.timeout(const Duration(seconds: 3));
    } finally {
      pushTimer?.cancel();
      await relay.close();
      await upstream.close(force: true);
    }
  });

  test('relay renews on scheduled lease even after an earlier failed degraded handover', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final upstream1 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final upstream2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final switchedTo2 = Completer<void>();
    var renewCalls = 0;

    upstream1.listen((req) async {
      req.response.bufferOutput = false;
      req.response.add(header);
      for (int t = 0; t <= 100; t += 20) {
        req.response.add(_k(t));
        req.response.add(_a(t));
      }
      // Trigger a severe 4s GOP drop so early degraded handover fires and fails.
      for (int t = 120; t <= 4120; t += 20) {
        req.response.add(_a(t));
      }
      req.response.add(_k(4100));
      // Keep pumping long enough for the scheduled refreshAt (150ms) to fire.
      for (int t = 4120; t <= 6000; t += 20) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        try {
          req.response.add(_v(t));
          req.response.add(_a(t));
        } catch (_) {
          break;
        }
      }
      try {
        await req.response.close();
      } catch (_) {}
    });

    upstream2.listen((req) async {
      if (!switchedTo2.isCompleted) switchedTo2.complete();
      req.response.bufferOutput = false;
      req.response.add(header);
      req.response.add(_k(7000));
      req.response.add(_a(7000));
      await req.response.close();
    });

    final relay = await FlvSpliceRelay.start(
      FlvLeasedSource(
        Uri.parse('http://127.0.0.1:${upstream1.port}/live.flv'),
        refreshAt: DateTime.now().add(const Duration(milliseconds: 180)),
      ),
      renew: (current) async {
        renewCalls++;
        if (renewCalls == 1) {
          expect(current.degraded, isTrue);
          throw StateError('transient api error');
        }
        return FlvLeasedSource(
          Uri.parse('http://127.0.0.1:${upstream2.port}/live.flv'),
          refreshAt: DateTime.now().add(const Duration(minutes: 5)),
        );
      },
      headers: const {},
      findProxy: (_) => 'DIRECT',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(relay.inputUri);
      final response = await request.close();
      final drained = response.drain<void>();
      await switchedTo2.future.timeout(const Duration(seconds: 5));
      expect(renewCalls, greaterThanOrEqualTo(2));
      await drained.timeout(const Duration(seconds: 5));
    } finally {
      client.close(force: true);
      await relay.close();
      await upstream1.close(force: true);
      await upstream2.close(force: true);
    }
  });

  test('DouyuSite.prioritizeCdns keeps primary order stable while demoting hw and scdn', () {
    expect(
      DouyuSite.prioritizeCdns(['tct-h5', 'hw-h5', 'ali-h5', 'scdn-h5', 'ws-h5', 'hw2-h5']),
      ['tct-h5', 'ali-h5', 'ws-h5', 'hw-h5', 'hw2-h5', 'scdn-h5'],
    );
  });

  test('same-timestamp distinct audio tags (Douyu ID_FIL + real AAC) are both forwarded', () async {
    Uint8List audioTag(int ts, List<int> payload) {
      final size = payload.length;
      return Uint8List.fromList([
        FlvTag.audio,
        (size >> 16) & 0xff, (size >> 8) & 0xff, size & 0xff,
        (ts >> 16) & 0xff, (ts >> 8) & 0xff, ts & 0xff, (ts >> 24) & 0xff,
        0, 0, 0,
        ...payload,
        0, 0, 0, 11 + size,
      ]);
    }

    // Douyu injects an AAC ID_FIL (0xde) metadata tag sharing the exact ms
    // timestamp of the real AAC stereo (0x21) frame right after it.
    final filTag = audioTag(1000, [0xAF, 0x01, 0xDE, 0xF6, 0x02, 0x46]);
    final realAac = audioTag(1000, [0xAF, 0x01, 0x21, 0x1C, 0x4B, 0x8D, 0x96]);
    final exactDupAac = audioTag(1000, [0xAF, 0x01, 0x21, 0x1C, 0x4B, 0x8D, 0x96]);
    final nextAac = audioTag(1023, [0xAF, 0x01, 0x21, 0x1C, 0x55, 0x66, 0x77]);

    final out = await _relay([_k(1000), filTag, realAac, exactDupAac, nextAac]);
    final audios = [for (final e in out) if (e.$1 == FlvTag.audio) e.$2];
    // Both ID_FIL and real AAC at ts=1000 survive; exact duplicate is dropped.
    expect(audios, [1000, 1000, 1023]);
  });

  test('throttled upstream falling behind real-time triggers early degraded handover', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final oldController = StreamController<Uint8List?>();
    final newController = StreamController<Uint8List?>();
    var clock = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final degradedFlags = <bool>[];
    var opened = 0;

    final session = FlvSpliceSession.forTesting(
      FlvLeasedSource(
        Uri.parse('http://scdn.test/live.flv'),
        refreshAt: clock.add(const Duration(minutes: 4)),
      ),
      (_) async {
        if (opened++ == 0) return _StreamReader(oldController.stream);
        return _StreamReader(newController.stream);
      },
      (_) {},
      renew: (current) async {
        if (degradedFlags.isNotEmpty) throw StateError('stop');
        degradedFlags.add(current.degraded);
        return FlvLeasedSource(Uri.parse('http://hw.test/live.flv'));
      },
      now: () => clock,
    );

    final runFuture = session.run();
    oldController.add(header);
    // Simulate a throttled CDN delivering only ~33% of real-time (~1s of video
    // per 3s of wall clock) for 9s without any GOP drops -> deficit ~6s >= 4.5s.
    var wallMs = 0;
    for (int videoMs = 0; videoMs <= 3000; videoMs += 33) {
      clock = DateTime.utc(2026, 1, 1, 0, 0, 0, wallMs);
      oldController.add(videoMs == 0 ? _k(videoMs) : _v(videoMs));
      oldController.add(_a(videoMs));
      wallMs += 100; // 3x slower than real-time
      await Future<void>.delayed(Duration.zero);
    }

    await Future<void>.delayed(Duration.zero);
    expect(degradedFlags, [true]);

    newController.add(header);
    newController.add(_k(3100));
    newController.add(_a(3100));
    await Future<void>.delayed(Duration.zero);
    await oldController.close();
    await newController.close();
    await runFuture;

    expect(session.switches, 1);
  });

  test('FlvTagFramer handles 1-byte chunks, multi-tag chunks, >64KB keyframes, and invalid headers', () {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    // Build a 90 KB video keyframe tag to exercise buffer growth & compaction.
    final bigPayload = Uint8List(90 * 1024);
    bigPayload[0] = 0x17;
    bigPayload[1] = 0x01;
    for (var i = 2; i < bigPayload.length; i++) {
      bigPayload[i] = i & 0xff;
    }
    final bigSize = bigPayload.length;
    final bigTag = Uint8List(11 + bigSize + 4);
    bigTag[0] = FlvTag.video;
    bigTag[1] = (bigSize >> 16) & 0xff;
    bigTag[2] = (bigSize >> 8) & 0xff;
    bigTag[3] = bigSize & 0xff;
    bigTag.setRange(11, 11 + bigSize, bigPayload);

    final small1 = _a(100);
    final small2 = _v(133);

    // 1. Byte-by-byte feeding across header + small tags.
    final byteFramer = FlvTagFramer();
    final combinedSmall = Uint8List.fromList([...header, ...small1, ...small2]);
    final outSmall = <Uint8List>[];
    for (var i = 0; i < combinedSmall.length; i++) {
      byteFramer.drain(combinedSmall.sublist(i, i + 1), outSmall.add);
    }
    expect(outSmall.length, 3);
    expect(outSmall[0], equals(header));
    expect(outSmall[1], equals(small1));
    expect(outSmall[2], equals(small2));
    expect(byteFramer.pendingBytes, 0);

    // 2. Multi-tag chunk with a >64KB keyframe followed by more tags.
    final bigFramer = FlvTagFramer();
    final combinedBig = Uint8List.fromList([...header, ...small1, ...bigTag, ...small2]);
    final outBig = <Uint8List>[];
    // Feed in uneven 5000-byte chunks to force compaction & buffer growth.
    for (var off = 0; off < combinedBig.length; off += 5000) {
      final end = off + 5000 > combinedBig.length ? combinedBig.length : off + 5000;
      bigFramer.drain(combinedBig.sublist(off, end), outBig.add);
    }
    expect(outBig.length, 4);
    expect(outBig[2], equals(bigTag));
    expect(outBig[3], equals(small2));
    expect(bigFramer.pendingBytes, 0);

    // 3. Invalid FLV header throws FormatException.
    expect(() => FlvTagFramer().add(Uint8List.fromList([0, 1, 2, 3, 4, 5, 6, 7, 8])), throwsFormatException);
  });

  test('background isolate FlvSpliceRelay forwards headers, invokes findProxy, and streams intact', () async {
    final header = Uint8List.fromList([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    String? seenHeader;
    final proxyQueried = <Uri>[];

    upstream.listen((req) async {
      seenHeader = req.headers.value('x-test-token');
      req.response.bufferOutput = false;
      req.response.add(header);
      for (var t = 0; t < 2000; t += 20) {
        req.response.add(t == 0 ? _k(t) : _v(t));
        req.response.add(_a(t));
      }
      await req.response.close();
    });

    final relay = await FlvSpliceRelay.start(
      FlvLeasedSource(
        Uri.parse('http://127.0.0.1:${upstream.port}/live.flv'),
        refreshAt: DateTime.now().add(const Duration(minutes: 5)),
      ),
      renew: (current) async => current,
      headers: const {'x-test-token': 'douyu-isolate-ok'},
      findProxy: (uri) {
        proxyQueried.add(uri);
        return 'DIRECT';
      },
    );

    final client = HttpClient();
    try {
      final req = await client.getUrl(relay.inputUri);
      final res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final framer = FlvTagFramer();
      final packets = <Uint8List>[];
      await for (final chunk in res) {
        framer.drain(chunk, packets.add);
      }
      expect(seenHeader, 'douyu-isolate-ok');
      expect(proxyQueried, isNotEmpty);
      // 1 FLV header + 100 video tags + 100 audio tags = 201 packets.
      expect(packets.length, 201);
    } finally {
      client.close(force: true);
      await relay.close();
      expect(relay.isClosed, isTrue);
      await upstream.close(force: true);
    }
  });
}

class _StreamReader implements FlvTagReader {
  _StreamReader(Stream<Uint8List?> stream) : _it = StreamIterator<Uint8List?>(stream);
  final StreamIterator<Uint8List?> _it;

  @override
  Future<Uint8List?> next() async => await _it.moveNext() ? _it.current : null;

  @override
  Future<void> cancel() => _it.cancel();
}

class _CallbackReader implements FlvTagReader {
  _CallbackReader(this._steps);
  final List<Uint8List Function()> _steps;
  int _i = 0;

  @override
  Future<Uint8List?> next() async => _i < _steps.length ? _steps[_i++]() : null;

  @override
  Future<void> cancel() async {}
}
