import 'dart:typed_data';

import 'seven_zip_byte_sink.dart';

/// Streaming 7-Zip Delta filter (`0x03`) decoder.
///
/// Reconstructs original bytes by adding each encoded byte to the decoded byte
/// [distance] positions earlier (`distance` is `1..256`, encoded as `prop + 1`).
class DeltaFilterSink extends SevenZipByteSink {
  final SevenZipByteSink _downstream;
  final int distance;
  final Uint8List _state = Uint8List(256);
  int _pos = 0;
  int _written = 0;

  DeltaFilterSink({
    required SevenZipByteSink downstream,
    required this.distance,
  }) : _downstream = downstream;

  @override
  int get bytesWritten => _written;

  @override
  bool get isDone => _downstream.isDone;

  @override
  void writeByte(int byte) {
    if (_downstream.isDone) return;
    final decoded = (byte + _state[(_pos - distance) & 0xFF]) & 0xFF;
    _state[_pos] = decoded;
    _pos = (_pos + 1) & 0xFF;
    _written++;
    _downstream.writeByte(decoded);
  }

  @override
  void writeBytes(Uint8List data, int offset, int length) {
    if (_downstream.isDone || length <= 0) return;
    final end = offset + length;
    for (var i = offset; i < end && !_downstream.isDone; i++) {
      final decoded = (data[i] + _state[(_pos - distance) & 0xFF]) & 0xFF;
      _state[_pos] = decoded;
      _pos = (_pos + 1) & 0xFF;
      _written++;
      _downstream.writeByte(decoded);
    }
  }

  @override
  void finish() {
    _downstream.finish();
  }
}

/// Streaming 7-Zip BCJ x86 executable filter (`0x03 0x03 0x01 0x03`) decoder.
///
/// Implements the LZMA SDK `x86_Convert` decoding algorithm for `CALL` (`0xE8`)
/// and `JMP` (`0xE9`) relative-to-absolute address conversion.
class BcjX86FilterSink extends SevenZipByteSink {
  static const List<bool> _maskToAllowedStatus = [
    true,
    true,
    true,
    false,
    true,
    false,
    false,
    false,
  ];
  static const List<int> _maskToBitNumber = [0, 1, 2, 2, 3, 3, 3, 3];
  static const int _chunkSize = 16384;

  final SevenZipByteSink _downstream;
  final Uint8List _buffer = Uint8List(_chunkSize);
  int _bufLen = 0;
  int _ip;
  int _prevMask = 0;
  int _written = 0;

  BcjX86FilterSink({
    required SevenZipByteSink downstream,
    int startOffset = 0,
  })  : _downstream = downstream,
        _ip = startOffset;

  @override
  int get bytesWritten => _written;

  @override
  bool get isDone => _downstream.isDone;

  static bool _test86MsByte(int b) => b == 0x00 || b == 0xFF;

  @override
  void writeByte(int byte) {
    if (_downstream.isDone) return;
    _buffer[_bufLen++] = byte;
    if (_bufLen == _chunkSize) {
      _processBuffer(isFinal: false);
    }
  }

  @override
  void writeBytes(Uint8List data, int offset, int length) {
    if (_downstream.isDone || length <= 0) return;
    var pos = offset;
    var remaining = length;
    while (remaining > 0 && !_downstream.isDone) {
      final space = _chunkSize - _bufLen;
      final toCopy = remaining < space ? remaining : space;
      _buffer.setRange(_bufLen, _bufLen + toCopy, data, pos);
      _bufLen += toCopy;
      pos += toCopy;
      remaining -= toCopy;
      if (_bufLen == _chunkSize) {
        _processBuffer(isFinal: false);
      }
    }
  }

  @override
  void finish() {
    if (_bufLen > 0 && !_downstream.isDone) {
      _processBuffer(isFinal: true);
    }
    _downstream.finish();
  }

  void _processBuffer({required bool isFinal}) {
    if (_bufLen == 0) return;

    final processed = _x86Convert(_buffer, _bufLen);
    if (processed > 0) {
      _downstream.writeBytes(_buffer, 0, processed);
      _written += processed;
      _ip = (_ip + processed) & 0xFFFFFFFF;
    }

    final leftover = _bufLen - processed;
    if (isFinal) {
      if (leftover > 0 && !_downstream.isDone) {
        _downstream.writeBytes(_buffer, processed, leftover);
        _written += leftover;
        _ip = (_ip + leftover) & 0xFFFFFFFF;
      }
      _bufLen = 0;
    } else if (leftover > 0) {
      _buffer.setRange(0, leftover, _buffer, processed);
      _bufLen = leftover;
    } else {
      _bufLen = 0;
    }
  }

  /// Decodes x86 CALL/JMP addresses in [data] up to [size], returning the
  /// number of bytes safely processed (leaving up to 4 trailing bytes when
  /// a potential 5-byte instruction straddles the buffer boundary).
  int _x86Convert(Uint8List data, int size) {
    if (size < 5) {
      return 0;
    }

    var prevPos = -1;
    var prevMask = _prevMask;
    final limit = size - 4;
    var pos = 0;

    while (pos < limit) {
      final b = data[pos];
      if (b != 0xE8 && b != 0xE9) {
        pos++;
        continue;
      }

      final offset = pos - prevPos;
      prevPos = pos;
      if (offset > 3) {
        prevMask = 0;
      } else {
        prevMask = (prevMask << (offset - 1)) & 0x07;
        if (prevMask != 0) {
          final checkByte = data[pos + 4 - _maskToBitNumber[prevMask]];
          if (!_maskToAllowedStatus[prevMask] || _test86MsByte(checkByte)) {
            prevMask = (prevMask << 1) | 1;
            pos++;
            continue;
          }
        }
      }

      if (_test86MsByte(data[pos + 4])) {
        var src = data[pos + 1] |
            (data[pos + 2] << 8) |
            (data[pos + 3] << 16) |
            (data[pos + 4] << 24);
        int dest;
        while (true) {
          dest = (src - (_ip + pos + 5)) & 0xFFFFFFFF;
          if (prevMask == 0) {
            break;
          }
          final index = _maskToBitNumber[prevMask] * 8;
          final bCheck = (dest >>> (24 - index)) & 0xFF;
          if (!_test86MsByte(bCheck)) {
            break;
          }
          src = dest ^ ((1 << (32 - index)) - 1);
        }

        data[pos + 1] = dest & 0xFF;
        data[pos + 2] = (dest >>> 8) & 0xFF;
        data[pos + 3] = (dest >>> 16) & 0xFF;
        data[pos + 4] = ((dest & 0x01000000) != 0) ? 0xFF : 0x00;
        pos += 5;
        prevMask = 0;
      } else {
        prevMask = (prevMask << 1) | 1;
        pos++;
      }
    }

    final delta = pos - prevPos;
    _prevMask = delta > 3 ? 0 : (prevMask << (delta - 1)) & 0x07;
    return pos;
  }
}

