import 'dart:typed_data';

import '../domain/extraction_domain_seven_zip_exception.dart';
import 'seven_zip_byte_reader.dart';
import 'seven_zip_crc32.dart';
import 'seven_zip_header_models.dart';

/// 7-Zip property IDs as defined in the official 7zFormat specification.
abstract class SevenZipPropertyId {
  static const int kEnd = 0x00;
  static const int kHeader = 0x01;
  static const int kArchiveProperties = 0x02;
  static const int kAdditionalStreamsInfo = 0x03;
  static const int kMainStreamsInfo = 0x04;
  static const int kFilesInfo = 0x05;
  static const int kPackInfo = 0x06;
  static const int kUnPackInfo = 0x07;
  static const int kSubStreamsInfo = 0x08;
  static const int kSize = 0x09;
  static const int kCrc = 0x0A;
  static const int kFolder = 0x0B;
  static const int kCodersUnPackSize = 0x0C;
  static const int kNumUnPackStream = 0x0D;
  static const int kEmptyStream = 0x0E;
  static const int kEmptyFile = 0x0F;
  static const int kAnti = 0x10;
  static const int kName = 0x11;
  static const int kCTime = 0x12;
  static const int kATime = 0x13;
  static const int kMTime = 0x14;
  static const int kWinAttributes = 0x15;
  static const int kComment = 0x16;
  static const int kEncodedHeader = 0x17;
  static const int kStartPos = 0x18;
  static const int kDummy = 0x19;
}

/// Parses 7-Zip Signature Headers, `StreamsInfo`, `EncodedHeader`, and `Header` structures.
class SevenZipHeaderParser {
  /// The 6-byte magic signature at the beginning of every `.7z` archive.
  static const List<int> kSignature = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C];

  /// Parses and validates the 32-byte Signature Header.
  static SevenZipSignatureHeader parseSignatureHeader(Uint8List bytes) {
    if (bytes.length < 32) {
      throw SevenZipException(
        'File is too short to be a valid 7-Zip archive (${bytes.length} bytes)',
      );
    }

    for (var i = 0; i < kSignature.length; i++) {
      if (bytes[i] != kSignature[i]) {
        throw SevenZipException('Invalid 7-Zip file signature');
      }
    }

    final reader = SevenZipByteReader(bytes);
    reader.skip(6);
    final majorVersion = reader.readUint8();
    final minorVersion = reader.readUint8();
    final startHeaderCrc = reader.readUint32Le();

    // Verify CRC32 over bytes 12..31 (NextHeaderOffset, NextHeaderSize, NextHeaderCRC).
    final computedStartCrc = SevenZipCrc32.compute(bytes, 12, 20);
    if (computedStartCrc != startHeaderCrc) {
      throw SevenZipException(
        '7-Zip StartHeader CRC mismatch: expected 0x${startHeaderCrc.toRadixString(16)}, '
        'got 0x${computedStartCrc.toRadixString(16)}',
      );
    }

    final nextHeaderOffset = reader.readUint64Le();
    final nextHeaderSize = reader.readUint64Le();
    final nextHeaderCrc = reader.readUint32Le();

    return SevenZipSignatureHeader(
      majorVersion: majorVersion,
      minorVersion: minorVersion,
      nextHeaderOffset: nextHeaderOffset,
      nextHeaderSize: nextHeaderSize,
      nextHeaderCrc: nextHeaderCrc,
    );
  }

  /// Parses an uncompressed `kHeader` payload (starting right after the `kHeader` byte).
  static SevenZipHeader parseHeaderBody(SevenZipByteReader reader) {
    SevenZipStreamsInfo? mainStreamsInfo;
    List<SevenZipFileMeta> files = const [];

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      switch (propId) {
        case SevenZipPropertyId.kArchiveProperties:
          _skipArchiveProperties(reader);
        case SevenZipPropertyId.kAdditionalStreamsInfo:
          // Parse and discard additional streams info (rarely used).
          parseStreamsInfo(reader);
        case SevenZipPropertyId.kMainStreamsInfo:
          mainStreamsInfo = parseStreamsInfo(reader);
        case SevenZipPropertyId.kFilesInfo:
          files = _parseFilesInfo(reader);
        default:
          throw SevenZipException(
            'Unexpected property ID 0x${propId.toRadixString(16)} in 7z Header',
          );
      }
    }

    return SevenZipHeader(
      mainStreamsInfo: mainStreamsInfo,
      files: files,
    );
  }

  /// Parses a `StreamsInfo` block (`PackInfo`, `UnPackInfo`, `SubStreamsInfo`).
  static SevenZipStreamsInfo parseStreamsInfo(SevenZipByteReader reader) {
    SevenZipPackInfo? packInfo;
    List<SevenZipFolder> folders = const [];

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      switch (propId) {
        case SevenZipPropertyId.kPackInfo:
          packInfo = _parsePackInfo(reader);
        case SevenZipPropertyId.kUnPackInfo:
          folders = _parseUnPackInfo(reader);
        case SevenZipPropertyId.kSubStreamsInfo:
          _parseSubStreamsInfo(reader, folders);
        default:
          throw SevenZipException(
            'Unexpected property ID 0x${propId.toRadixString(16)} in 7z StreamsInfo',
          );
      }
    }

    // Bind PackInfo offsets and packed sizes to each folder.
    if (packInfo != null && folders.isNotEmpty) {
      var currentOffset = 32 + packInfo.packPos;
      var packIdx = 0;
      for (final folder in folders) {
        final numPacked = folder.packedStreamIndices.length;
        folder.dataOffset = currentOffset;
        final folderPackSizes = <int>[];
        for (var i = 0; i < numPacked; i++) {
          if (packIdx >= packInfo.packSizes.length) {
            throw SevenZipException(
              '7z PackInfo has fewer packed streams than folders require',
            );
          }
          final pSize = packInfo.packSizes[packIdx++];
          folderPackSizes.add(pSize);
          currentOffset += pSize;
        }
        folder.packSizes = folderPackSizes;
      }
    }

    // Ensure every folder has default substream sizes/CRCs populated if SubStreamsInfo was omitted.
    for (final folder in folders) {
      if (folder.subStreamUnpackSizes.isEmpty && folder.numUnpackSubStreams == 1) {
        folder.subStreamUnpackSizes = [folder.finalUnpackSize];
        folder.subStreamCrcs = [folder.crc];
      }
    }

    return SevenZipStreamsInfo(
      packInfo: packInfo,
      folders: folders,
    );
  }

  static void _skipArchiveProperties(SevenZipByteReader reader) {
    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      final propSize = reader.readNumber();
      reader.skip(propSize);
    }
  }

  static SevenZipPackInfo _parsePackInfo(SevenZipByteReader reader) {
    final packPos = reader.readNumber();
    final numPackStreams = reader.readNumber();
    var packSizes = List<int>.filled(numPackStreams, 0);
    var crcs = List<int?>.filled(numPackStreams, null);

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      switch (propId) {
        case SevenZipPropertyId.kSize:
          packSizes = [
            for (var i = 0; i < numPackStreams; i++) reader.readNumber(),
          ];
        case SevenZipPropertyId.kCrc:
          crcs = _readDigests(reader, numPackStreams);
        default:
          throw SevenZipException(
            'Unexpected property ID 0x${propId.toRadixString(16)} in 7z PackInfo',
          );
      }
    }

    return SevenZipPackInfo(
      packPos: packPos,
      packSizes: packSizes,
      crcs: crcs,
    );
  }

  static List<SevenZipFolder> _parseUnPackInfo(SevenZipByteReader reader) {
    var folders = <SevenZipFolder>[];

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      switch (propId) {
        case SevenZipPropertyId.kFolder:
          final numFolders = reader.readNumber();
          final external = reader.readUint8();
          if (external != 0) {
            throw SevenZipException(
              'External folder definitions (external=$external) are not supported',
            );
          }
          folders = [
            for (var i = 0; i < numFolders; i++) _parseFolder(reader),
          ];
        case SevenZipPropertyId.kCodersUnPackSize:
          for (final folder in folders) {
            folder.unpackSizes = [
              for (var i = 0; i < folder.totalOutStreams; i++)
                reader.readNumber(),
            ];
          }
        case SevenZipPropertyId.kCrc:
          final crcs = _readDigests(reader, folders.length);
          for (var i = 0; i < folders.length; i++) {
            folders[i].crc = crcs[i];
          }
        default:
          throw SevenZipException(
            'Unexpected property ID 0x${propId.toRadixString(16)} in 7z UnPackInfo',
          );
      }
    }

    return folders;
  }

  static SevenZipFolder _parseFolder(SevenZipByteReader reader) {
    final numCoders = reader.readNumber();
    final coders = <SevenZipCoder>[];
    var totalInStreams = 0;
    var totalOutStreams = 0;

    for (var i = 0; i < numCoders; i++) {
      final flags = reader.readUint8();
      final idSize = flags & 0x0F;
      final isComplex = (flags & 0x10) != 0;
      final hasAttributes = (flags & 0x20) != 0;
      final hasMoreAlternativeMethods = (flags & 0x80) != 0;
      if (hasMoreAlternativeMethods) {
        throw SevenZipException(
          'Alternative coder methods in 7z folder are not supported',
        );
      }

      final codecId = Uint8List.fromList(reader.readBytes(idSize));
      var numInStreams = 1;
      var numOutStreams = 1;
      if (isComplex) {
        numInStreams = reader.readNumber();
        numOutStreams = reader.readNumber();
      }

      Uint8List properties = Uint8List(0);
      if (hasAttributes) {
        final propSize = reader.readNumber();
        properties = Uint8List.fromList(reader.readBytes(propSize));
      }

      totalInStreams += numInStreams;
      totalOutStreams += numOutStreams;

      coders.add(
        SevenZipCoder(
          codecId: codecId,
          numInStreams: numInStreams,
          numOutStreams: numOutStreams,
          properties: properties,
        ),
      );
    }

    final numBindPairs = totalOutStreams - 1;
    final bindPairs = <SevenZipBindPair>[];
    final boundInStreams = <int>{};
    for (var i = 0; i < numBindPairs; i++) {
      final inIndex = reader.readNumber();
      final outIndex = reader.readNumber();
      bindPairs.add(SevenZipBindPair(inIndex: inIndex, outIndex: outIndex));
      boundInStreams.add(inIndex);
    }

    final numPackedStreams = totalInStreams - numBindPairs;
    final packedStreamIndices = <int>[];
    if (numPackedStreams == 1) {
      for (var i = 0; i < totalInStreams; i++) {
        if (!boundInStreams.contains(i)) {
          packedStreamIndices.add(i);
          break;
        }
      }
    } else {
      for (var i = 0; i < numPackedStreams; i++) {
        packedStreamIndices.add(reader.readNumber());
      }
    }

    return SevenZipFolder(
      coders: coders,
      bindPairs: bindPairs,
      packedStreamIndices: packedStreamIndices,
      totalInStreams: totalInStreams,
      totalOutStreams: totalOutStreams,
    );
  }

  static void _parseSubStreamsInfo(
    SevenZipByteReader reader,
    List<SevenZipFolder> folders,
  ) {
    for (final folder in folders) {
      folder.numUnpackSubStreams = 1;
    }

    var hasExplicitSizes = false;
    var hasExplicitCrcs = false;
    List<int?> explicitCrcs = const [];

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      switch (propId) {
        case SevenZipPropertyId.kNumUnPackStream:
          for (final folder in folders) {
            folder.numUnpackSubStreams = reader.readNumber();
          }
        case SevenZipPropertyId.kSize:
          hasExplicitSizes = true;
          for (final folder in folders) {
            final count = folder.numUnpackSubStreams;
            if (count == 0) {
              folder.subStreamUnpackSizes = const [];
              continue;
            }
            final sizes = <int>[];
            var sum = 0;
            for (var i = 0; i < count - 1; i++) {
              final s = reader.readNumber();
              sizes.add(s);
              sum += s;
            }
            final remaining = folder.finalUnpackSize - sum;
            if (remaining < 0) {
              throw SevenZipException(
                'Invalid substream sizes in 7z folder: sum ($sum) exceeds folder unpack size (${folder.finalUnpackSize})',
              );
            }
            sizes.add(remaining);
            folder.subStreamUnpackSizes = sizes;
          }
        case SevenZipPropertyId.kCrc:
          hasExplicitCrcs = true;
          var numDigests = 0;
          for (final folder in folders) {
            if (folder.numUnpackSubStreams != 1 || folder.crc == null) {
              numDigests += folder.numUnpackSubStreams;
            }
          }
          explicitCrcs = _readDigests(reader, numDigests);
        default:
          throw SevenZipException(
            'Unexpected property ID 0x${propId.toRadixString(16)} in 7z SubStreamsInfo',
          );
      }
    }

    // Fill default sizes if kSize was omitted (e.g., all folders have 1 substream).
    if (!hasExplicitSizes) {
      for (final folder in folders) {
        if (folder.numUnpackSubStreams == 0) {
          folder.subStreamUnpackSizes = const [];
        } else if (folder.numUnpackSubStreams == 1) {
          folder.subStreamUnpackSizes = [folder.finalUnpackSize];
        } else {
          throw SevenZipException(
            'Missing kSize in SubStreamsInfo for multi-stream solid folder',
          );
        }
      }
    }

    // Assign CRCs to substreams according to the 7z spec.
    var crcCursor = 0;
    for (final folder in folders) {
      if (folder.numUnpackSubStreams == 1 && folder.crc != null) {
        folder.subStreamCrcs = [folder.crc];
      } else if (hasExplicitCrcs) {
        final list = <int?>[];
        for (var i = 0; i < folder.numUnpackSubStreams; i++) {
          list.add(
            crcCursor < explicitCrcs.length ? explicitCrcs[crcCursor++] : null,
          );
        }
        folder.subStreamCrcs = list;
      } else {
        folder.subStreamCrcs = List<int?>.filled(
          folder.numUnpackSubStreams,
          null,
        );
      }
    }
  }

  static List<int?> _readDigests(SevenZipByteReader reader, int count) {
    final defined = reader.readAllOrDefined(count);
    final digests = List<int?>.filled(count, null);
    for (var i = 0; i < count; i++) {
      if (defined[i]) {
        digests[i] = reader.readUint32Le();
      }
    }
    return digests;
  }

  static List<SevenZipFileMeta> _parseFilesInfo(SevenZipByteReader reader) {
    final numFiles = reader.readNumber();
    var emptyStreams = List<bool>.filled(numFiles, false);
    List<bool>? emptyFiles;
    List<bool>? antiItems;
    var names = List<String>.filled(numFiles, '');
    List<int?>? winAttributes;

    while (!reader.isAtEnd) {
      final propId = reader.readUint8();
      if (propId == SevenZipPropertyId.kEnd) {
        break;
      }
      final propSize = reader.readNumber();
      final propEnd = reader.offset + propSize;

      switch (propId) {
        case SevenZipPropertyId.kEmptyStream:
          emptyStreams = reader.readBitVector(numFiles);
        case SevenZipPropertyId.kEmptyFile:
          final numEmpty = emptyStreams.where((e) => e).length;
          emptyFiles = reader.readBitVector(numEmpty);
        case SevenZipPropertyId.kAnti:
          final numEmpty = emptyStreams.where((e) => e).length;
          antiItems = reader.readBitVector(numEmpty);
        case SevenZipPropertyId.kName:
          final external = reader.readUint8();
          if (external != 0) {
            throw SevenZipException(
              'External file names stream in 7z header is not supported',
            );
          }
          names = [
            for (var i = 0; i < numFiles; i++) reader.readUtf16LeString(),
          ];
        case SevenZipPropertyId.kWinAttributes:
          final defined = reader.readAllOrDefined(numFiles);
          final external = reader.readUint8();
          if (external != 0) {
            throw SevenZipException(
              'External Windows attributes stream in 7z header is not supported',
            );
          }
          winAttributes = List<int?>.filled(numFiles, null);
          for (var i = 0; i < numFiles; i++) {
            if (defined[i]) {
              winAttributes[i] = reader.readUint32Le();
            }
          }
        case SevenZipPropertyId.kCTime:
        case SevenZipPropertyId.kATime:
        case SevenZipPropertyId.kMTime:
        case SevenZipPropertyId.kStartPos:
        case SevenZipPropertyId.kComment:
        case SevenZipPropertyId.kDummy:
          reader.skip(propSize);
        default:
          // Unknown optional file property: safely skip propSize bytes.
          reader.skip(propSize);
      }

      if (reader.offset != propEnd) {
        // Align to propEnd in case a property had trailing padding.
        final diff = propEnd - reader.offset;
        if (diff > 0) {
          reader.skip(diff);
        }
      }
    }

    final files = <SevenZipFileMeta>[];
    var emptyIdx = 0;
    for (var i = 0; i < numFiles; i++) {
      final hasStream = !emptyStreams[i];
      var isEmptyFile = false;
      var isAnti = false;
      if (!hasStream) {
        if (emptyFiles != null && emptyIdx < emptyFiles.length) {
          isEmptyFile = emptyFiles[emptyIdx];
        }
        if (antiItems != null && emptyIdx < antiItems.length) {
          isAnti = antiItems[emptyIdx];
        }
        emptyIdx++;
      }
      files.add(
        SevenZipFileMeta(
          name: names[i],
          hasStream: hasStream,
          isEmptyFile: isEmptyFile,
          isAnti: isAnti,
          winAttributes: winAttributes?[i],
        ),
      );
    }

    return files;
  }
}

