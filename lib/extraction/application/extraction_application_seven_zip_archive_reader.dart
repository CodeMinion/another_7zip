import 'package:universal_io/io.dart';

import '../domain/extraction_domain_seven_zip_file.dart';
import '../infrastructure/extraction_infrastructure_seven_zip_file_impl.dart';

/// The entry-point class for accessing 7-Zip (`.7z`) archives.
///
/// This class implements the **Factory Method** design pattern, providing static
/// methods to open a 7-Zip archive and return a [SevenZipFile] instance.
class SevenZipArchiveReader {
  /// Opens the 7-Zip archive at the specified [filePath].
  ///
  /// Returns a [SevenZipFile] instance that can be used to read and extract files.
  /// Throws a [SevenZipException] if the file cannot be opened, has an invalid
  /// signature, or fails header parsing.
  static Future<SevenZipFile> open(String filePath) {
    return SevenZipFileImpl.open(filePath);
  }

  /// Opens the 7-Zip archive from the specified universal_io [file].
  ///
  /// Returns a [SevenZipFile] instance that can be used to read and extract files.
  /// Throws a [SevenZipException] if the file cannot be opened, has an invalid
  /// signature, or fails header parsing.
  static Future<SevenZipFile> openFile({required File file}) {
    return SevenZipFileImpl.openFile(file);
  }

  /// Opens the 7-Zip archive from the specified universal_io [uri].
  ///
  /// Returns a [SevenZipFile] instance that can be used to read and extract files.
  /// Throws a [SevenZipException] if the URI cannot be opened, has an invalid
  /// signature, or fails header parsing.
  static Future<SevenZipFile> openUri({required Uri uri}) {
    return SevenZipFileImpl.openUri(uri);
  }
}

