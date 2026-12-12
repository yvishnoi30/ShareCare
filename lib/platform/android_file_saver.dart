import 'dart:io';

import 'package:saf/saf.dart';

import '../transfer/transfer_models.dart';
import '../utils/file_utils.dart';
import 'file_saver.dart';

/// Saves received files into one folder the user picks once.
///
/// The folder is chosen with the Android folder picker (SAF). After that every
/// file of a transfer is written there without any further dialog.
/// Only use this implementation on Android.
class AndroidFileSaver implements FileSaver {
  final Saf _saf = Saf();

  String? _destinationUri;

  @override
  bool get needsDestinationFolder => true;

  /// Readable form of the chosen folder, for example
  /// "Internal storage/Download/ShareCare".
  @override
  String? get destinationPath {
    final String? uri = _destinationUri;
    return uri == null ? null : _describeTreeUri(uri);
  }

  /// The SAF tree URI of the chosen folder. Null until a folder is chosen.
  String? get destinationUri => _destinationUri;

  @override
  Future<bool> chooseDestination() async {
    final SafDocumentFile? picked = await _saf.pickDirectory();

    if (picked == null) {
      return false;
    }

    _destinationUri = picked.uri;
    return true;
  }

  @override
  Future<StagedFile> createStagedFile(String safeName) async {
    final Directory directory =
        await Directory.systemTemp.createTemp('sharecare_');

    return StagedFile(
      file: File('${directory.path}${Platform.pathSeparator}$safeName'),
      ownedDirectory: directory,
    );
  }

  @override
  Future<SaveResult> commit(
    StagedFile staged,
    String safeName,
  ) async {
    final String? destination = _destinationUri;

    if (destination == null) {
      throw const TransferException('Choose a destination folder first.');
    }

    for (int attempt = 0; attempt < 10000; attempt++) {
      final String candidate = numberedFileName(safeName, attempt);

      // Never overwrite a file that is already in the folder.
      if (await _saf.child(destination, <String>[candidate]) != null) {
        continue;
      }

      await _saf.pasteLocalFile(
        staged.file.path,
        destination,
        candidate,
        mimeTypeForFile(candidate),
        overwrite: false,
      );

      // Make sure the file really arrived before reporting success.
      if (await _saf.child(destination, <String>[candidate]) == null) {
        throw const TransferException(
          'The file could not be written to the chosen folder. '
          'Choose the folder again and retry.',
        );
      }

      return SaveResult.saved(
        name: candidate,
        location: '${destinationPath ?? ''}/$candidate',
      );
    }

    throw const TransferException(
      'Could not find a free file name in the chosen folder.',
    );
  }

  static String _describeTreeUri(String uri) {
    try {
      final int start = uri.indexOf('/tree/');

      if (start < 0) return uri;

      String tree = uri.substring(start + '/tree/'.length);
      final int document = tree.indexOf('/document/');

      if (document >= 0) {
        tree = tree.substring(0, document);
      }

      tree = Uri.decodeComponent(tree);

      final int colon = tree.indexOf(':');

      if (colon < 0) return tree;

      final String volume = tree.substring(0, colon);
      final String rest = tree.substring(colon + 1);
      final String label =
          volume == 'primary' ? 'Internal storage' : 'SD card ($volume)';

      return rest.isEmpty ? label : '$label/$rest';
    } catch (_) {
      return uri;
    }
  }
}