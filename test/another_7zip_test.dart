import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:another_7zip/seven_zip_reader.dart';
import 'package:test/test.dart';
import 'package:universal_io/io.dart';

void main() {
  const sampleCb7Path =
      '/home/fhern/Projects/Other/another-7zip-workspace/reference/Teen Titans 003.cb7';

  group('Real-world .cb7 sample (Teen Titans 003.cb7)', () {
    test('lists entries and extracts individual pages from solid LZMA block',
        () async {
      final sampleFile = File(sampleCb7Path);
      if (!await sampleFile.exists()) {
        markTestSkipped('Sample .cb7 file not found at $sampleCb7Path');
        return;
      }

      final archive = await SevenZipArchiveReader.open(sampleCb7Path);
      final entries = await archive.getArchiveEntries();

      expect(entries.length, equals(4));

      final page0 = await archive.findEntry(
        name:
            'Teen Titans 003/Teen Titans (2003-2011) 003/7Z Teen Titans (2003-2011) 003-000.jpg',
      );
      final page1 = await archive.findEntry(
        name:
            'Teen Titans 003/Teen Titans (2003-2011) 003/7Z Teen Titans (2003-2011) 003-001.jpg',
      );

      expect(page0.isDirectory, isFalse);
      expect(page0.isSolid, isTrue);
      expect(page0.compressionMethod, equals('LZMA'));
      expect(page0.size, equals(1101402));
      expect(page0.crc, equals(0xD50E8B0E));
      expect(page0.offsetInFolder, equals(0));

      expect(page1.isDirectory, isFalse);
      expect(page1.isSolid, isTrue);
      expect(page1.compressionMethod, equals('LZMA'));
      expect(page1.size, equals(1421565));
      expect(page1.crc, equals(0xF90F9908));
      expect(page1.offsetInFolder, equals(1101402));

      // Extract page 0 only (stops early before page 1).
      final page0Bytes = await archive.extractEntry(entry: page0);
      expect(page0Bytes.length, equals(1101402));
      expect(page0Bytes.sublist(0, 3), equals([0xFF, 0xD8, 0xFF]));

      // Extract page 1 (streams past page 0 without buffering it, verifies CRC).
      final page1Bytes = await archive.extractEntry(entry: page1);
      expect(page1Bytes.length, equals(1421565));
      expect(page1Bytes.sublist(0, 3), equals([0xFF, 0xD8, 0xFF]));

      // Directory entries.
      final dirEntry = await archive.findEntry(name: 'Teen Titans 003');
      expect(dirEntry.isDirectory, isTrue);
      expect(
        () => archive.extractEntry(entry: dirEntry),
        throwsA(isA<SevenZipException>()),
      );
    });

    test('supports openFile and openUri factory methods', () async {
      final sampleFile = File(sampleCb7Path);
      if (!await sampleFile.exists()) {
        markTestSkipped('Sample .cb7 file not found at $sampleCb7Path');
        return;
      }

      final fromFile = await SevenZipArchiveReader.openFile(file: sampleFile);
      expect((await fromFile.getArchiveEntries()).length, equals(4));

      final fromUri = await SevenZipArchiveReader.openUri(uri: sampleFile.uri);
      expect((await fromUri.getArchiveEntries()).length, equals(4));
    });
  });

  group('Generated 7z codec & structure test matrix', () {
    late Directory tempDir;
    late Directory srcDir;
    late Map<String, Uint8List> expectedFiles;

    Future<String> create7z(String name, List<String> extraArgs) async {
      final outPath = '${tempDir.path}/$name';
      final result = await Process.run(
        '7z',
        ['a', ...extraArgs, outPath, '.'],
        workingDirectory: srcDir.path,
      );
      if (result.exitCode != 0) {
        fail('7z failed ($name): ${result.stdout}\n${result.stderr}');
      }
      return outPath;
    }

    setUpAll(() async {
      tempDir = await Directory.systemTemp.createTemp('another_7zip_test_');
      srcDir = Directory('${tempDir.path}/src');
      await srcDir.create(recursive: true);

      final rng = Random(42);

      // 1. Repetitive text file (highly compressible).
      final textData = Uint8List.fromList(
        utf8.encode(
          List.generate(
            400,
            (i) => 'Line $i: The quick brown fox jumps over the lazy dog.\n',
          ).join(),
        ),
      );

      // 2. Mixed compressible + incompressible random binary data (exercises LZMA2 uncompressed chunks).
      final mixedData = Uint8List(90000);
      for (var i = 0; i < 30000; i++) {
        mixedData[i] = i & 0xFF;
      }
      for (var i = 30000; i < 70000; i++) {
        mixedData[i] = rng.nextInt(256);
      }
      for (var i = 70000; i < 90000; i++) {
        mixedData[i] = (i ~/ 7) & 0xFF;
      }

      // 3. Synthetic x86-like machine code with CALL (0xE8) and JMP (0xE9) instructions for BCJ.
      final x86Data = Uint8List(40000);
      for (var i = 0; i < x86Data.length; i++) {
        x86Data[i] = 0x90; // NOP
      }
      for (var i = 16; i < x86Data.length - 16; i += 23) {
        x86Data[i] = (i % 2 == 0) ? 0xE8 : 0xE9;
        final target = (i * 17) & 0x00FFFFFF;
        x86Data[i + 1] = target & 0xFF;
        x86Data[i + 2] = (target >> 8) & 0xFF;
        x86Data[i + 3] = (target >> 16) & 0xFF;
        x86Data[i + 4] = (i % 3 == 0) ? 0xFF : 0x00;
      }

      // 4. Structured 4-byte channel waveform data for Delta:4 filter.
      final deltaData = Uint8List(32768);
      for (var i = 0; i < deltaData.length; i += 4) {
        final sample = (sin(i / 50.0) * 127 + 128).round() & 0xFF;
        deltaData[i] = sample;
        deltaData[i + 1] = (sample + 10) & 0xFF;
        deltaData[i + 2] = (255 - sample) & 0xFF;
        deltaData[i + 3] = (i >> 2) & 0xFF;
      }

      // 5. Empty file & nested Unicode filename.
      final emptyData = Uint8List(0);
      final unicodeData = Uint8List.fromList(
        utf8.encode('Hello café 日本語 🚀 — 7zip pure Dart!'),
      );

      expectedFiles = {
        'a_text.txt': textData,
        'b_mixed.bin': mixedData,
        'c_x86.bin': x86Data,
        'd_delta.raw': deltaData,
        'empty.txt': emptyData,
        'nested/café_日本語.txt': unicodeData,
      };

      for (final entry in expectedFiles.entries) {
        final file = File('${srcDir.path}/${entry.key}');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.value);
      }
    });

    tearDownAll(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<void> verifyAllEntries(
      String archivePath, {
      bool? expectSolidNonEmpty,
    }) async {
      final archive = await SevenZipArchiveReader.open(archivePath);
      final entries = await archive.getArchiveEntries();
      expect(entries, isNotEmpty);

      // Extract in reverse order to verify random-access & solid streaming independence.
      for (final expected in expectedFiles.entries.toList().reversed) {
        final entry = await archive.findEntry(name: expected.key);
        expect(entry.isDirectory, isFalse);
        expect(entry.size, equals(expected.value.length));
        if (expectSolidNonEmpty != null && expected.value.isNotEmpty) {
          expect(entry.isSolid, equals(expectSolidNonEmpty));
        }

        final extracted = await archive.extractEntry(entry: entry);
        expect(
          extracted,
          equals(expected.value),
          reason: 'Mismatch extracting ${expected.key} from $archivePath',
        );
      }
    }

    test('Copy (store) non-solid archive', () async {
      final path = await create7z('copy.7z', ['-mx=0', '-ms=off']);
      await verifyAllEntries(path, expectSolidNonEmpty: false);
    });

    test('LZMA non-solid archive with uncompressed header', () async {
      final path = await create7z(
        'lzma_nonsolid_plainhdr.7z',
        ['-m0=LZMA', '-ms=off', '-mhc=off'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: false);
    });

    test('LZMA solid archive with encoded header', () async {
      final path = await create7z(
        'lzma_solid_enchdr.7z',
        ['-m0=LZMA', '-ms=on', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: true);
    });

    test('LZMA2 non-solid archive', () async {
      final path = await create7z(
        'lzma2_nonsolid.7z',
        ['-m0=LZMA2', '-ms=off', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: false);
    });

    test('LZMA2 solid archive', () async {
      final path = await create7z(
        'lzma2_solid.7z',
        ['-m0=LZMA2', '-ms=on', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: true);
    });

    test('LZMA2 multi-block solid archive (-ms=2f)', () async {
      final path = await create7z(
        'lzma2_multiblock.7z',
        ['-m0=LZMA2', '-ms=2f', '-mhc=on'],
      );
      await verifyAllEntries(path);
    });

    test('Deflate non-solid archive', () async {
      final path = await create7z(
        'deflate_nonsolid.7z',
        ['-m0=Deflate', '-ms=off', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: false);
    });

    test('Deflate solid archive', () async {
      final path = await create7z(
        'deflate_solid.7z',
        ['-m0=Deflate', '-ms=on', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: true);
    });

    test('Delta:4 + LZMA2 chained filter archive', () async {
      final path = await create7z(
        'delta_lzma2.7z',
        ['-m0=Delta:4', '-m1=LZMA2', '-ms=on', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: true);
    });

    test('BCJ (x86) + LZMA2 chained filter archive', () async {
      final path = await create7z(
        'bcj_lzma2.7z',
        ['-m0=BCJ', '-m1=LZMA2', '-ms=on', '-mhc=on'],
      );
      await verifyAllEntries(path, expectSolidNonEmpty: true);
    });

    test('throws SevenZipException for unsupported codec (BZip2)', () async {
      final path = await create7z(
        'bzip2.7z',
        ['-m0=BZip2', '-ms=off', '-mhc=off'],
      );
      final archive = await SevenZipArchiveReader.open(path);
      final entry = await archive.findEntry(name: 'a_text.txt');
      expect(entry.compressionMethod, equals('BZip2'));
      expect(
        () => archive.extractEntry(entry: entry),
        throwsA(
          isA<SevenZipException>().having(
            (e) => e.message,
            'message',
            contains('BZip2'),
          ),
        ),
      );
    });

    test('throws SevenZipException for missing file, bad signature, missing entry',
        () async {
      expect(
        () => SevenZipArchiveReader.open('${tempDir.path}/does_not_exist.7z'),
        throwsA(isA<SevenZipException>()),
      );

      final badFile = File('${tempDir.path}/not_a_7z.bin');
      await badFile.writeAsBytes(List.filled(64, 0x42));
      expect(
        () => SevenZipArchiveReader.open(badFile.path),
        throwsA(isA<SevenZipException>()),
      );

      final validPath = await create7z('valid_for_lookup.7z', ['-mx=0']);
      final archive = await SevenZipArchiveReader.open(validPath);
      expect(
        () => archive.findEntry(name: 'non_existent_file.txt'),
        throwsA(isA<SevenZipException>()),
      );
    });
  });
}

