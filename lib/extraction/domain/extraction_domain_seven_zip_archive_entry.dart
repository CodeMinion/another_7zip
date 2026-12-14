/// Represents a file or directory entry inside a 7-Zip (`.7z`) archive.
///
/// This class acts as a domain entity used in the [SevenZipFile] facade
/// interface to represent individual archive entries.
class SevenZipArchiveEntry {
  /// The name (relative path) of the entry in the archive.
  final String name;

  /// The unpacked size of the entry in bytes.
  final int size;

  /// Whether this entry represents a directory.
  final bool isDirectory;

  /// The byte offset in the `.7z` archive where the containing folder's
  /// compressed data begins (`0` for empty files and directories).
  final int dataOffset;

  /// The compressed (packed) size in bytes of the containing folder
  /// (`0` for empty files and directories).
  ///
  /// For solid archives, this is the packed size of the shared solid block.
  final int packedSize;

  /// Human-readable name of the compression method / filter pipeline used
  /// for this entry (e.g., `'Copy'`, `'LZMA'`, `'LZMA2'`, `'LZMA2+BCJ'`).
  final String compressionMethod;

  /// The CRC32 checksum of the unpacked file data, if present in the archive header.
  final int? crc;

  /// The index of the 7z folder (compressed block) containing this entry,
  /// or `null` for empty files and directories.
  final int? folderIndex;

  /// The byte offset of this entry within its containing folder's unpacked stream.
  ///
  /// Always `0` for non-solid entries or the first entry in a solid block.
  final int offsetInFolder;

  /// Whether this entry shares its compressed folder with other entries (solid block).
  final bool isSolid;

  /// Creates a new [SevenZipArchiveEntry].
  const SevenZipArchiveEntry({
    required this.name,
    required this.size,
    required this.isDirectory,
    required this.dataOffset,
    required this.packedSize,
    required this.compressionMethod,
    this.crc,
    this.folderIndex,
    this.offsetInFolder = 0,
    this.isSolid = false,
  });

  @override
  String toString() {
    return 'SevenZipArchiveEntry(name: $name, size: $size, isDirectory: $isDirectory, method: $compressionMethod, isSolid: $isSolid)';
  }
}

