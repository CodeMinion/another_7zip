import 'dart:typed_data';

/// IEEE 802.3 CRC32 implementation used by the 7-Zip format for verifying
/// signature headers, end headers, and unpacked stream data.
class SevenZipCrc32 {
  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var k = 0; k < 8; k++) {
        if ((c & 1) != 0) {
          c = 0xEDB88320 ^ (c >>> 1);
        } else {
          c = c >>> 1;
        }
      }
      table[i] = c;
    }
    return table;
  }

  int _crc = 0xFFFFFFFF;

  /// Updates the running CRC32 with bytes in [data] from [offset] for [length] bytes.
  void update(List<int> data, [int offset = 0, int? length]) {
    final end = length == null ? data.length : offset + length;
    var c = _crc;
    for (var i = offset; i < end; i++) {
      c = _table[(c ^ data[i]) & 0xFF] ^ (c >>> 8);
    }
    _crc = c;
  }

  /// Updates the running CRC32 with a single [byte].
  void updateByte(int byte) {
    _crc = _table[(_crc ^ byte) & 0xFF] ^ (_crc >>> 8);
  }

  /// Returns the finalized unsigned 32-bit CRC32 value.
  int get value => (_crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;

  /// Computes the CRC32 of [data] in a single call.
  static int compute(List<int> data, [int offset = 0, int? length]) {
    final crc = SevenZipCrc32();
    crc.update(data, offset, length);
    return crc.value;
  }
}

