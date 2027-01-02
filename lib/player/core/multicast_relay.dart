import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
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
/// Running the UDP socket, [TsStartAligner], and loopback HTTP server in a
/// dedicated background [Isolate] keeps 40–50 Mbps packet draining completely
/// off the Flutter UI thread, and pre-joining the multicast group immediately
/// on [start] overlaps IGMP join and keyframe alignment with player setup so
/// the first frame appears as soon as the player connects.
class MulticastRelay {
  MulticastRelay._(
    this._port,
    this._secret,
    this._isolate,
    this._workerSendPort,
    this._mainPort,
    this._exitPort,
    this._closedCompleter,
  );

  static const int _flushBytes = 16 * 1024;
  static const Duration _flushInterval = Duration(milliseconds: 10);
  static const Duration _firstPacketTimeout = Duration(seconds: 10);
  static const Duration _alignTimeout = Duration(milliseconds: 3500);
  static const Duration _prewarmIdleTimeout = Duration(seconds: 10);
  static const int _maxPreBufferBytes = 4 * 1024 * 1024;
  static const int _desiredSocketRcvBuf = 4 * 1024 * 1024;

  final int _port;
  final String _secret;
  final Isolate _isolate;
  final SendPort _workerSendPort;
  final ReceivePort _mainPort;
  final ReceivePort _exitPort;
  final Completer<void> _closedCompleter;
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
  Uri get inputUri => Uri(scheme: 'http', host: '127.0.0.1', port: _port, path: '/$_secret/live.ts');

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

  /// Spawns the background relay isolate, binds the loopback HTTP server, and
  /// immediately joins the UDP/multicast group to begin PAT+PMT+Keyframe
  /// pre-alignment before the player connects.
  static Future<MulticastRelay> start(String url) async {
    final target = _parseTarget(url);
    if (target == null) {
      throw const FormatException('Expected an rtp:// or multicast udp:// input');
    }

    final random = Random.secure();
    final secret = base64UrlEncode(List<int>.generate(18, (_) => random.nextInt(256))).replaceAll('=', '');

    final mainPort = ReceivePort();
    final exitPort = ReceivePort();
    final readyCompleter = Completer<(SendPort, int)>();
    final closedCompleter = Completer<void>();

    exitPort.listen((_) {
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(StateError('Multicast relay isolate exited before ready'));
      }
      if (!closedCompleter.isCompleted) {
        closedCompleter.complete();
      }
    });

    mainPort.listen((dynamic raw) {
      if (raw is! List || raw.isEmpty) return;
      switch (raw[0]) {
        case 'ready':
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete((raw[1] as SendPort, raw[2] as int));
          }
        case 'ready_err':
          if (!readyCompleter.isCompleted) {
            readyCompleter.completeError(SocketException(raw[1].toString()));
          }
        case 'log':
          final level = raw[1] as String;
          final msg = raw[2] as String;
          if (level == 'warn') {
            _logWarn(msg);
          } else {
            _logInfo(msg);
          }
        case 'closed':
          if (!closedCompleter.isCompleted) {
            closedCompleter.complete();
          }
      }
    });

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn<List<Object?>>(
        _multicastRelayIsolateMain,
        <Object?>[
          mainPort.sendPort,
          target.address.address,
          target.port,
          target.isRtp,
          target.isMulticast,
          target.localAddr,
          secret,
        ],
        onExit: exitPort.sendPort,
        debugName: 'multicast-relay',
      );
    } on Object {
      mainPort.close();
      exitPort.close();
      rethrow;
    }

    try {
      final (workerSendPort, httpPort) = await readyCompleter.future.timeout(const Duration(seconds: 5));
      return MulticastRelay._(
        httpPort,
        secret,
        isolate,
        workerSendPort,
        mainPort,
        exitPort,
        closedCompleter,
      );
    } on Object {
      isolate.kill(priority: Isolate.immediate);
      mainPort.close();
      exitPort.close();
      rethrow;
    }
  }

  /// Closes the loopback server, every active multicast socket, and the worker
  /// isolate. Idempotent.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    try {
      _workerSendPort.send(const <Object?>['close']);
      await _closedCompleter.future.timeout(const Duration(seconds: 2));
    } on Object {
      _isolate.kill(priority: Isolate.immediate);
    } finally {
      _mainPort.close();
      _exitPort.close();
    }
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
}

/// Background isolate entry point for one [MulticastRelay].
Future<void> _multicastRelayIsolateMain(List<Object?> init) async {
  final mainSendPort = init[0] as SendPort;
  final target = _MulticastTarget(
    address: InternetAddress(init[1] as String),
    port: init[2] as int,
    isRtp: init[3] as bool,
    isMulticast: init[4] as bool,
    localAddr: init[5] as String?,
  );
  final secret = init[6] as String;

  final workerPort = ReceivePort();
  final runner = _MulticastRelayRunner(
    mainSendPort,
    workerPort,
    target,
    secret,
  );
  await runner.start();
}

class _MulticastRelayRunner {
  _MulticastRelayRunner(this._mainSendPort, this._workerPort, this._target, String secret)
      : _expectedPath = '/$secret/live.ts';

  final SendPort _mainSendPort;
  final ReceivePort _workerPort;
  final _MulticastTarget _target;
  final String _expectedPath;

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _requests;
  _UdpIngestSession? _prewarmSession;
  final Set<_UdpIngestSession> _sessions = <_UdpIngestSession>{};
  final Set<Future<void>> _serving = <Future<void>>{};
  Future<void>? _closing;
  bool _closed = false;

  void _logInfo(String msg) => _mainSendPort.send(<Object?>['log', 'info', msg]);
  void _logWarn(String msg) => _mainSendPort.send(<Object?>['log', 'warn', msg]);

  Future<void> start() async {
    _workerPort.listen((dynamic raw) {
      if (raw is List && raw.isNotEmpty && raw[0] == 'close') {
        unawaited(_close());
      }
    });

    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: false);
      _server = server;

      // Immediately pre-bind the UDP socket and join the multicast group so
      // IGMP join + PAT/PMT/Keyframe alignment overlap with player open().
      final prewarm = _UdpIngestSession(_target, _logInfo, _logWarn, _onSessionEnded);
      _sessions.add(prewarm);
      try {
        await prewarm.startPrewarm();
        if (!_closed && !prewarm.ended) {
          _prewarmSession = prewarm;
        }
      } catch (error) {
        _sessions.remove(prewarm);
        prewarm.close();
        _logWarn('prewarm failed for ${_target.address.address}:${_target.port}: $error');
      }

      _requests = server.listen((request) {
        if (request.uri.path != _expectedPath || _closed) {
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
        serving = _serve(request).whenComplete(() => _serving.remove(serving));
        _serving.add(serving);
      });

      _mainSendPort.send(<Object?>['ready', _workerPort.sendPort, server.port]);
    } on Object catch (error) {
      _mainSendPort.send(<Object?>['ready_err', '$error']);
      await _close();
    }
  }

  void _onSessionEnded(_UdpIngestSession session) {
    _sessions.remove(session);
    if (identical(_prewarmSession, session)) {
      _prewarmSession = null;
    }
  }

  Future<void> _serve(HttpRequest downstream) async {
    final _UdpIngestSession session;
    final prewarm = _prewarmSession;
    if (prewarm != null && !prewarm.ended) {
      _prewarmSession = null;
      session = prewarm;
    } else {
      session = _UdpIngestSession(_target, _logInfo, _logWarn, _onSessionEnded);
      _sessions.add(session);
    }

    await session.attachDownstream(downstream);
  }

  Future<void> _close() => _closing ??= _closeImpl();

  Future<void> _closeImpl() async {
    _closed = true;
    _prewarmSession = null;
    for (final session in _sessions.toList()) {
      session.close();
    }
    _sessions.clear();
    await _server?.close(force: true);
    await _requests?.cancel();
    await Future.wait(_serving.toList());
    _mainSendPort.send(const <Object?>['closed']);
    _workerPort.close();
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

/// One UDP/multicast ingest session that can begin draining and aligning before
/// an HTTP client connects (pre-warm), then attach seamlessly to [HttpRequest].
class _UdpIngestSession {
  _UdpIngestSession(this._target, this._logInfo, this._logWarn, this._onEnded);

  final _MulticastTarget _target;
  final void Function(String) _logInfo;
  final void Function(String) _logWarn;
  final void Function(_UdpIngestSession) _onEnded;

  final TsStartAligner _aligner = TsStartAligner();
  final BytesBuilder _staging = BytesBuilder(copy: false);
  final Queue<Uint8List> _preBuffer = Queue<Uint8List>();
  final Stopwatch _startedAt = Stopwatch();
  final Completer<void> _done = Completer<void>();

  RawDatagramSocket? _socket;
  NetworkInterface? _joinedInterface;
  StreamSubscription<RawSocketEvent>? _sub;
  Timer? _flushTimer;
  Timer? _firstPacketTimer;
  Timer? _alignTimer;
  Timer? _idleTimer;

  HttpRequest? _downstream;
  Stopwatch? _attachedAt;
  int _preBufferBytes = 0;
  bool _started = false;
  bool _prewarmed = false;
  bool _joinedGroup = false;
  bool _firstPacketSeen = false;
  bool _headersSent = false;
  bool _ended = false;

  bool get ended => _ended;

  Future<void> startPrewarm() async {
    _prewarmed = true;
    await _ensureStarted();
    if (_ended) return;
    _idleTimer = Timer(MulticastRelay._prewarmIdleTimeout, () {
      if (_downstream == null && !_ended) {
        close();
      }
    });
  }

  Future<void> attachDownstream(HttpRequest downstream) async {
    _downstream = downstream;
    _attachedAt = Stopwatch()..start();
    _idleTimer?.cancel();
    _idleTimer = null;

    try {
      if (!_started) {
        await _ensureStarted();
      }
      if (_ended) {
        await _finishHttp(downstream, statusOnNoHeaders: HttpStatus.badGateway);
        return;
      }

      unawaited(downstream.response.done.then((_) => close(), onError: (_) => close()));

      // Arm first-packet timeout if no UDP datagram has arrived yet.
      if (!_firstPacketSeen) {
        _firstPacketTimer ??= Timer(MulticastRelay._firstPacketTimeout, () {
          if (!_headersSent && !_ended) {
            _logWarn(
              'first-packet timeout (${MulticastRelay._firstPacketTimeout.inSeconds}s) '
              'for ${_target.address.address}:${_target.port}',
            );
            try {
              downstream.response.statusCode = HttpStatus.gatewayTimeout;
            } on StateError {
              /* Headers already sent. */
            }
            close();
          }
        });
      }

      // If pre-warming already aligned PAT+PMT+Keyframe (plus live GOP packets),
      // immediately burst them to the player with 0ms wait.
      if (_aligner.isAligned) {
        _flushPreBufferToDownstream();
      }

      await _done.future;
    } catch (error) {
      _logWarn('serve error for ${_target.address.address}:${_target.port}: $error');
      close();
    } finally {
      close();
      await _finishHttp(downstream, statusOnNoHeaders: HttpStatus.badGateway);
    }
  }

  Future<void> _ensureStarted() async {
    if (_started || _ended) return;
    _started = true;
    _startedAt.start();

    final socket = await _bindUdpSocket(_target);
    if (_ended) {
      socket.close();
      return;
    }
    _socket = socket;
    _configureReceiveBuffer(socket);

    if (_target.isMulticast) {
      _joinedInterface = await _resolveMulticastInterface(_target.localAddr);
      try {
        socket.joinMulticast(_target.address, _joinedInterface);
        _joinedGroup = true;
      } catch (_) {
        _joinedInterface = null;
        socket.joinMulticast(_target.address);
        _joinedGroup = true;
      }
    }

    _logInfo(
      'serve ${_target.address.address}:${_target.port} '
      'iface=${_joinedInterface?.name ?? 'default'} rtp=${_target.isRtp} prewarm=$_prewarmed',
    );

    _flushTimer = Timer.periodic(MulticastRelay._flushInterval, (_) => _flushStaging());

    _sub = socket.listen(
      (event) {
        if (_ended) return;
        if (event == RawSocketEvent.read) {
          while (true) {
            final dg = _socket?.receive();
            if (dg == null) break;
            final payload = MulticastRelay.extractPayload(dg.data, preferRtp: _target.isRtp);
            if (payload == null || payload.isEmpty) continue;

            if (!_firstPacketSeen) {
              _firstPacketSeen = true;
              _firstPacketTimer?.cancel();
              _firstPacketTimer = null;
              _alignTimer = Timer(MulticastRelay._alignTimeout, () {
                if (!_ended && !_aligner.isAligned) {
                  _emitAligned(_aligner.forceFlush(), timedOut: true);
                }
              });
            }

            if (!_aligner.isAligned) {
              final aligned = _aligner.add(payload);
              if (aligned != null) {
                _emitAligned(aligned, timedOut: false);
              }
              continue;
            }

            _staging.add(payload);
            if (_staging.length >= MulticastRelay._flushBytes) {
              _flushStaging();
            }
          }
        } else if (event == RawSocketEvent.closed) {
          close();
        }
      },
      onError: (_) => close(),
      onDone: close,
    );
  }

  void _emitAligned(Uint8List data, {required bool timedOut}) {
    _alignTimer?.cancel();
    _alignTimer = null;
    final waitAfterGetMs = _attachedAt?.elapsedMilliseconds;
    _logInfo(
      'aligned ${_target.address.address}:${_target.port} in ${_startedAt.elapsedMilliseconds}ms '
      '(waitAfterGet=${waitAfterGetMs == null ? 'prewarm' : '${waitAfterGetMs}ms'} '
      'timedOut=$timedOut pat=${_aligner.hasPat} pmt=${_aligner.hasPmt} '
      'vidPid=${_aligner.videoPid == null ? '-' : '0x${_aligner.videoPid!.toRadixString(16)}'} '
      'stype=${_aligner.videoStreamType == null ? '-' : '0x${_aligner.videoStreamType!.toRadixString(16)}'} '
      'streams=${_aligner.pmtStreamsSummary} '
      'initialBytes=${data.length})',
    );
    if (data.isNotEmpty) {
      _deliverChunk(data);
    }
  }

  void _flushStaging() {
    if (_ended || _staging.isEmpty) return;
    final chunk = _staging.takeBytes();
    if (chunk.isNotEmpty) {
      _deliverChunk(chunk);
    }
  }

  void _deliverChunk(Uint8List chunk) {
    if (_ended || chunk.isEmpty) return;
    final downstream = _downstream;
    if (downstream == null) {
      // Pre-warm buffer before the player's HTTP GET arrives: if the buffer
      // fills before a client connects, drop the stale GOP and re-align on the
      // next fresh keyframe rather than trimming the opening PAT+PMT+Keyframe.
      if (_preBufferBytes + chunk.length > MulticastRelay._maxPreBufferBytes) {
        _preBuffer.clear();
        _preBufferBytes = 0;
        _staging.clear();
        _aligner.resetForNextKeyframe();
        return;
      }
      _preBuffer.addLast(chunk);
      _preBufferBytes += chunk.length;
      return;
    }

    _writeToDownstream(downstream, chunk);
  }

  void _flushPreBufferToDownstream() {
    final downstream = _downstream;
    if (downstream == null || _ended) return;
    final flushedBytes = _preBufferBytes + _staging.length;
    if (flushedBytes > 0) {
      _logInfo(
        'prewarm burst ${_target.address.address}:${_target.port} '
        'bytes=$flushedBytes after ${_startedAt.elapsedMilliseconds}ms',
      );
    }
    while (_preBuffer.isNotEmpty && !_ended) {
      final chunk = _preBuffer.removeFirst();
      _preBufferBytes -= chunk.length;
      _writeToDownstream(downstream, chunk);
    }
    _flushStaging();
  }

  void _ensureHeaders(HttpRequest downstream) {
    if (_headersSent) return;
    _headersSent = true;
    _firstPacketTimer?.cancel();
    _firstPacketTimer = null;
    _alignTimer?.cancel();
    _alignTimer = null;
    downstream.response.statusCode = HttpStatus.ok;
    downstream.response.headers.contentType = ContentType('video', 'mp2t');
    downstream.response.headers.set('cache-control', 'no-store');
    downstream.response.headers.set(HttpHeaders.connectionHeader, 'close');
    downstream.response.bufferOutput = false;
  }

  void _writeToDownstream(HttpRequest downstream, Uint8List chunk) {
    if (_ended || chunk.isEmpty) return;
    try {
      _ensureHeaders(downstream);
      downstream.response.add(chunk);
    } on Object {
      close();
    }
  }

  Future<void> _finishHttp(HttpRequest downstream, {required int statusOnNoHeaders}) async {
    if (!_headersSent) {
      try {
        downstream.response.statusCode = statusOnNoHeaders;
      } on StateError {
        /* Headers already sent. */
      }
    }
    try {
      await downstream.response.close();
    } on Object {
      /* The native reader may already have gone. */
    }
  }

  void close() {
    if (_ended) return;
    _ended = true;
    _flushTimer?.cancel();
    _firstPacketTimer?.cancel();
    _alignTimer?.cancel();
    _idleTimer?.cancel();
    unawaited(_sub?.cancel());
    _preBuffer.clear();
    _preBufferBytes = 0;
    _staging.clear();
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      if (_joinedGroup) {
        try {
          socket.leaveMulticast(_target.address, _joinedInterface);
        } catch (_) {
          /* Best-effort IGMP leave during teardown. */
        }
      }
      socket.close();
    }
    _onEnded(this);
    if (!_done.isCompleted) _done.complete();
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
      socket.setRawOption(
        RawSocketOption.fromInt(RawSocketOption.levelSocket, opt, MulticastRelay._desiredSocketRcvBuf),
      );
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
  String _pmtStreamsSummary = '-';
  final Map<int, Uint8List> _candidatePmts = <int, Uint8List>{};

  int? _gopPid;
  final BytesBuilder _gopBuffer = BytesBuilder(copy: false);

  bool get isAligned => _aligned;
  bool get hasPat => _patPacket != null;
  bool get hasPmt => _pmtPacket != null;
  int? get videoPid => _videoPid;
  int? get videoStreamType => _videoStreamType;
  String get pmtStreamsSummary => _pmtStreamsSummary;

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
          _patPacket = Uint8List.sublistView(payload, offset, packetEnd);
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
            _adoptPmt(Uint8List.sublistView(payload, offset, packetEnd), 0);
          }
        } else if (_pmtPid == null &&
            pid >= 0x0020 &&
            pid < 0x1FFF &&
            _candidatePmts.length < _maxCandidatePmts &&
            _looksLikePmt(payload, payloadStart, packetEnd)) {
          _candidatePmts[pid] = Uint8List.sublistView(payload, offset, packetEnd);
        }
      }

      // 3. Detect video keyframe / parameter-set PES start.
      final bool isKnownVideo = _videoPid != null && pid == _videoPid;
      if (pusi && payloadStart < packetEnd) {
        final bool isKeyframe = isKnownVideo
            ? (rai || _isCodecRandomAccess(payload, payloadStart, packetEnd, _videoStreamType!))
            : (_pmtPacket == null &&
                  ((rai && _pesVideoEsStart(payload, payloadStart, packetEnd) != null) ||
                      _isPrePmtVideoKeyframe(payload, payloadStart, packetEnd)));
        if (isKeyframe) {
          if (_patPacket != null && _pmtPacket != null && isKnownVideo) {
            return _finish(remainingTail: Uint8List.sublistView(payload, offset));
          }
          // Keyframe arrived before PAT/PMT: retain a bounded rolling GOP buffer
          // so we can flush immediately once PAT+PMT arrive.
          _gopPid = pid;
          _gopBuffer.clear();
          _gopBuffer.add(Uint8List.sublistView(payload, offset, packetEnd));
          continue;
        }
      }

      // Append subsequent packets to the pre-PAT rolling GOP buffer if active.
      if (_gopPid != null) {
        if (_gopBuffer.length + _tsPacketSize <= _maxGopBufferBytes) {
          _gopBuffer.add(Uint8List.sublistView(payload, offset, packetEnd));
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

  /// Re-arms keyframe alignment while preserving the already-parsed PAT/PMT,
  /// used if a pre-warm buffer overflows before any HTTP client connects so
  /// byte 0 still begins at `PAT + PMT + Keyframe` at the live edge.
  void resetForNextKeyframe() {
    _aligned = false;
    _clearBuffers();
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
    final streams = _parsePmtStreams(pmtPacket, payloadStart, packetEnd);
    _pmtStreamsSummary = streams.isEmpty
        ? '-'
        : '[${streams.map((s) => '0x${s.$2.toRadixString(16)}@0x${s.$1.toRadixString(16)}').join(',')}]';
    for (final (esPid, streamType) in streams) {
      if (_isVideoStreamType(streamType)) {
        _videoPid = esPid;
        _videoStreamType = streamType;
        return;
      }
    }
    _videoPid = null;
    _videoStreamType = null;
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

  static List<(int, int)> _parsePmtStreams(Uint8List buf, int payloadStart, int packetEnd) {
    final ptr = buf[payloadStart];
    final secStart = payloadStart + 1 + ptr;
    if (secStart + 12 > packetEnd) return const <(int, int)>[];
    if (buf[secStart] != 0x02) return const <(int, int)>[];
    final secLen = ((buf[secStart + 1] & 0x0F) << 8) | buf[secStart + 2];
    final progInfoLen = ((buf[secStart + 10] & 0x0F) << 8) | buf[secStart + 11];
    final end = min(packetEnd, secStart + 3 + secLen - 4);
    var pos = secStart + 12 + progInfoLen;
    final result = <(int, int)>[];
    while (pos + 5 <= end) {
      final streamType = buf[pos];
      final esPid = ((buf[pos + 1] & 0x1F) << 8) | buf[pos + 2];
      final esInfoLen = ((buf[pos + 3] & 0x0F) << 8) | buf[pos + 4];
      result.add((esPid, streamType));
      pos += 5 + esInfoLen;
    }
    return result;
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
