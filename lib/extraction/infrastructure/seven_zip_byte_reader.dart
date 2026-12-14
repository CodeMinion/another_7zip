import 'dart:typed_data';

import '../domain/extraction_domain_seven_zip_exception.dart';

/// Sequential binary reader over a [Uint8List] for parsing 7-Zip metadata structures.
class SevenZipByteReader {
  final Uint8List _data;
  int _offset = 0;

  SevenZipByteReader(this._data);

  /// Current byte offset in the buffer.
  int get offset => _offset;

  /// Total length of the buffer.
  int get length => _data.length;

  /// Remaining unread bytes.
  int get remaining => _data.length - _offset;

  /// Whether all bytes have been consumed.
  bool get isAtEnd => _offset >= _data.length;

  void _ensureAvailable(int count) {
    if (count < 0 || _offset + count > _data.length) {
      throw SevenZipException(
        'Unexpected end of 7z header data at offset $_offset '
        '(needed $count bytes, remaining $remaining)',
      );
    }
  }

  /// Reads an unsigned 8-bit integer.
  int readUint8() {
    _ensureAvailable(1);
    return _data[_offset++];
  }

  /// Peeks at the next unsigned 8-bit integer without advancing [offset].
  int peekUint8() {
    _ensureAvailable(1);
    return _data[_offset];
  }

  /// Reads an unsigned 32-bit little-endian integer.
  int readUint32Le() {
    _ensureAvailable(4);
    final b0 = _data[_offset];
    final b1 = _data[_offset + 1];
    final b2 = _data[_offset + 2];
    final b3 = _data[_offset + 3];
    _offset += 4;
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
  }

  /// Reads an unsigned 64-bit little-endian integer.
  ///
  /// Note: On Dart VM, `int` is signed 64-bit; archive sizes/offsets fit well
  /// within 63 bits.
  int readUint64Le() {
    _ensureAvailable(8);
    var value = 0;
    for (var i = 0; i < 8; i++) {
      value |= _data[_offset + i] << (8 * i);
    }
    _offset += 8;
    return value;
  }

  /// Reads a 7-Zip variable-length encoded `UINT64` number.
  ///
  /// The number of leading `1` bits in the first byte indicates how many
  /// additional bytes follow.
  int readNumber() {
    final firstByte = readUint8();
    var mask = 0x80;
    var value = 0;
    for (var i = 0; i < 8; i++) {
      if ((firstByte & mask) == 0) {
        final highPart = firstByte & (mask - 1);
        value |= highPart << (8 * i);
        return value;
      }
      value |= readUint8() << (8 * i);
      mask >>= 1;
    }
    return value;
  }

  /// Reads [count] bytes as a [Uint8List] view.
  Uint8List readBytes(int count) {
    _ensureAvailable(count);
    final slice = Uint8List.sublistView(_data, _offset, _offset + count);
    _offset += count;
    return slice;
  }

  /// Advances [offset] by [count] bytes.
  void skip(int count) {
    _ensureAvailable(count);
    _offset += count;
  }

  /// Reads a bit vector of [count] bits packed MSB-first into bytes.
  List<bool> readBitVector(int count) {
    final result = List<bool>.filled(count, false);
    var mask = 0;
    var currentByte = 0;
    for (var i = 0; i < count; i++) {
      if (mask == 0) {
        currentByte = readUint8();
        mask = 0x80;
      }
      result[i] = (currentByte & mask) != 0;
      mask >>= 1;
    }
    return result;
  }

  /// Reads a 7z `AllAreDefined` flag followed by an optional bit vector.
  List<bool> readAllOrDefined(int count) {
    final allAreDefined = readUint8();
    if (allAreDefined != 0) {
      return List<bool>.filled(count, true);
    }
    return readBitVector(count);
  }

  /// Reads a null-terminated UTF-16LE string from the current position.
  String readUtf16LeString() {
    final codeUnits = <int>[];
    while (true) {
      _ensureAvailable(2);
      final low = _data[_offset];
      final high = _data[_offset + 1];
      _offset += 2;
      final unit = low | (high << 8);
      if (unit == 0) {
        break;
      }
      codeUnits.add(unit);
    }
    return String.fromCharCodes(codeUnits);
  }
}

