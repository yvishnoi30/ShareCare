import 'dart:io';


import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:saf/saf.dart';

/// One immediate child of a directory shown in the Windows folder browser.
///
/// Size is intentionally not queried while browsing. Calling stat() once per
/// entry creates thousands of extra filesystem operations in large folders.
class FolderBrowserItem {
  const FolderBrowserItem({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size = 0,
  });

  final String name;
  final String path;
  final bool isDirectory;
  final int size;
}

/// Selects folders and creates temporary ZIP archives for ShareCare.
///
/// Performance strategy:
/// - Windows directory browsing streams entries in batches without per-file
///   stat calls or a global sort.
/// - Windows/macOS ZIP creation walks the tree incrementally and stores files
///   without recompressing already-compressed media, avoiding an extra full
///   directory copy and reducing CPU time.
/// - Android writes SAF documents directly into the ZIP through temporary
///   file descriptors. It no longer copies every document to a staging tree
///   and then reads that entire tree a second time to create the ZIP.
/// - iOS remains delegated to its existing native folder-picker channel; its
///   native implementation must be optimized separately.
///
/// The source folder is never modified.
class FolderArchiveService {
  const FolderArchiveService._();

  static const MethodChannel _iosFolderChannel = MethodChannel(
    'sharecare/ios_folder_picker',
  );

  // ------------------------------------------------------------
  // PLATFORM ENTRY POINT
  // ------------------------------------------------------------

  static Future<PlatformFile?> pickAndCreateZip() async {
    if (Platform.isAndroid) {
      return _pickAndZipAndroid();
    }

    if (Platform.isIOS) {
      return _pickAndZipIOS();
    }

    return _pickAndZipPathBased();
  }

  // ------------------------------------------------------------
  // FAST WINDOWS DIRECTORY BROWSING
  // ------------------------------------------------------------

  /// Streams immediate children as the operating system enumerates them.
  ///
  /// Do not call File.stat() for every file here. The browser only needs names
  /// and item types. For directories with tens of thousands of entries this
  /// removes a serial metadata request per item and lets the UI render batches
  /// before enumeration completes.
  static Stream<FolderBrowserItem> streamDirectoryContents(
    String directoryPath,
  ) async* {
    final Directory directory = Directory(directoryPath);

    if (!await directory.exists()) {
      throw FileSystemException(
        'The selected directory does not exist.',
        directoryPath,
      );
    }

    await for (final FileSystemEntity entity in directory.list(
      recursive: false,
      followLinks: false,
    )) {
      if (entity is Directory) {
        yield FolderBrowserItem(
          name: _basename(entity.path),
          path: entity.path,
          isDirectory: true,
        );
      } else if (entity is File) {
        yield FolderBrowserItem(
          name: _basename(entity.path),
          path: entity.path,
          isDirectory: false,
        );
      }
      // Links are deliberately not followed or shown.
    }
  }

  /// Kept for compatibility with any existing caller that needs a full list.
  /// The Windows picker should use [streamDirectoryContents] instead.
  static Future<List<FolderBrowserItem>> listDirectoryContents(
    String directoryPath,
  ) {
    return streamDirectoryContents(directoryPath).toList();
  }

  /// Creates an archive from the folder selected in the Windows in-app picker.
  static Future<PlatformFile> createZipFromDirectoryPath(
    String selectedPath,
  ) async {
    final Directory source = Directory(selectedPath);

    if (!await source.exists()) {
      throw FileSystemException(
        'The selected folder no longer exists.',
        selectedPath,
      );
    }

    final String folderName = _safeName(_basename(source.path));
    final Directory temp = await getTemporaryDirectory();
    final String stamp = DateTime.now().microsecondsSinceEpoch.toString();
    final File zipFile = File(
      _join(temp.path, 'sharecare_${stamp}_$folderName.zip'),
    );

    await _writeZip(source, zipFile);

    return _asPlatformFile(zipFile, '$folderName.sharecare-folder.zip');
  }

  // ------------------------------------------------------------
  // iOS FOLDER PICKER
  // ------------------------------------------------------------

  static Future<PlatformFile?> _pickAndZipIOS() async {
    final Map<String, dynamic>? response = await _iosFolderChannel
        .invokeMapMethod<String, dynamic>('pickAndZipFolder');

    if (response == null) {
      return null;
    }

    final Object? pathValue = response['path'];
    final Object? folderNameValue = response['folderName'];

    if (pathValue is! String ||
        pathValue.isEmpty ||
        folderNameValue is! String) {
      throw StateError('The iOS folder picker returned invalid information.');
    }

    final File zipFile = File(pathValue);

    if (!await zipFile.exists()) {
      throw FileSystemException(
        'The generated folder ZIP could not be found.',
        pathValue,
      );
    }

    final String folderName = _safeName(folderNameValue);

    return PlatformFile(
      name: '$folderName.sharecare-folder.zip',
      path: zipFile.path,
      size: await zipFile.length(),
    );
  }

  // ------------------------------------------------------------
  // WINDOWS / MACOS PATH-BASED FOLDER PICKER
  // ------------------------------------------------------------

  static Future<PlatformFile?> _pickAndZipPathBased() async {
    final String? selectedPath = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Choose a folder to share',
    );

    if (selectedPath == null || selectedPath.isEmpty) {
      return null;
    }

    final Directory source = Directory(selectedPath);

    if (!await source.exists()) {
      throw FileSystemException(
        'The selected folder no longer exists.',
        selectedPath,
      );
    }

    final String folderName = _safeName(_basename(source.path));
    final Directory temp = await getTemporaryDirectory();
    final File zipFile = File(
      _join(
        temp.path,
        'sharecare_${DateTime.now().microsecondsSinceEpoch}_$folderName.zip',
      ),
    );

    await _writeZip(source, zipFile);

    return _asPlatformFile(zipFile, '$folderName.sharecare-folder.zip');
  }

  // ------------------------------------------------------------
  // FAST ANDROID SAF ZIP CREATION
  // ------------------------------------------------------------

  static Future<PlatformFile?> _pickAndZipAndroid() async {
    final Saf saf = Saf();
    final SafDocumentFile? selected = await saf.pickDirectory();

    if (selected == null) {
      return null;
    }

    final String folderName = _safeName(selected.name);
    final Directory temp = await getTemporaryDirectory();
    final String stamp = DateTime.now().microsecondsSinceEpoch.toString();
    final File zipFile = File(
      _join(temp.path, 'sharecare_${stamp}_$folderName.zip'),
    );

    final ZipFileEncoder encoder = ZipFileEncoder();
    encoder.create(zipFile.path, level: ZipFileEncoder.store);
    int fallbackIndex = 0;

    try {
      // Walk one directory at a time. SAF's list() returns child metadata in
      // one native query, unlike issuing a separate metadata request per file.
      final List<_SafDirectoryTask> pending = <_SafDirectoryTask>[
        _SafDirectoryTask(uri: selected.uri, relativePath: ''),
      ];

      while (pending.isNotEmpty) {
        final _SafDirectoryTask task = pending.removeLast();
        final List<SafDocumentFile> children = await saf.list(task.uri);

        for (final SafDocumentFile child in children) {
          final String segment = _safeArchiveSegment(child.name);
          final String relativePath = task.relativePath.isEmpty
              ? segment
              : '${task.relativePath}/$segment';

          if (child.isDir) {
            // Keep empty directories and their paths in the ZIP as well.
            encoder.addArchiveFile(
              ArchiveFile.directory('$relativePath/'),
            );
            pending.add(
              _SafDirectoryTask(
                uri: child.uri,
                relativePath: relativePath,
              ),
            );
          } else {
            // Use the provider's live descriptor path. This avoids copying the
            // original file into a staging directory before zipping it.
            SafOpenFd? descriptor;
            File? fallbackFile;
            try {
              descriptor = await saf.openFileDescriptor(child.uri, 'r');
            } on SafException {
              // A few document providers do not expose raw descriptors. Keep
              // those providers working with a one-file temporary fallback.
              fallbackFile = File(
                _join(
                  temp.path,
                  'sharecare_${stamp}_fallback_${fallbackIndex++}_'
                      '${_safeName(child.name)}',
                ),
              );
              try {
                await saf.copyToLocalFile(child.uri, fallbackFile.path);
              } catch (_) {
                try {
                  if (await fallbackFile.exists()) {
                    await fallbackFile.delete();
                  }
                } catch (_) {}
                rethrow;
              }
            }

            try {
              final File sourceFile = descriptor != null
                  ? File(descriptor.path)
                  : fallbackFile!;
              await encoder.addFile(
                sourceFile,
                relativePath,
                ZipFileEncoder.store,
              );
            } finally {
              if (descriptor != null) {
                await saf.closeFileDescriptor(descriptor.fd);
              }
              if (fallbackFile != null && await fallbackFile.exists()) {
                await fallbackFile.delete();
              }
            }
          }
        }
      }

      await encoder.close();
      return await _asPlatformFile(
        zipFile,
        '$folderName.sharecare-folder.zip',
      );
    } catch (_) {
      try {
        await encoder.close();
      } catch (_) {}

      try {
        if (await zipFile.exists()) {
          await zipFile.delete();
        }
      } catch (_) {}

      rethrow;
    }
  }

  // ------------------------------------------------------------
  // STREAMED PATH-BASED ZIP CREATION
  // ------------------------------------------------------------

  static Future<void> _writeZip(Directory source, File zipFile) async {
    final ZipFileEncoder encoder = ZipFileEncoder();

    // Store entries instead of spending CPU recompressing JPEG, PNG, MP4,
    // APK, PDF, ZIP and other data that is already compressed. This makes
    // archive generation substantially faster at the cost of a larger ZIP
    // for files that could otherwise compress well (for example TXT files).
    encoder.create(zipFile.path, level: ZipFileEncoder.store);

    try {
      final List<Directory> pending = <Directory>[source];

      // Iterative depth-first traversal avoids building one giant in-memory
      // list of every file before writing the first ZIP entry.
      while (pending.isNotEmpty) {
        final Directory current = pending.removeLast();

        await for (final FileSystemEntity entity in current.list(
          recursive: false,
          followLinks: false,
        )) {
          if (entity is Directory) {
            final String relativePath = _relativePath(source, entity.path);
            encoder.addArchiveFile(
              ArchiveFile.directory('$relativePath/'),
            );
            pending.add(entity);
          } else if (entity is File) {
            final String relativePath = _relativePath(source, entity.path);
            await encoder.addFile(
              entity,
              relativePath,
              ZipFileEncoder.store,
            );
          }
          // Do not follow symbolic links.
        }
      }

      await encoder.close();
    } catch (_) {
      try {
        await encoder.close();
      } catch (_) {}

      try {
        if (await zipFile.exists()) {
          await zipFile.delete();
        }
      } catch (_) {}

      rethrow;
    }
  }

  // ------------------------------------------------------------
  // PLATFORM FILE CONVERSION
  // ------------------------------------------------------------

  static Future<PlatformFile> _asPlatformFile(File file, String name) async {
    return PlatformFile(
      name: name,
      path: file.path,
      size: await file.length(),
    );
  }

  // ------------------------------------------------------------
  // PATH HELPERS
  // ------------------------------------------------------------

  static String _basename(String path) {
    final String normalized = path
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final int slash = normalized.lastIndexOf('/');
    return slash < 0 ? normalized : normalized.substring(slash + 1);
  }

  static String _relativePath(Directory root, String childPath) {
    String normalize(String value) => value.replaceAll('\\', '/');

    String rootPath = normalize(root.absolute.path);
    final String normalizedChild = normalize(File(childPath).absolute.path);

    while (rootPath.length > 1 &&
        rootPath.endsWith('/') &&
        !RegExp(r'^[A-Za-z]:/$').hasMatch(rootPath)) {
      rootPath = rootPath.substring(0, rootPath.length - 1);
    }

    final String prefix = rootPath.endsWith('/') ? rootPath : '$rootPath/';
    final bool isWithinRoot = Platform.isWindows
        ? normalizedChild.toLowerCase().startsWith(prefix.toLowerCase())
        : normalizedChild.startsWith(prefix);
    if (!isWithinRoot) {
      throw FormatException('A folder entry was outside the selected folder.');
    }

    final String relative = normalizedChild.substring(prefix.length);
    return _safeArchivePath(relative);
  }

  static String _safeArchiveSegment(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\')) {
      throw const FormatException(
        'The selected folder contains an invalid file or folder name.',
      );
    }
    return name;
  }

  static String _safeArchivePath(String path) {
    final String normalized = path.replaceAll('\\', '/');
    final List<String> parts = normalized.split('/');
    if (parts.isEmpty ||
        parts.any(
          (String part) =>
              part.isEmpty || part == '.' || part == '..',
        )) {
      throw const FormatException(
        'The selected folder contains an invalid relative path.',
      );
    }
    return parts.join('/');
  }

  static String _safeName(String name) {
    final String cleaned = name
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'[. ]+$'), '')
        .trim();
    return cleaned.isEmpty ? 'SharedFolder' : cleaned;
  }

  static String _join(String left, String right) {
    final String separator = Platform.pathSeparator;
    final String trimmedLeft = left.replaceFirst(RegExp(r'[\\/]+$'), '');
    final String trimmedRight = right.replaceAll(RegExp(r'^[\\/]+'), '');
    return '$trimmedLeft$separator$trimmedRight';
  }
}

class _SafDirectoryTask {
  const _SafDirectoryTask({required this.uri, required this.relativePath});

  final String uri;
  final String relativePath;
}
