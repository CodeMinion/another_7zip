import 'extraction_domain_seven_zip_archive_entry.dart';

/// An abstract interface representing an opened 7-Zip (`.7z`) archive file.
///
/// This interface implements the **Facade** design pattern, providing a simplified
/// and unified interface for retrieving entries and extracting individual file
/// content without exposing the caller to the low-level 7z binary container
/// and codec pipeline details.
abstract class SevenZipFile {
  /// Returns a list of all entries present in the 7-Zip archive.
  Future<List<SevenZipArchiveEntry>> getArchiveEntries();

  /// Extracts the content of the specified [entry] from the 7-Zip archive.
  ///
  /// For non-solid archives, seeks directly to the entry's compressed block and
  /// decompresses only that file. For solid archives, seeks directly to the
  /// containing block, streams past preceding files without buffering them,
  /// captures the target file, and stops immediately.
  ///
  /// Returns a list of bytes representing the unpacked content of the entry.
  /// Throws a [SevenZipException] if extraction fails, CRC verification fails,
  /// or the entry uses an unsupported compression method.
  Future<List<int>> extractEntry({required SevenZipArchiveEntry entry});

  // TODO(future): Add `Stream<List<int>> extractEntryStream({required SevenZipArchiveEntry entry})`
  // to support streaming extraction of very large files without buffering the full unpacked
  // file in memory.

  /// Finds an archive entry by its exact name.
  ///
  /// Returns a [SevenZipArchiveEntry] if the entry is found.
  /// Throws a [SevenZipException] if no entry matches the specified [name].
  Future<SevenZipArchiveEntry> findEntry({required String name});
}

