import 'dart:typed_data';

import '../../domain/extraction_domain_seven_zip_exception.dart';
import 'seven_zip_byte_sink.dart';

const int _kNumStates = 12;
const int _kNumPosBitsMax = 4;
const int _kNumPosStatesMax = 1 << _kNumPosBitsMax;
const int _kNumLenToPosStates = 4;
const int _kMatchMinLen = 2;
const int _kStartPosModelIndex = 4;
const int _kEndPosModelIndex = 14;
const int _kNumFullDistances = 1 << (_kEndPosModelIndex >> 1); // 128
const int _kNumAlignBits = 4;
const int _kBitModelTotal = 2048; // 1 << 11
const int _kNumMoveBits = 5;
const int _kProbInit = _kBitModelTotal >> 1; // 1024

/// Range decoder for LZMA / LZMA2 compressed bitstreams.
class _LzmaRangeDecoder {
  final Uint8List _data;
  int _pos;
  final int _end;

  int _range = 0xFFFFFFFF;
  int _code = 0;

  _LzmaRangeDecoder(this._data, int offset, int length)
      : _pos = offset,
        _end = offset + length {
    if (length < 5) {
      throw SevenZipException('LZMA compressed stream is too short ($length bytes)');
    }
    final first = _readByte();
    if (first != 0) {
      throw SevenZipException(
        'Invalid LZMA range coder leading byte: 0x${first.toRadixString(16)}',
      );
    }
    for (var i = 0; i < 4; i++) {
      _code = ((_code << 8) | _readByte()) & 0xFFFFFFFF;
    }
  }

  int _readByte() {
    if (_pos >= _end) {
      return 0;
    }
    return _data[_pos++];
  }

  void _normalize() {
    if (_range < 0x01000000) {
      _range = (_range << 8) & 0xFFFFFFFF;
      _code = ((_code << 8) | _readByte()) & 0xFFFFFFFF;
    }
  }

  int decodeBit(Uint16List probs, int index) {
    final prob = probs[index];
    final bound = (_range >>> 11) * prob;
    if (_code < bound) {
      _range = bound;
      probs[index] = prob + ((_kBitModelTotal - prob) >>> _kNumMoveBits);
      _normalize();
      return 0;
    } else {
      _range -= bound;
      _code -= bound;
      probs[index] = prob - (prob >>> _kNumMoveBits);
      _normalize();
      return 1;
    }
  }

  int decodeDirectBits(int numBits) {
    var result = 0;
    for (var i = numBits; i > 0; i--) {
      _range >>>= 1;
      if (_code >= _range) {
        _code -= _range;
        result = (result << 1) | 1;
      } else {
        result = result << 1;
      }
      _normalize();
    }
    return result;
  }

  int decodeBitTree(Uint16List probs, int offset, int numBits) {
    var m = 1;
    for (var i = 0; i < numBits; i++) {
      m = (m << 1) | decodeBit(probs, offset + m);
    }
    return m - (1 << numBits);
  }

  int decodeReverseBitTree(Uint16List probs, int offset, int numBits) {
    var m = 1;
    var symbol = 0;
    for (var i = 0; i < numBits; i++) {
      final bit = decodeBit(probs, offset + m);
      m = (m << 1) | bit;
      symbol |= bit << i;
    }
    return symbol;
  }
}

/// Sliding dictionary window that mirrors decoded bytes into a [SevenZipByteSink].
class _LzmaOutWindow {
  final Uint8List _buf;
  final int _dictSize;
  final SevenZipByteSink _sink;

  int _pos = 0;
  int _totalOut = 0;
  bool _hasWrapped = false;

  _LzmaOutWindow(int dictSize, this._sink)
      : _dictSize = dictSize < 4096 ? 4096 : dictSize,
        _buf = Uint8List(dictSize < 4096 ? 4096 : dictSize);

  int get totalOut => _totalOut;
  bool get isDone => _sink.isDone;

  void reset() {
    _pos = 0;
    _totalOut = 0;
    _hasWrapped = false;
  }

  void putByte(int b) {
    _buf[_pos++] = b;
    if (_pos >= _dictSize) {
      _pos = 0;
      _hasWrapped = true;
    }
    _totalOut++;
    _sink.writeByte(b);
  }

  void putBytes(Uint8List data, int offset, int length) {
    for (var i = 0; i < length && !_sink.isDone; i++) {
      putByte(data[offset + i]);
    }
  }

  int getByte(int distance) {
    var idx = _pos - distance - 1;
    if (idx < 0) {
      idx += _dictSize;
    }
    return _buf[idx];
  }

  bool isValidDistance(int distance) {
    if (distance < 0 || distance >= _dictSize) return false;
    if (!_hasWrapped && distance >= _pos) return false;
    return true;
  }

  int copyBlock(int distance, int length) {
    if (!isValidDistance(distance)) {
      throw SevenZipException(
        'Invalid LZMA match distance $distance (dictSize=$_dictSize, totalOut=$_totalOut)',
      );
    }
    var src = _pos - distance - 1;
    if (src < 0) {
      src += _dictSize;
    }
    var copied = 0;
    for (var i = 0; i < length && !_sink.isDone; i++) {
      final b = _buf[src++];
      if (src >= _dictSize) {
        src = 0;
      }
      putByte(b);
      copied++;
    }
    return copied;
  }
}

class _LzmaLenDecoder {
  final Uint16List choice = Uint16List(2);
  final List<Uint16List> lowCoder = [
    for (var i = 0; i < _kNumPosStatesMax; i++) Uint16List(1 << 3),
  ];
  final List<Uint16List> midCoder = [
    for (var i = 0; i < _kNumPosStatesMax; i++) Uint16List(1 << 3),
  ];
  final Uint16List highCoder = Uint16List(1 << 8);

  void reset() {
    choice.fillRange(0, choice.length, _kProbInit);
    for (final c in lowCoder) {
      c.fillRange(0, c.length, _kProbInit);
    }
    for (final c in midCoder) {
      c.fillRange(0, c.length, _kProbInit);
    }
    highCoder.fillRange(0, highCoder.length, _kProbInit);
  }

  int decode(_LzmaRangeDecoder rc, int posState) {
    if (rc.decodeBit(choice, 0) == 0) {
      return rc.decodeBitTree(lowCoder[posState], 0, 3);
    }
    if (rc.decodeBit(choice, 1) == 0) {
      return 8 + rc.decodeBitTree(midCoder[posState], 0, 3);
    }
    return 16 + rc.decodeBitTree(highCoder, 0, 8);
  }
}

/// Core stateful LZMA decoder shared by both LZMA (`0x03 0x01 0x01`) and LZMA2 (`0x21`).
class _LzmaCoreDecoder {
  int _lc = 3;
  int _lp = 0;
  int _pb = 2;
  int _lpMask = 0;
  int _pbMask = 3;

  int _state = 0;
  int _rep0 = 0;
  int _rep1 = 0;
  int _rep2 = 0;
  int _rep3 = 0;

  final Uint16List _isMatch = Uint16List(_kNumStates << _kNumPosBitsMax);
  final Uint16List _isRep = Uint16List(_kNumStates);
  final Uint16List _isRepG0 = Uint16List(_kNumStates);
  final Uint16List _isRepG1 = Uint16List(_kNumStates);
  final Uint16List _isRepG2 = Uint16List(_kNumStates);
  final Uint16List _isRep0Long = Uint16List(_kNumStates << _kNumPosBitsMax);

  final List<Uint16List> _posSlotDecoder = [
    for (var i = 0; i < _kNumLenToPosStates; i++) Uint16List(1 << 6),
  ];
  final Uint16List _posDecoders = Uint16List(_kNumFullDistances - _kEndPosModelIndex + 1);
  final Uint16List _posAlignDecoder = Uint16List(1 << _kNumAlignBits);

  final _LzmaLenDecoder _lenDecoder = _LzmaLenDecoder();
  final _LzmaLenDecoder _repLenDecoder = _LzmaLenDecoder();

  Uint16List _litProbs = Uint16List(0x300 << 3);

  void setProperties(int propByte) {
    if (propByte >= 9 * 5 * 5) {
      throw SevenZipException('Invalid LZMA properties byte: $propByte');
    }
    _lc = propByte % 9;
    final rem = propByte ~/ 9;
    _lp = rem % 5;
    _pb = rem ~/ 5;
    _lpMask = (1 << _lp) - 1;
    _pbMask = (1 << _pb) - 1;

    final neededLitProbs = 0x300 << (_lc + _lp);
    if (_litProbs.length != neededLitProbs) {
      _litProbs = Uint16List(neededLitProbs);
    }
  }

  void resetState() {
    _state = 0;
    _rep0 = 0;
    _rep1 = 0;
    _rep2 = 0;
    _rep3 = 0;

    _isMatch.fillRange(0, _isMatch.length, _kProbInit);
    _isRep.fillRange(0, _isRep.length, _kProbInit);
    _isRepG0.fillRange(0, _isRepG0.length, _kProbInit);
    _isRepG1.fillRange(0, _isRepG1.length, _kProbInit);
    _isRepG2.fillRange(0, _isRepG2.length, _kProbInit);
    _isRep0Long.fillRange(0, _isRep0Long.length, _kProbInit);

    for (final d in _posSlotDecoder) {
      d.fillRange(0, d.length, _kProbInit);
    }
    _posDecoders.fillRange(0, _posDecoders.length, _kProbInit);
    _posAlignDecoder.fillRange(0, _posAlignDecoder.length, _kProbInit);

    _lenDecoder.reset();
    _repLenDecoder.reset();
    _litProbs.fillRange(0, _litProbs.length, _kProbInit);
  }

  /// Decodes up to [unpackSize] bytes from [rc] into [window], stopping early
  /// as soon as [window.isDone] becomes `true` or an EOS marker is encountered.
  void decodeChunk(
    _LzmaRangeDecoder rc,
    _LzmaOutWindow window,
    int unpackSize,
  ) {
    var decoded = 0;
    while (decoded < unpackSize && !window.isDone) {
      final posState = window.totalOut & _pbMask;
      final statePosIdx = (_state << _kNumPosBitsMax) + posState;

      if (rc.decodeBit(_isMatch, statePosIdx) == 0) {
        // Literal byte.
        final prevByte = window.totalOut == 0 ? 0 : window.getByte(0);
        final litState =
            ((window.totalOut & _lpMask) << _lc) + (prevByte >>> (8 - _lc));
        final litBase = litState * 0x300;

        int symbol = 1;
        if (_state < 7) {
          do {
            symbol = (symbol << 1) | rc.decodeBit(_litProbs, litBase + symbol);
          } while (symbol < 0x100);
        } else {
          var matchByte = window.getByte(_rep0);
          do {
            final matchBit = (matchByte >>> 7) & 1;
            matchByte = (matchByte << 1) & 0xFF;
            final bit = rc.decodeBit(
              _litProbs,
              litBase + ((1 + matchBit) << 8) + symbol,
            );
            symbol = (symbol << 1) | bit;
            if (matchBit != bit) {
              while (symbol < 0x100) {
                symbol =
                    (symbol << 1) | rc.decodeBit(_litProbs, litBase + symbol);
              }
              break;
            }
          } while (symbol < 0x100);
        }

        window.putByte(symbol & 0xFF);
        decoded++;
        _state = _state < 4 ? 0 : (_state < 10 ? _state - 3 : _state - 6);
      } else {
        int len;
        if (rc.decodeBit(_isRep, _state) == 1) {
          // Repeated distance match.
          if (rc.decodeBit(_isRepG0, _state) == 0) {
            if (rc.decodeBit(_isRep0Long, statePosIdx) == 0) {
              // ShortRep (1-byte match at rep0).
              _state = _state < 7 ? 9 : 11;
              window.putByte(window.getByte(_rep0));
              decoded++;
              continue;
            }
          } else {
            int dist;
            if (rc.decodeBit(_isRepG1, _state) == 0) {
              dist = _rep1;
            } else {
              if (rc.decodeBit(_isRepG2, _state) == 0) {
                dist = _rep2;
              } else {
                dist = _rep3;
                _rep3 = _rep2;
              }
              _rep2 = _rep1;
            }
            _rep1 = _rep0;
            _rep0 = dist;
          }
          len = _repLenDecoder.decode(rc, posState) + _kMatchMinLen;
          _state = _state < 7 ? 8 : 11;
        } else {
          // Simple match (new distance).
          _rep3 = _rep2;
          _rep2 = _rep1;
          _rep1 = _rep0;
          final rawLen = _lenDecoder.decode(rc, posState);
          len = rawLen + _kMatchMinLen;
          _state = _state < 7 ? 7 : 10;

          final lenToPosState =
              rawLen < _kNumLenToPosStates ? rawLen : _kNumLenToPosStates - 1;
          final posSlot = rc.decodeBitTree(_posSlotDecoder[lenToPosState], 0, 6);

          if (posSlot < _kStartPosModelIndex) {
            _rep0 = posSlot;
          } else {
            final numDirectBits = (posSlot >> 1) - 1;
            _rep0 = (2 | (posSlot & 1)) << numDirectBits;
            if (posSlot < _kEndPosModelIndex) {
              _rep0 += rc.decodeReverseBitTree(
                _posDecoders,
                _rep0 - posSlot,
                numDirectBits,
              );
            } else {
              _rep0 += rc.decodeDirectBits(numDirectBits - _kNumAlignBits) <<
                  _kNumAlignBits;
              _rep0 += rc.decodeReverseBitTree(
                _posAlignDecoder,
                0,
                _kNumAlignBits,
              );
              if (_rep0 == 0xFFFFFFFF) {
                // End-of-stream marker.
                break;
              }
            }
          }
        }

        final remaining = unpackSize - decoded;
        final copyLen = len <= remaining ? len : remaining;
        decoded += window.copyBlock(_rep0, copyLen);
      }
    }
  }
}

/// Pure Dart LZMA (`0x03 0x01 0x01`) decoder.
class SevenZipLzmaDecoder {
  /// Decodes an LZMA stream with 5-byte 7z coder [properties] into [sink].
  static void decode({
    required Uint8List input,
    required Uint8List properties,
    required int unpackSize,
    required SevenZipByteSink sink,
  }) {
    if (properties.length != 5) {
      throw SevenZipException(
        'Invalid LZMA properties length: expected 5 bytes, got ${properties.length}',
      );
    }

    final propByte = properties[0];
    var dictSize = properties[1] |
        (properties[2] << 8) |
        (properties[3] << 16) |
        (properties[4] << 24);
    if (unpackSize > 0 && dictSize > unpackSize) {
      dictSize = unpackSize;
    }

    final window = _LzmaOutWindow(dictSize, sink);
    final core = _LzmaCoreDecoder()
      ..setProperties(propByte)
      ..resetState();
    final rc = _LzmaRangeDecoder(input, 0, input.length);

    core.decodeChunk(rc, window, unpackSize);
    sink.finish();
  }
}

/// Pure Dart LZMA2 (`0x21`) decoder.
class SevenZipLzma2Decoder {
  /// Decodes an LZMA2 stream with 1-byte 7z coder [properties] into [sink].
  static void decode({
    required Uint8List input,
    required Uint8List properties,
    required int unpackSize,
    required SevenZipByteSink sink,
  }) {
    if (properties.length != 1) {
      throw SevenZipException(
        'Invalid LZMA2 properties length: expected 1 byte, got ${properties.length}',
      );
    }

    final prop = properties[0];
    if (prop > 40) {
      throw SevenZipException('Invalid LZMA2 dictionary property: $prop');
    }

    int dictSize;
    if (prop == 40) {
      dictSize = 0xFFFFFFFF;
    } else {
      dictSize = (2 | (prop & 1)) << ((prop ~/ 2) + 11);
    }
    if (unpackSize > 0 && dictSize > unpackSize) {
      dictSize = unpackSize;
    }

    final window = _LzmaOutWindow(dictSize, sink);
    final core = _LzmaCoreDecoder();
    var needDictReset = true;
    var needProps = true;
    var pos = 0;

    while (pos < input.length && !sink.isDone) {
      final control = input[pos++];
      if (control == 0x00) {
        // End of LZMA2 stream.
        break;
      }

      if (control == 0x01 || control == 0x02) {
        // Uncompressed chunk.
        if (pos + 2 > input.length) {
          throw SevenZipException('Truncated LZMA2 uncompressed chunk header');
        }
        final chunkSize = ((input[pos] << 8) | input[pos + 1]) + 1;
        pos += 2;
        if (pos + chunkSize > input.length) {
          throw SevenZipException('Truncated LZMA2 uncompressed chunk data');
        }
        if (control == 0x01) {
          window.reset();
          needDictReset = false;
        } else if (needDictReset) {
          throw SevenZipException('LZMA2 stream missing initial dictionary reset');
        }
        window.putBytes(input, pos, chunkSize);
        pos += chunkSize;
      } else if (control >= 0x80) {
        // LZMA compressed chunk.
        if (pos + 4 > input.length) {
          throw SevenZipException('Truncated LZMA2 compressed chunk header');
        }
        final chunkUnpackSize =
            (((control & 0x1F) << 16) | (input[pos] << 8) | input[pos + 1]) + 1;
        final chunkPackSize = ((input[pos + 2] << 8) | input[pos + 3]) + 1;
        pos += 4;

        final resetMode = (control >> 5) & 0x03;
        if (resetMode == 3) {
          window.reset();
          needDictReset = false;
        } else if (needDictReset) {
          throw SevenZipException('LZMA2 stream missing initial dictionary reset');
        }

        if (resetMode >= 2) {
          if (pos >= input.length) {
            throw SevenZipException('Truncated LZMA2 properties byte');
          }
          core.setProperties(input[pos++]);
          needProps = false;
        } else if (needProps) {
          throw SevenZipException('LZMA2 stream missing initial LZMA properties');
        }

        if (resetMode >= 1) {
          core.resetState();
        }

        if (pos + chunkPackSize > input.length) {
          throw SevenZipException('Truncated LZMA2 compressed chunk payload');
        }
        final rc = _LzmaRangeDecoder(input, pos, chunkPackSize);
        pos += chunkPackSize;

        core.decodeChunk(rc, window, chunkUnpackSize);
      } else {
        throw SevenZipException(
          'Invalid LZMA2 control byte: 0x${control.toRadixString(16)}',
        );
      }
    }

    sink.finish();
  }
}

