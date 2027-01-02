import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/core/models/live_room/live_room.dart';
import 'package:pure_live/modules/live/iptv/parsers/m3u_parser.dart';
import 'package:pure_live/modules/live/iptv/parsers/txt_parser.dart';
import 'package:pure_live/player/core/multicast_relay.dart';
import 'package:pure_live/player/live_player_facade.dart';

Uint8List _makeTsPacket(int seed, {int pid = 0x121, bool pusi = false}) {
  final pkt = Uint8List(188);
  pkt[0] = 0x47;
  pkt[1] = (pusi ? 0x40 : 0x00) | ((pid >> 8) & 0x1F);
  pkt[2] = pid & 0xFF;
  pkt[3] = 0x10 | (seed & 0x0F); // payload only
  for (var i = 4; i < 188; i++) {
    pkt[i] = (seed + i) & 0xFF;
  }
  return pkt;
}

Uint8List _makePatPacket({int program = 400, int pmtPid = 0x100}) {
  final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
  pkt[0] = 0x47;
  pkt[1] = 0x40; // PUSI=1, PID=0x0000
  pkt[2] = 0x00;
  pkt[3] = 0x10;
  pkt[4] = 0x00; // pointer_field
  // PAT section: table_id=0x00, section_length=13 (header 5 + 1 prog 4 + CRC 4)
  pkt[5] = 0x00;
  pkt[6] = 0xB0;
  pkt[7] = 13;
  pkt[8] = 0x00;
  pkt[9] = 0x01; // tsid
  pkt[10] = 0xC1;
  pkt[11] = 0x00;
  pkt[12] = 0x00;
  pkt[13] = (program >> 8) & 0xFF;
  pkt[14] = program & 0xFF;
  pkt[15] = 0xE0 | ((pmtPid >> 8) & 0x1F);
  pkt[16] = pmtPid & 0xFF;
  // 4-byte placeholder CRC
  pkt[17] = 0x00;
  pkt[18] = 0x00;
  pkt[19] = 0x00;
  pkt[20] = 0x00;
  return pkt;
}

Uint8List _makePmtPacket({
  int pmtPid = 0x100,
  int program = 400,
  required List<(int streamType, int esPid)> streams,
}) {
  final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
  pkt[0] = 0x47;
  pkt[1] = 0x40 | ((pmtPid >> 8) & 0x1F);
  pkt[2] = pmtPid & 0xFF;
  pkt[3] = 0x10;
  pkt[4] = 0x00; // pointer_field
  final secLen = 9 + streams.length * 5 + 4;
  pkt[5] = 0x02; // PMT table_id
  pkt[6] = 0xB0 | ((secLen >> 8) & 0x0F);
  pkt[7] = secLen & 0xFF;
  pkt[8] = (program >> 8) & 0xFF;
  pkt[9] = program & 0xFF;
  pkt[10] = 0xC1;
  pkt[11] = 0x00;
  pkt[12] = 0x00;
  pkt[13] = 0xE1;
  pkt[14] = 0x21; // PCR PID
  pkt[15] = 0xF0;
  pkt[16] = 0x00; // program_info_length = 0
  var pos = 17;
  for (final (stype, epid) in streams) {
    pkt[pos++] = stype;
    pkt[pos++] = 0xE0 | ((epid >> 8) & 0x1F);
    pkt[pos++] = epid & 0xFF;
    pkt[pos++] = 0xF0;
    pkt[pos++] = 0x00; // es_info_length = 0
  }
  return pkt;
}

Uint8List _makeVideoPesPacket(int pid, List<int> esBytes, {int cc = 0}) {
  final pkt = Uint8List(188);
  pkt[0] = 0x47;
  pkt[1] = 0x40 | ((pid >> 8) & 0x1F);
  pkt[2] = pid & 0xFF;
  pkt[3] = 0x10 | (cc & 0x0F);
  // Minimal PES header: 00 00 01 E0 00 00 80 00 00
  final pes = <int>[0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x00, 0x00];
  pkt.setRange(4, 4 + pes.length, pes);
  pkt.setRange(4 + pes.length, 4 + pes.length + esBytes.length, esBytes);
  return pkt;
}

Uint8List _wrapRtp(
  Uint8List payload, {
  int csrcCount = 0,
  bool extension = false,
  int extWords = 1,
  int paddingBytes = 0,
}) {
  final headerLen = 12 + csrcCount * 4 + (extension ? 4 + extWords * 4 : 0);
  final out = Uint8List(headerLen + payload.length + paddingBytes);
  out[0] = 0x80 | (paddingBytes > 0 ? 0x20 : 0) | (extension ? 0x10 : 0) | (csrcCount & 0x0F);
  out[1] = 33; // MP2T payload type
  out[2] = 0x00;
  out[3] = 0x01;
  if (extension) {
    final extOff = 12 + csrcCount * 4;
    out[extOff] = 0xBE;
    out[extOff + 1] = 0xDE;
    out[extOff + 2] = (extWords >> 8) & 0xFF;
    out[extOff + 3] = extWords & 0xFF;
  }
  out.setRange(headerLen, headerLen + payload.length, payload);
  if (paddingBytes > 0) {
    out[out.length - 1] = paddingBytes;
  }
  return out;
}

void main() {
  group('IPTV playlist parsers accept rtp://', () {
    test('M3uParser parses rtp://, RTP://, rtp://@, and udp:// entries', () {
      const m3u = '''
#EXTM3U
#EXTINF:-1 tvg-id="CCTV1" group-title="央视",CCTV1综合
rtp://233.50.201.118:5140
#EXTINF:-1 tvg-id="CCTV4K" group-title="4K",CCTV-4K
RTP://233.50.202.100:5140
#EXTINF:-1 tvg-id="ZJ4K" group-title="4K",浙江卫视4K
rtp://@233.50.202.104:5140
#EXTINF:-1 tvg-id="CCTV5" group-title="央视",CCTV5体育
udp://233.50.201.120:5140
''';
      final result = M3uParser().parse(m3u, providerId: 'hz');
      expect(result.hasErrors, isFalse, reason: 'Unexpected errors: ${result.errors}');
      expect(result.channels.length, 4);
      expect(result.channels[0].streamUrl, 'rtp://233.50.201.118:5140');
      expect(result.channels[1].streamUrl, 'RTP://233.50.202.100:5140');
      expect(result.channels[2].streamUrl, 'rtp://@233.50.202.104:5140');
      expect(result.channels[3].streamUrl, 'udp://233.50.201.120:5140');
    });

    test('TxtParser parses rtp:// channels', () {
      const txt = '''
央视,#genre#
CCTV1综合,rtp://233.50.201.118:5140
浙江卫视4K,rtp://233.50.202.104:5140
''';
      final result = TxtParser().parse(txt, providerId: 'hz');
      expect(result.hasErrors, isFalse);
      expect(result.channels.length, 2);
      expect(result.channels[0].streamUrl, 'rtp://233.50.201.118:5140');
      expect(result.channels[1].streamUrl, 'rtp://233.50.202.104:5140');
    });
  });

  group('MulticastRelay URL matching and RTP extraction', () {
    test('appliesTo matches rtp and multicast udp only', () {
      expect(MulticastRelay.appliesTo('rtp://233.50.201.118:5140'), isTrue);
      expect(MulticastRelay.appliesTo('rtp://@233.50.201.118:5140'), isTrue);
      expect(MulticastRelay.appliesTo('RTP://127.0.0.1:5140'), isTrue);
      expect(MulticastRelay.appliesTo('udp://233.50.201.118:5140'), isTrue);
      expect(MulticastRelay.appliesTo('udp://@233.50.201.118:5140?localaddr=192.168.5.92'), isTrue);

      expect(MulticastRelay.appliesTo('udp://192.168.5.10:5140'), isFalse);
      expect(MulticastRelay.appliesTo('http://192.168.1.250:4022/rtp/233.50.201.118:5140'), isFalse);
      expect(MulticastRelay.appliesTo('rtp://233.50.201.118'), isFalse);
    });

    test('extractPayload passes raw MPEG-TS unchanged', () {
      final ts = _makeTsPacket(7);
      final out = MulticastRelay.extractPayload(ts, preferRtp: true);
      expect(out, equals(ts));
    });

    test('extractPayload strips 12-byte RTP header, CSRC, extension, and padding', () {
      final ts = _makeTsPacket(42);
      expect(MulticastRelay.extractPayload(_wrapRtp(ts), preferRtp: true), equals(ts));
      expect(MulticastRelay.extractPayload(_wrapRtp(ts), preferRtp: false), equals(ts));
      expect(
        MulticastRelay.extractPayload(
          _wrapRtp(ts, csrcCount: 2, extension: true, extWords: 3, paddingBytes: 4),
          preferRtp: true,
        ),
        equals(ts),
      );
    });

    test('extractPayload ignores short RTCP packets', () {
      final rtcp = Uint8List(32);
      rtcp[0] = 0x80;
      rtcp[1] = 200; // RTCP Sender Report
      expect(MulticastRelay.extractPayload(rtcp, preferRtp: true), isNull);
    });
  });

  group('TsStartAligner aligns MPEG-TS openings to PAT + PMT + Keyframe', () {
    test('waits for PAT, PMT, then HEVC keyframe and strips preceding mid-GOP packets', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final pmt = _makePmtPacket(streams: [(0x24, 0x121), (0x0F, 0x122)]);
      final nonIdr = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xAA]);
      final hevcKey = _makeVideoPesPacket(
        0x121,
        [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01],
        cc: 3,
      );

      expect(aligner.add(nonIdr), isNull);
      expect(aligner.add(pat), isNull);
      expect(aligner.add(pmt), isNull);
      expect(aligner.add(nonIdr), isNull);

      final out = aligner.add(hevcKey);
      expect(out, isNotNull);
      expect(aligner.isAligned, isTrue);
      expect(out!.length, 188 * 3);
      expect(out.sublist(0, 188), equals(pat));
      expect(out.sublist(188, 376), equals(pmt));
      expect(out.sublist(376, 564), equals(hevcKey));
    });

    test('captures PMT and HEVC VPS+SPS arriving before PAT and flushes immediately on PAT', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final pmt = _makePmtPacket(streams: [(0x24, 0x121), (0x0F, 0x122)]);
      final hevcKey = _makeVideoPesPacket(
        0x121,
        [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01],
      );
      final follow = _makeTsPacket(9, pid: 0x122);

      // Exact broadcast order observed on Zhejiang Telecom 4K: PMT -> Keyframe -> follow -> PAT
      expect(aligner.add(pmt), isNull);
      expect(aligner.add(hevcKey), isNull);
      expect(aligner.add(follow), isNull);

      final out = aligner.add(pat);
      expect(out, isNotNull);
      expect(aligner.isAligned, isTrue);
      expect(out!.sublist(0, 188), equals(pat));
      expect(out.sublist(188, 376), equals(pmt));
      expect(out.sublist(376, 564), equals(hevcKey));
      expect(out.sublist(564, 752), equals(follow));
    });

    test('flushes audio-only radio programs immediately once PAT and PMT arrive', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final audioPmt = _makePmtPacket(streams: [(0x0F, 0x122)]);

      expect(aligner.add(pat), isNull);
      final out = aligner.add(audioPmt);
      expect(out, isNotNull);
      expect(aligner.isAligned, isTrue);
      expect(aligner.videoPid, isNull);
      expect(out!.length, 188 * 2);
      expect(out.sublist(0, 188), equals(pat));
      expect(out.sublist(188, 376), equals(audioPmt));
    });

    test('H.264 non-IDR 0x41 slice does not false-trigger HEVC VPS, while SPS 0x67 aligns', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final h264Pmt = _makePmtPacket(streams: [(0x1B, 0x121)]);
      final h264Slice = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x11]);
      final h264Sps = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28]);

      expect(aligner.add(h264Slice), isNull);
      expect(aligner.add(pat), isNull);
      expect(aligner.add(h264Pmt), isNull);
      expect(aligner.add(h264Slice), isNull);

      final out = aligner.add(h264Sps);
      expect(out, isNotNull);
      expect(out!.sublist(0, 188), equals(pat));
      expect(out.sublist(188, 376), equals(h264Pmt));
      expect(out.sublist(376, 564), equals(h264Sps));
    });

    test('forceFlush emits cached PAT+PMT on timeout so playback never stalls', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final pmt = _makePmtPacket(streams: [(0x24, 0x121)]);
      expect(aligner.add(pat), isNull);
      expect(aligner.add(pmt), isNull);

      final flushed = aligner.forceFlush();
      expect(aligner.isAligned, isTrue);
      expect(flushed.length, 188 * 2);
      expect(flushed.sublist(0, 188), equals(pat));
      expect(flushed.sublist(188, 376), equals(pmt));
    });

    test('resetForNextKeyframe preserves PAT+PMT and re-aligns cleanly on the next keyframe', () {
      final aligner = TsStartAligner();
      final pat = _makePatPacket();
      final pmt = _makePmtPacket(streams: [(0x24, 0x121), (0x0F, 0x122)]);
      final key1 = _makeVideoPesPacket(
        0x121,
        [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01],
        cc: 1,
      );
      final nonIdr = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xAA], cc: 2);
      final key2 = _makeVideoPesPacket(
        0x121,
        [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x02],
        cc: 3,
      );

      expect(aligner.add(pat), isNull);
      expect(aligner.add(pmt), isNull);
      expect(aligner.add(key1), isNotNull);
      expect(aligner.isAligned, isTrue);

      aligner.resetForNextKeyframe();
      expect(aligner.isAligned, isFalse);
      expect(aligner.hasPat, isTrue);
      expect(aligner.hasPmt, isTrue);
      expect(aligner.add(nonIdr), isNull);

      final out = aligner.add(key2);
      expect(out, isNotNull);
      expect(aligner.isAligned, isTrue);
      expect(out!.sublist(0, 188), equals(pat));
      expect(out.sublist(188, 376), equals(pmt));
      expect(out.sublist(376, 564), equals(key2));
    });
  });

  group('IPTV engine fallback policy', () {
    test('identifies IPTV rooms and multicast URLs to disable mpv->ijk engine fallback', () {
      expect(
        LivePlayerFacade.isIptvPlayback(
          const ['http://192.168.1.250:4022/rtp/233.50.202.110:5140'],
          room: const LiveRoom(platform: 'iptv', roomId: 'cctv4k'),
        ),
        isTrue,
      );
      expect(
        LivePlayerFacade.isIptvPlayback(const ['rtp://233.50.202.110:5140']),
        isTrue,
      );
      expect(
        LivePlayerFacade.isIptvPlayback(
          const ['https://example.com/live/room.flv'],
          room: const LiveRoom(platform: 'douyu', roomId: '6657'),
        ),
        isFalse,
      );
    });
  });

  group('MulticastRelay end-to-end loopback streaming', () {
    test('strips RTP headers, aligns on PAT+PMT+Keyframe, and streams MPEG-TS over loopback HTTP', () async {
      // Reserve an ephemeral free UDP port on loopback, then release it for the relay.
      final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      probe.close();

      final relay = await MulticastRelay.start('rtp://127.0.0.1:$port');
      final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient();
      try {
        // HEAD probe succeeds immediately.
        final headReq = await client.headUrl(relay.inputUri);
        final headResp = await headReq.close();
        expect(headResp.statusCode, HttpStatus.ok);
        expect(headResp.headers.contentType?.mimeType, 'video/mp2t');
        await headResp.drain<void>();

        final junk = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xBB]);
        final pat = _makePatPacket();
        final pmt = _makePmtPacket(streams: [(0x24, 0x121), (0x0F, 0x122)]);
        final keyframe = _makeVideoPesPacket(
          0x121,
          [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01],
          cc: 1,
        );
        final tail = _makeTsPacket(77, pid: 0x122);

        final expected = BytesBuilder()
          ..add(pat)
          ..add(pmt)
          ..add(keyframe)
          ..add(tail);

        final getReq = await client.getUrl(relay.inputUri);
        final respFuture = getReq.close();

        // Give the relay a moment to bind the UDP socket, then transmit RTP-wrapped TS packets.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        for (final ts in [junk, pat, pmt, junk, keyframe, tail]) {
          sender.send(_wrapRtp(ts), InternetAddress.loopbackIPv4, port);
        }

        final resp = await respFuture.timeout(const Duration(seconds: 3));
        expect(resp.statusCode, HttpStatus.ok);
        expect(resp.headers.contentType?.mimeType, 'video/mp2t');

        final received = BytesBuilder();
        final gotAll = Completer<void>();
        late final StreamSubscription<List<int>> sub;
        sub = resp.listen((chunk) {
          received.add(chunk);
          if (received.length >= expected.length && !gotAll.isCompleted) {
            gotAll.complete();
          }
        });

        await gotAll.future.timeout(const Duration(seconds: 3));
        await sub.cancel();

        expect(received.toBytes().sublist(0, expected.length), equals(expected.toBytes()));
      } finally {
        client.close(force: true);
        sender.close();
        await relay.close();
      }
    });

    test('pre-warms UDP ingest before HTTP GET and bursts aligned PAT+PMT+Keyframe immediately', () async {
      final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      probe.close();

      final relay = await MulticastRelay.start('rtp://127.0.0.1:$port');
      final sender = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient();
      try {
        final junk = _makeVideoPesPacket(0x121, [0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xBB]);
        final pat = _makePatPacket();
        final pmt = _makePmtPacket(streams: [(0x24, 0x121), (0x0F, 0x122)]);
        final keyframe = _makeVideoPesPacket(
          0x121,
          [0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01],
          cc: 1,
        );
        final tail = _makeTsPacket(88, pid: 0x122);

        final expected = BytesBuilder()
          ..add(pat)
          ..add(pmt)
          ..add(keyframe)
          ..add(tail);

        // Transmit RTP packets BEFORE any HTTP client connects — the background
        // isolate must already be listening and aligning them.
        for (final ts in [junk, pat, pmt, keyframe, tail]) {
          sender.send(_wrapRtp(ts), InternetAddress.loopbackIPv4, port);
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // HEAD probe must not consume the pre-warmed buffer.
        final headReq = await client.headUrl(relay.inputUri);
        final headResp = await headReq.close();
        expect(headResp.statusCode, HttpStatus.ok);
        await headResp.drain<void>();

        // Now connect GET with zero additional packets sent: must receive the
        // pre-aligned burst immediately.
        final getReq = await client.getUrl(relay.inputUri);
        final resp = await getReq.close().timeout(const Duration(seconds: 2));
        expect(resp.statusCode, HttpStatus.ok);

        final received = BytesBuilder();
        final gotAll = Completer<void>();
        late final StreamSubscription<List<int>> sub;
        sub = resp.listen((chunk) {
          received.add(chunk);
          if (received.length >= expected.length && !gotAll.isCompleted) {
            gotAll.complete();
          }
        });

        await gotAll.future.timeout(const Duration(seconds: 2));
        await sub.cancel();

        expect(received.toBytes().sublist(0, expected.length), equals(expected.toBytes()));
      } finally {
        client.close(force: true);
        sender.close();
        await relay.close();
      }
    });
  });
}
