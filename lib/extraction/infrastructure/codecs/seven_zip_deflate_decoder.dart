import 'dart:typed_data';

import '../../domain/extraction_domain_seven_zip_exception.dart';
import 'seven_zip_byte_sink.dart';

/// Pure Dart RFC 1951 raw DEFLATE (Inflate) decoder (`0x04 0x01 0x08`).
///
/// Streams output into a [SevenZipByteSink] and stops early when [sink.isDone].
class SevenZipDeflateDecoder {
  static const List<int> _lengthBase = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
  ];
  static const List<int> _lengthExtra = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
  ];
  static const List<int> _distBase = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289,
    16385, 24577,
  ];
  static const List<int> _distExtra = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
  ];
  static const List<int> _codeLengthOrder = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
  ];

  static final _HuffmanTable _fixedLitLenTable = _buildFixedLitLenTable();
  static final _HuffmanTable _fixedDistTable = _buildFixedDistTable();

  /// Decodes raw DEFLATE [input] into [sink].
  static void decode({
    required Uint8List input,
    required SevenZipByteSink sink,
  }) {
    final bits = _DeflateBitReader(input);
    final window = Uint8List(32768);
    var winPos = 0;

    void emitByte(int b) {
      window[winPos] = b;
      winPos = (winPos + 1) & 0x7FFF;
      sink.writeByte(b);
    }

    var isFinal = false;
    while (!isFinal && !sink.isDone) {
      isFinal = bits.readBits(1) == 1;
      final blockType = bits.readBits(2);

      if (blockType == 0) {
        // Uncompressed (stored) block.
        bits.alignToByte();
        final len = bits.readUint16Le();
        final nlen = bits.readUint16Le();
        if ((len ^ 0xFFFF) != nlen) {
          throw SevenZipException('Corrupt DEFLATE stored block length');
        }
        for (var i = 0; i < len && !sink.isDone; i++) {
          emitByte(bits.readAlignedByte());
        }
      } else if (blockType == 1 || blockType == 2) {
        late final _HuffmanTable litLenTable;
        late final _HuffmanTable distTable;
        if (blockType == 1) {
          litLenTable = _fixedLitLenTable;
          distTable = _fixedDistTable;
        } else {
          final tables = _readDynamicTables(bits);
          litLenTable = tables.$1;
          distTable = tables.$2;
        }

        while (!sink.isDone) {
          final sym = litLenTable.decode(bits);
          if (sym < 256) {
            emitByte(sym);
          } else if (sym == 256) {
            break;
          } else if (sym <= 285) {
            final lenIdx = sym - 257;
            final length =
                _lengthBase[lenIdx] + bits.readBits(_lengthExtra[lenIdx]);
            final distSym = distTable.decode(bits);
            if (distSym >= _distBase.length) {
              throw SevenZipException('Invalid DEFLATE distance symbol: $distSym');
            }
            final dist =
                _distBase[distSym] + bits.readBits(_distExtra[distSym]);
            for (var i = 0; i < length && !sink.isDone; i++) {
              final b = window[(winPos - dist) & 0x7FFF];
              emitByte(b);
            }
          } else {
            throw SevenZipException('Invalid DEFLATE literal/length symbol: $sym');
          }
        }
      } else {
        throw SevenZipException('Invalid DEFLATE block type: $blockType');
      }
    }

    sink.finish();
  }

  static (_HuffmanTable, _HuffmanTable) _readDynamicTables(
    _DeflateBitReader bits,
  ) {
    final hlit = bits.readBits(5) + 257;
    final hdist = bits.readBits(5) + 1;
    final hclen = bits.readBits(4) + 4;

    final codeLenLengths = List<int>.filled(19, 0);
    for (var i = 0; i < hclen; i++) {
      codeLenLengths[_codeLengthOrder[i]] = bits.readBits(3);
    }
    final codeLenTable = _HuffmanTable.fromCodeLengths(codeLenLengths);

    final totalCodes = hlit + hdist;
    final lengths = List<int>.filled(totalCodes, 0);
    var i = 0;
    while (i < totalCodes) {
      final sym = codeLenTable.decode(bits);
      if (sym < 16) {
        lengths[i++] = sym;
      } else if (sym == 16) {
        if (i == 0) {
          throw SevenZipException('Invalid DEFLATE repeat code at index 0');
        }
        final repeat = bits.readBits(2) + 3;
        final prev = lengths[i - 1];
        for (var r = 0; r < repeat && i < totalCodes; r++) {
          lengths[i++] = prev;
        }
      } else if (sym == 17) {
        final repeat = bits.readBits(3) + 3;
        for (var r = 0; r < repeat && i < totalCodes; r++) {
          lengths[i++] = 0;
        }
      } else if (sym == 18) {
        final repeat = bits.readBits(7) + 11;
        for (var r = 0; r < repeat && i < totalCodes; r++) {
          lengths[i++] = 0;
        }
      } else {
        throw SevenZipException('Invalid DEFLATE code length symbol: $sym');
      }
    }

    return (
      _HuffmanTable.fromCodeLengths(lengths.sublist(0, hlit)),
      _HuffmanTable.fromCodeLengths(lengths.sublist(hlit)),
    );
  }

  static _HuffmanTable _buildFixedLitLenTable() {
    final lengths = List<int>.filled(288, 0);
    for (var i = 0; i <= 143; i++) {
      lengths[i] = 8;
    }
    for (var i = 144; i <= 255; i++) {
      lengths[i] = 9;
    }
    for (var i = 256; i <= 279; i++) {
      lengths[i] = 7;
    }
    for (var i = 280; i <= 287; i++) {
      lengths[i] = 8;
    }
    return _HuffmanTable.fromCodeLengths(lengths);
  }

  static _HuffmanTable _buildFixedDistTable() {
    return _HuffmanTable.fromCodeLengths(List<int>.filled(32, 5));
  }
}

class _DeflateBitReader {
  final Uint8List _data;
  int _bytePos = 0;
  int _bitBuf = 0;
  int _bitCount = 0;

  _DeflateBitReader(this._data);

  int readBits(int count) {
    if (count == 0) return 0;
    while (_bitCount < count) {
      if (_bytePos >= _data.length) {
        throw SevenZipException('Unexpected end of DEFLATE stream');
      }
      _bitBuf |= _data[_bytePos++] << _bitCount;
      _bitCount += 8;
    }
    final result = _bitBuf & ((1 << count) - 1);
    _bitBuf >>>= count;
    _bitCount -= count;
    return result;
  }

  void alignToByte() {
    final discard = _bitCount & 7;
    if (discard > 0) {
      _bitBuf >>>= discard;
      _bitCount -= discard;
    }
  }

  int readAlignedByte() {
    if (_bitCount >= 8) {
      final b = _bitBuf & 0xFF;
      _bitBuf >>>= 8;
      _bitCount -= 8;
      return b;
    }
    if (_bytePos >= _data.length) {
      throw SevenZipException('Unexpected end of DEFLATE stream');
    }
    return _data[_bytePos++];
  }

  int readUint16Le() {
    final lo = readAlignedByte();
    final hi = readAlignedByte();
    return lo | (hi << 8);
  }
}

class _HuffmanTable {
  final int maxBits;
  final List<int> counts;
  final List<int> symbols;

  _HuffmanTable(this.maxBits, this.counts, this.symbols);

  factory _HuffmanTable.fromCodeLengths(List<int> lengths) {
    const maxAllowedBits = 15;
    final counts = List<int>.filled(maxAllowedBits + 1, 0);
    var maxBits = 0;
    for (final len in lengths) {
      if (len > 0) {
        counts[len]++;
        if (len > maxBits) maxBits = len;
      }
    }

    final offsets = List<int>.filled(maxAllowedBits + 1, 0);
    var total = 0;
    for (var bits = 1; bits <= maxAllowedBits; bits++) {
      offsets[bits] = total;
      total += counts[bits];
    }

    final symbols = List<int>.filled(total, 0);
    for (var sym = 0; sym < lengths.length; sym++) {
      final len = lengths[sym];
      if (len > 0) {
        symbols[offsets[len]++] = sym;
      }
    }

    return _HuffmanTable(maxBits, counts, symbols);
  }

  int decode(_DeflateBitReader bits) {
    var code = 0;
    var first = 0;
    var index = 0;
    for (var len = 1; len <= maxBits; len++) {
      code = (code << 1) | bits.readBits(1);
      final count = counts[len];
      if (code - count < first) {
        return symbols[index + (code - first)];
      }
      index += count;
      first = (first + count) << 1;
    }
    throw SevenZipException('Invalid Huffman code in DEFLATE stream');
  }
}

