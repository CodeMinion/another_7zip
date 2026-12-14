import 'dart:typed_data';

import '../../domain/extraction_domain_seven_zip_exception.dart';
import '../seven_zip_header_models.dart';
import 'seven_zip_byte_sink.dart';
import 'seven_zip_deflate_decoder.dart';
import 'seven_zip_filters.dart';
import 'seven_zip_lzma_decoder.dart';

/// Builds and executes the pure Dart decoding pipeline for a [SevenZipFolder].
///
/// Supported codecs and filters:
/// - Copy (`0x00`)
/// - Delta filter (`0x03`)
/// - LZMA (`0x03 0x01 0x01`)
/// - BCJ x86 filter (`0x03 0x03 0x01 0x03`)
/// - Deflate (`0x04 0x01 0x08`)
/// - LZMA2 (`0x21`)
///
/// Future codecs planned for later implementation:
/// - TODO(future): BZip2 (`0x04 0x02 0x02`)
/// - TODO(future): PPMd (`0x03 0x04 0x01`)
/// - TODO(future): BCJ2 (`0x03 0x03 0x01 0x1B`) — requires 4-input-stream folder graph
/// - TODO(future): 7zAES encryption (`0x06 0xF1 0x07 0x01`) — SHA-256 KDF + AES-256-CBC
class SevenZipCodecPipeline {
  /// Decodes [packedData] for [folder] into [sink].
  ///
  /// The pipeline streams directly into [sink] and terminates early once
  /// [sink.isDone] becomes `true`, avoiding unnecessary decompression of
  /// trailing files in solid folders.
  static void decodeFolder({
    required SevenZipFolder folder,
    required Uint8List packedData,
    required SevenZipByteSink sink,
  }) {
    if (folder.coders.isEmpty) {
      throw SevenZipException('7z folder contains no coders');
    }

    // Verify all coders are single-input, single-output for linear pipelines.
    // (Multi-stream coders like BCJ2 will be supported when BCJ2 is implemented.)
    for (final coder in folder.coders) {
      if (coder.numInStreams != 1 || coder.numOutStreams != 1) {
        throw SevenZipException(
          'Unsupported multi-stream 7z coder: ${coder.displayName} '
          '(in=${coder.numInStreams}, out=${coder.numOutStreams})',
        );
      }
    }

    // Order coders from packed input -> ... -> final output using bindPairs.
    final orderedIndices = _resolveCoderOrder(folder);
    final firstCoderIdx = orderedIndices.first;
    final firstCoder = folder.coders[firstCoderIdx];
    final firstUnpackSize = folder.unpackSizes[firstCoderIdx];

    // Wrap downstream filters in reverse order so data flows:
    // packedData -> primaryDecoder -> filter1 -> filter2 -> ... -> sink.
    var targetSink = sink;
    for (var i = orderedIndices.length - 1; i >= 1; i--) {
      final filterCoder = folder.coders[orderedIndices[i]];
      targetSink = _wrapFilterSink(filterCoder, targetSink);
    }

    // Execute the primary (outermost packed-input) coder.
    _runPrimaryCoder(
      coder: firstCoder,
      packedData: packedData,
      unpackSize: firstUnpackSize,
      sink: targetSink,
    );
  }

  /// Resolves the linear execution order of 1-in/1-out coders from the packed
  /// input stream to the final unbound output stream.
  static List<int> _resolveCoderOrder(SevenZipFolder folder) {
    if (folder.coders.length == 1) {
      return [0];
    }

    final outToIn = <int, int>{
      for (final bp in folder.bindPairs) bp.outIndex: bp.inIndex,
    };

    final order = <int>[];
    final visited = <int>{};
    var current = folder.packedStreamIndices.first;
    while (true) {
      if (!visited.add(current)) {
        throw SevenZipException('Cyclic bind pair detected in 7z folder');
      }
      order.add(current);
      final next = outToIn[current];
      if (next == null) {
        break;
      }
      current = next;
    }

    if (order.length != folder.coders.length) {
      throw SevenZipException(
        'Disconnected coder graph in 7z folder '
        '(resolved ${order.length} of ${folder.coders.length} coders)',
      );
    }

    return order;
  }

  static SevenZipByteSink _wrapFilterSink(
    SevenZipCoder coder,
    SevenZipByteSink downstream,
  ) {
    if (_isDelta(coder.codecId)) {
      final distance = coder.properties.isEmpty ? 1 : coder.properties[0] + 1;
      return DeltaFilterSink(downstream: downstream, distance: distance);
    }
    if (_isBcjX86(coder.codecId)) {
      var startOffset = 0;
      if (coder.properties.length == 4) {
        startOffset = coder.properties[0] |
            (coder.properties[1] << 8) |
            (coder.properties[2] << 16) |
            (coder.properties[3] << 24);
      }
      return BcjX86FilterSink(
        downstream: downstream,
        startOffset: startOffset,
      );
    }
    if (_isCopy(coder.codecId)) {
      return downstream;
    }

    throw SevenZipException(
      'Unsupported 7z filter/chained coder: ${coder.displayName}',
    );
  }

  static void _runPrimaryCoder({
    required SevenZipCoder coder,
    required Uint8List packedData,
    required int unpackSize,
    required SevenZipByteSink sink,
  }) {
    final id = coder.codecId;

    if (_isCopy(id)) {
      final len = packedData.length < unpackSize ? packedData.length : unpackSize;
      sink.writeBytes(packedData, 0, len);
      sink.finish();
      return;
    }

    if (_isLzma(id)) {
      SevenZipLzmaDecoder.decode(
        input: packedData,
        properties: coder.properties,
        unpackSize: unpackSize,
        sink: sink,
      );
      return;
    }

    if (_isLzma2(id)) {
      SevenZipLzma2Decoder.decode(
        input: packedData,
        properties: coder.properties,
        unpackSize: unpackSize,
        sink: sink,
      );
      return;
    }

    if (_isDeflate(id)) {
      SevenZipDeflateDecoder.decode(
        input: packedData,
        sink: sink,
      );
      return;
    }

    if (_isDelta(id) || _isBcjX86(id)) {
      final filterSink = _wrapFilterSink(coder, sink);
      final len = packedData.length < unpackSize ? packedData.length : unpackSize;
      filterSink.writeBytes(packedData, 0, len);
      filterSink.finish();
      return;
    }

    // TODO(future): Implement BZip2 (0x04 0x02 0x02), PPMd (0x03 0x04 0x01),
    // BCJ2 (0x03 0x03 0x01 0x1B), and 7zAES encryption (0x06 0xF1 0x07 0x01).
    throw SevenZipException(
      'Unsupported 7z compression method: ${coder.displayName}',
    );
  }

  static bool _isCopy(Uint8List id) => id.length == 1 && id[0] == 0x00;
  static bool _isDelta(Uint8List id) => id.length == 1 && id[0] == 0x03;
  static bool _isLzma2(Uint8List id) => id.length == 1 && id[0] == 0x21;
  static bool _isLzma(Uint8List id) =>
      id.length == 3 && id[0] == 0x03 && id[1] == 0x01 && id[2] == 0x01;
  static bool _isDeflate(Uint8List id) =>
      id.length == 3 && id[0] == 0x04 && id[1] == 0x01 && id[2] == 0x08;
  static bool _isBcjX86(Uint8List id) =>
      id.length == 4 &&
      id[0] == 0x03 &&
      id[1] == 0x03 &&
      id[2] == 0x01 &&
      id[3] == 0x03;
}

