import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:pure_live/core/utils/core_log.dart';
import 'package:pure_live/core/utils/lan_address.dart';

/// Playback-only loopback relay for IPTV `rtp://` and multicast `udp://` streams.
///
/// ### Why this lives in the app
///
/// Carrier IPTV multicast feeds (e.g. China Telecom `rtp://233.x.x.x:5140`)
/// carry 12-byte RTP headers wrapping 7×188-byte MPEG-TS packets at up to
/// 45–50 Mbps for 4K HEVC. Android's bundled `libmpv` and `libijkffmpeg` do not
/// compile FFmpeg's background UDP circular-buffer thread (`pthread_cancel` is
/// absent on Bionic) and default to a 64 KiB socket receive buffer, causing
/// severe kernel UDP drops (mosaic/macroblocking) on 4K streams; ExoPlayer also
/// lacks native `rtp://` support.
///
/// In addition, carrier 4K broadcasts repeat PAT/PMT only once per ~0.6–1.0s
/// (~3–5 MB) and HEVC VPS/SPS/PPS/IDR keyframes once per ~2s (~10 MB). Joining
/// mid-GOP exhausts mpv's live `probesize` (1 MiB), causing `libavformat` to
/// either drop the video track (`vid=no`) or emit HEVC `PPS id out of range`
/// decoder errors that abort `mpv` and fall back to software-decoded `ijk`.
///
/// Relaying through a loopback HTTP MPEG-TS stream with [TsStartAligner] solves
/// all four engines at once: a non-blocking Dart `RawDatagramSocket` with a
/// large receive buffer drains UDP continuously, strips RFC 3550 RTP headers,
/// aligns the stream's very first bytes to `PAT + PMT + Keyframe`, and feeds
/// clean `video/mp2t` over `127.0.0.1` with bounded backpressure.
class MulticastRelay {
  MulticastRelay._(this._server, this._target, this._secret);

  static const int _flushBytes = 32 * 1024;
  static const Duration _flushInterval = Duration(milliseconds: 25);
  static const Duration _firstPacketTimeout = Duration(seconds: 10);
  static const Duration _alignTimeout = Duration(milliseconds: 3500);
  static const int _maxPendingBytes = 8 * 1024 * 1024;
  static const int _desiredSocketRcvBuf = 4 * 1024 * 1024;

  final HttpServer _server;
  final _MulticastTarget _target;
  final String _secret;
  final Set<RawDatagramSocket> _sockets = <RawDatagramSocket>{};
  final Set<Future<void>> _serving = <Future<void>>{};
  StreamSubscription<HttpRequest>? _requests;
  Future<void>? _closing;
  bool _closed = false;

  static void _logInfo(String message) {
    try {
      CoreLog.i('[multicast-relay] $message');
    } catch (_) {}
  }

  static void _logWarn(String message) {
    try {
      CoreLog.w('[multicast-relay] $message');
    } catch (_) {}
  }

  /// Whether the relay has been closed and must not be handed out again.
  bool get isClosed => _closed;

  /// The loopback URI the native player should open.
  Uri get inputUri => Uri(scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/$_secret/live.ts');

  /// Whether [url] is an `rtp://` stream or an IPv4 multicast `udp://` stream
  /// this relay can serve.
  static bool appliesTo(String url) => _parseTarget(url) != null;

  /// Whether [address] falls in the IPv4 multicast block (`224.0.0.0/4`).
  static bool isIpv4Multicast(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    final raw = address.rawAddress;
    return raw.length == 4 && raw[0] >= 224 && raw[0] <= 239;
  }

  /// Extracts the MPEG-TS payload from a single UDP datagram.
  ///
  /// Raw MPEG-TS starts with sync byte `0x47` (`0100_0111`), whereas RFC 3550
  /// RTP v2 always has version bits `10` (`0x80..0xBF`), so the two formats are
  /// unambiguous on byte 0. Returns `null` for malformed packets or RTCP control
  /// packets.
  static Uint8List? extractPayload(Uint8List datagram, {required bool preferRtp}) {
    final len = datagram.length;
    if (len == 0) return null;

    // Raw MPEG-TS (sync byte 0x47 cannot collide with RTP v2 version bits 0b10).
    if (datagram[0] == 0x47) return datagram;

    // RFC 3550 RTP v2 header: V=2 (bits 7..6 == 0b10), P (bit 5), X (bit 4), CC (bits 3..0).
    if (len >= 12 && (datagram[0] & 0xC0) == 0x80) {
      final ptByte = datagram[1];
      // Ignore small RTCP packets (SR/RR/SDES/BYE/APP = 200..204) multiplexed on the port.
      if (ptByte >= 200 && ptByte <= 204 && len < 188) return null;

      final csrcCount = datagram[0] & 0x0F;
      var offset = 12 + csrcCount * 4;
      if (offset > len) return null;

      // Optional RTP header extension (X bit).
      if ((datagram[0] & 0x10) != 0) {
        if (offset + 4 > len) return null;
        final extWords = (datagram[offset + 2] << 8) | datagram[offset + 3];
        offset += 4 + extWords * 4;
        if (offset > len) return null;
      }

      // Optional RTP trailing padding (P bit).
      var end = len;
      if ((datagram[0] & 0x20) != 0) {
        final padLen = datagram[len - 1];
        if (padLen == 0 || offset + padLen > end) return null;
        end -= padLen;
      }

      if (offset >= end) return null;
      return Uint8List.sublistView(datagram, offset, end);
    }

    return preferRtp ? null : datagram;
  }

  /// Binds the loopback HTTP server for [url].
  static Future<MulticastRelay> start(String url) async {
    final target = _parseTarget(url);
    if (target == null) {
      throw const FormatException('Expected an rtp:// or multicast udp:// input');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: false);
    final random = Random.secure();
    final secret = base64UrlEncode(List<int>.generate(18, (_) => random.nextInt(256))).replaceAll('=', '');
    final relay = MulticastRelay._(server, target, secret);
    relay._requests = server.listen((request) {
      if (request.uri.path != relay.inputUri.path || relay._closed) {
        unawaited(_reject(request, HttpStatus.notFound));
        return;
      }
      if (request.method == 'HEAD') {
        unawaited(_replyHead(request));
        return;
      }
      if (request.method != 'GET') {
        unawaited(_reject(request, HttpStatus.methodNotAllowed));
        return;
      }
      late final Future<void> serving;
      serving = relay._serve(request).whenComplete(() => relay._serving.remove(serving));
      relay._serving.add(serving);
    });
    return relay;
  }

  Future<void> _serve(HttpRequest downstream) async {
    RawDatagramSocket? socket;
    NetworkInterface? joinedInterface;
    var joinedGroup = false;
    Timer? flushTimer;
    Timer? firstPacketTimer;
    Timer? alignTimer;
    StreamSubscription<RawSocketEvent>? sub;

    final sessionDone = Completer<void>();
    final staging = BytesBuilder(copy: false);
    final pendingQueue = Queue<Uint8List>();
    final aligner = TsStartAligner();
    final startedAt = Stopwatch()..start();
    var firstPacketSeen = false;
    var pendingBytes = 0;
    var flushing = false;
    var headersSent = false;
    var ended = false;

    void finish() {
      if (ended) return;
      ended = true;
      flushTimer?.cancel();
      firstPacketTimer?.cancel();
      alignTimer?.cancel();
      unawaited(sub?.cancel());
      pendingQueue.clear();
      pendingBytes = 0;
      staging.clear();
      if (socket != null) {
        if (joinedGroup) {
          try {
            socket.leaveMulticast(_target.address, joinedInterface);
          } catch (_) {
            /* Best-effort IGMP leave during teardown. */
          }
        }
        _sockets.remove(socket);
        socket.close();
      }
      if (!sessionDone.isCompleted) sessionDone.complete();
    }

    void ensureHeaders() {
      if (headersSent) return;
      headersSent = true;
      firstPacketTimer?.cancel();
      alignTimer?.cancel();
      downstream.response.statusCode = HttpStatus.ok;
      downstream.response.headers.contentType = ContentType('video', 'mp2t');
      downstream.response.headers.set('cache-control', 'no-store');
      downstream.response.headers.set(HttpHeaders.connectionHeader, 'close');
      downstream.response.bufferOutput = false;
    }

    void drainPending() {
      if (ended || _closed || flushing || pendingQueue.isEmpty) return;
      flushing = true;
      final chunk = pendingQueue.removeFirst();
      pendingBytes -= chunk.length;
      try {
        ensureHeaders();
        downstream.response.add(chunk);
        downstream.response.flush().then(
          (_) {
            flushing = false;
            if (!ended && !_closed) {
              drainPending();
            }
          },
          onError: (_) {
            flushing = false;
            finish();
          },
        );
      } catch (_) {
        flushing = false;
        finish();
      }
    }

    void enqueueChunk(Uint8List chunk) {
      if (ended || _closed || chunk.isEmpty) return;
      while (pendingBytes + chunk.length > _maxPendingBytes && pendingQueue.isNotEmpty) {
        pendingBytes -= pendingQueue.removeFirst().length;
      }
      pendingQueue.addLast(chunk);
      pendingBytes += chunk.length;
      drainPending();
    }

    void enqueueStaging() {
      if (ended || _closed || staging.isEmpty) return;
      final chunk = staging.takeBytes();
      if (chunk.isEmpty) return;
      enqueueChunk(chunk);
    }

    void emitAligned(Uint8List data, {required bool timedOut}) {
      alignTimer?.cancel();
      _logInfo(
        'aligned ${_target.address.address}:${_target.port} in ${startedAt.elapsedMilliseconds}ms '
        '(timedOut=$timedOut pat=${aligner.hasPat} pmt=${aligner.hasPmt} '
        'vidPid=${aligner.videoPid == null ? '-' : '0x${aligner.videoPid!.toRadixString(16)}'} '
        'stype=${aligner.videoStreamType == null ? '-' : '0x${aligner.videoStreamType!.toRadixString(16)}'} '
        'initialBytes=${data.length})',
      );
      if (data.isNotEmpty) {
        enqueueChunk(data);
      }
    }

    try {
      socket = await _bindUdpSocket(_target);
      if (_closed) {
        socket.close();
        return;
      }
      _sockets.add(socket);
      _configureReceiveBuffer(socket);

      if (_target.isMulticast) {
        joinedInterface = await _resolveMulticastInterface(_target.localAddr);
        try {
          socket.joinMulticast(_target.address, joinedInterface);
          joinedGroup = true;
        } catch (_) {
          // Fall back to the kernel's default route interface if the explicit
          // interface rejected the membership request.
          joinedInterface = null;
          socket.joinMulticast(_target.address);
          joinedGroup = true;
        }
      }

      _logInfo(
        'serve ${_target.address.address}:${_target.port} '
        'iface=${joinedInterface?.name ?? 'default'} rtp=${_target.isRtp}',
      );

      unawaited(downstream.response.done.then((_) => finish(), onError: (_) => finish()));

      firstPacketTimer = Timer(_firstPacketTimeout, () {
        if (!headersSent && !ended) {
          _logWarn(
            'first-packet timeout (${_firstPacketTimeout.inSeconds}s) '
            'for ${_target.address.address}:${_target.port}',
          );
          try {
            downstream.response.statusCode = HttpStatus.gatewayTimeout;
          } on StateError {
            /* Headers already sent. */
          }
          finish();
        }
      });

      flushTimer = Timer.periodic(_flushInterval, (_) => enqueueStaging());

      sub = socket.listen(
        (event) {
          if (ended || _closed) return;
          if (event == RawSocketEvent.read) {
            while (true) {
              final dg = socket!.receive();
              if (dg == null) break;
              final payload = extractPayload(dg.data, preferRtp: _target.isRtp);
              if (payload == null || payload.isEmpty) continue;

              if (!firstPacketSeen) {
                firstPacketSeen = true;
                firstPacketTimer?.cancel();
                alignTimer = Timer(_alignTimeout, () {
                  if (!ended && !_closed && !aligner.isAligned) {
                    emitAligned(aligner.forceFlush(), timedOut: true);
                  }
                });
              }

              if (!aligner.isAligned) {
                final aligned = aligner.add(payload);
                if (aligned != null) {
                  emitAligned(aligned, timedOut: false);
                }
                continue;
              }

              staging.add(payload);
              if (staging.length >= _flushBytes) {
                enqueueStaging();
              }
            }
          } else if (event == RawSocketEvent.closed) {
            finish();
          }
        },
        onError: (_) => finish(),
        onDone: finish,
      );

      await sessionDone.future;
    } catch (error) {
      debugPrint('MulticastRelay serve error for ${_target.address.address}:${_target.port}: $error');
      _logWarn('serve error for ${_target.address.address}:${_target.port}: $error');
      if (!headersSent) {
        try {
          downstream.response.statusCode = HttpStatus.badGateway;
        } on StateError {
          /* Headers already sent. */
        }
      }
      finish();
    } finally {
      finish();
      try {
        await downstream.response.close();
      } on Object {
        /* The native reader may already have gone. */
      }
    }
  }

  /// Closes the loopback server and every active multicast socket. Idempotent.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    for (final socket in _sockets.toList()) {
      socket.close();
    }
    _sockets.clear();
    await _server.close(force: true);
    await _requests?.cancel();
    await Future.wait(_serving.toList());
  }

  static Future<RawDatagramSocket> _bindUdpSocket(_MulticastTarget target) async {
    // On POSIX (Android/Linux/macOS), binding directly to the multicast group
    // IP filters packets in the kernel so concurrent streams sharing the same
    // port (e.g. carrier IPTV on :5140) never bleed across channel switches.
    // Deliberately keep reusePort=false: on Linux, SO_REUSEPORT puts multiple
    // sockets into a load-balancing group instead of delivering a full copy of
    // every multicast datagram, whereas SO_REUSEADDR alone lets listeners share
    // a multicast port without splitting packets.
    final bindAddresses = <InternetAddress>[
      if (target.isMulticast && !Platform.isWindows) target.address,
      InternetAddress.anyIPv4,
    ];
    Object? lastError;
    for (final bindAddr in bindAddresses) {
      try {
        return await RawDatagramSocket.bind(bindAddr, target.port, reuseAddress: true, reusePort: false);
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError ?? SocketException('Failed to bind UDP port ${target.port}');
  }

  static void _configureReceiveBuffer(RawDatagramSocket socket) {
    final int? opt = Platform.isAndroid || Platform.isLinux
        ? 8 // SO_RCVBUF on Linux/Android
        : (Platform.isMacOS || Platform.isIOS || Platform.isWindows ? 0x1002 : null);
    if (opt == null) return;
    try {
      socket.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, opt, _desiredSocketRcvBuf));
    } catch (_) {
      /* Kernel clamps or ignores unsupported buffer hints; best effort only. */
    }
  }

  static Future<NetworkInterface?> _resolveMulticastInterface(String? localAddr) async {
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
      if (interfaces.isEmpty) return null;

      if (localAddr != null && localAddr.isNotEmpty) {
        for (final iface in interfaces) {
          if (iface.addresses.any((a) => a.address == localAddr)) return iface;
        }
      }

      final ranked = LanAddress.rank([
        for (final iface in interfaces)
          for (final addr in iface.addresses) LanCandidate(iface.name, addr.address),
      ]);
      if (ranked.isEmpty) return null;
      final preferredIp = ranked.first;
      for (final iface in interfaces) {
        if (iface.addresses.any((a) => a.address == preferredIp)) return iface;
      }
    } catch (_) {
      /* Fall back to default routing table interface. */
    }
    return null;
  }

  static _MulticastTarget? _parseTarget(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'rtp' && scheme != 'udp') return null;

    final host = uri.host.trim();
    if (host.isEmpty || uri.port <= 0 || uri.port > 65535) return null;
    final address = InternetAddress.tryParse(host);
    if (address == null || address.type != InternetAddressType.IPv4) return null;

    final multicast = isIpv4Multicast(address);
    if (scheme == 'udp' && !multicast) return null;

    final localAddr = uri.queryParameters['localaddr']?.trim();
    return _MulticastTarget(
      address: address,
      port: uri.port,
      isRtp: scheme == 'rtp',
      isMulticast: multicast,
      localAddr: (localAddr != null && localAddr.isNotEmpty) ? localAddr : null,
    );
  }

  static Future<void> _replyHead(HttpRequest request) async {
    try {
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType('video', 'mp2t');
      request.response.headers.set('cache-control', 'no-store');
      await request.response.close();
    } on Object {
      /* Peer closed its request. */
    }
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

/// Aligns the start of a live MPEG-TS byte stream to `PAT + PMT + Keyframe`.
///
/// Carrier IPTV broadcasts repeat PAT/PMT roughly once per 0.6–1.0s (~3–5 MB
/// on 40 Mbps 4K HEVC) and keyframes once per ~2s (~10 MB). Delivering raw
/// mid-GOP packets directly to `libavformat` causes probe failures (audio-only
/// `vid=no`) or initial HEVC `PPS id out of range` decoder errors.
///
/// Once aligned, callers bypass this object and stream incoming TS packets
/// directly with zero per-packet parsing overhead.
@visibleForTesting
class TsStartAligner {
  static const int _tsPacketSize = 188;
  static const int _maxGopBufferBytes = 8 * 1024 * 1024;
  static const int _maxCandidatePmts = 16;

  bool _aligned = false;
  Uint8List? _patPacket;
  int? _pmtPid;
  Uint8List? _pmtPacket;
  int? _videoPid;
  int? _videoStreamType;
  final Map<int, Uint8List> _candidatePmts = <int, Uint8List>{};

  int? _gopPid;
  final BytesBuilder _gopBuffer = BytesBuilder(copy: false);

  bool get isAligned => _aligned;
  bool get hasPat => _patPacket != null;
  bool get hasPmt => _pmtPacket != null;
  int? get videoPid => _videoPid;
  int? get videoStreamType => _videoStreamType;

  /// Consumes one payload (one or more 188-byte MPEG-TS packets).
  ///
  /// Returns `null` while still waiting for `PAT + PMT + Keyframe`. Once ready,
  /// marks [isAligned] `true` and returns the aligned opening burst starting at
  /// `PAT + PMT + Keyframe`. Non-TS payloads immediately fall through unchanged.
  Uint8List? add(Uint8List payload) {
    if (_aligned) return payload;
    if (payload.length < _tsPacketSize || payload.length % _tsPacketSize != 0 || payload[0] != 0x47) {
      _aligned = true;
      _clearBuffers();
      return payload;
    }

    for (var offset = 0; offset + _tsPacketSize <= payload.length; offset += _tsPacketSize) {
      if (payload[offset] != 0x47) continue;

      final b1 = payload[offset + 1];
      // Skip packets flagged with Transport Error Indicator.
      if ((b1 & 0x80) != 0) continue;

      final pusi = (b1 & 0x40) != 0;
      final pid = ((b1 & 0x1F) << 8) | payload[offset + 2];
      final afc = (payload[offset + 3] >> 4) & 0x03;

      var payloadStart = offset + 4;
      var rai = false;
      if (afc == 2 || afc == 0) {
        payloadStart = offset + _tsPacketSize;
      } else if (afc == 3) {
        final afLen = payload[offset + 4];
        if (afLen > 0 && offset + 5 < offset + _tsPacketSize) {
          rai = (payload[offset + 5] & 0x40) != 0;
        }
        payloadStart = offset + 5 + afLen;
      }
      final packetEnd = offset + _tsPacketSize;

      // 1. PAT (PID 0x0000)
      if (pid == 0x0000 && pusi && payloadStart < packetEnd) {
        final parsedPmtPid = _parsePat(payload, payloadStart, packetEnd);
        if (parsedPmtPid != null) {
          _patPacket = Uint8List.fromList(payload.sublist(offset, packetEnd));
          _pmtPid = parsedPmtPid;
          if (_pmtPacket == null) {
            final cachedPmt = _candidatePmts[parsedPmtPid];
            if (cachedPmt != null) {
              _adoptPmt(cachedPmt, 0);
            }
          }
        }
      }
      // 2. PMT (known PID or pre-PAT candidate table_id == 0x02)
      else if (pusi && payloadStart < packetEnd) {
        if (_pmtPid != null && pid == _pmtPid) {
          if (_looksLikePmt(payload, payloadStart, packetEnd)) {
            _adoptPmt(Uint8List.fromList(payload.sublist(offset, packetEnd)), 0);
          }
        } else if (_pmtPid == null &&
            pid >= 0x0020 &&
            pid < 0x1FFF &&
            _candidatePmts.length < _maxCandidatePmts &&
            _looksLikePmt(payload, payloadStart, packetEnd)) {
          _candidatePmts[pid] = Uint8List.fromList(payload.sublist(offset, packetEnd));
        }
      }

      // 3. Detect video keyframe / parameter-set PES start.
      final bool isKnownVideo = _videoPid != null && pid == _videoPid;
      if (pusi && payloadStart < packetEnd) {
        final bool isKeyframe = isKnownVideo
            ? (rai || _isCodecRandomAccess(payload, payloadStart, packetEnd, _videoStreamType!))
            : (_pmtPacket == null && _isPrePmtVideoKeyframe(payload, payloadStart, packetEnd));
        if (isKeyframe) {
          if (_patPacket != null && _pmtPacket != null && isKnownVideo) {
            return _finish(remainingTail: Uint8List.sublistView(payload, offset));
          }
          // Keyframe arrived before PAT/PMT: retain a bounded rolling GOP buffer
          // so we can flush immediately once PAT+PMT arrive.
          _gopPid = pid;
          _gopBuffer.clear();
          _gopBuffer.add(Uint8List.fromList(payload.sublist(offset, packetEnd)));
          continue;
        }
      }

      // Append subsequent packets to the pre-PAT rolling GOP buffer if active.
      if (_gopPid != null) {
        if (_gopBuffer.length + _tsPacketSize <= _maxGopBufferBytes) {
          _gopBuffer.add(Uint8List.fromList(payload.sublist(offset, packetEnd)));
        } else {
          _gopPid = null;
          _gopBuffer.clear();
        }
      }

      // 4. Once both PAT and PMT are known, check whether we can flush right now:
      //    - Audio-only program (no video PID in PMT): flush immediately.
      //    - Video program whose keyframe was already captured in `_gopBuffer`:
      //      flush PAT + PMT + buffered GOP + remainder of this datagram.
      if (_patPacket != null && _pmtPacket != null) {
        final nextOffset = offset + _tsPacketSize;
        final tail = nextOffset < payload.length ? Uint8List.sublistView(payload, nextOffset) : null;
        if (_videoPid == null) {
          return _finish(remainingTail: tail);
        }
        if (_gopPid == _videoPid && _gopBuffer.isNotEmpty) {
          return _finish(gopData: _gopBuffer.takeBytes(), remainingTail: tail);
        }
      }
    }

    return null;
  }

  /// Ends alignment early (on timeout) and returns whatever `PAT + PMT + GOP`
  /// data has been accumulated so playback starts rather than stalling.
  Uint8List forceFlush() {
    if (_aligned) return Uint8List(0);
    final gop = _gopBuffer.isNotEmpty ? _gopBuffer.takeBytes() : null;
    return _finish(gopData: gop);
  }

  Uint8List _finish({Uint8List? gopData, Uint8List? remainingTail}) {
    _aligned = true;
    final out = BytesBuilder(copy: false);
    if (_patPacket != null) out.add(_patPacket!);
    if (_pmtPacket != null) out.add(_pmtPacket!);
    if (gopData != null && gopData.isNotEmpty) out.add(gopData);
    if (remainingTail != null && remainingTail.isNotEmpty) out.add(remainingTail);
    _clearBuffers();
    return out.takeBytes();
  }

  void _clearBuffers() {
    _candidatePmts.clear();
    _gopBuffer.clear();
    _gopPid = null;
  }

  void _adoptPmt(Uint8List pmtPacket, int packetOffset) {
    final afc = (pmtPacket[packetOffset + 3] >> 4) & 0x03;
    var payloadStart = packetOffset + 4;
    if (afc == 3) {
      payloadStart = packetOffset + 5 + pmtPacket[packetOffset + 4];
    }
    final packetEnd = packetOffset + _tsPacketSize;
    if (payloadStart >= packetEnd) return;

    _pmtPacket = pmtPacket;
    final video = _parsePmtVideoStream(pmtPacket, payloadStart, packetEnd);
    _videoPid = video?.$1;
    _videoStreamType = video?.$2;
  }

  static int? _parsePat(Uint8List buf, int payloadStart, int packetEnd) {
    final ptr = buf[payloadStart];
    final secStart = payloadStart + 1 + ptr;
    if (secStart + 12 > packetEnd) return null;
    if (buf[secStart] != 0x00) return null;
    if ((buf[secStart + 1] & 0x80) == 0) return null;
    final secLen = ((buf[secStart + 1] & 0x0F) << 8) | buf[secStart + 2];
    final end = min(packetEnd, secStart + 3 + secLen - 4);
    for (var pos = secStart + 8; pos + 4 <= end; pos += 4) {
      final programNumber = (buf[pos] << 8) | buf[pos + 1];
      final pid = ((buf[pos + 2] & 0x1F) << 8) | buf[pos + 3];
      if (programNumber != 0 && pid != 0) {
        return pid;
      }
    }
    return null;
  }

  static bool _looksLikePmt(Uint8List buf, int payloadStart, int packetEnd) {
    final ptr = buf[payloadStart];
    final secStart = payloadStart + 1 + ptr;
    if (secStart + 12 > packetEnd) return false;
    // table_id == 0x02 (PMT) and section_syntax_indicator == 1.
    return buf[secStart] == 0x02 && (buf[secStart + 1] & 0x80) != 0;
  }

  static (int, int)? _parsePmtVideoStream(Uint8List buf, int payloadStart, int packetEnd) {
    final ptr = buf[payloadStart];
    final secStart = payloadStart + 1 + ptr;
    if (secStart + 12 > packetEnd) return null;
    if (buf[secStart] != 0x02) return null;
    final secLen = ((buf[secStart + 1] & 0x0F) << 8) | buf[secStart + 2];
    final progInfoLen = ((buf[secStart + 10] & 0x0F) << 8) | buf[secStart + 11];
    final end = min(packetEnd, secStart + 3 + secLen - 4);
    var pos = secStart + 12 + progInfoLen;
    while (pos + 5 <= end) {
      final streamType = buf[pos];
      final esPid = ((buf[pos + 1] & 0x1F) << 8) | buf[pos + 2];
      final esInfoLen = ((buf[pos + 3] & 0x0F) << 8) | buf[pos + 4];
      if (_isVideoStreamType(streamType)) {
        return (esPid, streamType);
      }
      pos += 5 + esInfoLen;
    }
    return null;
  }

  static bool _isVideoStreamType(int streamType) {
    return streamType == 0x24 || // HEVC (H.265)
        streamType == 0x1B || // AVC (H.264)
        streamType == 0x01 || // MPEG-1 Video
        streamType == 0x02 || // MPEG-2 Video
        streamType == 0x42 || // AVS / AVS+
        streamType == 0xD2 || // AVS2
        streamType == 0xD4; // AVS3
  }

  static int? _pesVideoEsStart(Uint8List buf, int payloadStart, int packetEnd) {
    if (payloadStart + 9 > packetEnd) return null;
    if (buf[payloadStart] != 0x00 || buf[payloadStart + 1] != 0x00 || buf[payloadStart + 2] != 0x01) {
      return null;
    }
    // Video elementary stream IDs are 0xE0..0xEF.
    if ((buf[payloadStart + 3] & 0xF0) != 0xE0) return null;
    final pesHeaderLen = buf[payloadStart + 8];
    final esStart = payloadStart + 9 + pesHeaderLen;
    return esStart < packetEnd ? esStart : null;
  }

  static bool _isCodecRandomAccess(Uint8List buf, int payloadStart, int packetEnd, int streamType) {
    final esStart = _pesVideoEsStart(buf, payloadStart, packetEnd);
    if (esStart == null) return false;

    for (var i = esStart; i + 4 <= packetEnd; i++) {
      if (buf[i] != 0x00 || buf[i + 1] != 0x00 || buf[i + 2] != 0x01) continue;
      final nal = buf[i + 3];
      switch (streamType) {
        case 0x24: // HEVC: require valid 2-byte NAL header (layer 0, tid >= 1)
          if (i + 5 <= packetEnd && (nal & 0x81) == 0) {
            final b1 = buf[i + 4];
            if ((b1 & 0xF8) == 0 && (b1 & 0x07) >= 1) {
              final nalType = (nal >> 1) & 0x3F;
              if (nalType == 32 || nalType == 33 || nalType == 19 || nalType == 20 || nalType == 21) {
                return true;
              }
            }
          }
        case 0x1B: // H.264: SPS (7) or IDR (5)
          if ((nal & 0x80) == 0) {
            final nalType = nal & 0x1F;
            if (nalType == 7 || nalType == 5) return true;
          }
        case 0x01:
        case 0x02: // MPEG-1/2 sequence header
          if (nal == 0xB3) return true;
        case 0x42:
        case 0xD2:
        case 0xD4: // AVS / AVS2 / AVS3 video sequence start
          if (nal == 0xB0) return true;
      }
    }
    return false;
  }

  /// Conservative codec-agnostic keyframe detector used before PMT arrives.
  ///
  /// Matches HEVC packets carrying both VPS (`0x40 0x01`) and SPS (`0x42 0x01`)
  /// or H.264 packets carrying SPS (`nalType == 7`), avoiding any ambiguity
  /// with H.264 non-IDR slices (`0x41`).
  static bool _isPrePmtVideoKeyframe(Uint8List buf, int payloadStart, int packetEnd) {
    final esStart = _pesVideoEsStart(buf, payloadStart, packetEnd);
    if (esStart == null) return false;

    var sawHevcVps = false;
    var sawHevcSps = false;
    for (var i = esStart; i + 4 <= packetEnd; i++) {
      if (buf[i] != 0x00 || buf[i + 1] != 0x00 || buf[i + 2] != 0x01) continue;
      final nal = buf[i + 3];
      if (i + 5 <= packetEnd && (nal & 0x81) == 0) {
        final b1 = buf[i + 4];
        if ((b1 & 0xF8) == 0 && (b1 & 0x07) >= 1) {
          final hevcType = (nal >> 1) & 0x3F;
          if (hevcType == 32) sawHevcVps = true;
          if (hevcType == 33) sawHevcSps = true;
          if (sawHevcVps && sawHevcSps) return true;
        }
      }
      if ((nal & 0x80) == 0 && (nal & 0x1F) == 7) {
        return true;
      }
    }
    return false;
  }
}

class _MulticastTarget {
  const _MulticastTarget({
    required this.address,
    required this.port,
    required this.isRtp,
    required this.isMulticast,
    required this.localAddr,
  });

  final InternetAddress address;
  final int port;
  final bool isRtp;
  final bool isMulticast;
  final String? localAddr;
}
