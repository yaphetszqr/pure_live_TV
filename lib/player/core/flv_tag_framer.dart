import 'dart:typed_data';

/// Splits an FLV byte stream into complete tags.
///
/// The stream is framed by DataSize rather than by the trailing
/// PreviousTagSize, which several FLV producers write incorrectly. The FLV
/// header and its initial zero-size field are yielded unchanged.
class FlvTagFramer {
  static const int _initialBufferSize = 64 * 1024;

  Uint8List _buf = Uint8List(_initialBufferSize);
  int _start = 0;
  int _end = 0;
  int _expectedHeaderBytes = 9;
  int _phase = 0;

  /// Bytes held back until the next complete tag arrives.
  int get pendingBytes => _end - _start;

  /// Feeds [source] and invokes [onPacket] for every complete record it finishes.
  ///
  /// Throws [FormatException] when the stream is not FLV.
  void drain(List<int> source, void Function(Uint8List packet) onPacket) {
    final len = source.length;
    if (len == 0) return;
    _append(source, len);

    while (true) {
      final available = _end - _start;
      if (_phase == 0) {
        if (available < 9) break;
        if (_buf[_start] != 0x46 ||
            _buf[_start + 1] != 0x4c ||
            _buf[_start + 2] != 0x56 ||
            _buf[_start + 3] != 1) {
          throw const FormatException('Invalid FLV header');
        }
        final headerSize =
            (_buf[_start + 5] << 24) |
            (_buf[_start + 6] << 16) |
            (_buf[_start + 7] << 8) |
            _buf[_start + 8];
        if (headerSize < 9 || headerSize > 65536) {
          throw const FormatException('Invalid FLV header size');
        }
        _expectedHeaderBytes = headerSize + 4;
        _phase = 1;
      } else if (_phase == 1) {
        if (available < _expectedHeaderBytes) break;
        final tail = _start + _expectedHeaderBytes - 4;
        if (_buf[tail] != 0 || _buf[tail + 1] != 0 || _buf[tail + 2] != 0 || _buf[tail + 3] != 0) {
          throw const FormatException('Invalid FLV initial tag size');
        }
        final packet = _buf.sublist(_start, _start + _expectedHeaderBytes);
        _start += _expectedHeaderBytes;
        _phase = 2;
        onPacket(packet);
      } else {
        if (available < 11) break;
        final dataSize = (_buf[_start + 1] << 16) | (_buf[_start + 2] << 8) | _buf[_start + 3];
        final total = 11 + dataSize + 4;
        if (available < total) break;
        // PreviousTagSize is unreliable in some FLV producers FFmpeg accepts.
        // DataSize defines the boundary; the trailing field is preserved.
        final packet = _buf.sublist(_start, _start + total);
        _start += total;
        onPacket(packet);
      }
    }

    if (_start == _end) {
      _start = 0;
      _end = 0;
    }
  }

  /// Feeds [source] and returns every complete record it finishes.
  ///
  /// Throws [FormatException] when the stream is not FLV.
  Iterable<Uint8List> add(List<int> source) {
    List<Uint8List>? packets;
    drain(source, (packet) {
      (packets ??= <Uint8List>[]).add(packet);
    });
    return packets ?? const <Uint8List>[];
  }

  void _append(List<int> source, int len) {
    if (_buf.length - _end < len) {
      final pending = _end - _start;
      final needed = pending + len;
      if (needed <= _buf.length) {
        _buf.setRange(0, pending, _buf, _start);
      } else {
        var nextCapacity = _buf.length;
        while (nextCapacity < needed) {
          nextCapacity <<= 1;
        }
        final grown = Uint8List(nextCapacity);
        if (pending > 0) {
          grown.setRange(0, pending, _buf, _start);
        }
        _buf = grown;
      }
      _start = 0;
      _end = pending;
    }
    _buf.setRange(_end, _end + len, source);
    _end += len;
  }
}
