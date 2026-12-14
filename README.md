# another_7zip

A pure Dart library for reading and extracting 7-Zip (`.7z`, `.cb7`) archives in a random-access fashion without extracting the entire archive.

## Features

- Pure Dart with zero external compression dependencies (`meta` and `universal_io` only).
- Random-access header parsing (reads only the 7z signature and end header to list entries).
- Single-file extraction:
  - **Non-solid archives:** seeks directly to the entry's compressed block and decodes only that file.
  - **Solid archives:** seeks directly to the containing block, streams past preceding files without buffering them, extracts the target file, and stops immediately.
- Supported codecs & filters: Copy (Store), LZMA, LZMA2, Deflate, Delta, BCJ (x86), plus LZMA-encoded metadata headers.

## Usage

```dart
import 'package:another_7zip/seven_zip_reader.dart';

Future<void> main() async {
  final archive = await SevenZipArchiveReader.open('path/to/archive.7z');
  final entries = await archive.getArchiveEntries();

  final target = await archive.findEntry(name: 'folder/image.jpg');
  final bytes = await archive.extractEntry(entry: target);
}
```

