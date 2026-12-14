import 'dart:typed_data';

/// Abstract byte sink consumed by 7-Zip decoders and filters.
///
/// Supports early termination via [isDone] so solid folders stop decoding
/// immediately once the target file slice has been captured.
abstract class SevenZipByteSink {
  /// Total number of bytes written to this sink so far.
  int get bytesWritten;

  /// Whether this sink has received all the bytes it needs and decoding may stop.
  bool get isDone;

  /// Writes a single byte to the sink.
  void writeByte(int byte);

  /// Writes [length] bytes from [data] starting at [offset].
  void writeBytes(Uint8List data, int offset, int length);

  /// Signals that the upstream producer has finished emitting bytes.
  void finish() {}
}

/// A [SevenZipByteSink] that discards the first [skipBytes] bytes without
/// buffering them, captures the next [collectLength] bytes into a pre-allocated
/// [Uint8List], and signals [isDone] immediately once [collectLength] bytes are collected.
///
/// This enables low-memory, early-terminating single-file extraction from
/// both non-solid and solid 7-Zip folders.
class SliceCollectorSink extends SevenZipByteSink {
  final int skipBytes;
  final int collectLength;
  final Uint8List _output;

  int _totalWritten = 0;
  int _collected = 0;

  SliceCollectorSink({
    required this.skipBytes,
    required this.collectLength,
  }) : _output = Uint8List(collectLength);

  @override
  int get bytesWritten => _totalWritten;

  @override
  bool get isDone => _collected >= collectLength;

  /// The captured bytes (valid once [isDone] is `true`).
  Uint8List get output => _output;

  @override
  void writeByte(int byte) {
    if (_collected >= collectLength) {
      return;
    }
    if (_totalWritten >= skipBytes) {
      _output[_collected++] = byte;
    }
    _totalWritten++;
  }

  @override
  void writeBytes(Uint8List data, int offset, int length) {
    if (length <= 0 || _collected >= collectLength) {
      return;
    }

    var srcPos = offset;
    var remaining = length;

    // Skip bytes before our target window.
    if (_totalWritten < skipBytes) {
      final toSkip = skipBytes - _totalWritten;
      if (remaining <= toSkip) {
        _totalWritten += remaining;
        return;
      }
      _totalWritten += toSkip;
      srcPos += toSkip;
      remaining -= toSkip;
    }

    // Copy bytes within our target window.
    final needed = collectLength - _collected;
    final toCopy = remaining < needed ? remaining : needed;
    _output.setRange(_collected, _collected + toCopy, data, srcPos);
    _collected += toCopy;
    _totalWritten += toCopy;
  }
}

