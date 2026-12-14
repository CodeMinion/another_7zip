import 'dart:typed_data';

/// Parsed 32-byte 7-Zip Signature Header located at offset 0 of every `.7z` file.
class SevenZipSignatureHeader {
  /// Major format version (expected `0`).
  final int majorVersion;

  /// Minor format version.
  final int minorVersion;

  /// Byte offset of the End Header relative to the end of the 32-byte Signature Header.
  final int nextHeaderOffset;

  /// Byte size of the End Header.
  final int nextHeaderSize;

  /// Expected CRC32 of the End Header bytes.
  final int nextHeaderCrc;

  const SevenZipSignatureHeader({
    required this.majorVersion,
    required this.minorVersion,
    required this.nextHeaderOffset,
    required this.nextHeaderSize,
    required this.nextHeaderCrc,
  });

  /// Absolute byte offset of the End Header in the `.7z` file.
  int get absoluteNextHeaderOffset => 32 + nextHeaderOffset;
}

/// A single coder (compression codec or filter) inside a 7-Zip [SevenZipFolder].
class SevenZipCoder {
  /// Raw codec ID bytes (e.g., `[0x00]` for Copy, `[0x03, 0x01, 0x01]` for LZMA, `[0x21]` for LZMA2).
  final Uint8List codecId;

  /// Number of input streams consumed by this coder.
  final int numInStreams;

  /// Number of output streams produced by this coder.
  final int numOutStreams;

  /// Optional codec-specific properties bytes.
  final Uint8List properties;

  const SevenZipCoder({
    required this.codecId,
    required this.numInStreams,
    required this.numOutStreams,
    required this.properties,
  });

  /// Returns a human-readable codec name for diagnostics and entry metadata.
  String get displayName {
    if (codecId.length == 1) {
      switch (codecId[0]) {
        case 0x00:
          return 'Copy';
        case 0x03:
          return 'Delta';
        case 0x21:
          return 'LZMA2';
      }
    } else if (codecId.length == 3) {
      if (codecId[0] == 0x03 && codecId[1] == 0x01 && codecId[2] == 0x01) {
        return 'LZMA';
      }
      if (codecId[0] == 0x04 && codecId[1] == 0x01 && codecId[2] == 0x08) {
        return 'Deflate';
      }
      if (codecId[0] == 0x04 && codecId[1] == 0x02 && codecId[2] == 0x02) {
        return 'BZip2';
      }
      if (codecId[0] == 0x03 && codecId[1] == 0x04 && codecId[2] == 0x01) {
        return 'PPMd';
      }
    } else if (codecId.length == 4) {
      if (codecId[0] == 0x03 &&
          codecId[1] == 0x03 &&
          codecId[2] == 0x01 &&
          codecId[3] == 0x03) {
        return 'BCJ';
      }
      if (codecId[0] == 0x03 &&
          codecId[1] == 0x03 &&
          codecId[2] == 0x01 &&
          codecId[3] == 0x1B) {
        return 'BCJ2';
      }
      if (codecId[0] == 0x06 &&
          codecId[1] == 0xF1 &&
          codecId[2] == 0x07 &&
          codecId[3] == 0x01) {
        return '7zAES';
      }
    }
    return codecId
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(':');
  }
}

/// Connects one coder's output stream to another coder's input stream within a folder.
class SevenZipBindPair {
  final int inIndex;
  final int outIndex;

  const SevenZipBindPair({required this.inIndex, required this.outIndex});
}

/// Represents a 7-Zip Folder (a single independently compressed block / solid unit).
class SevenZipFolder {
  final List<SevenZipCoder> coders;
  final List<SevenZipBindPair> bindPairs;
  final List<int> packedStreamIndices;
  final int totalInStreams;
  final int totalOutStreams;

  /// Unpack sizes for each output stream of the coders in this folder.
  List<int> unpackSizes = const [];

  /// Optional folder-level CRC32.
  int? crc;

  /// Number of file substreams packed into this folder (1 = non-solid, >1 = solid).
  int numUnpackSubStreams = 1;

  /// Unpack size of each file substream in this folder.
  List<int> subStreamUnpackSizes = const [];

  /// Optional CRC32 of each file substream in this folder.
  List<int?> subStreamCrcs = const [];

  /// Absolute file offset of the first packed stream belonging to this folder.
  int dataOffset = 0;

  /// Packed stream sizes belonging to this folder (usually length 1).
  List<int> packSizes = const [];

  SevenZipFolder({
    required this.coders,
    required this.bindPairs,
    required this.packedStreamIndices,
    required this.totalInStreams,
    required this.totalOutStreams,
  });

  /// Finds the index of the final (unbound) output stream of this folder.
  int get finalOutStreamIndex {
    final boundOut = <int>{for (final bp in bindPairs) bp.outIndex};
    for (var i = 0; i < totalOutStreams; i++) {
      if (!boundOut.contains(i)) {
        return i;
      }
    }
    return totalOutStreams - 1;
  }

  /// Total unpacked size of the folder's final output stream.
  int get finalUnpackSize {
    if (unpackSizes.isEmpty) return 0;
    return unpackSizes[finalOutStreamIndex];
  }

  /// Total packed size across all packed input streams of this folder.
  int get totalPackedSize {
    var total = 0;
    for (final s in packSizes) {
      total += s;
    }
    return total;
  }

  /// Returns a combined display name for the coder pipeline (e.g. `'LZMA2+BCJ'`).
  String get methodDisplayName {
    if (coders.isEmpty) return 'None';
    return coders.map((c) => c.displayName).join('+');
  }
}

/// Parsed `PackInfo` section describing packed stream positions and sizes.
class SevenZipPackInfo {
  /// Offset relative to the end of the 32-byte signature header.
  final int packPos;
  final List<int> packSizes;
  final List<int?> crcs;

  const SevenZipPackInfo({
    required this.packPos,
    required this.packSizes,
    required this.crcs,
  });
}

/// Parsed `StreamsInfo` section (`PackInfo` + `UnPackInfo` + `SubStreamsInfo`).
class SevenZipStreamsInfo {
  final SevenZipPackInfo? packInfo;
  final List<SevenZipFolder> folders;

  const SevenZipStreamsInfo({
    required this.packInfo,
    required this.folders,
  });
}

/// Parsed file metadata entry from `FilesInfo`.
class SevenZipFileMeta {
  final String name;
  final bool hasStream;
  final bool isEmptyFile;
  final bool isAnti;
  final int? winAttributes;

  const SevenZipFileMeta({
    required this.name,
    required this.hasStream,
    required this.isEmptyFile,
    required this.isAnti,
    this.winAttributes,
  });

  bool get isDirectory {
    if (hasStream) return false;
    if (isEmptyFile) return false;
    if (isAnti) return false;
    // In 7z, an empty stream that is neither an empty file nor an anti-item is a directory.
    return true;
  }
}

/// Complete parsed 7-Zip archive header.
class SevenZipHeader {
  final SevenZipStreamsInfo? mainStreamsInfo;
  final List<SevenZipFileMeta> files;

  const SevenZipHeader({
    required this.mainStreamsInfo,
    required this.files,
  });
}

