import 'dart:typed_data';
import 'package:universal_io/io.dart';

import '../domain/extraction_domain_seven_zip_archive_entry.dart';
import '../domain/extraction_domain_seven_zip_exception.dart';
import '../domain/extraction_domain_seven_zip_file.dart';
import 'codecs/seven_zip_byte_sink.dart';
import 'codecs/seven_zip_codec_pipeline.dart';
import 'seven_zip_byte_reader.dart';
import 'seven_zip_crc32.dart';
import 'seven_zip_header_models.dart';
import 'seven_zip_header_parser.dart';

/// Concrete infrastructure implementation of the [SevenZipFile] interface.
///
/// Parses the 7-Zip signature header and end header (including LZMA-encoded
/// headers) in a random-access manner using [RandomAccessFile], and extracts
/// individual entries without decompressing the entire archive.
class SevenZipFileImpl implements SevenZipFile {
  final File _file;
  final List<SevenZipArchiveEntry> _entries = [];
  List<SevenZipFolder> _folders = const [];

  SevenZipFileImpl._(this._file);

  /// Opens and parses the 7-Zip archive at [filePath].
  static Future<SevenZipFileImpl> open(String filePath) {
    return openFile(File(filePath));
  }

  /// Opens and parses the 7-Zip archive at the specified [file].
  static Future<SevenZipFileImpl> openFile(File file) async {
    try {
      final sevenZipFile = SevenZipFileImpl._(file);
      await sevenZipFile._parse();
      return sevenZipFile;
    } catch (e) {
      if (e is SevenZipException) {
        rethrow;
      }
      throw SevenZipException('Failed to open 7-Zip archive: ${file.path}', e);
    }
  }

  /// Opens and parses the 7-Zip archive at the specified [uri].
  static Future<SevenZipFileImpl> openUri(Uri uri) async {
    try {
      return await openFile(File.fromUri(uri));
    } catch (e) {
      if (e is SevenZipException) {
        rethrow;
      }
      throw SevenZipException('Failed to open 7-Zip URI: $uri', e);
    }
  }

  Future<void> _parse() async {
    if (!await _file.exists()) {
      throw SevenZipException('7-Zip file does not exist: ${_file.path}');
    }

    final raf = await _file.open(mode: FileMode.read);
    try {
      final fileLength = await raf.length();
      if (fileLength < 32) {
        throw SevenZipException(
          'File is too short to be a valid 7-Zip archive ($fileLength bytes)',
        );
      }

      // 1. Read and validate the 32-byte Signature Header at offset 0.
      final sigBytes = await _readExact(raf, 0, 32);
      final sigHeader = SevenZipHeaderParser.parseSignatureHeader(sigBytes);

      if (sigHeader.nextHeaderSize == 0) {
        // Valid empty 7z archive.
        return;
      }

      final endHeaderOffset = sigHeader.absoluteNextHeaderOffset;
      final endHeaderSize = sigHeader.nextHeaderSize;
      if (endHeaderOffset < 32 || endHeaderOffset + endHeaderSize > fileLength) {
        throw SevenZipException(
          '7-Zip End Header out of bounds '
          '(offset=$endHeaderOffset, size=$endHeaderSize, fileLength=$fileLength)',
        );
      }

      // 2. Seek directly to the End Header and verify its CRC32.
      final endHeaderBytes = await _readExact(raf, endHeaderOffset, endHeaderSize);
      final computedNextCrc = SevenZipCrc32.compute(endHeaderBytes);
      if (computedNextCrc != sigHeader.nextHeaderCrc) {
        throw SevenZipException(
          '7-Zip End Header CRC mismatch: '
          'expected 0x${sigHeader.nextHeaderCrc.toRadixString(16)}, '
          'got 0x${computedNextCrc.toRadixString(16)}',
        );
      }

      // 3. Parse Header (decompressing kEncodedHeader if needed).
      final header = await _decodeAndParseHeader(raf, endHeaderBytes);
      _buildEntries(header);
    } finally {
      await raf.close();
    }
  }

  Future<SevenZipHeader> _decodeAndParseHeader(
    RandomAccessFile raf,
    Uint8List headerBytes, {
    int depth = 0,
  }) async {
    if (depth > 4) {
      throw SevenZipException('Exceeded maximum nested EncodedHeader depth');
    }

    final reader = SevenZipByteReader(headerBytes);
    final propId = reader.readUint8();

    if (propId == SevenZipPropertyId.kHeader) {
      return SevenZipHeaderParser.parseHeaderBody(reader);
    }

    if (propId == SevenZipPropertyId.kEncodedHeader) {
      final streamsInfo = SevenZipHeaderParser.parseStreamsInfo(reader);
      if (streamsInfo.folders.isEmpty) {
        throw SevenZipException('7-Zip EncodedHeader contains no folders');
      }
      if (streamsInfo.folders.length != 1) {
        throw SevenZipException(
          '7-Zip EncodedHeader with multiple folders (${streamsInfo.folders.length}) is not supported',
        );
      }

      final folder = streamsInfo.folders.first;
      final packedData = await _readExact(
        raf,
        folder.dataOffset,
        folder.totalPackedSize,
      );
      final unpackSize = folder.finalUnpackSize;
      final sink = SliceCollectorSink(skipBytes: 0, collectLength: unpackSize);

      SevenZipCodecPipeline.decodeFolder(
        folder: folder,
        packedData: packedData,
        sink: sink,
      );

      if (!sink.isDone) {
        throw SevenZipException(
          'Failed to fully decompress 7-Zip EncodedHeader '
          '(decoded ${sink.bytesWritten} of $unpackSize bytes)',
        );
      }

      if (folder.crc != null) {
        final computedCrc = SevenZipCrc32.compute(sink.output);
        if (computedCrc != folder.crc) {
          throw SevenZipException(
            '7-Zip EncodedHeader unpacked CRC mismatch: '
            'expected 0x${folder.crc!.toRadixString(16)}, '
            'got 0x${computedCrc.toRadixString(16)}',
          );
        }
      }

      return _decodeAndParseHeader(raf, sink.output, depth: depth + 1);
    }

    throw SevenZipException(
      'Unexpected 7-Zip End Header property ID: 0x${propId.toRadixString(16)}',
    );
  }

  void _buildEntries(SevenZipHeader header) {
    _folders = header.mainStreamsInfo?.folders ?? const [];
    _entries.clear();

    var folderIdx = 0;
    var subStreamIdx = 0;
    var offsetInFolder = 0;

    for (final fileMeta in header.files) {
      if (!fileMeta.hasStream) {
        _entries.add(
          SevenZipArchiveEntry(
            name: fileMeta.name,
            size: 0,
            isDirectory: fileMeta.isDirectory,
            dataOffset: 0,
            packedSize: 0,
            compressionMethod: 'None',
            crc: null,
            folderIndex: null,
            offsetInFolder: 0,
            isSolid: false,
          ),
        );
        continue;
      }

      while (folderIdx < _folders.length &&
          _folders[folderIdx].numUnpackSubStreams == 0) {
        folderIdx++;
      }
      if (folderIdx >= _folders.length) {
        throw SevenZipException(
          '7-Zip header has more file streams than folder substreams',
        );
      }

      final folder = _folders[folderIdx];
      final entrySize = folder.subStreamUnpackSizes[subStreamIdx];
      final entryCrc = subStreamIdx < folder.subStreamCrcs.length
          ? folder.subStreamCrcs[subStreamIdx]
          : null;

      _entries.add(
        SevenZipArchiveEntry(
          name: fileMeta.name,
          size: entrySize,
          isDirectory: false,
          dataOffset: folder.dataOffset,
          packedSize: folder.totalPackedSize,
          compressionMethod: folder.methodDisplayName,
          crc: entryCrc,
          folderIndex: folderIdx,
          offsetInFolder: offsetInFolder,
          isSolid: folder.numUnpackSubStreams > 1,
        ),
      );

      offsetInFolder += entrySize;
      subStreamIdx++;
      if (subStreamIdx >= folder.numUnpackSubStreams) {
        folderIdx++;
        subStreamIdx = 0;
        offsetInFolder = 0;
      }
    }
  }

  Future<Uint8List> _readExact(
    RandomAccessFile raf,
    int offset,
    int length,
  ) async {
    if (length == 0) {
      return Uint8List(0);
    }
    await raf.setPosition(offset);
    final bytes = await raf.read(length);
    if (bytes.length != length) {
      throw SevenZipException(
        'Unexpected EOF while reading 7-Zip archive at offset $offset '
        '(expected $length bytes, got ${bytes.length})',
      );
    }
    return bytes;
  }

  @override
  Future<List<SevenZipArchiveEntry>> getArchiveEntries() async {
    return List.unmodifiable(_entries);
  }

  @override
  Future<SevenZipArchiveEntry> findEntry({required String name}) async {
    for (final entry in _entries) {
      if (entry.name == name) {
        return entry;
      }
    }
    throw SevenZipException('Entry not found in 7-Zip archive: $name');
  }

  @override
  Future<List<int>> extractEntry({required SevenZipArchiveEntry entry}) async {
    if (entry.isDirectory) {
      throw SevenZipException(
        'Cannot extract a directory entry: ${entry.name}',
      );
    }

    if (entry.size == 0 || entry.folderIndex == null) {
      return Uint8List(0);
    }

    final folderIndex = entry.folderIndex!;
    if (folderIndex < 0 || folderIndex >= _folders.length) {
      throw SevenZipException(
        'Invalid folder index $folderIndex for entry: ${entry.name}',
      );
    }

    final folder = _folders[folderIndex];
    final raf = await _file.open(mode: FileMode.read);
    late final Uint8List packedData;
    try {
      packedData = await _readExact(
        raf,
        folder.dataOffset,
        folder.totalPackedSize,
      );
    } finally {
      await raf.close();
    }

    final sink = SliceCollectorSink(
      skipBytes: entry.offsetInFolder,
      collectLength: entry.size,
    );

    SevenZipCodecPipeline.decodeFolder(
      folder: folder,
      packedData: packedData,
      sink: sink,
    );

    if (!sink.isDone) {
      throw SevenZipException(
        'Failed to extract complete entry "${entry.name}" '
        '(decoded ${sink.bytesWritten} bytes, needed up to ${entry.offsetInFolder + entry.size})',
      );
    }

    final result = sink.output;
    if (entry.crc != null) {
      final computedCrc = SevenZipCrc32.compute(result);
      if (computedCrc != entry.crc) {
        throw SevenZipException(
          'CRC32 mismatch extracting "${entry.name}": '
          'expected 0x${entry.crc!.toRadixString(16)}, '
          'got 0x${computedCrc.toRadixString(16)}',
        );
      }
    }

    return result;
  }
}

